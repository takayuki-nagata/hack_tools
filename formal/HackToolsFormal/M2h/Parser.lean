import HackToolsFormal.Has.Assembler

namespace HackToolsFormal.M2h

/-! ### Algebraic MSP430 Register Set (`r0..r15`) & Predefined Hack Symbol Mapping -/

/-- The 16 architectural registers of the MSP430 ISA (`r0..r15`). -/
inductive Reg where
  | r0  | r1  | r2  | r3
  | r4  | r5  | r6  | r7
  | r8  | r9  | r10 | r11
  | r12 | r13 | r14 | r15
  deriving Repr, BEq, DecidableEq

/-- Canonical lowercase register name (`"r0"`..`"r15"`). -/
def Reg.toCanonical : Reg → String
  | .r0  => "r0"  | .r1  => "r1"  | .r2  => "r2"  | .r3  => "r3"
  | .r4  => "r4"  | .r5  => "r5"  | .r6  => "r6"  | .r7  => "r7"
  | .r8  => "r8"  | .r9  => "r9"  | .r10 => "r10" | .r11 => "r11"
  | .r12 => "r12" | .r13 => "r13" | .r14 => "r14" | .r15 => "r15"

/-- Predefined Hack assembly symbol corresponding to each MSP430 register (`"R0"`, `"SP"`, `"R2"`..`"R15"`). -/
def Reg.hackSym : Reg → String
  | .r0  => "R0"  | .r1  => "SP"  | .r2  => "R2"  | .r3  => "R3"
  | .r4  => "R4"  | .r5  => "R5"  | .r6  => "R6"  | .r7  => "R7"
  | .r8  => "R8"  | .r9  => "R9"  | .r10 => "R10" | .r11 => "R11"
  | .r12 => "R12" | .r13 => "R13" | .r14 => "R14" | .r15 => "R15"

/-- 15-bit Data RAM address backing each virtual MSP430 register in Hack RAM
    (`r1` maps to `SP = RAM[0]`, `r2..r15` map to `R2..R15 = RAM[2..15]`).
    `r0` (`pc`) is not supported as a general data operand: both `m2h` (`reg_to_hack_symbol`
    raises `ValueError`) and the Lean model (`regToHackSymbol` returns `none`, propagated
    through `emitLoadOperand`/`emitStoreOperand`/`emitInstr`) reject `r0`/`pc` to avoid
    aliasing `RAM[0] = SP`. The `0#15` entry here is a placeholder excluded by `r ≠ .r0`
    in `StateMatchesRam` and all semantics-preservation theorems. -/
def Reg.ramAddr : Reg → BitVec 15
  | .r0  => 0#15  | .r1  => 0#15  | .r2  => 2#15  | .r3  => 3#15
  | .r4  => 4#15  | .r5  => 5#15  | .r6  => 6#15  | .r7  => 7#15
  | .r8  => 8#15  | .r9  => 9#15  | .r10 => 10#15 | .r11 => 11#15
  | .r12 => 12#15 | .r13 => 13#15 | .r14 => 14#15 | .r15 => 15#15

/-- MSP430 instruction operand width (`.w` 16-bit word vs `.b` 8-bit byte). -/
inductive OpWidth where
  | word
  | byte
  deriving Repr, BEq, DecidableEq

def OpWidth.toTag : OpWidth → String
  | .word => "W"
  | .byte => "B"

def OpWidth.isByte : OpWidth → Bool
  | .word => false
  | .byte => true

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

/-- Construct a register-direct `Operand` from an algebraic `Reg`. -/
def Reg.toOperand (r : Reg) : Operand :=
  { opType := .register, value := r.toCanonical }

/-- Parsed MSP430 assembly statement (label, directive, or width-tagged instruction). -/
structure Stmt where
  label         : Option String := none
  mnemonic      : Option String := none
  width         : OpWidth := .word
  operands      : List Operand := []
  directive     : Option String := none
  directiveArgs : List String := []
  deriving Repr, BEq, DecidableEq

/-! ### String Normalization & Register / Symbol Helpers -/

private def toLowerAsciiChar (c : Char) : Char :=
  if 'A' ≤ c && c ≤ 'Z' then Char.ofNat (c.toNat + 32) else c

def toLowerAscii (s : String) : String :=
  String.ofList (s.toList.map toLowerAsciiChar)

private def isSpaceChar (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r'

def trimAscii (s : String) : String :=
  let cs := s.toList.dropWhile isSpaceChar
  String.ofList (cs.reverse.dropWhile isSpaceChar).reverse

private def listStartsWith (cs pref : List Char) : Bool :=
  cs.take pref.length == pref

private def listEndsWith (cs suf : List Char) : Bool :=
  listStartsWith cs.reverse suf.reverse

/-- Normalize MSP430 register aliases (`sp`, `pc`, `sr`, `cg`) to canonical `r0..r15`. -/
def normalizeRegisterName (name : String) : String :=
  match toLowerAscii (trimAscii name) with
  | "sp" => "r1"
  | "pc" => "r0"
  | "sr" => "r2"
  | "cg" => "r3"
  | r    => r

/-- Parse a register name or alias into an algebraic `Reg`. -/
def Reg.parse? (name : String) : Option Reg :=
  match normalizeRegisterName name with
  | "r0"  => some .r0  | "r1"  => some .r1  | "r2"  => some .r2  | "r3"  => some .r3
  | "r4"  => some .r4  | "r5"  => some .r5  | "r6"  => some .r6  | "r7"  => some .r7
  | "r8"  => some .r8  | "r9"  => some .r9  | "r10" => some .r10 | "r11" => some .r11
  | "r12" => some .r12 | "r13" => some .r13 | "r14" => some .r14 | "r15" => some .r15
  | _     => none

/-- Canonical list of MSP430 registers `r0`..`r15`. -/
def canonicalRegisters : List String :=
  ["r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7",
   "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]

/-- Check whether `name` denotes a valid MSP430 register (`r0..r15`, `sp`, `pc`, `sr`, `cg`). -/
def isRegister (name : String) : Bool :=
  canonicalRegisters.contains (normalizeRegisterName name)

/-- Map normalized MSP430 register name (`r1..r15`) to Hack predefined symbol
    (`m2h/src/m2h/emitter.py`). Returns `none` for `r0`/`pc` because Hack `RAM[0]`
    is reserved for `SP` (`r1`). -/
def regToHackSymbol (regName : String) : Option String :=
  match toLowerAscii regName with
  | "r0" | "pc" => none
  | "r1" | "sp" => some "SP"
  | "r2" | "sr" => some "R2"
  | "r3" | "cg" => some "R3"
  | r =>
    match r.toList with
    | 'r' :: rest => some ("R" ++ String.ofList rest)
    | _ => some r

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
  let cs := s.toList
  let lowCs := (toLowerAscii s).toList
  let prefixes : List (List Char) :=
    ["%llo(", "llo(", "%hlo(", "hlo(", "%lo(", "lo(", "%hi(", "hi(", "%ll(", "ll("].map String.toList
  match prefixes.find? (fun p => listStartsWith lowCs p && listEndsWith cs [')']) with
  | some p =>
    let inner := (cs.drop p.length).dropLast
    trimAscii (String.ofList inner)
  | none => s

/-- Normalize immediate expressions (e.g., `llo(-1)` → `-1`, `%lo(foo)` → `foo`, `(4)` → `4`). -/
def normalizeImmediateExpr (val : String) : String :=
  stripOuterParens (stripRelocPrefix (trimAscii val))

private def splitIndexed (s : String) : Option (String × String) :=
  let cs := s.toList
  if !listEndsWith cs [')'] then none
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
  match s.toList with
  | [] => none
  | '#' :: rest =>
    let val := normalizeImmediateExpr (trimAscii (String.ofList rest))
    some { opType := .immediate, value := val }
  | '@' :: rest =>
    match rest.reverse with
    | '+' :: innerRev =>
      let regName := normalizeRegisterName (String.ofList innerRev.reverse)
      if isRegister regName then some { opType := .indirectAutoinc, value := regName }
      else none
    | _ =>
      let regName := normalizeRegisterName (String.ofList rest)
      if isRegister regName then some { opType := .indirect, value := regName }
      else none
  | cs =>
    match splitIndexed s with
    | some (offset, regRaw) =>
      let regName := normalizeRegisterName regRaw
      if isRegister regName then some { opType := .indexed, value := offset, reg := some regName }
      else none
    | none =>
      match cs with
      | '&' :: rest =>
        some { opType := .absolute, value := trimAscii (String.ofList rest) }
      | _ =>
        if isRegister s then
          some { opType := .register, value := normalizeRegisterName s }
        else
          some { opType := .absolute, value := s }

/-! ### Full Line & Source Assembly Parser (`clean_line`, `parse_line`, `parse_assembly`) -/

/-- Strip `;` and `//` line comments from a character list. -/
def stripAsmLineComment : List Char → List Char
  | [] => []
  | ';' :: _ => []
  | '/' :: '/' :: _ => []
  | c :: rest => c :: stripAsmLineComment rest

/-- Pure specification of `clean_line` (`m2h/src/m2h/parser.py`). -/
def cleanAsmLine (line : String) : String :=
  trimAscii (String.ofList (stripAsmLineComment line.toList))

/-- Strip C-style block comments `/* ... */` across multiple lines. -/
def stripBlockCommentsChars : Bool → List Char → List Char
  | _, [] => []
  | false, '/' :: '*' :: rest => stripBlockCommentsChars true rest
  | false, c :: rest => c :: stripBlockCommentsChars false rest
  | true, '*' :: '/' :: rest => stripBlockCommentsChars false rest
  | true, _ :: rest => stripBlockCommentsChars true rest

def stripBlockComments (source : String) : String :=
  String.ofList (stripBlockCommentsChars false source.toList)

/-- Normalize `{` instruction bundles (e.g. `CMP.W R13, R12 { JGE .L2`) into separate lines. -/
def splitBundledSource (source : String) : List String :=
  let noComments := stripBlockComments source
  let expanded := String.ofList (noComments.toList.map (fun c => if c == '{' then '\n' else c))
  expanded.splitOn "\n"

private def isLabelIdentChar (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') || ('0' ≤ c && c ≤ '9') ||
  c == '_' || c == '$' || c == '.'

/-- Split optional leading `label:` prefix if all characters before `:` are valid identifier chars. -/
def splitLeadingLabel (s : String) : Option String × String :=
  let rec go (acc : List Char) : List Char → Option (String × String)
    | [] => none
    | ':' :: rest =>
      if !acc.isEmpty && acc.all isLabelIdentChar then
        some (String.ofList acc.reverse, trimAscii (String.ofList rest))
      else
        none
    | c :: rest =>
      if isLabelIdentChar c then go (c :: acc) rest else none
  match go [] s.toList with
  | some (lbl, rem) => (some lbl, rem)
  | none => (none, s)

/-- Split the first whitespace-delimited token from the rest of a trimmed string. -/
def splitFirstToken (s : String) : String × String :=
  let cs := s.toList
  let tok := cs.takeWhile (fun c => !isSpaceChar c)
  let rem := cs.dropWhile (fun c => !isSpaceChar c)
  (String.ofList tok, trimAscii (String.ofList rem))

/-- Normalize an MSP430 mnemonic into its base lowercase name and `OpWidth` (`.w` vs `.b`). -/
def splitMnemonicWidth (rawMn : String) : String × OpWidth :=
  let cs := (toLowerAscii (trimAscii rawMn)).toList
  match cs.reverse with
  | 'b' :: '.' :: restRev => (String.ofList restRev.reverse, .byte)
  | 'w' :: '.' :: restRev => (String.ofList restRev.reverse, .word)
  | _ => (String.ofList cs, .word)

/-- Split comma-separated operand strings while respecting parentheses depth. -/
def splitOperandStrings (s : String) : List String :=
  let rec go (depth : Nat) (cur : List Char) (acc : List String) : List Char → List String
    | [] =>
      let last := trimAscii (String.ofList cur.reverse)
      let acc' := if last.isEmpty then acc else last :: acc
      acc'.reverse
    | '(' :: rest => go (depth + 1) ('(' :: cur) acc rest
    | ')' :: rest => go (depth - 1) (')' :: cur) acc rest
    | ',' :: rest =>
      if depth == 0 then
        let item := trimAscii (String.ofList cur.reverse)
        let acc' := if item.isEmpty then acc else item :: acc
        go 0 [] acc' rest
      else
        go depth (',' :: cur) acc rest
    | c :: rest => go depth (c :: cur) acc rest
  go 0 [] [] s.toList

/-- Pure specification of `parse_line` (`m2h/src/m2h/parser.py`), preserving `.w`/`.b` `OpWidth`. -/
def parseLine (line : String) : Option (Option Stmt) :=
  let cleaned := cleanAsmLine line
  if cleaned.isEmpty then some none
  else
    let (lblOpt, afterLbl) := splitLeadingLabel cleaned
    match afterLbl.toList with
    | [] =>
      some (some { label := lblOpt })
    | '.' :: _ =>
      let (dir, argStr) := splitFirstToken afterLbl
      let args :=
        if argStr.isEmpty then []
        else (argStr.splitOn ",").map trimAscii
      some (some { label := lblOpt, directive := some dir, directiveArgs := args })
    | _ =>
      let (mnRaw, opsRaw) := splitFirstToken afterLbl
      let (mn, width) := splitMnemonicWidth mnRaw
      let opStrs := if opsRaw.isEmpty then [] else splitOperandStrings opsRaw
      match opStrs.mapM parseOperand with
      | some ops =>
        some (some { label := lblOpt, mnemonic := some mn, width := width, operands := ops })
      | none => none

/-- Parse complete MSP430 assembly source text (handling `/* ... */` comments and `{` bundles). -/
def parseAssembly (source : String) : Option (List Stmt) := do
  let rawLines := splitBundledSource source
  let parsed ← rawLines.mapM parseLine
  return parsed.filterMap id

/-! ### Parser & Register Mapping Theorems -/

@[simp]
theorem Reg.parse?_toCanonical (r : Reg) :
    Reg.parse? r.toCanonical = some r := by
  cases r <;> decide

@[simp]
theorem Reg.hackSym_eq (r : Reg) (hr : r ≠ .r0) :
    regToHackSymbol r.toCanonical = some r.hackSym := by
  revert hr
  cases r <;> decide

@[simp]
theorem Reg.isNumeric_hackSym (r : Reg) :
    Has.isNumericValue r.hackSym = false := by
  cases r <;> decide

@[simp]
theorem Reg.symLookup_predefined (r : Reg) :
    Has.symLookup Has.predefinedSymbols r.hackSym = some r.ramAddr := by
  cases r <;> decide

@[simp]
theorem Reg.cleanLine_at (r : Reg) :
    Has.cleanLine ("@" ++ r.hackSym) = "@" ++ r.hackSym := by
  cases r <;> decide

@[simp]
theorem Reg.parseClean_at (r : Reg) :
    Has.parseCleanCommand ("@" ++ r.hackSym) = some (.aCmd r.hackSym) := by
  cases r <;> decide

/-- All 15 non-PC registers (`r1..r15`, corresponding to `SP` at `RAM[0]` and `R2..R15` at `RAM[2..15]`)
    have pairwise distinct Data RAM addresses. -/
theorem Reg.ramAddr_ne_of_ne (regA regB : Reg)
    (ha : regA ≠ .r0) (hb : regB ≠ .r0) (hne : regA ≠ regB) :
    regA.ramAddr ≠ regB.ramAddr := by
  revert ha hb hne
  cases regA <;> cases regB <;> decide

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

/-- Every non-PC MSP430 register (`r1..r15`, `sp`, `sr`, `cg`) maps via `regToHackSymbol`
    to a predefined symbol in `has`, while `r0` and `pc` are rejected (`none`). -/
theorem regToHackSymbol_all_in_has_predefined :
    let dataRegs := (canonicalRegisters.filter (· != "r0")) ++ ["sp", "sr", "cg"]
    dataRegs.all (fun r =>
      match regToHackSymbol r with
      | some sym => Has.symContains Has.predefinedSymbols sym
      | none => false) = true ∧
    regToHackSymbol "r0" = none ∧
    regToHackSymbol "pc" = none := by
  decide

/-- `sanitizeSymbol` maps empty string to empty string and `.L2` to `DOT_L2`. -/
theorem sanitizeSymbol_examples :
    sanitizeSymbol "" = "" ∧
    sanitizeSymbol ".L2" = "DOT_L2" ∧
    sanitizeSymbol "main" = "main" := by
  decide

/-- `splitMnemonicWidth` accurately distinguishes `.b` byte operations from `.w`/default word operations. -/
theorem splitMnemonicWidth_examples :
    splitMnemonicWidth "MOV.B" = ("mov", .byte) ∧
    splitMnemonicWidth "mov.b" = ("mov", .byte) ∧
    splitMnemonicWidth "MOV.W" = ("mov", .word) ∧
    splitMnemonicWidth "add"   = ("add", .word) := by
  decide

end HackToolsFormal.M2h
