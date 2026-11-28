import HackToolsFormal.Has.Assembler

namespace HackToolsFormal.M2h

/-- MSP430 addressing modes (`m2h/src/m2h/parser.py`). -/
inductive OperandType where
  | register
  | immediate
  | indirect
  | indirectAutoinc
  | indexed
  | absolute
  deriving Repr, BEq, DecidableEq

def OperandType.toTag : OperandType → String
  | .register        => "REGISTER"
  | .immediate       => "IMMEDIATE"
  | .indirect        => "INDIRECT"
  | .indirectAutoinc => "INDIRECT_AUTOINC"
  | .indexed         => "INDEXED"
  | .absolute        => "ABSOLUTE"

/-- Parsed MSP430 operand. -/
structure Operand where
  opType : OperandType
  value  : String
  reg    : Option String := none
  deriving Repr, BEq, DecidableEq

private def toLowerAsciiChar (c : Char) : Char :=
  if 'A' ≤ c && c ≤ 'Z' then Char.ofNat (c.toNat + 32) else c

def toLowerAscii (s : String) : String :=
  String.ofList (s.toList.map toLowerAsciiChar)

private def isSpaceChar (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r'

def trimAscii (s : String) : String :=
  let cs := s.toList.dropWhile isSpaceChar
  String.ofList (cs.reverse.dropWhile isSpaceChar).reverse

/-- Normalize MSP430 register aliases (`sp`, `pc`, `sr`, `cg`) to canonical `r0..r15`. -/
def normalizeRegisterName (name : String) : String :=
  match toLowerAscii (trimAscii name) with
  | "sp" => "r1"
  | "pc" => "r0"
  | "sr" => "r2"
  | "cg" => "r3"
  | r    => r

/-- Canonical list of MSP430 registers `r0`..`r15`. -/
def canonicalRegisters : List String :=
  ["r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7",
   "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]

/-- Check whether `name` denotes a valid MSP430 register (`r0..r15`, `sp`, `pc`, `sr`, `cg`). -/
def isRegister (name : String) : Bool :=
  canonicalRegisters.contains (normalizeRegisterName name)

/-- Map normalized MSP430 register name to Hack predefined symbol (`m2h/src/m2h/emitter.py`). -/
def regToHackSymbol (regName : String) : String :=
  match toLowerAscii regName with
  | "r0" | "pc" => "R0"
  | "r1" | "sp" => "SP"
  | "r2" | "sr" => "R2"
  | "r3" | "cg" => "R3"
  | r =>
    match r.toList with
    | 'r' :: rest => "R" ++ String.ofList rest
    | _ => r

/-- Sanitize symbols and labels for Hack Assembler compatibility (`m2h/src/m2h/emitter.py`). -/
def sanitizeSymbol (name : String) : String :=
  match name.toList with
  | [] => ""
  | '.' :: rest => "DOT_" ++ String.ofList rest
  | _ => name

private def stripOuterParens (s : String) : String :=
  let rec go (fuel : Nat) (cur : String) : String :=
    match fuel with
    | 0 => cur
    | n + 1 =>
      let cs := cur.toList
      match cs with
      | '(' :: rest =>
        match rest.reverse with
        | ')' :: innerRev => go n (trimAscii (String.ofList innerRev.reverse))
        | _ => cur
      | _ => cur
  go s.length s

private def stripRelocPrefix (s : String) : String :=
  let low := toLowerAscii s
  let prefixes := ["%llo(", "llo(", "%hlo(", "hlo(", "%lo(", "lo(", "%hi(", "hi(", "%ll(", "ll("]
  match prefixes.find? (fun p => low.startsWith p && s.endsWith ")") with
  | some p =>
    let inner := (s.toList.drop p.length).dropLast
    trimAscii (String.ofList inner)
  | none => s

/-- Normalize immediate expressions (e.g., `llo(-1)` → `-1`, `%lo(foo)` → `foo`, `(4)` → `4`). -/
def normalizeImmediateExpr (val : String) : String :=
  stripOuterParens (stripRelocPrefix (trimAscii val))

private def splitIndexed (s : String) : Option (String × String) :=
  let cs := s.toList
  if !s.endsWith ")" then none
  else
    let rec go (acc : List Char) : List Char → Option (String × String)
      | [] => none
      | '(' :: rest =>
        if acc.isEmpty then none
        else
          let inside := rest.dropLast
          if inside.contains ')' then none
          else some (trimAscii (String.ofList acc.reverse), trimAscii (String.ofList inside))
      | c :: rest => go (c :: acc) rest
    go [] cs

/-- Pure specification of `parse_operand` (`m2h/src/m2h/parser.py`). -/
def parseOperand (opStr : String) : Option Operand :=
  let s := trimAscii opStr
  if s.isEmpty then none
  else if s.startsWith "#" then
    let val := normalizeImmediateExpr (trimAscii (String.ofList (s.toList.drop 1)))
    some { opType := .immediate, value := val }
  else if s.startsWith "@" && s.endsWith "+" then
    let inner := String.ofList ((s.toList.drop 1).dropLast)
    let regName := normalizeRegisterName inner
    if isRegister regName then some { opType := .indirectAutoinc, value := regName }
    else none
  else if s.startsWith "@" then
    let inner := String.ofList (s.toList.drop 1)
    let regName := normalizeRegisterName inner
    if isRegister regName then some { opType := .indirect, value := regName }
    else none
  else
    match splitIndexed s with
    | some (offset, regRaw) =>
      let regName := normalizeRegisterName regRaw
      if isRegister regName then some { opType := .indexed, value := offset, reg := some regName }
      else none
    | none =>
      if s.startsWith "&" then
        some { opType := .absolute, value := trimAscii (String.ofList (s.toList.drop 1)) }
      else if isRegister s then
        some { opType := .register, value := normalizeRegisterName s }
      else
        some { opType := .absolute, value := s }

/-! ### Parser & Symbol Mapping Theorems -/

theorem normalizeRegisterName_aliases :
    normalizeRegisterName "sp" = "r1" ∧
    normalizeRegisterName "SP" = "r1" ∧
    normalizeRegisterName "pc" = "r0" ∧
    normalizeRegisterName "sr" = "r2" ∧
    normalizeRegisterName "cg" = "r3" := by
  decide

/-- `normalizeRegisterName` is idempotent on all 20 canonical and alias register names. -/
theorem normalizeRegisterName_idempotent_all :
    let allRegs := canonicalRegisters ++ ["sp", "pc", "sr", "cg", "SP", "PC", "SR", "CG"]
    allRegs.all (fun r => normalizeRegisterName (normalizeRegisterName r) == normalizeRegisterName r) = true := by
  decide

/-- Every valid MSP430 register maps via `regToHackSymbol` to a predefined symbol in `has`. -/
theorem regToHackSymbol_all_in_has_predefined :
    let allRegs := canonicalRegisters ++ ["sp", "pc", "sr", "cg"]
    allRegs.all (fun r => Has.symContains Has.predefinedSymbols (regToHackSymbol r)) = true := by
  decide

/-- `sanitizeSymbol` maps empty string to empty string and `.L2` to `DOT_L2`. -/
theorem sanitizeSymbol_examples :
    sanitizeSymbol "" = "" ∧
    sanitizeSymbol ".L2" = "DOT_L2" ∧
    sanitizeSymbol "main" = "main" := by
  decide

end HackToolsFormal.M2h
