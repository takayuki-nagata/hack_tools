import Std.Tactic.BVDecide
import HackCpuFormal.Hack.Decode
import HackCpuFormal.Hack.Alu

namespace HackToolsFormal.Has

open HackCpuFormal.Hack

/-! ### Algebraic Mnemonic Parsers Connected Directly to `HackCpuFormal.Hack` -/

/-- Parse a Hack `dest` mnemonic into an algebraic `DestMask` (`a`, `d`, `m`). -/
def parseDest : String → Option DestMask
  | ""    => some { a := false, d := false, m := false }
  | "M"   => some { a := false, d := false, m := true  }
  | "D"   => some { a := false, d := true,  m := false }
  | "MD"  => some { a := false, d := true,  m := true  }
  | "A"   => some { a := true,  d := false, m := false }
  | "AM"  => some { a := true,  d := false, m := true  }
  | "AD"  => some { a := true,  d := true,  m := false }
  | "AMD" => some { a := true,  d := true,  m := true  }
  | _     => none

/-- Canonical mnemonic string for an algebraic `DestMask`. -/
def destToMnemonic (dm : DestMask) : String :=
  match dm.a, dm.d, dm.m with
  | false, false, false => ""
  | false, false, true  => "M"
  | false, true,  false => "D"
  | false, true,  true  => "MD"
  | true,  false, false => "A"
  | true,  false, true  => "AM"
  | true,  true,  false => "AD"
  | true,  true,  true  => "AMD"

/-- Parse a Hack `jump` mnemonic into an algebraic `JumpCond`. -/
def parseJump : String → Option JumpCond
  | ""    => some .null
  | "JGT" => some .jgt
  | "JEQ" => some .jeq
  | "JGE" => some .jge
  | "JLT" => some .jlt
  | "JNE" => some .jne
  | "JLE" => some .jle
  | "JMP" => some .jmp
  | _     => none

/-- Canonical mnemonic string for an algebraic `JumpCond`. -/
def jumpToMnemonic : JumpCond → String
  | .null => ""
  | .jgt  => "JGT"
  | .jeq  => "JEQ"
  | .jge  => "JGE"
  | .jlt  => "JLT"
  | .jne  => "JNE"
  | .jle  => "JLE"
  | .jmp  => "JMP"

/-- Parse a Hack `comp` mnemonic into `(useM : Bool, op : Comp)`. -/
def parseComp : String → Option (Bool × Comp)
  -- a = 0 (useM = false, 18 operations)
  | "0"   => some (false, .zero)
  | "1"   => some (false, .one)
  | "-1"  => some (false, .negOne)
  | "D"   => some (false, .x)
  | "A"   => some (false, .y)
  | "!D"  => some (false, .notX)
  | "!A"  => some (false, .notY)
  | "-D"  => some (false, .negX)
  | "-A"  => some (false, .negY)
  | "D+1" => some (false, .xPlusOne)
  | "A+1" => some (false, .yPlusOne)
  | "D-1" => some (false, .xMinusOne)
  | "A-1" => some (false, .yMinusOne)
  | "D+A" => some (false, .xPlusY)
  | "D-A" => some (false, .xMinusY)
  | "A-D" => some (false, .yMinusX)
  | "D&A" => some (false, .xAndY)
  | "D|A" => some (false, .xOrY)
  -- a = 1 (useM = true, 10 operations using M instead of A)
  | "M"   => some (true,  .y)
  | "!M"  => some (true,  .notY)
  | "-M"  => some (true,  .negY)
  | "M+1" => some (true,  .yPlusOne)
  | "M-1" => some (true,  .yMinusOne)
  | "D+M" => some (true,  .xPlusY)
  | "D-M" => some (true,  .xMinusY)
  | "M-D" => some (true,  .yMinusX)
  | "D&M" => some (true,  .xAndY)
  | "D|M" => some (true,  .xOrY)
  | _     => none

/-- Canonical mnemonic string for `(useM : Bool, op : Comp)` (returns `none` for `useM = true`
    when `op` does not reference `Y`, since Hack syntax has no `M` variant of `0`, `1`, `-1`, `D`, etc.). -/
def compToMnemonic (useM : Bool) (op : Comp) : Option String :=
  match useM, op with
  | false, .zero      => some "0"
  | false, .one       => some "1"
  | false, .negOne    => some "-1"
  | false, .x         => some "D"
  | false, .y         => some "A"
  | false, .notX      => some "!D"
  | false, .notY      => some "!A"
  | false, .negX      => some "-D"
  | false, .negY      => some "-A"
  | false, .xPlusOne  => some "D+1"
  | false, .yPlusOne  => some "A+1"
  | false, .xMinusOne => some "D-1"
  | false, .yMinusOne => some "A-1"
  | false, .xPlusY    => some "D+A"
  | false, .xMinusY   => some "D-A"
  | false, .yMinusX   => some "A-D"
  | false, .xAndY     => some "D&A"
  | false, .xOrY      => some "D|A"
  | true,  .y         => some "M"
  | true,  .notY      => some "!M"
  | true,  .negY      => some "-M"
  | true,  .yPlusOne  => some "M+1"
  | true,  .yMinusOne => some "M-1"
  | true,  .xPlusY    => some "D+M"
  | true,  .xMinusY   => some "D-M"
  | true,  .yMinusX   => some "M-D"
  | true,  .xAndY     => some "D&M"
  | true,  .xOrY      => some "D|M"
  | true,  _          => none

/-- Parse `(dest, comp, jump)` strings directly into a canonical algebraic `Hack.Instr.c`. -/
def encodeCInstr (dest comp jump : String) : Option Instr := do
  let dm ← parseDest dest
  let (useM, op) ← parseComp comp
  let jc ← parseJump jump
  return .c useM op dm jc

/-- Parse a decimal constant `val` (`0..32767`) into a canonical algebraic `Hack.Instr.a`. -/
def encodeAInstr (val : Nat) : Option Instr :=
  if val < 32768 then some (.a (BitVec.ofNat 15 val)) else none

/-! ### Bit-Level Encoders Matching `has/code.c` & `has/code.h` -/

/-- Pure specification of `code_dest` (`has/code.c`). -/
def codeDest (s : String) : Option (BitVec 3) :=
  (parseDest s).map DestMask.toBits

/-- Pure specification of `code_jump` (`has/code.c`). -/
def codeJump (s : String) : Option (BitVec 3) :=
  (parseJump s).map JumpCond.toBits

/-- Pack `(useM : Bool, op : Comp)` into a 7-bit `a c1..c6` vector. -/
def packCompBits (useM : Bool) (op : Comp) : BitVec 7 :=
  (if useM then 1#1 else 0#1) ++ op.toBits

/-- Pure specification of `code_comp` (`has/code.c`).
    Bit 6 is the `a` bit (`0` for A, `1` for M); bits [5:0] are `c1..c6`. -/
def codeComp (s : String) : Option (BitVec 7) :=
  (parseComp s).map (fun (useM, op) => packCompBits useM op)

/-- All 8 valid `dest` mnemonics. -/
def allValidDests : List String :=
  ["", "M", "D", "MD", "A", "AM", "AD", "AMD"]

/-- All 8 valid `jump` mnemonics. -/
def allValidJumps : List String :=
  ["", "JGT", "JEQ", "JGE", "JLT", "JNE", "JLE", "JMP"]

/-- All 28 valid `comp` mnemonics. -/
def allValidComps : List String :=
  [ "0", "1", "-1", "D", "A", "!D", "!A", "-D", "-A",
    "D+1", "A+1", "D-1", "A-1", "D+A", "D-A", "A-D", "D&A", "D|A",
    "M", "!M", "-M", "M+1", "M-1", "D+M", "D-M", "M-D", "D&M", "D|M" ]

/-- Pure specification of `CODE_COMPOSE(dest, comp, jump)` (`has/code.h`). -/
def codeCompose (dest : BitVec 3) (comp : BitVec 7) (jump : BitVec 3) : BitVec 16 :=
  (0b111#3 ++ comp ++ dest ++ jump).cast (by decide)

/-- Pure specification of 15-bit A-instruction word encoding (`0..32767`). -/
def encodeA (val : Nat) : Option (BitVec 16) :=
  if val < 32768 then some (BitVec.ofNat 16 val) else none

/-! ### Determinism, Bijectivity, and Full Injectivity of `Has.Code` -/

theorem parseDest_toMnemonic (dm : DestMask) :
    parseDest (destToMnemonic dm) = some dm := by
  cases dm with
  | mk a d m => cases a <;> cases d <;> cases m <;> decide

theorem toMnemonic_of_parseDest (s : String) (dm : DestMask)
    (h : parseDest s = some dm) :
    destToMnemonic dm = s := by
  unfold parseDest at h
  split at h <;> cases h <;> rfl

theorem parseDest_injective (s1 s2 : String) (dm : DestMask)
    (h1 : parseDest s1 = some dm) (h2 : parseDest s2 = some dm) :
    s1 = s2 := by
  rw [← toMnemonic_of_parseDest s1 dm h1, ← toMnemonic_of_parseDest s2 dm h2]

theorem parseJump_toMnemonic (jc : JumpCond) :
    parseJump (jumpToMnemonic jc) = some jc := by
  cases jc <;> decide

theorem toMnemonic_of_parseJump (s : String) (jc : JumpCond)
    (h : parseJump s = some jc) :
    jumpToMnemonic jc = s := by
  unfold parseJump at h
  split at h <;> cases h <;> rfl

theorem parseJump_injective (s1 s2 : String) (jc : JumpCond)
    (h1 : parseJump s1 = some jc) (h2 : parseJump s2 = some jc) :
    s1 = s2 := by
  rw [← toMnemonic_of_parseJump s1 jc h1, ← toMnemonic_of_parseJump s2 jc h2]

theorem compToMnemonic_of_parseComp (s : String) (useM : Bool) (op : Comp)
    (h : parseComp s = some (useM, op)) :
    compToMnemonic useM op = some s := by
  unfold parseComp at h
  split at h <;> cases h <;> rfl

theorem parseComp_injective (s1 s2 : String) (useM : Bool) (op : Comp)
    (h1 : parseComp s1 = some (useM, op)) (h2 : parseComp s2 = some (useM, op)) :
    s1 = s2 := by
  have hm1 := compToMnemonic_of_parseComp s1 useM op h1
  have hm2 := compToMnemonic_of_parseComp s2 useM op h2
  rw [hm1] at hm2
  injection hm2

/-- Full AST-level and Wire-level Injectivity of C-instruction Encoding:
    If two C-instruction mnemonic triples `(d1, c1, j1)` and `(d2, c2, j2)` encode to
    the same 16-bit Hack machine word, the original source strings are identical. -/
theorem encodeCInstr_word_injective (d1 c1 j1 d2 c2 j2 : String) (i1 i2 : Instr)
    (h1 : encodeCInstr d1 c1 j1 = some i1)
    (h2 : encodeCInstr d2 c2 j2 = some i2)
    (hw : i1.encode = i2.encode) :
    d1 = d2 ∧ c1 = c2 ∧ j1 = j2 := by
  have hi : i1 = i2 := by
    have hdec := congrArg Instr.decode? hw
    rw [Instr.decode?_encode, Instr.decode?_encode] at hdec
    injection hdec
  subst hi
  unfold encodeCInstr at h1 h2
  cases hd1 : parseDest d1 with
  | none => simp [hd1] at h1
  | some dm1 =>
    cases hd2 : parseDest d2 with
    | none => simp [hd2] at h2
    | some dm2 =>
      cases hc1 : parseComp c1 with
      | none => simp [hd1, hc1] at h1
      | some p1 =>
        rcases p1 with ⟨u1, op1⟩
        cases hc2 : parseComp c2 with
        | none => simp [hd2, hc2] at h2
        | some p2 =>
          rcases p2 with ⟨u2, op2⟩
          cases hj1 : parseJump j1 with
          | none => simp [hd1, hc1, hj1] at h1
          | some jc1 =>
            cases hj2 : parseJump j2 with
            | none => simp [hd2, hc2, hj2] at h2
            | some jc2 =>
              simp [hd1, hc1, hj1] at h1
              simp [hd2, hc2, hj2] at h2
              rw [← h2] at h1
              injection h1 with hu hop hdm hjc
              subst hu hop hdm hjc
              exact ⟨parseDest_injective d1 d2 dm1 hd1 hd2,
                     parseComp_injective c1 c2 u1 op1 hc1 hc2,
                     parseJump_injective j1 j2 jc1 hj1 hj2⟩

/-- Every encoded A-instruction and C-instruction have strictly disjoint 16-bit machine words. -/
theorem encodeAInstr_disjoint_encodeCInstr (val : Nat) (d c j : String) (ia ic : Instr)
    (ha : encodeAInstr val = some ia) (hc : encodeCInstr d c j = some ic) :
    ia.encode ≠ ic.encode := by
  unfold encodeAInstr at ha
  split at ha
  · injection ha with ha'
    subst ha'
    unfold encodeCInstr at hc
    cases hd : parseDest d <;> cases hcp : parseComp c <;> cases hj : parseJump j <;>
      simp [hd, hcp, hj] at hc
    rcases hc with rfl
    intro heq
    have hmsb := congrArg BitVec.msb heq
    have hma : (Instr.a (BitVec.ofNat 15 val)).encode.msb = false := by
      simp only [Instr.encode, mkAInstr]; bv_decide
    have hmc : ∀ (u : Bool) (b6 : BitVec 6) (b3a b3b : BitVec 3),
        (mkCInstr u b6 b3a b3b).msb = true := by
      intro u b6 b3a b3b; cases u <;> (simp only [mkCInstr]; bv_decide)
    rw [hma] at hmsb
    simp [Instr.encode, hmc] at hmsb
  · cases ha

/-- `encodeCInstr` followed by `Instr.encode` is identical to `codeDest`/`codeComp`/`codeJump`
    composed with `codeCompose`. -/
theorem encodeCInstr_eq_codeCompose (dStr cStr jStr : String) :
    (encodeCInstr dStr cStr jStr).map Instr.encode =
      match codeDest dStr, codeComp cStr, codeJump jStr with
      | some d, some c, some j => some (codeCompose d c j)
      | _, _, _ => none := by
  unfold encodeCInstr codeDest codeComp codeJump
  cases hd : parseDest dStr with
  | none => simp
  | some dm =>
    cases hc : parseComp cStr with
    | none => simp
    | some p =>
      rcases p with ⟨useM, op⟩
      cases hj : parseJump jStr with
      | none => simp
      | some jc =>
        simp [Instr.encode, mkCInstr, packCompBits, codeCompose]
        cases useM <;> bv_decide

/-- `encodeAInstr` followed by `Instr.encode` is identical to `encodeA`. -/
theorem encodeAInstr_eq_encodeA (val : Nat) :
    (encodeAInstr val).map Instr.encode = encodeA val := by
  unfold encodeAInstr encodeA
  by_cases hlt : val < 32768
  · simp only [hlt, ↓reduceIte, Option.map_some, Instr.encode, mkAInstr]
    congr 1
    apply BitVec.eq_of_toNat_eq
    have hlt65 : val < 65536 := Nat.lt_trans hlt (by decide)
    simp [BitVec.toNat_append, Nat.mod_eq_of_lt hlt, Nat.mod_eq_of_lt hlt65]
  · simp [hlt]

/-! ### Encoding / Decoding Roundtrip Theorems (Proven against `HackCpuFormal.Hack.decode`) -/

/-- `codeCompose` is bit-identical to the C macro `CODE_COMPOSE(dest, comp, jump)` in `has/code.h`. -/
theorem codeCompose_eq_c_macro (dest : BitVec 3) (comp : BitVec 7) (jump : BitVec 3) :
    codeCompose dest comp jump =
      ((0x7#16 <<< 13) |||
       ((comp.zeroExtend 16 &&& 0x7f#16) <<< 6) |||
       ((dest.zeroExtend 16 &&& 0x7#16) <<< 3) |||
       (jump.zeroExtend 16 &&& 0x7#16)) := by
  simp only [codeCompose]
  bv_decide

/-- Decoding a composed C-instruction via `HackCpuFormal.Hack.decode` recovers every field. -/
theorem codeCompose_decode_roundtrip (dest : BitVec 3) (comp : BitVec 7) (jump : BitVec 3) :
    decode (codeCompose dest comp jump) =
      { i := true
        v := 0#15
        a := comp.getLsbD 6
        c := comp.extractLsb' 0 6
        d := dest
        j := jump } := by
  have hmsb : (codeCompose dest comp jump).msb = true := by
    simp only [codeCompose]; bv_decide
  have ha : (codeCompose dest comp jump).getLsbD 12 = comp.getLsbD 6 := by
    simp only [codeCompose]; bv_decide
  have hc : (codeCompose dest comp jump).extractLsb' 6 6 = comp.extractLsb' 0 6 := by
    simp only [codeCompose]; bv_decide
  have hd : (codeCompose dest comp jump).extractLsb' 3 3 = dest := by
    simp only [codeCompose]; bv_decide
  have hj : (codeCompose dest comp jump).extractLsb' 0 3 = jump := by
    simp only [codeCompose]; bv_decide
  simp only [decode, hmsb, ha, hc, hd, hj]
  rfl

/-- Encoding a valid 15-bit A-instruction produces `msb = false` and decodes back to `v`. -/
theorem encodeA_decode_roundtrip (v : BitVec 15) :
    encodeA v.toNat = some (0#1 ++ v) ∧
    (decode (0#1 ++ v)).i = false ∧
    (decode (0#1 ++ v)).v = v := by
  have hlt : v.toNat < 32768 := v.isLt
  have hbv : BitVec.ofNat 16 v.toNat = (0#1 ++ v) := by
    apply BitVec.eq_of_toNat_eq
    simp [BitVec.toNat_append, Nat.mod_eq_of_lt (Nat.lt_trans hlt (by decide : 32768 < 65536))]
  refine ⟨by simp [encodeA, hlt, hbv], ?_, ?_⟩
  · have hmsb : (0#1 ++ v).msb = false := by bv_decide
    simp [decode, hmsb]
  · have hmsb : (0#1 ++ v).msb = false := by bv_decide
    have htr : (0#1 ++ v).truncate 15 = v := by bv_decide
    simp [decode, hmsb, htr]

/-- Values >= 32768 are rejected by `encodeA`. -/
theorem encodeA_reject_oob (val : Nat) (h : val ≥ 32768) :
    encodeA val = none := by
  have hnot : ¬ (val < 32768) := Nat.not_lt.mpr h
  simp [encodeA, hnot]

/-! ### Complete Semantic Soundness of All 28 `codeComp` Mnemonics against `HackCpuFormal.Hack.alu` -/

/-- Evaluate a 7-bit `codeComp` encoding on `(d, a, m)` using `HackCpuFormal.Hack.alu`. -/
def evalCompBits (cb : BitVec 7) (d a m : BitVec 16) : BitVec 16 :=
  let y := if cb.getLsbD 6 then m else a
  (alu d y (AluCtrl.ofBitVec (cb.extractLsb' 0 6))).out

/-- Bit-level ALU soundness for any algebraic `(useM, op)` packed into 7 bits (`packCompBits`). -/
theorem packCompBits_alu_sound (useM : Bool) (op : Comp) (d a m : BitVec 16) :
    evalCompBits (packCompBits useM op) d a m = op.eval d (if useM then m else a) := by
  have hbit6 : (packCompBits useM op).getLsbD 6 = useM := by
    cases useM <;> (simp only [packCompBits]; bv_decide)
  have hlow6 : (packCompBits useM op).extractLsb' 0 6 = op.toBits := by
    cases useM <;> (simp only [packCompBits]; bv_decide)
  simp only [evalCompBits, hbit6, hlow6, AluCtrl.ofBitVec, alu_comp_correct]

/-- Master Semantic Soundness Theorem for `parseComp` / `codeComp`:
    For any mnemonic string `s` with `parseComp s = some (useM, op)` and `codeComp s = some cb`,
    evaluating `cb` on the gate-level 16-bit `Hack.alu` computes `op.eval d (if useM then m else a)`
    for all $2^{48}$ triples `(d, a, m)`.
    (Note: the human-readable meaning of each mnemonic string in `parseComp` is part of the spec TCB.) -/
theorem parseComp_alu_sound (s : String) (useM : Bool) (op : Comp) (cb : BitVec 7)
    (hp : parseComp s = some (useM, op)) (hc : codeComp s = some cb) (d a m : BitVec 16) :
    evalCompBits cb d a m = op.eval d (if useM then m else a) := by
  unfold codeComp at hc
  rw [hp] at hc
  injection hc with hcb
  rw [← hcb]
  exact packCompBits_alu_sound useM op d a m

theorem codeComp_sound_zero (d a m : BitVec 16) :
    ∀ cb, codeComp "0" = some cb → evalCompBits cb d a m = 0#16 :=
  fun cb h => parseComp_alu_sound "0" false .zero cb rfl h d a m

theorem codeComp_sound_one (d a m : BitVec 16) :
    ∀ cb, codeComp "1" = some cb → evalCompBits cb d a m = 1#16 :=
  fun cb h => parseComp_alu_sound "1" false .one cb rfl h d a m

theorem codeComp_sound_neg_one (d a m : BitVec 16) :
    ∀ cb, codeComp "-1" = some cb → evalCompBits cb d a m = -1#16 :=
  fun cb h => parseComp_alu_sound "-1" false .negOne cb rfl h d a m

theorem codeComp_sound_D (d a m : BitVec 16) :
    ∀ cb, codeComp "D" = some cb → evalCompBits cb d a m = d :=
  fun cb h => parseComp_alu_sound "D" false .x cb rfl h d a m

theorem codeComp_sound_A (d a m : BitVec 16) :
    ∀ cb, codeComp "A" = some cb → evalCompBits cb d a m = a :=
  fun cb h => parseComp_alu_sound "A" false .y cb rfl h d a m

theorem codeComp_sound_M (d a m : BitVec 16) :
    ∀ cb, codeComp "M" = some cb → evalCompBits cb d a m = m :=
  fun cb h => parseComp_alu_sound "M" true .y cb rfl h d a m

theorem codeComp_sound_not_D (d a m : BitVec 16) :
    ∀ cb, codeComp "!D" = some cb → evalCompBits cb d a m = ~~~d :=
  fun cb h => parseComp_alu_sound "!D" false .notX cb rfl h d a m

theorem codeComp_sound_not_A (d a m : BitVec 16) :
    ∀ cb, codeComp "!A" = some cb → evalCompBits cb d a m = ~~~a :=
  fun cb h => parseComp_alu_sound "!A" false .notY cb rfl h d a m

theorem codeComp_sound_not_M (d a m : BitVec 16) :
    ∀ cb, codeComp "!M" = some cb → evalCompBits cb d a m = ~~~m :=
  fun cb h => parseComp_alu_sound "!M" true .notY cb rfl h d a m

theorem codeComp_sound_neg_D (d a m : BitVec 16) :
    ∀ cb, codeComp "-D" = some cb → evalCompBits cb d a m = -d :=
  fun cb h => parseComp_alu_sound "-D" false .negX cb rfl h d a m

theorem codeComp_sound_neg_A (d a m : BitVec 16) :
    ∀ cb, codeComp "-A" = some cb → evalCompBits cb d a m = -a :=
  fun cb h => parseComp_alu_sound "-A" false .negY cb rfl h d a m

theorem codeComp_sound_neg_M (d a m : BitVec 16) :
    ∀ cb, codeComp "-M" = some cb → evalCompBits cb d a m = -m :=
  fun cb h => parseComp_alu_sound "-M" true .negY cb rfl h d a m

theorem codeComp_sound_D_plus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "D+1" = some cb → evalCompBits cb d a m = d + 1#16 :=
  fun cb h => parseComp_alu_sound "D+1" false .xPlusOne cb rfl h d a m

theorem codeComp_sound_A_plus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "A+1" = some cb → evalCompBits cb d a m = a + 1#16 :=
  fun cb h => parseComp_alu_sound "A+1" false .yPlusOne cb rfl h d a m

theorem codeComp_sound_M_plus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "M+1" = some cb → evalCompBits cb d a m = m + 1#16 :=
  fun cb h => parseComp_alu_sound "M+1" true .yPlusOne cb rfl h d a m

theorem codeComp_sound_D_minus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "D-1" = some cb → evalCompBits cb d a m = d - 1#16 :=
  fun cb h => parseComp_alu_sound "D-1" false .xMinusOne cb rfl h d a m

theorem codeComp_sound_A_minus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "A-1" = some cb → evalCompBits cb d a m = a - 1#16 :=
  fun cb h => parseComp_alu_sound "A-1" false .yMinusOne cb rfl h d a m

theorem codeComp_sound_M_minus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "M-1" = some cb → evalCompBits cb d a m = m - 1#16 :=
  fun cb h => parseComp_alu_sound "M-1" true .yMinusOne cb rfl h d a m

theorem codeComp_sound_D_plus_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D+A" = some cb → evalCompBits cb d a m = d + a :=
  fun cb h => parseComp_alu_sound "D+A" false .xPlusY cb rfl h d a m

theorem codeComp_sound_D_plus_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D+M" = some cb → evalCompBits cb d a m = d + m :=
  fun cb h => parseComp_alu_sound "D+M" true .xPlusY cb rfl h d a m

theorem codeComp_sound_D_minus_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D-A" = some cb → evalCompBits cb d a m = d - a :=
  fun cb h => parseComp_alu_sound "D-A" false .xMinusY cb rfl h d a m

theorem codeComp_sound_D_minus_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D-M" = some cb → evalCompBits cb d a m = d - m :=
  fun cb h => parseComp_alu_sound "D-M" true .xMinusY cb rfl h d a m

theorem codeComp_sound_A_minus_D (d a m : BitVec 16) :
    ∀ cb, codeComp "A-D" = some cb → evalCompBits cb d a m = a - d :=
  fun cb h => parseComp_alu_sound "A-D" false .yMinusX cb rfl h d a m

theorem codeComp_sound_M_minus_D (d a m : BitVec 16) :
    ∀ cb, codeComp "M-D" = some cb → evalCompBits cb d a m = m - d :=
  fun cb h => parseComp_alu_sound "M-D" true .yMinusX cb rfl h d a m

theorem codeComp_sound_D_and_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D&A" = some cb → evalCompBits cb d a m = d &&& a :=
  fun cb h => parseComp_alu_sound "D&A" false .xAndY cb rfl h d a m

theorem codeComp_sound_D_and_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D&M" = some cb → evalCompBits cb d a m = d &&& m :=
  fun cb h => parseComp_alu_sound "D&M" true .xAndY cb rfl h d a m

theorem codeComp_sound_D_or_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D|A" = some cb → evalCompBits cb d a m = d ||| a :=
  fun cb h => parseComp_alu_sound "D|A" false .xOrY cb rfl h d a m

theorem codeComp_sound_D_or_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D|M" = some cb → evalCompBits cb d a m = d ||| m :=
  fun cb h => parseComp_alu_sound "D|M" true .xOrY cb rfl h d a m

/-! ### Uniqueness / Bijectivity of Mnemonic Tables -/

theorem codeDest_all_valid_and_unique :
    (allValidDests.filterMap codeDest).length = 8 ∧
    (allValidDests.filterMap codeDest).Nodup := by
  decide

theorem codeJump_all_valid_and_unique :
    (allValidJumps.filterMap codeJump).length = 8 ∧
    (allValidJumps.filterMap codeJump).Nodup := by
  decide

theorem codeComp_all_valid_and_unique :
    (allValidComps.filterMap codeComp).length = 28 ∧
    (allValidComps.filterMap codeComp).Nodup := by
  decide

end HackToolsFormal.Has
