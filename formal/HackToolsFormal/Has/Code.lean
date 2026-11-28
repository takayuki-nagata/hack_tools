import Std.Tactic.BVDecide
import HackCpuFormal.Hack.Types
import HackCpuFormal.Hack.Decode
import HackCpuFormal.Hack.Alu

namespace HackToolsFormal.Has

open HackCpuFormal.Hack

/-- Pure specification of `code_dest` (`has/code.c`). -/
def codeDest : String → Option (BitVec 3)
  | ""    => some 0b000#3
  | "M"   => some 0b001#3
  | "D"   => some 0b010#3
  | "MD"  => some 0b011#3
  | "A"   => some 0b100#3
  | "AM"  => some 0b101#3
  | "AD"  => some 0b110#3
  | "AMD" => some 0b111#3
  | _     => none

/-- Pure specification of `code_jump` (`has/code.c`). -/
def codeJump : String → Option (BitVec 3)
  | ""    => some 0b000#3
  | "JGT" => some 0b001#3
  | "JEQ" => some 0b010#3
  | "JGE" => some 0b011#3
  | "JLT" => some 0b100#3
  | "JNE" => some 0b101#3
  | "JLE" => some 0b110#3
  | "JMP" => some 0b111#3
  | _     => none

/-- Pure specification of `code_comp` (`has/code.c`).
    Bit 6 is the `a` bit (`0` for A, `1` for M); bits [5:0] are `c1..c6`. -/
def codeComp : String → Option (BitVec 7)
  -- a = 0 (comp_tbl0)
  | "0"   => some 0b0101010#7
  | "1"   => some 0b0111111#7
  | "-1"  => some 0b0111010#7
  | "D"   => some 0b0001100#7
  | "A"   => some 0b0110000#7
  | "!D"  => some 0b0001101#7
  | "!A"  => some 0b0110001#7
  | "-D"  => some 0b0001111#7
  | "-A"  => some 0b0110011#7
  | "D+1" => some 0b0011111#7
  | "A+1" => some 0b0110111#7
  | "D-1" => some 0b0001110#7
  | "A-1" => some 0b0110010#7
  | "D+A" => some 0b0000010#7
  | "D-A" => some 0b0010011#7
  | "A-D" => some 0b0000111#7
  | "D&A" => some 0b0000000#7
  | "D|A" => some 0b0010101#7
  -- a = 1 (comp_tbl1)
  | "M"   => some 0b1110000#7
  | "!M"  => some 0b1110001#7
  | "-M"  => some 0b1110011#7
  | "M+1" => some 0b1110111#7
  | "M-1" => some 0b1110010#7
  | "D+M" => some 0b1000010#7
  | "D-M" => some 0b1010011#7
  | "M-D" => some 0b1000111#7
  | "D&M" => some 0b1000000#7
  | "D|M" => some 0b1010101#7
  | _     => none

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

/-- Pure specification of 15-bit A-instruction encoding (`0..32767`). -/
def encodeA (val : Nat) : Option (BitVec 16) :=
  if val < 32768 then some (BitVec.ofNat 16 val) else none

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

theorem codeComp_sound_zero (d a m : BitVec 16) :
    ∀ cb, codeComp "0" = some cb → evalCompBits cb d a m = 0#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_one (d a m : BitVec 16) :
    ∀ cb, codeComp "1" = some cb → evalCompBits cb d a m = 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_neg_one (d a m : BitVec 16) :
    ∀ cb, codeComp "-1" = some cb → evalCompBits cb d a m = -1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D (d a m : BitVec 16) :
    ∀ cb, codeComp "D" = some cb → evalCompBits cb d a m = d := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_A (d a m : BitVec 16) :
    ∀ cb, codeComp "A" = some cb → evalCompBits cb d a m = a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_M (d a m : BitVec 16) :
    ∀ cb, codeComp "M" = some cb → evalCompBits cb d a m = m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_not_D (d a m : BitVec 16) :
    ∀ cb, codeComp "!D" = some cb → evalCompBits cb d a m = ~~~d := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_not_A (d a m : BitVec 16) :
    ∀ cb, codeComp "!A" = some cb → evalCompBits cb d a m = ~~~a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_not_M (d a m : BitVec 16) :
    ∀ cb, codeComp "!M" = some cb → evalCompBits cb d a m = ~~~m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_neg_D (d a m : BitVec 16) :
    ∀ cb, codeComp "-D" = some cb → evalCompBits cb d a m = -d := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_neg_A (d a m : BitVec 16) :
    ∀ cb, codeComp "-A" = some cb → evalCompBits cb d a m = -a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_neg_M (d a m : BitVec 16) :
    ∀ cb, codeComp "-M" = some cb → evalCompBits cb d a m = -m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_plus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "D+1" = some cb → evalCompBits cb d a m = d + 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_A_plus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "A+1" = some cb → evalCompBits cb d a m = a + 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_M_plus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "M+1" = some cb → evalCompBits cb d a m = m + 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_minus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "D-1" = some cb → evalCompBits cb d a m = d - 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_A_minus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "A-1" = some cb → evalCompBits cb d a m = a - 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_M_minus_1 (d a m : BitVec 16) :
    ∀ cb, codeComp "M-1" = some cb → evalCompBits cb d a m = m - 1#16 := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_plus_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D+A" = some cb → evalCompBits cb d a m = d + a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_plus_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D+M" = some cb → evalCompBits cb d a m = d + m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_minus_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D-A" = some cb → evalCompBits cb d a m = d - a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_minus_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D-M" = some cb → evalCompBits cb d a m = d - m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_A_minus_D (d a m : BitVec 16) :
    ∀ cb, codeComp "A-D" = some cb → evalCompBits cb d a m = a - d := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_M_minus_D (d a m : BitVec 16) :
    ∀ cb, codeComp "M-D" = some cb → evalCompBits cb d a m = m - d := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_and_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D&A" = some cb → evalCompBits cb d a m = d &&& a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_and_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D&M" = some cb → evalCompBits cb d a m = d &&& m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_or_A (d a m : BitVec 16) :
    ∀ cb, codeComp "D|A" = some cb → evalCompBits cb d a m = d ||| a := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

theorem codeComp_sound_D_or_M (d a m : BitVec 16) :
    ∀ cb, codeComp "D|M" = some cb → evalCompBits cb d a m = d ||| m := by
  intro cb h; cases h; simp only [evalCompBits, alu, AluCtrl.ofBitVec]; bv_decide

/-! ### Uniqueness / Bijectivity of Mnemonic Encodings -/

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
