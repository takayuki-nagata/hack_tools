import Std.Tactic.BVDecide
import HackToolsFormal.Hack.Vm
import HackToolsFormal.Has.Code
import HackToolsFormal.Has.Parser

namespace HackToolsFormal.Has

open HackCpuFormal.Hack
open HackToolsFormal.Hack

/-! ### Type-Safe 15-Bit Functional Symbol Table (`BitVec 15`) -/

/-- Functional symbol table storing 15-bit Hack addresses (`0..32767`).
    Typing addresses as `BitVec 15` structurally guarantees that every symbol
    resolves to a valid A-instruction `Instr.a addr` (`msb = false`). -/
abbrev SymTable := List (String × BitVec 15)

def symAdd (tbl : SymTable) (sym : String) (addr : BitVec 15) : SymTable :=
  (sym, addr) :: tbl

def symLookup (tbl : SymTable) (sym : String) : Option (BitVec 15) :=
  match tbl with
  | [] => none
  | (k, v) :: rest => if k == sym then some v else symLookup rest sym

def symContains (tbl : SymTable) (sym : String) : Bool :=
  (symLookup tbl sym).isSome

/-- Initial predefined symbol table matching `symbol_table_open()` (`has/symbol_table.c`). -/
def predefinedSymbols : SymTable :=
  let base : SymTable :=
    [ ("SP", 0x0000#15), ("LCL", 0x0001#15), ("ARG", 0x0002#15),
      ("THIS", 0x0003#15), ("THAT", 0x0004#15),
      ("SCREEN", 0x4000#15), ("KBD", 0x6000#15) ]
  let regs : SymTable :=
    (List.range 16).map (fun i => (s!"R{i}", BitVec.ofNat 15 i))
  regs ++ base

/-! ### Canonical 2-Pass Hack Assembler Specification -/

/-- Pass 1: collect `(LABEL)` addresses at current ROM instruction count (`pc`).
    Enforces:
    1. Valid symbol names (`isValidSymbolName sym`),
    2. No duplicate labels or shadowing of predefined symbols (`!symContains tbl sym`),
    3. 15-bit ROM address space bound (`pc < 32768` on instructions/labels, total ROM `≤ 32768`). -/
def pass1Go (pc : Nat) (tbl : SymTable) : List Command → Option SymTable
  | [] => if pc ≤ 32768 then some tbl else none
  | .aCmd _ :: rest =>
    if pc < 32768 then pass1Go (pc + 1) tbl rest else none
  | .cCmd _ _ _ :: rest =>
    if pc < 32768 then pass1Go (pc + 1) tbl rest else none
  | .lCmd sym :: rest =>
    if isValidSymbolName sym && !symContains tbl sym && pc < 32768 then
      pass1Go pc (symAdd tbl sym (BitVec.ofNat 15 pc)) rest
    else
      none

def pass1 (cmds : List Command) : Option SymTable :=
  pass1Go 0 predefinedSymbols cmds

/-- Pass 2 (Algebraic AST level): resolve A-instruction symbols/constants, allocate variables
    in `0x0010 .. 0x3FFF` (`16 .. 16383`, strictly below `SCREEN = 0x4000`), and parse
    C-instructions into canonical `HackCpuFormal.Hack.Instr` AST nodes. -/
def pass2InstrGo (varAddr : Nat) (tbl : SymTable) (acc : List Instr) :
    List Command → Option (List Instr × SymTable × Nat)
  | [] => some (acc.reverse, tbl, varAddr)
  | .lCmd _ :: rest => pass2InstrGo varAddr tbl acc rest
  | .aCmd sym :: rest =>
    if isNumericValue sym then
      match parseDecimalNat sym with
      | some val =>
        match encodeAInstr val with
        | some inst => pass2InstrGo varAddr tbl (inst :: acc) rest
        | none => none
      | none => none
    else
      match symLookup tbl sym with
      | some addr => pass2InstrGo varAddr tbl (.a addr :: acc) rest
      | none =>
        if isValidSymbolName sym && varAddr < 16384 then
          let addr := BitVec.ofNat 15 varAddr
          pass2InstrGo (varAddr + 1) (symAdd tbl sym addr) (.a addr :: acc) rest
        else
          none
  | .cCmd dest comp jump :: rest =>
    match encodeCInstr dest comp jump with
    | some inst => pass2InstrGo varAddr tbl (inst :: acc) rest
    | none => none

def pass2Instrs (cmds : List Command) (tbl : SymTable) : Option (List Instr) :=
  (pass2InstrGo 16 tbl [] cmds).map (·.1)

/-- Pass 2 (16-bit machine word level): encode the resolved `List Instr` via `Instr.encode`. -/
def pass2 (cmds : List Command) (tbl : SymTable) : Option (List (BitVec 16)) :=
  (pass2Instrs cmds tbl).map (List.map Instr.encode)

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

/-- Complete 2-pass Hack assembler producing canonical algebraic `Hack.Instr` AST list. -/
def assembleToInstrs (lines : List String) : Option (List Instr) := do
  let cmds ← parseSourceLines lines
  let tbl ← pass1 cmds
  pass2Instrs cmds tbl

/-- Complete 2-pass Hack assembler specification producing 16-bit machine words (`has/assembler.c`). -/
def assembleLines (lines : List String) : Option (List (BitVec 16)) :=
  (assembleToInstrs lines).map (List.map Instr.encode)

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

/-! ### Symbol Table & 2-Pass Symbol Resolution Correctness Proofs -/

@[simp]
theorem symLookup_symAdd_self (tbl : SymTable) (sym : String) (addr : BitVec 15) :
    symLookup (symAdd tbl sym addr) sym = some addr := by
  simp [symAdd, symLookup]

theorem symLookup_symAdd_ne (tbl : SymTable) (sym other : String) (addr : BitVec 15)
    (hne : sym ≠ other) :
    symLookup (symAdd tbl sym addr) other = symLookup tbl other := by
  have hbeq : (sym == other) = false := beq_eq_false_iff_ne.mpr hne
  simp [symAdd, symLookup, hbeq]

/-- Adding a fresh symbol (`symContains tbl sym = false`) preserves all existing bindings in `tbl`. -/
theorem symLookup_symAdd_of_not_contains (tbl : SymTable) (sym k : String)
    (addr v : BitVec 15) (hfresh : symContains tbl sym = false)
    (hk : symLookup tbl k = some v) :
    symLookup (symAdd tbl sym addr) k = some v := by
  have hne : sym ≠ k := by
    intro heq
    subst heq
    unfold symContains at hfresh
    simp [hk] at hfresh
  rw [symLookup_symAdd_ne tbl sym k addr hne, hk]

theorem predefined_symbols_spec :
    symLookup predefinedSymbols "SP" = some 0x0000#15 ∧
    symLookup predefinedSymbols "LCL" = some 0x0001#15 ∧
    symLookup predefinedSymbols "ARG" = some 0x0002#15 ∧
    symLookup predefinedSymbols "THIS" = some 0x0003#15 ∧
    symLookup predefinedSymbols "THAT" = some 0x0004#15 ∧
    symLookup predefinedSymbols "R0" = some 0x0000#15 ∧
    symLookup predefinedSymbols "R15" = some 0x000F#15 ∧
    symLookup predefinedSymbols "SCREEN" = some 0x4000#15 ∧
    symLookup predefinedSymbols "KBD" = some 0x6000#15 := by
  decide

/-- Pass 1 monotonically preserves every symbol binding already in `tbl`
    (because duplicate/shadowing label declarations are rejected). -/
theorem pass1Go_preserves_existing (pc : Nat) (tbl tbl' : SymTable) (cmds : List Command)
    (h1 : pass1Go pc tbl cmds = some tbl')
    (k : String) (v : BitVec 15) (hk : symLookup tbl k = some v) :
    symLookup tbl' k = some v := by
  induction cmds generalizing pc tbl with
  | nil =>
    unfold pass1Go at h1
    split at h1
    · injection h1 with h1'; subst h1'; exact hk
    · cases h1
  | cons cmd rest ih =>
    cases cmd with
    | aCmd _ =>
      unfold pass1Go at h1
      split at h1
      · exact ih (pc + 1) tbl h1 hk
      · cases h1
    | cCmd _ _ _ =>
      unfold pass1Go at h1
      split at h1
      · exact ih (pc + 1) tbl h1 hk
      · cases h1
    | lCmd sym =>
      unfold pass1Go at h1
      by_cases hcond : isValidSymbolName sym && !symContains tbl sym && decide (pc < 32768)
      · simp [hcond] at h1
        have hnot : symContains tbl sym = false := by
          revert hcond; cases isValidSymbolName sym <;> cases symContains tbl sym <;> simp
        have hk' := symLookup_symAdd_of_not_contains tbl sym k (BitVec.ofNat 15 pc) v hnot hk
        exact ih pc (symAdd tbl sym (BitVec.ofNat 15 pc)) h1 hk'
      · simp [hcond] at h1

/-- All 23 predefined symbols (`SP`, `LCL`, `ARG`, `THIS`, `THAT`, `R0..R15`, `SCREEN`, `KBD`)
    retain their exact architectural addresses after `pass1`. -/
theorem pass1_preserves_predefined (cmds : List Command) (tbl : SymTable)
    (h : pass1 cmds = some tbl) (k : String) (v : BitVec 15)
    (hpre : symLookup predefinedSymbols k = some v) :
    symLookup tbl k = some v :=
  pass1Go_preserves_existing 0 predefinedSymbols tbl cmds h k v hpre

/-- Collect all `(label, romPc)` pairs declared in a command sequence starting from `pc`. -/
def collectLabels (pc : Nat) : List Command → List (String × Nat)
  | [] => []
  | .aCmd _ :: rest => collectLabels (pc + 1) rest
  | .cCmd _ _ _ :: rest => collectLabels (pc + 1) rest
  | .lCmd sym :: rest => (sym, pc) :: collectLabels pc rest

/-- **Pass 1 Forward & Backward Label Resolution Theorem**:
    If `pass1Go pc tbl cmds = some tbl'`, then every label `(lbl)` declared at ROM instruction
    offset `targetPc` in `cmds` satisfies `targetPc < 32768` and resolves in `tbl'` to
    `some (BitVec.ofNat 15 targetPc)`. -/
theorem pass1Go_resolves_labels (pc : Nat) (tbl tbl' : SymTable) (cmds : List Command)
    (h1 : pass1Go pc tbl cmds = some tbl') :
    ∀ lbl targetPc, (lbl, targetPc) ∈ collectLabels pc cmds →
      targetPc < 32768 ∧ symLookup tbl' lbl = some (BitVec.ofNat 15 targetPc) := by
  induction cmds generalizing pc tbl with
  | nil =>
    intro lbl targetPc hmem
    simp [collectLabels] at hmem
  | cons cmd rest ih =>
    cases cmd with
    | aCmd _ =>
      unfold pass1Go at h1
      split at h1
      · intro lbl targetPc hmem
        simp only [collectLabels] at hmem
        exact ih (pc + 1) tbl h1 lbl targetPc hmem
      · cases h1
    | cCmd _ _ _ =>
      unfold pass1Go at h1
      split at h1
      · intro lbl targetPc hmem
        simp only [collectLabels] at hmem
        exact ih (pc + 1) tbl h1 lbl targetPc hmem
      · cases h1
    | lCmd sym =>
      unfold pass1Go at h1
      by_cases hcond : isValidSymbolName sym && !symContains tbl sym && decide (pc < 32768)
      · simp [hcond] at h1
        have hlt : pc < 32768 := by
          revert hcond
          cases isValidSymbolName sym <;> cases symContains tbl sym <;>
            cases hdec : decide (pc < 32768) <;> simp_all
        intro lbl targetPc hmem
        simp only [collectLabels, List.mem_cons] at hmem
        rcases hmem with heq | hrest
        · injection heq with hsym hpc
          subst hsym hpc
          refine ⟨hlt, ?_⟩
          exact pass1Go_preserves_existing targetPc (symAdd tbl lbl (BitVec.ofNat 15 targetPc)) tbl' rest h1
            lbl (BitVec.ofNat 15 targetPc) (symLookup_symAdd_self tbl lbl (BitVec.ofNat 15 targetPc))
        · exact ih pc (symAdd tbl sym (BitVec.ofNat 15 pc)) h1 lbl targetPc hrest
      · simp [hcond] at h1

/-- Top-level Pass 1 Label Resolution Correctness:
    Every `(lbl)` at ROM instruction index `targetPc` in `cmds` is mapped by `pass1 cmds`
    to `some (BitVec.ofNat 15 targetPc)`. -/
theorem pass1_label_pc_correct (cmds : List Command) (tbl : SymTable)
    (h : pass1 cmds = some tbl) (lbl : String) (targetPc : Nat)
    (hmem : (lbl, targetPc) ∈ collectLabels 0 cmds) :
    targetPc < 32768 ∧ symLookup tbl lbl = some (BitVec.ofNat 15 targetPc) :=
  pass1Go_resolves_labels 0 predefinedSymbols tbl cmds h lbl targetPc hmem

/-- Pass 2 monotonically preserves all existing symbol bindings in `tbl` and keeps `varAddr`
    monotonically increasing within `[varAddr, 16384]`. -/
theorem pass2InstrGo_preserves_and_bounds (varAddr varAddr' : Nat) (tbl tbl' : SymTable)
    (acc out : List Instr) (cmds : List Command)
    (h : pass2InstrGo varAddr tbl acc cmds = some (out, tbl', varAddr'))
    (hle : varAddr ≤ 16384) :
    varAddr ≤ varAddr' ∧ varAddr' ≤ 16384 ∧
    (∀ k v, symLookup tbl k = some v → symLookup tbl' k = some v) := by
  induction cmds generalizing varAddr tbl acc with
  | nil =>
    simp only [pass2InstrGo, Option.some.injEq, Prod.mk.injEq] at h
    rcases h with ⟨_, rfl, rfl⟩
    exact ⟨Nat.le_refl _, hle, fun _ _ hk => hk⟩
  | cons cmd rest ih =>
    cases cmd with
    | lCmd _ =>
      simp only [pass2InstrGo] at h
      exact ih varAddr tbl acc h hle
    | cCmd d c j =>
      simp only [pass2InstrGo] at h
      split at h
      · exact ih varAddr tbl _ h hle
      · cases h
    | aCmd sym =>
      simp only [pass2InstrGo] at h
      split at h
      · split at h
        · split at h
          · exact ih varAddr tbl _ h hle
          · cases h
        · cases h
      · cases hlook : symLookup tbl sym with
        | some addr =>
          rw [hlook] at h
          exact ih varAddr tbl _ h hle
        | none =>
          rw [hlook] at h
          by_cases hvar : isValidSymbolName sym && decide (varAddr < 16384)
          · simp [hvar] at h
            have hlt : varAddr < 16384 := by
              revert hvar
              cases isValidSymbolName sym <;> cases hdec : decide (varAddr < 16384) <;> simp_all
            have hnot : symContains tbl sym = false := by
              unfold symContains; simp [hlook]
            have ⟨h1, h2, h3⟩ := ih (varAddr + 1) (symAdd tbl sym (BitVec.ofNat 15 varAddr)) _ h (by omega)
            refine ⟨by omega, h2, ?_⟩
            intro k v hk
            apply h3 k v
            exact symLookup_symAdd_of_not_contains tbl sym k (BitVec.ofNat 15 varAddr) v hnot hk
          · simp [hvar] at h

/-- Element-wise correspondence between parsed `Command`s and resolved `Hack.Instr`s
    produced by Pass 2 under the final symbol table `tbl'`. -/
inductive Pass2CmdsMatch (tbl' : SymTable) : List Command → List Instr → Prop where
  | nil : Pass2CmdsMatch tbl' [] []
  | lCmd (sym : String) {cmds : List Command} {instrs : List Instr} :
      Pass2CmdsMatch tbl' cmds instrs →
      Pass2CmdsMatch tbl' (.lCmd sym :: cmds) instrs
  | aCmdNum (sym : String) (val : Nat) (inst : Instr) {cmds : List Command} {instrs : List Instr} :
      isNumericValue sym = true →
      parseDecimalNat sym = some val →
      encodeAInstr val = some inst →
      Pass2CmdsMatch tbl' cmds instrs →
      Pass2CmdsMatch tbl' (.aCmd sym :: cmds) (inst :: instrs)
  | aCmdSym (sym : String) (addr : BitVec 15) {cmds : List Command} {instrs : List Instr} :
      isNumericValue sym = false →
      symLookup tbl' sym = some addr →
      Pass2CmdsMatch tbl' cmds instrs →
      Pass2CmdsMatch tbl' (.aCmd sym :: cmds) (.a addr :: instrs)
  | cCmd (d c j : String) (inst : Instr) {cmds : List Command} {instrs : List Instr} :
      encodeCInstr d c j = some inst →
      Pass2CmdsMatch tbl' cmds instrs →
      Pass2CmdsMatch tbl' (.cCmd d c j :: cmds) (inst :: instrs)

/-- **Pass 2 Command-to-Instruction Soundness (`pass2InstrGo_sound`)**:
    When `pass2InstrGo varAddr tbl acc cmds = some (out, tbl', varAddr')` with `varAddr ≤ 16384`,
    `out` equals `acc.reverse ++ emitted` where every command in `cmds` maps element-wise to its
    exact resolved instruction in `emitted` under `tbl'`. -/
theorem pass2InstrGo_sound (varAddr varAddr' : Nat) (tbl tbl' : SymTable)
    (acc out : List Instr) (cmds : List Command)
    (h : pass2InstrGo varAddr tbl acc cmds = some (out, tbl', varAddr'))
    (hle : varAddr ≤ 16384) :
    ∃ emitted, out = acc.reverse ++ emitted ∧ Pass2CmdsMatch tbl' cmds emitted := by
  induction cmds generalizing varAddr tbl acc with
  | nil =>
    simp only [pass2InstrGo, Option.some.injEq, Prod.mk.injEq] at h
    rcases h with ⟨rfl, _, _⟩
    exact ⟨[], by simp, .nil⟩
  | cons cmd rest ih =>
    cases cmd with
    | lCmd sym =>
      simp only [pass2InstrGo] at h
      rcases ih varAddr tbl acc h hle with ⟨emitted, hout, hm⟩
      exact ⟨emitted, hout, .lCmd sym hm⟩
    | cCmd d c j =>
      simp only [pass2InstrGo] at h
      cases henc : encodeCInstr d c j with
      | none => simp [henc] at h
      | some inst =>
        simp only [henc] at h
        rcases ih varAddr tbl (inst :: acc) h hle with ⟨emitted, hout, hm⟩
        refine ⟨inst :: emitted, ?_, .cCmd d c j inst henc hm⟩
        simpa [List.reverse_cons, List.append_assoc] using hout
    | aCmd sym =>
      simp only [pass2InstrGo] at h
      cases hnum : isNumericValue sym with
      | true =>
        simp only [hnum, ↓reduceIte] at h
        cases hdec : parseDecimalNat sym with
        | none => simp [hdec] at h
        | some val =>
          simp only [hdec] at h
          cases henc : encodeAInstr val with
          | none => simp [henc] at h
          | some inst =>
            simp only [henc] at h
            rcases ih varAddr tbl (inst :: acc) h hle with ⟨emitted, hout, hm⟩
            refine ⟨inst :: emitted, ?_, .aCmdNum sym val inst hnum hdec henc hm⟩
            simpa [List.reverse_cons, List.append_assoc] using hout
      | false =>
        simp only [hnum, Bool.false_eq_true, ↓reduceIte] at h
        cases hlook : symLookup tbl sym with
        | some addr =>
          simp only [hlook] at h
          have ⟨_, _, hpres⟩ := pass2InstrGo_preserves_and_bounds varAddr varAddr' tbl tbl'
            (.a addr :: acc) out rest h hle
          rcases ih varAddr tbl (.a addr :: acc) h hle with ⟨emitted, hout, hm⟩
          refine ⟨.a addr :: emitted, ?_, .aCmdSym sym addr hnum (hpres sym addr hlook) hm⟩
          simpa [List.reverse_cons, List.append_assoc] using hout
        | none =>
          simp only [hlook] at h
          by_cases hvar : isValidSymbolName sym && decide (varAddr < 16384)
          · simp only [hvar, ↓reduceIte] at h
            have hlt : varAddr < 16384 := by
              revert hvar
              cases isValidSymbolName sym <;> cases hdec : decide (varAddr < 16384) <;> simp_all
            have ⟨_, _, hpres⟩ := pass2InstrGo_preserves_and_bounds (varAddr + 1) varAddr'
              (symAdd tbl sym (BitVec.ofNat 15 varAddr)) tbl'
              (.a (BitVec.ofNat 15 varAddr) :: acc) out rest h (by omega)
            have hsym' : symLookup tbl' sym = some (BitVec.ofNat 15 varAddr) :=
              hpres sym (BitVec.ofNat 15 varAddr) (symLookup_symAdd_self tbl sym _)
            rcases ih (varAddr + 1) (symAdd tbl sym (BitVec.ofNat 15 varAddr))
              (.a (BitVec.ofNat 15 varAddr) :: acc) h (by omega) with ⟨emitted, hout, hm⟩
            refine ⟨.a (BitVec.ofNat 15 varAddr) :: emitted, ?_, .aCmdSym sym _ hnum hsym' hm⟩
            simpa [List.reverse_cons, List.append_assoc] using hout
          · simp [hvar] at h

/-- Top-level Pass 2 Command Soundness: every command in `cmds` corresponds element-wise
    to its resolved instruction in `out` under the final symbol table `tbl'`. -/
theorem pass2_cmds_sound (cmds : List Command) (tbl tbl' : SymTable)
    (out : List Instr) (varAddr' : Nat)
    (h : pass2InstrGo 16 tbl [] cmds = some (out, tbl', varAddr')) :
    Pass2CmdsMatch tbl' cmds out := by
  rcases pass2InstrGo_sound 16 varAddr' tbl tbl' [] out cmds h (by decide) with ⟨emitted, hout, hm⟩
  simp only [List.reverse_nil, List.nil_append] at hout
  subst hout
  exact hm

/-- **Pass 2 Variable Allocation Distinctness & Range Invariant**:
    Every variable newly allocated by `pass2InstrGo` (absent from `tbl`, present in `tbl'`)
    receives an address in `[varAddr, varAddr')`, and distinct newly allocated variables
    receive strictly distinct RAM addresses. -/
theorem pass2InstrGo_var_alloc_distinct (varAddr varAddr' : Nat) (tbl tbl' : SymTable)
    (acc out : List Instr) (cmds : List Command)
    (h : pass2InstrGo varAddr tbl acc cmds = some (out, tbl', varAddr'))
    (hle : varAddr ≤ 16384) :
    (∀ k addr, symLookup tbl k = none → symLookup tbl' k = some addr →
      varAddr ≤ addr.toNat ∧ addr.toNat < varAddr') ∧
    (∀ k1 k2 a1 a2, k1 ≠ k2 →
      symLookup tbl k1 = none → symLookup tbl k2 = none →
      symLookup tbl' k1 = some a1 → symLookup tbl' k2 = some a2 →
      a1 ≠ a2) := by
  induction cmds generalizing varAddr tbl acc with
  | nil =>
    simp only [pass2InstrGo, Option.some.injEq, Prod.mk.injEq] at h
    rcases h with ⟨_, rfl, rfl⟩
    exact ⟨fun k _ h1 h2 => by simp [h1] at h2, fun k1 _ _ _ _ h1 _ h3 _ => by simp [h1] at h3⟩
  | cons cmd rest ih =>
    cases cmd with
    | lCmd _ =>
      simp only [pass2InstrGo] at h
      exact ih varAddr tbl acc h hle
    | cCmd d c j =>
      simp only [pass2InstrGo] at h
      split at h
      · exact ih varAddr tbl _ h hle
      · cases h
    | aCmd sym =>
      simp only [pass2InstrGo] at h
      split at h
      · split at h
        · split at h
          · exact ih varAddr tbl _ h hle
          · cases h
        · cases h
      · cases hlook : symLookup tbl sym with
        | some addr =>
          rw [hlook] at h
          exact ih varAddr tbl _ h hle
        | none =>
          rw [hlook] at h
          by_cases hvar : isValidSymbolName sym && decide (varAddr < 16384)
          · simp only [hvar, ↓reduceIte] at h
            have hlt : varAddr < 16384 := by
              revert hvar
              cases isValidSymbolName sym <;> cases hdec : decide (varAddr < 16384) <;> simp_all
            have hbounds := pass2InstrGo_preserves_and_bounds (varAddr + 1) varAddr'
              (symAdd tbl sym (BitVec.ofNat 15 varAddr)) tbl' _ out rest h (by omega)
            have ⟨hRange, hDist⟩ := ih (varAddr + 1) (symAdd tbl sym (BitVec.ofNat 15 varAddr)) _ h (by omega)
            have hsym' : symLookup tbl' sym = some (BitVec.ofNat 15 varAddr) :=
              hbounds.2.2 sym (BitVec.ofNat 15 varAddr) (symLookup_symAdd_self tbl sym _)
            have haddr_toNat : (BitVec.ofNat 15 varAddr).toNat = varAddr := by
              simp only [BitVec.toNat_ofNat]
              omega
            refine ⟨?_, ?_⟩
            · intro k addr hk_none hk_some
              by_cases hks : k = sym
              · subst hks
                rw [hsym'] at hk_some
                injection hk_some with heq
                subst heq
                omega
              · have hk1 : symLookup (symAdd tbl sym (BitVec.ofNat 15 varAddr)) k = none := by
                  rw [symLookup_symAdd_ne tbl sym k _ (Ne.symm hks), hk_none]
                have ⟨hlo, hhi⟩ := hRange k addr hk1 hk_some
                omega
            · intro k1 k2 a1 a2 hne hk1 hk2 ha1 ha2
              by_cases h1s : k1 = sym
              · subst h1s
                rw [hsym'] at ha1
                injection ha1 with heq1
                subst heq1
                have hk2' : symLookup (symAdd tbl k1 (BitVec.ofNat 15 varAddr)) k2 = none := by
                  rw [symLookup_symAdd_ne tbl k1 k2 _ hne, hk2]
                have ⟨hlo, _⟩ := hRange k2 a2 hk2' ha2
                intro heq
                have htn := congrArg BitVec.toNat heq
                omega
              · by_cases h2s : k2 = sym
                · subst h2s
                  rw [hsym'] at ha2
                  injection ha2 with heq2
                  subst heq2
                  have hk1' : symLookup (symAdd tbl k2 (BitVec.ofNat 15 varAddr)) k1 = none := by
                    rw [symLookup_symAdd_ne tbl k2 k1 _ (Ne.symm hne), hk1]
                  have ⟨hlo, _⟩ := hRange k1 a1 hk1' ha1
                  intro heq
                  have htn := congrArg BitVec.toNat heq
                  omega
                · have hk1' : symLookup (symAdd tbl sym (BitVec.ofNat 15 varAddr)) k1 = none := by
                    rw [symLookup_symAdd_ne tbl sym k1 _ (Ne.symm h1s), hk1]
                  have hk2' : symLookup (symAdd tbl sym (BitVec.ofNat 15 varAddr)) k2 = none := by
                    rw [symLookup_symAdd_ne tbl sym k2 _ (Ne.symm h2s), hk2]
                  exact hDist k1 k2 a1 a2 hne hk1' hk2' ha1 ha2
          · simp [hvar] at h

/-- **Top-Level Pass 2 Variable Non-Collision Theorem**:
    Starting from any Pass 1 symbol table `tbl`, every variable newly allocated in Pass 2
    receives a RAM address in `[16, 16384)` (disjoint from predefined `R0..R15`/`SP..THAT`
    in `0..15` and `SCREEN`/`KBD` in `≥ 16384`), distinct variables receive distinct addresses,
    and no predefined symbol or Pass 1 label binding in `tbl` is ever overwritten. -/
theorem pass2_vars_distinct_and_disjoint (cmds : List Command) (tbl tbl' : SymTable)
    (out : List Instr) (varAddr' : Nat)
    (h : pass2InstrGo 16 tbl [] cmds = some (out, tbl', varAddr')) :
    (∀ k v, symLookup tbl k = some v → symLookup tbl' k = some v) ∧
    (∀ k addr, symLookup tbl k = none → symLookup tbl' k = some addr →
      16 ≤ addr.toNat ∧ addr.toNat < 16384) ∧
    (∀ k1 k2 a1 a2, k1 ≠ k2 →
      symLookup tbl k1 = none → symLookup tbl k2 = none →
      symLookup tbl' k1 = some a1 → symLookup tbl' k2 = some a2 →
      a1 ≠ a2) := by
  have ⟨_, hle, hpres⟩ := pass2InstrGo_preserves_and_bounds 16 varAddr' tbl tbl' [] out cmds h (by decide)
  have ⟨hRange, hDist⟩ := pass2InstrGo_var_alloc_distinct 16 varAddr' tbl tbl' [] out cmds h (by decide)
  refine ⟨hpres, ?_, hDist⟩
  intro k addr hk_none hk_some
  have ⟨hlo, hhi⟩ := hRange k addr hk_none hk_some
  omega

/-! ### Assembled Binary Validity, Length, and Formatter Roundtrip Theorems -/

/-- Count of ROM-emitting instructions (A and C commands; labels emit 0 words). -/
def countRomInstructions : List Command → Nat
  | [] => 0
  | .lCmd _ :: rest => countRomInstructions rest
  | .aCmd _ :: rest => 1 + countRomInstructions rest
  | .cCmd _ _ _ :: rest => 1 + countRomInstructions rest

private theorem pass2InstrGo_length (varAddr varAddr' : Nat) (tbl tbl' : SymTable)
    (acc out : List Instr) (cmds : List Command)
    (h : pass2InstrGo varAddr tbl acc cmds = some (out, tbl', varAddr')) :
    out.length = acc.length + countRomInstructions cmds := by
  induction cmds generalizing varAddr tbl acc with
  | nil =>
    simp only [pass2InstrGo, Option.some.injEq, Prod.mk.injEq] at h
    rcases h with ⟨rfl, _, _⟩
    simp [countRomInstructions]
  | cons cmd rest ih =>
    cases cmd with
    | lCmd _ =>
      simp only [pass2InstrGo] at h
      simpa [countRomInstructions] using ih varAddr tbl acc h
    | aCmd sym =>
      simp only [pass2InstrGo] at h
      split at h
      · split at h
        · split at h
          · have hlen := ih varAddr tbl _ h
            simp only [List.length_cons, countRomInstructions] at hlen ⊢; omega
          · cases h
        · cases h
      · split at h
        · have hlen := ih varAddr tbl _ h
          simp only [List.length_cons, countRomInstructions] at hlen ⊢; omega
        · split at h
          · have hlen := ih (varAddr + 1) _ _ h
            simp only [List.length_cons, countRomInstructions] at hlen ⊢; omega
          · cases h
    | cCmd dest comp jump =>
      simp only [pass2InstrGo] at h
      split at h
      · have hlen := ih varAddr tbl _ h
        simp only [List.length_cons, countRomInstructions] at hlen ⊢; omega
      · cases h

/-- Pass 2 emits exactly one 16-bit word per A/C instruction and zero words for labels. -/
theorem pass2_length_eq_rom_count (cmds : List Command) (tbl : SymTable)
    (out : List (BitVec 16)) (h : pass2 cmds tbl = some out) :
    out.length = countRomInstructions cmds := by
  unfold pass2 pass2Instrs at h
  cases hp : pass2InstrGo 16 tbl [] cmds with
  | none => simp [hp] at h
  | some res =>
    rcases res with ⟨instrs, tbl', varAddr'⟩
    simp [hp] at h
    subst h
    have hlen := pass2InstrGo_length 16 varAddr' tbl tbl' [] instrs cmds hp
    simpa using hlen

/-- **ISA Validity of Assembled Binaries (`assembleLines_all_valid`)**:
    Every 16-bit machine word in a ROM image produced by `assembleLines` is a valid
    canonical Hack ISA instruction (`Hack.isValidInstr w = true`, i.e., `IsValidRom rom`). -/
theorem assembleLines_all_valid (lines : List String) (rom : List (BitVec 16))
    (h : assembleLines lines = some rom) :
    IsValidRom rom := by
  unfold assembleLines at h
  cases ha : assembleToInstrs lines with
  | none => simp [ha] at h
  | some instrs =>
    simp [ha] at h
    subst h
    intro w hw
    rcases List.mem_map.mp hw with ⟨i, _, rfl⟩
    exact Instr.isValid_encode i

/-- Decoding every word of `instrs.map Instr.encode` via `Instr.decode?` recovers the exact
    algebraic instruction AST list `instrs`. -/
theorem encode_filterMap_decode?_roundtrip (instrs : List Instr) :
    (instrs.map Instr.encode).filterMap Instr.decode? = instrs := by
  induction instrs with
  | nil => rfl
  | cons i rest ih =>
    simp [Instr.decode?_encode, ih]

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
