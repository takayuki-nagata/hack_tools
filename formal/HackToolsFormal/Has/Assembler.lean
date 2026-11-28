import Std.Tactic.BVDecide
import HackToolsFormal.Has.Code
import HackToolsFormal.Has.Parser

namespace HackToolsFormal.Has

/-- Functional symbol table mirroring `has/symbol_table.c` (prepend + first-match lookup). -/
abbrev SymTable := List (String × BitVec 16)

def symAdd (tbl : SymTable) (sym : String) (addr : BitVec 16) : SymTable :=
  (sym, addr) :: tbl

def symLookup (tbl : SymTable) (sym : String) : Option (BitVec 16) :=
  match tbl with
  | [] => none
  | (k, v) :: rest => if k == sym then some v else symLookup rest sym

def symContains (tbl : SymTable) (sym : String) : Bool :=
  (symLookup tbl sym).isSome

/-- Initial predefined symbol table matching `symbol_table_open()` (`has/symbol_table.c`). -/
def predefinedSymbols : SymTable :=
  let base : SymTable :=
    [ ("SP", 0x0000#16), ("LCL", 0x0001#16), ("ARG", 0x0002#16),
      ("THIS", 0x0003#16), ("THAT", 0x0004#16),
      ("SCREEN", 0x4000#16), ("KBD", 0x6000#16) ]
  let regs : SymTable :=
    (List.range 16).map (fun i => (s!"R{i}", BitVec.ofNat 16 i))
  regs ++ base

/-- Pass 1: collect `(LABEL)` addresses at current ROM instruction count (`pc`). -/
def pass1Go (pc : Nat) (tbl : SymTable) : List Command → Option SymTable
  | [] => some tbl
  | .aCmd _ :: rest => pass1Go (pc + 1) tbl rest
  | .cCmd _ _ _ :: rest => pass1Go (pc + 1) tbl rest
  | .lCmd sym :: rest =>
    if isValidSymbolName sym then
      pass1Go pc (symAdd tbl sym (BitVec.ofNat 16 pc)) rest
    else
      none

def pass1 (cmds : List Command) : Option SymTable :=
  pass1Go 0 predefinedSymbols cmds

/-- Pass 2: resolve A-instruction symbols/constants, allocate variables from `0x0010`,
    and encode C-instructions into 16-bit Hack machine words. -/
def pass2Go (varAddr : Nat) (tbl : SymTable) (acc : List (BitVec 16)) :
    List Command → Option (List (BitVec 16))
  | [] => some acc.reverse
  | .lCmd _ :: rest => pass2Go varAddr tbl acc rest
  | .aCmd sym :: rest =>
    if isNumericValue sym then
      match parseDecimalNat sym with
      | some val =>
        match encodeA val with
        | some word => pass2Go varAddr tbl (word :: acc) rest
        | none => none
      | none => none
    else
      match symLookup tbl sym with
      | some addr => pass2Go varAddr tbl (addr :: acc) rest
      | none =>
        if isValidSymbolName sym then
          let addr := BitVec.ofNat 16 varAddr
          pass2Go (varAddr + 1) (symAdd tbl sym addr) (addr :: acc) rest
        else
          none
  | .cCmd dest comp jump :: rest =>
    match codeDest dest, codeComp comp, codeJump jump with
    | some d, some c, some j =>
      pass2Go varAddr tbl (codeCompose d c j :: acc) rest
    | _, _, _ => none

def pass2 (cmds : List Command) (tbl : SymTable) : Option (List (BitVec 16)) :=
  pass2Go 16 tbl [] cmds

/-- Parse raw source lines into commands (ignoring blank/comment-only lines). -/
def parseSourceLines (lines : List String) : Option (List Command) :=
  let rec go (acc : List Command) : List String → Option (List Command)
    | [] => some acc.reverse
    | line :: rest =>
      let cleaned := cleanLine line
      if cleaned.isEmpty then go acc rest
      else
        match parseCleanCommand cleaned with
        | some cmd => go (cmd :: acc) rest
        | none => none
  go [] lines

/-- Complete 2-pass Hack assembler specification (`has/assembler.c`). -/
def assembleLines (lines : List String) : Option (List (BitVec 16)) := do
  let cmds ← parseSourceLines lines
  let tbl ← pass1 cmds
  pass2 cmds tbl

/-! ### Output Formatters (`has/output_formatter.c`) -/

/-- Format a 16-bit word as a 16-character `'0'`/`'1'` string (`HACK` format). -/
def formatHackWord (w : BitVec 16) : String :=
  let rec go (k : Nat) (acc : List Char) : List Char :=
    match k with
    | 0 => acc
    | k' + 1 =>
      let ch := if w.getLsbD k' then '1' else '0'
      go k' (ch :: acc)
  String.ofList (go 16 []).reverse

/-- Parse a 16-character `'0'`/`'1'` string back to `BitVec 16`. -/
def parseHackWord (s : String) : Option (BitVec 16) :=
  let cs := s.toList
  if cs.length != 16 then none
  else
    let rec go (acc : Nat) : List Char → Option (BitVec 16)
      | [] => some (BitVec.ofNat 16 acc)
      | '0' :: rest => go (acc * 2) rest
      | '1' :: rest => go (acc * 2 + 1) rest
      | _ :: _ => none
    go 0 cs

/-- Format a 16-bit word as big-endian `(upper, lower)` bytes (`RAW` format). -/
def formatRawWord (w : BitVec 16) : BitVec 8 × BitVec 8 :=
  (w.extractLsb' 8 8, w.extractLsb' 0 8)

private def lowerHexDigit (n : Nat) : Char :=
  match n % 16 with
  | 0  => '0' | 1  => '1' | 2  => '2' | 3  => '3'
  | 4  => '4' | 5  => '5' | 6  => '6' | 7  => '7'
  | 8  => '8' | 9  => '9' | 10 => 'a' | 11 => 'b'
  | 12 => 'c' | 13 => 'd' | 14 => 'e' | _  => 'f'

/-- Format a 16-bit word as 4 lowercase hex digits (`COE` format `%04x`). -/
def formatCoeWord (w : BitVec 16) : String :=
  let n := w.toNat
  String.ofList
    [ lowerHexDigit ((n >>> 12) &&& 0xF)
    , lowerHexDigit ((n >>> 8) &&& 0xF)
    , lowerHexDigit ((n >>> 4) &&& 0xF)
    , lowerHexDigit (n &&& 0xF) ]

/-! ### Assembler & Formatter Theorems -/

theorem predefined_symbols_spec :
    symLookup predefinedSymbols "SP" = some 0x0000#16 ∧
    symLookup predefinedSymbols "LCL" = some 0x0001#16 ∧
    symLookup predefinedSymbols "ARG" = some 0x0002#16 ∧
    symLookup predefinedSymbols "THIS" = some 0x0003#16 ∧
    symLookup predefinedSymbols "THAT" = some 0x0004#16 ∧
    symLookup predefinedSymbols "R0" = some 0x0000#16 ∧
    symLookup predefinedSymbols "R15" = some 0x000F#16 ∧
    symLookup predefinedSymbols "SCREEN" = some 0x4000#16 ∧
    symLookup predefinedSymbols "KBD" = some 0x6000#16 := by
  decide

/-- Count of ROM-emitting instructions (A and C commands; labels emit 0 words). -/
def countRomInstructions : List Command → Nat
  | [] => 0
  | .lCmd _ :: rest => countRomInstructions rest
  | .aCmd _ :: rest => 1 + countRomInstructions rest
  | .cCmd _ _ _ :: rest => 1 + countRomInstructions rest

private theorem pass2Go_length (varAddr : Nat) (tbl : SymTable)
    (acc : List (BitVec 16)) (cmds : List Command) (out : List (BitVec 16))
    (h : pass2Go varAddr tbl acc cmds = some out) :
    out.length = acc.length + countRomInstructions cmds := by
  induction cmds generalizing varAddr tbl acc with
  | nil =>
    simp only [pass2Go, Option.some.injEq] at h
    subst h
    simp [countRomInstructions]
  | cons cmd rest ih =>
    cases cmd with
    | lCmd sym =>
      simp only [pass2Go] at h
      simpa [countRomInstructions] using ih varAddr tbl acc h
    | aCmd sym =>
      simp only [pass2Go] at h
      split at h
      · split at h
        · split at h
          · have hlen := ih varAddr tbl _ h
            simp only [List.length_cons, countRomInstructions] at hlen ⊢
            omega
          · cases h
        · cases h
      · split at h
        · have hlen := ih varAddr tbl _ h
          simp only [List.length_cons, countRomInstructions] at hlen ⊢
          omega
        · split at h
          · have hlen := ih (varAddr + 1) _ _ h
            simp only [List.length_cons, countRomInstructions] at hlen ⊢
            omega
          · cases h
    | cCmd dest comp jump =>
      simp only [pass2Go] at h
      split at h
      · have hlen := ih varAddr tbl _ h
        simp only [List.length_cons, countRomInstructions] at hlen ⊢
        omega
      · cases h

/-- Pass 2 emits exactly one 16-bit word per A/C instruction and zero words for labels. -/
theorem pass2_length_eq_rom_count (cmds : List Command) (tbl : SymTable)
    (out : List (BitVec 16)) (h : pass2 cmds tbl = some out) :
    out.length = countRomInstructions cmds := by
  have hlen := pass2Go_length 16 tbl [] cmds out h
  simpa using hlen

/-- `RAW` big-endian byte formatting is strictly invertible for all 16-bit words. -/
theorem formatRawWord_roundtrip (w : BitVec 16) :
    let (hi, lo) := formatRawWord w
    (hi ++ lo).cast (by decide) = w := by
  simp only [formatRawWord]
  bv_decide

/-- `formatCoeWord` always produces a 4-character hex string. -/
theorem formatCoeWord_length (w : BitVec 16) :
    (formatCoeWord w).length = 4 := by
  simp [formatCoeWord]

end HackToolsFormal.Has
