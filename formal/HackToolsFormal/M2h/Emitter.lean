import Std.Tactic.BVDecide
import HackCpuFormal.Hack.Types
import HackCpuFormal.Hack.Decode
import HackCpuFormal.Hack.Alu
import HackCpuFormal.Hack.Cpu
import HackToolsFormal.Hack.Vm
import HackToolsFormal.Has.Code
import HackToolsFormal.Has.Assembler
import HackToolsFormal.M2h.Parser

namespace HackToolsFormal.M2h

open HackCpuFormal.Hack
open HackToolsFormal.Hack
open HackToolsFormal.Has

/-- Startup sequence (`m2h/src/m2h/crt0.py`). -/
def generateCrt0 (stackStart : Nat := 16384) (entryPoint : String := "main") : List String :=
  [ "// === Runtime Startup (crt0) ==="
  , s!"@{stackStart}"
  , "D=A"
  , "@SP"
  , "M=D"
  , "// Call entry point"
  , "@__HALT"
  , "D=A"
  , "@SP"
  , "M=M-1"
  , "A=M"
  , "M=D"
  , s!"@{entryPoint}"
  , "0;JMP"
  , "(__HALT)"
  , "@__HALT"
  , "0;JMP"
  , "// === End of Startup ===" ]

private def parseSignedInt (s : String) : Option Int :=
  let t := trimAscii s
  match t.toList with
  | [] => none
  | '-' :: rest =>
    match parseDecimalNat (String.ofList rest) with
    | some n => some (-(n : Int))
    | none => none
  | _ =>
    match parseDecimalNat t with
    | some n => some (n : Int)
    | none => none

/-- Pure specification of `HackEmitter.emit_load_operand` (`m2h/src/m2h/emitter.py`). -/
def emitLoadOperand (op : Operand) (isByte : Bool := false) : List String :=
  match op.opType with
  | .register =>
    let sym := regToHackSymbol op.value
    [s!"@{sym}", "D=M"]
  | .immediate =>
    let valStr := trimAscii op.value
    match parseSignedInt valStr with
    | some 0 => ["@0", "D=A"]
    | some 1 => ["@1", "D=A"]
    | some (-1) => ["D=-1"]
    | some n =>
      if n < 0 then [s!"@{-n}", "D=-A"]
      else [s!"@{n}", "D=A"]
    | none =>
      let sym := sanitizeSymbol valStr
      [s!"@{sym}", "D=A"]
  | .indirect =>
    let sym := regToHackSymbol op.value
    [s!"@{sym}", "A=M", "D=M"]
  | .indirectAutoinc =>
    let sym := regToHackSymbol op.value
    if isByte then
      [s!"@{sym}", "A=M", "D=M", s!"@{sym}", "M=M+1"]
    else
      [s!"@{sym}", "A=M", "D=M", s!"@{sym}", "M=M+1", s!"@{sym}", "M=M+1"]
  | .indexed =>
    let sym := regToHackSymbol (op.reg.getD "r0")
    if op.value == "0" then
      [s!"@{sym}", "A=M", "D=M"]
    else
      let loadOffset :=
        match parseSignedInt op.value with
        | some (-1) => ["D=-1"]
        | some 1 => ["@1", "D=A"]
        | some n => if n < 0 then [s!"@{-n}", "D=-A"] else [s!"@{n}", "D=A"]
        | none => [s!"@{sanitizeSymbol op.value}", "D=A"]
      loadOffset ++ [s!"@{sym}", "A=D+M", "D=M"]
  | .absolute =>
    let sym := sanitizeSymbol (trimAscii op.value)
    [s!"@{sym}", "D=M"]

/-- Pure specification of `HackEmitter.emit_store_operand` (`m2h/src/m2h/emitter.py`). -/
def emitStoreOperand (op : Operand) : Option (List String) :=
  match op.opType with
  | .register =>
    let sym := regToHackSymbol op.value
    some [s!"@{sym}", "M=D"]
  | .indirect =>
    let sym := regToHackSymbol op.value
    some [s!"@{sym}", "A=M", "M=D"]
  | .indexed =>
    let sym := regToHackSymbol (op.reg.getD "r0")
    if op.value == "0" then
      some [s!"@{sym}", "A=M", "M=D"]
    else
      let loadOffset :=
        match parseSignedInt op.value with
        | some (-1) => ["D=-1"]
        | some 1 => ["@1", "D=A"]
        | some n => if n < 0 then [s!"@{-n}", "D=-A"] else [s!"@{n}", "D=A"]
        | none => [s!"@{sanitizeSymbol op.value}", "D=A"]
      some (["@__M2H_TMP_VAL", "M=D"] ++ loadOffset ++
        [ s!"@{sym}", "D=D+M", "@__M2H_TMP_ADDR", "M=D"
        , "@__M2H_TMP_VAL", "D=M", "@__M2H_TMP_ADDR", "A=M", "M=D" ])
  | .absolute =>
    let sym := sanitizeSymbol (trimAscii op.value)
    some [s!"@{sym}", "M=D"]
  | _ => none

/-- Pure specification of core MSP430 instruction emission (without label prefix). -/
def emitInstr (mn : String) (ops : List Operand) (callCounter : Nat := 0) :
    Option (List String × Nat) :=
  match mn, ops with
  | "mov", [src, dst] => do
    let st ← emitStoreOperand dst
    return (emitLoadOperand src ++ st, callCounter)
  | "add", [src, dst] => do
    if src.opType == .immediate && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      if src.value == "1" then return ([s!"@{sym}", "M=M+1"], callCounter)
      if src.value == "-1" then return ([s!"@{sym}", "M=M-1"], callCounter)
    let ld := emitLoadOperand src
    if dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D+M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D+M"] ++ st, callCounter)
  | "sub", [src, dst] => do
    if src.opType == .immediate && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      if src.value == "1" then return ([s!"@{sym}", "M=M-1"], callCounter)
      if src.value == "-1" then return ([s!"@{sym}", "M=M+1"], callCounter)
    let ld := emitLoadOperand src
    if dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=M-D"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D-M"] ++ st, callCounter)
  | "and", [src, dst] => do
    let ld := emitLoadOperand src
    if dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D&M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D&M"] ++ st, callCounter)
  | "bis", [src, dst] => do
    let ld := emitLoadOperand src
    if dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D|M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D|M"] ++ st, callCounter)
  | "bic", [src, dst] => do
    let ld := emitLoadOperand src ++ ["D=!D"]
    if dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D&M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D&M"] ++ st, callCounter)
  | "xor", [src, dst] => do
    let st ← emitStoreOperand dst
    return (emitLoadOperand src ++ ["@__M2H_TMP_A", "M=D"] ++
            emitLoadOperand dst ++ ["@__M2H_TMP_B", "M=D"] ++
            ["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D|M", "@__M2H_TMP_OR", "M=D"] ++
            ["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D&M", "D=!D"] ++
            ["@__M2H_TMP_OR", "D=D&M"] ++ st, callCounter)
  | "clr", [dst] => do
    let st ← emitStoreOperand dst
    return (["@0", "D=A"] ++ st, callCounter)
  | "inc", [dst] => do
    if dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=M+1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["D=D+1"] ++ st, callCounter)
  | "incd", [dst] => do
    if dst.opType == .register then
      let s := regToHackSymbol dst.value
      return ([s!"@{s}", "M=M+1", s!"@{s}", "M=M+1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["D=D+1", "D=D+1"] ++ st, callCounter)
  | "dec", [dst] => do
    if dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=M-1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["D=D-1"] ++ st, callCounter)
  | "decd", [dst] => do
    if dst.opType == .register then
      let s := regToHackSymbol dst.value
      return ([s!"@{s}", "M=M-1", s!"@{s}", "M=M-1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["D=D-1", "D=D-1"] ++ st, callCounter)
  | "inv", [dst] => do
    if dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=!M"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["D=!D"] ++ st, callCounter)
  | "neg", [dst] => do
    if dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=-M"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["D=-D"] ++ st, callCounter)
  | "tst", [dst] => some (emitLoadOperand dst, callCounter)
  | "cmp", [src, dst] =>
    let ld := emitLoadOperand src
    if dst.opType == .register then
      some (ld ++ [s!"@{regToHackSymbol dst.value}", "D=M-D"], callCounter)
    else
      some (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D-M"], callCounter)
  | "bit", [src, dst] =>
    let ld := emitLoadOperand src
    if dst.opType == .register then
      some (ld ++ [s!"@{regToHackSymbol dst.value}", "D=D&M"], callCounter)
    else
      some (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "D=D&M"], callCounter)
  | "jeq", [tgt] | "jz", [tgt] => some ([s!"@{sanitizeSymbol tgt.value}", "D;JEQ"], callCounter)
  | "jne", [tgt] | "jnz", [tgt] => some ([s!"@{sanitizeSymbol tgt.value}", "D;JNE"], callCounter)
  | "jge", [tgt] | "jhs", [tgt] | "jc", [tgt] => some ([s!"@{sanitizeSymbol tgt.value}", "D;JGE"], callCounter)
  | "jl", [tgt] | "jn", [tgt] | "jnc", [tgt] | "jlo", [tgt] => some ([s!"@{sanitizeSymbol tgt.value}", "D;JLT"], callCounter)
  | "jmp", [tgt] => some ([s!"@{sanitizeSymbol tgt.value}", "0;JMP"], callCounter)
  | "push", [src] =>
    some (emitLoadOperand src ++ ["@SP", "M=M-1", "A=M", "M=D"], callCounter)
  | "pop", [dst] => do
    let st ← emitStoreOperand dst
    return (["@SP", "A=M", "D=M", "@SP", "M=M+1"] ++ st, callCounter)
  | "ret", [] =>
    some (["@SP", "A=M", "D=M", "@SP", "M=M+1", "A=D", "0;JMP"], callCounter)
  | "rla", [dst] | "rlc", [dst] => do
    if dst.opType == .register then
      let s := regToHackSymbol dst.value
      return ([s!"@{s}", "D=M", s!"@{s}", "M=D+M"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst ++ ["@__M2H_TMP_VAL", "M=D", "D=D+M"] ++ st, callCounter)
  | "nop", [] => some (["// nop"], callCounter)
  | _, _ => none

/-- Pure specification of `emit_statement` with optional same-line label prefix. -/
def emitStatement (label : Option String) (mn : String) (ops : List Operand)
    (callCounter : Nat := 0) : Option (List String × Nat) := do
  let (body, nextCnt) ← emitInstr mn ops callCounter
  let prefixLines := match label with
    | some l => [s!"({sanitizeSymbol l})"]
    | none => []
  return (prefixLines ++ body, nextCnt)

/-- Every emitted statement with a same-line label preserves `(sanitized_label)` as its first line. -/
theorem emitStatement_preserves_label (lbl mn : String) (ops : List Operand) (cnt : Nat)
    (out : List String) (nextCnt : Nat)
    (h : emitStatement (some lbl) mn ops cnt = some (out, nextCnt)) :
    out.head? = some s!"({sanitizeSymbol lbl})" := by
  unfold emitStatement at h
  cases hinst : emitInstr mn ops cnt with
  | none => simp [hinst] at h
  | some res =>
    simp [hinst] at h
    rcases h with ⟨rfl, _⟩
    rfl

/-! ### Bitwise & Semantic Correctness Proofs on Hack CPU (`HackCpuFormal.Hack`) -/

/-- `xor` decomposition used by `m2h`: `(a | b) & ~(a & b) = a ^ b` for all 16-bit values. -/
theorem m2h_xor_equiv (a b : BitVec 16) :
    (a ||| b) &&& (~~~(a &&& b)) = a ^^^ b := by
  bv_decide

/-- `bic` (Bit Clear) equivalence: `(~src) & dst = dst & ~src`. -/
theorem m2h_bic_equiv (dst src : BitVec 16) :
    (~~~src) &&& dst = dst &&& (~~~src) := by
  bv_decide

/-- `rla` (1-bit left shift) via `D+M` doubling: `x + x = x <<< 1` for all 16-bit values. -/
theorem m2h_rla_equiv (x : BitVec 16) :
    x + x = x <<< 1 := by
  bv_decide

/-- Helper: concrete 16-bit Hack instruction word for `@addr`. -/
private def mkA (addr : BitVec 15) : BitVec 16 := 0#1 ++ addr

/-- Helper: concrete 16-bit Hack C-instruction word. -/
private def mkC (d : BitVec 3) (c : BitVec 7) (j : BitVec 3) : BitVec 16 :=
  codeCompose d c j

/-- Helper: execute one A-instruction at `pc` when `fetchRom rom pc = mkA addr`. -/
private theorem stepVm_mkA (rom : List (BitVec 16)) (st : VmState) (addr : BitVec 15)
    (hf : fetchRom rom st.cpu.pcReg = mkA addr) :
    stepVm rom st =
      { cpu := { aReg := mkA addr, dReg := st.cpu.dReg, pcReg := st.cpu.pcReg + 1#16 }
        ram := st.ram } := by
  have hmsb : (mkA addr).msb = false := by simp only [mkA]; bv_decide
  have hspec := stepVm_a_instr rom st (by rw [hf]; exact hmsb)
  rcases hspec with ⟨hA, hD, hPC, hR⟩
  rw [hf] at hA
  cases hst' : stepVm rom st with
  | mk c r =>
    cases c with
    | mk a d p =>
      simp only [hst'] at hA hD hPC hR
      simp [hA, hD, hPC, hR]

/-- Helper: execute a non-jumping C-instruction (`j = 0`) at `pc`. -/
private theorem stepVm_mkC_nojump (rom : List (BitVec 16)) (st : VmState)
    (d : BitVec 3) (c : BitVec 7)
    (hf : fetchRom rom st.cpu.pcReg = mkC d c 0b000#3) :
    let yIn := if c.getLsbD 6 then st.ram (st.cpu.aReg.truncate 15) else st.cpu.aReg
    let out := (alu st.cpu.dReg yIn (AluCtrl.ofBitVec (c.extractLsb' 0 6))).out
    stepVm rom st =
      { cpu :=
          { aReg := if d.getLsbD 2 then out else st.cpu.aReg
            dReg := if d.getLsbD 1 then out else st.cpu.dReg
            pcReg := st.cpu.pcReg + 1#16 }
        ram := if d.getLsbD 0 then updateRam st.ram (st.cpu.aReg.truncate 15) out else st.ram } := by
  have hdec := codeCompose_decode_roundtrip d c 0b000#3
  have hj : ∀ zr ng, shouldJump 0b000#3 zr ng = false := by
    intro zr ng; simp [shouldJump]
  simp only [stepVm, hf, mkC, evalComb, step, hdec, hj, Bool.not_true, Bool.false_eq_true, ↓reduceIte]

/-- Semantic correctness of `mov r_src, r_dst` on the proven Hack VM:
    Executing `@src; D=M; @dst; M=D` (4 cycles) stores `ram src` into `ram dst`
    and leaves all other RAM addresses untouched. -/
theorem vm_mov_reg_reg (src dst : BitVec 15) (st : VmState) (hpc : st.cpu.pcReg = 0#16) :
    let rom :=
      [ mkA src
      , mkC 0b010#3 0b1110000#7 0b000#3   -- D=M
      , mkA dst
      , mkC 0b001#3 0b0001100#7 0b000#3 ] -- M=D
    let st' := runVm rom 4 st
    st'.ram dst = st.ram src ∧
    (∀ a, a ≠ dst → st'.ram a = st.ram a) ∧
    st'.cpu.pcReg = 4#16 := by
  intro rom
  have htr : ∀ x : BitVec 15, (mkA x).truncate 15 = x := by intro x; simp only [mkA]; bv_decide
  have hs0 : stepVm rom st =
      { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom st src (by simp [rom, fetchRom, hpc])
    simpa [hpc] using h
  have hs1 : stepVm rom { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } =
      { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram }
      0b010#3 0b1110000#7 (by simp [rom, fetchRom])
    have halu : (alu st.cpu.dReg (st.ram src) (AluCtrl.ofBitVec 0b110000#6)).out = st.ram src :=
      alu_spec_y st.cpu.dReg (st.ram src)
    simpa [htr, halu] using h
  have hs2 : stepVm rom { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram } =
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom
      { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram }
      dst (by simp [rom, fetchRom])
    simpa using h
  have hs3 : stepVm rom { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram } =
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 4#16 }
        ram := updateRam st.ram dst (st.ram src) } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram }
      0b001#3 0b0001100#7 (by simp [rom, fetchRom])
    have halu : (alu (st.ram src) (mkA dst) (AluCtrl.ofBitVec 0b001100#6)).out = st.ram src :=
      alu_spec_x (st.ram src) (mkA dst)
    simpa [htr, halu] using h
  simp only [runVm, hs0, hs1, hs2, hs3]
  refine ⟨updateRam_eq _ _ _, fun a hne => updateRam_ne _ _ _ _ hne, trivial⟩

/-- Semantic correctness of `add r_src, r_dst` on the proven Hack VM:
    Executing `@src; D=M; @dst; M=D+M` (4 cycles) sets `ram dst := ram src + ram dst`. -/
theorem vm_add_reg_reg (src dst : BitVec 15) (st : VmState) (hpc : st.cpu.pcReg = 0#16) :
    let rom :=
      [ mkA src
      , mkC 0b010#3 0b1110000#7 0b000#3   -- D=M
      , mkA dst
      , mkC 0b001#3 0b1000010#7 0b000#3 ] -- M=D+M
    let st' := runVm rom 4 st
    st'.ram dst = st.ram src + st.ram dst ∧
    (∀ a, a ≠ dst → st'.ram a = st.ram a) := by
  intro rom
  have htr : ∀ x : BitVec 15, (mkA x).truncate 15 = x := by intro x; simp only [mkA]; bv_decide
  have hs0 : stepVm rom st =
      { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom st src (by simp [rom, fetchRom, hpc])
    simpa [hpc] using h
  have hs1 : stepVm rom { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } =
      { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram }
      0b010#3 0b1110000#7 (by simp [rom, fetchRom])
    have halu : (alu st.cpu.dReg (st.ram src) (AluCtrl.ofBitVec 0b110000#6)).out = st.ram src :=
      alu_spec_y st.cpu.dReg (st.ram src)
    simpa [htr, halu] using h
  have hs2 : stepVm rom { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram } =
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom
      { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram }
      dst (by simp [rom, fetchRom])
    simpa using h
  have hs3 : stepVm rom { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram } =
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 4#16 }
        ram := updateRam st.ram dst (st.ram src + st.ram dst) } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram }
      0b001#3 0b1000010#7 (by simp [rom, fetchRom])
    have halu : (alu (st.ram src) (st.ram dst) (AluCtrl.ofBitVec 0b000010#6)).out =
        st.ram src + st.ram dst :=
      alu_spec_x_plus_y (st.ram src) (st.ram dst)
    simpa [htr, halu] using h
  simp only [runVm, hs0, hs1, hs2, hs3]
  exact ⟨updateRam_eq _ _ _, fun a hne => updateRam_ne _ _ _ _ hne⟩

/-- Semantic correctness of `sub r_src, r_dst` on the proven Hack VM:
    Executing `@src; D=M; @dst; M=M-D` (4 cycles) sets `ram dst := ram dst - ram src`. -/
theorem vm_sub_reg_reg (src dst : BitVec 15) (st : VmState) (hpc : st.cpu.pcReg = 0#16) :
    let rom :=
      [ mkA src
      , mkC 0b010#3 0b1110000#7 0b000#3   -- D=M
      , mkA dst
      , mkC 0b001#3 0b1000111#7 0b000#3 ] -- M=M-D
    let st' := runVm rom 4 st
    st'.ram dst = st.ram dst - st.ram src ∧
    (∀ a, a ≠ dst → st'.ram a = st.ram a) := by
  intro rom
  have htr : ∀ x : BitVec 15, (mkA x).truncate 15 = x := by intro x; simp only [mkA]; bv_decide
  have hs0 : stepVm rom st =
      { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom st src (by simp [rom, fetchRom, hpc])
    simpa [hpc] using h
  have hs1 : stepVm rom { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } =
      { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA src, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram }
      0b010#3 0b1110000#7 (by simp [rom, fetchRom])
    have halu : (alu st.cpu.dReg (st.ram src) (AluCtrl.ofBitVec 0b110000#6)).out = st.ram src :=
      alu_spec_y st.cpu.dReg (st.ram src)
    simpa [htr, halu] using h
  have hs2 : stepVm rom { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram } =
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom
      { cpu := { aReg := mkA src, dReg := st.ram src, pcReg := 2#16 }, ram := st.ram }
      dst (by simp [rom, fetchRom])
    simpa using h
  have hs3 : stepVm rom { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram } =
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 4#16 }
        ram := updateRam st.ram dst (st.ram dst - st.ram src) } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA dst, dReg := st.ram src, pcReg := 3#16 }, ram := st.ram }
      0b001#3 0b1000111#7 (by simp [rom, fetchRom])
    have halu : (alu (st.ram src) (st.ram dst) (AluCtrl.ofBitVec 0b000111#6)).out =
        st.ram dst - st.ram src :=
      alu_spec_y_minus_x (st.ram src) (st.ram dst)
    simpa [htr, halu] using h
  simp only [runVm, hs0, hs1, hs2, hs3]
  exact ⟨updateRam_eq _ _ _, fun a hne => updateRam_ne _ _ _ _ hne⟩

/-- Semantic correctness of `rla r_dst` on the proven Hack VM:
    Executing `@dst; D=M; @dst; M=D+M` (4 cycles) sets `ram dst := ram dst <<< 1`. -/
theorem vm_rla_reg (dst : BitVec 15) (st : VmState) (hpc : st.cpu.pcReg = 0#16) :
    let rom :=
      [ mkA dst
      , mkC 0b010#3 0b1110000#7 0b000#3   -- D=M
      , mkA dst
      , mkC 0b001#3 0b1000010#7 0b000#3 ] -- M=D+M
    let st' := runVm rom 4 st
    st'.ram dst = st.ram dst <<< 1 ∧
    (∀ a, a ≠ dst → st'.ram a = st.ram a) := by
  have hadd := vm_add_reg_reg dst dst st hpc
  rcases hadd with ⟨hdst, hframe⟩
  refine ⟨?_, hframe⟩
  rw [hdst]
  exact m2h_rla_equiv (st.ram dst)

/-- Semantic correctness of non-register `rla`/`rlc` doubling sequence (`@tmp; M=D; D=D+M`):
    Executing 3 cycles doubles `D` into `D <<< 1` while touching only `RAM[tmp]`. -/
theorem vm_double_via_tmp (tmp : BitVec 15) (st : VmState) (hpc : st.cpu.pcReg = 0#16) :
    let rom :=
      [ mkA tmp
      , mkC 0b001#3 0b0001100#7 0b000#3   -- M=D
      , mkC 0b010#3 0b1000010#7 0b000#3 ] -- D=D+M
    let st' := runVm rom 3 st
    st'.cpu.dReg = st.cpu.dReg <<< 1 ∧
    (∀ a, a ≠ tmp → st'.ram a = st.ram a) := by
  intro rom
  have htr : ∀ x : BitVec 15, (mkA x).truncate 15 = x := by intro x; simp only [mkA]; bv_decide
  have hs0 : stepVm rom st =
      { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } := by
    have h := stepVm_mkA rom st tmp (by simp [rom, fetchRom, hpc])
    simpa [hpc] using h
  have hs1 : stepVm rom { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram } =
      { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg, pcReg := 2#16 }
        ram := updateRam st.ram tmp st.cpu.dReg } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg, pcReg := 1#16 }, ram := st.ram }
      0b001#3 0b0001100#7 (by simp [rom, fetchRom])
    have halu : (alu st.cpu.dReg (mkA tmp) (AluCtrl.ofBitVec 0b001100#6)).out = st.cpu.dReg :=
      alu_spec_x st.cpu.dReg (mkA tmp)
    simpa [htr, halu] using h
  have hs2 : stepVm rom
      { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg, pcReg := 2#16 }
        ram := updateRam st.ram tmp st.cpu.dReg } =
      { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg + st.cpu.dReg, pcReg := 3#16 }
        ram := updateRam st.ram tmp st.cpu.dReg } := by
    have h := stepVm_mkC_nojump rom
      { cpu := { aReg := mkA tmp, dReg := st.cpu.dReg, pcReg := 2#16 }
        ram := updateRam st.ram tmp st.cpu.dReg }
      0b010#3 0b1000010#7 (by simp [rom, fetchRom])
    have halu : (alu st.cpu.dReg st.cpu.dReg (AluCtrl.ofBitVec 0b000010#6)).out =
        st.cpu.dReg + st.cpu.dReg :=
      alu_spec_x_plus_y st.cpu.dReg st.cpu.dReg
    simpa [htr, updateRam_eq, halu] using h
  simp only [runVm, hs0, hs1, hs2]
  exact ⟨m2h_rla_equiv st.cpu.dReg, fun a hne => updateRam_ne _ _ _ _ hne⟩

end HackToolsFormal.M2h
