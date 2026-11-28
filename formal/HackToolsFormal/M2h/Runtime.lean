import Std.Tactic.BVDecide

namespace HackToolsFormal.M2h

/-! ### Runtime Library Symbol Selection (`m2h/src/m2h/runtime.py`) -/

def mpySymbols : List String := ["__mspabi_mpyi", "__mulhi3"]
def divSymbols : List String :=
  [ "__mspabi_divi", "__divhi3", "__mspabi_divu", "__udivhi3"
  , "__mspabi_remi", "__modhi3", "__mspabi_remu", "__umodhi3" ]
def epilogSymbols : List String :=
  [ "__mspabi_func_epilog_1", "__mspabi_func_epilog_2", "__mspabi_func_epilog_3"
  , "__mspabi_func_epilog_4", "__mspabi_func_epilog_5", "__mspabi_func_epilog_6"
  , "__mspabi_func_epilog_7" ]
def shiftSymbols : List String := ["__m2h_rrc", "__m2h_rra"]
def sllSymbols : List String := ["__mspabi_slli", "__ashlhi3"]

/-- Pure specification of which runtime routine groups are linked for a symbol set. -/
def requiredRuntimeGroups (used : List String) : List String :=
  let g1 := if mpySymbols.any (fun s => used.contains s) then ["mpy"] else []
  let g2 := if divSymbols.any (fun s => used.contains s) then ["div"] else []
  let g3 := if epilogSymbols.any (fun s => used.contains s) then ["epilog"] else []
  let g4 := if shiftSymbols.any (fun s => used.contains s) then ["shift"] else []
  let g5 := if sllSymbols.any (fun s => used.contains s) then ["sll"] else []
  g1 ++ g2 ++ g3 ++ g4 ++ g5

/-! ### 16-bit Software Arithmetic Algorithms (`libm2h`) -/

/-- Exact 16-iteration shift-and-add multiplication matching `__mspabi_mpyi` (`runtime.py`). -/
def mpy16Loop : Nat → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16
  | 0, _, _, _, res => res
  | n + 1, a, b, mask, res =>
    let res' := if (mask &&& b) != 0#16 then res + a else res
    mpy16Loop n (a + a) b (mask + mask) res'

def mpy16 (a b : BitVec 16) : BitVec 16 :=
  mpy16Loop 16 a b 1#16 0#16

/-- Exact 16-iteration unsigned restoring binary long division matching `__m2h_udivmod` (`runtime.py`). -/
def udivmod16Loop : Nat → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 × BitVec 16
  | 0, _, _, q, r => (q, r)
  | n + 1, a, b, q, r =>
    let r1 := r + r
    let r2 := if a.msb then r1 + 1#16 else r1
    let a' := a + a
    let q1 := q + q
    -- Unsigned comparison `r2 ≥ b` implemented via signed checks in Hack assembly
    let ge : Bool :=
      if r2.msb then
        if !b.msb then true
        else !(r2 - b).msb
      else
        if b.msb then false
        else !(r2 - b).msb
    let (q', r') := if ge then (q1 + 1#16, r2 - b) else (q1, r2)
    udivmod16Loop n a' b q' r'

def udivmod16 (a b : BitVec 16) : BitVec 16 × BitVec 16 :=
  if b == 0#16 then (0#16, 0#16)
  else udivmod16Loop 16 a b 0#16 0#16

def divu16 (a b : BitVec 16) : BitVec 16 := (udivmod16 a b).1
def remu16 (a b : BitVec 16) : BitVec 16 := (udivmod16 a b).2

/-- Signed 16-bit division matching `__mspabi_divi` (`runtime.py`). -/
def divi16 (a b : BitVec 16) : BitVec 16 :=
  let (aAbs, sgn1) := if a.msb then (-a, true) else (a, false)
  let (bAbs, sgn2) := if b.msb then (-b, !sgn1) else (b, sgn1)
  let q := (udivmod16 aAbs bAbs).1
  if sgn2 then -q else q

/-- Signed 16-bit remainder matching `__mspabi_remi` (`runtime.py`). -/
def remi16 (a b : BitVec 16) : BitVec 16 :=
  let (aAbs, sgnR) := if a.msb then (-a, true) else (a, false)
  let bAbs := if b.msb then -b else b
  let r := (udivmod16 aAbs bAbs).2
  if sgnR then -r else r

/-- Exact 15-iteration logical right shift 1 bit matching `__m2h_rrc` (`runtime.py`). -/
def rrc16Loop : Nat → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16
  | 0, _, _, _, res => res
  | n + 1, x, dmask, smask, res =>
    let res' := if (smask &&& x) != 0#16 then res + dmask else res
    rrc16Loop n x (dmask + dmask) (smask + smask) res'

def rrc16 (x : BitVec 16) : BitVec 16 :=
  rrc16Loop 15 x 1#16 2#16 0#16

/-- Exact 15-iteration arithmetic right shift 1 bit matching `__m2h_rra` (`runtime.py`). -/
def rra16 (x : BitVec 16) : BitVec 16 :=
  let base := rrc16Loop 15 x 1#16 2#16 0#16
  if x.msb then base ||| (~~~(32767#16)) else base

/-- Logical shift left matching `__mspabi_slli` (`runtime.py`).
    If `n` is non-positive as signed 16-bit (`n == 0` or `n.msb`), returns `x`. -/
def sll16Loop : Nat → BitVec 16 → BitVec 16
  | 0, x => x
  | k + 1, x => sll16Loop k (x + x)

def sll16 (x n : BitVec 16) : BitVec 16 :=
  if n == 0#16 || n.msb then x
  else sll16Loop n.toNat x

/-! ### Formal Correctness Proofs for `libm2h` Algorithms -/

private theorem mpy16Loop_add_res (k : Nat) (x b mask r1 r2 : BitVec 16) :
    mpy16Loop k x b mask (r1 + r2) = r1 + mpy16Loop k x b mask r2 := by
  induction k generalizing x mask r2 with
  | zero => simp [mpy16Loop]
  | succ n ih =>
    simp only [mpy16Loop]
    split
    · rw [BitVec.add_assoc, ih (x + x) (mask + mask) (r2 + x)]
    · rw [ih (x + x) (mask + mask) r2]

private theorem mpy16Loop_factor (k : Nat) (a b cur mask res : BitVec 16) :
    mpy16Loop k (a * cur) b mask res = res + a * mpy16Loop k cur b mask 0#16 := by
  induction k generalizing cur mask res with
  | zero => simp [mpy16Loop]
  | succ n ih =>
    simp only [mpy16Loop]
    have hmul2 : a * cur + a * cur = a * (cur + cur) := by rw [BitVec.mul_add]
    rw [hmul2]
    split
    · rw [ih (cur + cur) (mask + mask) (res + a * cur)]
      rw [BitVec.zero_add, ← BitVec.add_zero cur, mpy16Loop_add_res]
      simp only [BitVec.add_zero, BitVec.mul_add, BitVec.add_assoc]
    · rw [ih (cur + cur) (mask + mask) res]

private theorem mpy16_unit (b : BitVec 16) :
    mpy16Loop 16 1#16 b 1#16 0#16 = b := by
  simp only [mpy16Loop]
  bv_decide

/-- The 16-iteration shift-and-add loop in `__mspabi_mpyi` computes exact 16-bit multiplication
    for ALL `2^32` input pairs `(a, b)`. -/
theorem mpy16_correct (a b : BitVec 16) :
    mpy16 a b = a * b := by
  unfold mpy16
  have h1 : a = a * 1#16 := by simp
  conv => lhs; rw [h1]
  rw [mpy16Loop_factor, mpy16_unit, BitVec.zero_add]

/-- Unsigned comparison used inside `__m2h_udivmod` is bit-exact with `BitVec.ule b r2`. -/
theorem udivmod_cmp_equiv (r2 b : BitVec 16) :
    (if r2.msb then
      if !b.msb then true else !(r2 - b).msb
    else
      if b.msb then false else !(r2 - b).msb) = BitVec.ule b r2 := by
  bv_decide

/-- Division by zero returns `(0, 0)` in `__m2h_udivmod`. -/
theorem udivmod16_div_zero (a : BitVec 16) :
    udivmod16 a 0#16 = (0#16, 0#16) := by
  simp [udivmod16]

/-- `__m2h_rrc` computes exact 1-bit logical right shift `x >>> 1` for all `x : BitVec 16`. -/
theorem rrc16_correct (x : BitVec 16) :
    rrc16 x = x >>> 1 := by
  simp only [rrc16, rrc16Loop]
  bv_decide

/-- `__m2h_rra` computes exact 1-bit arithmetic right shift `x.sshiftRight 1` for all `x : BitVec 16`. -/
theorem rra16_correct (x : BitVec 16) :
    rra16 x = x.sshiftRight 1 := by
  simp only [rra16, rrc16Loop]
  bv_decide

/-- `sll16Loop k x = x <<< k` for all `k : Nat` and `x : BitVec 16`. -/
theorem sll16Loop_correct (k : Nat) (x : BitVec 16) :
    sll16Loop k x = x <<< k := by
  induction k generalizing x with
  | zero => simp [sll16Loop]
  | succ m ih =>
    simp only [sll16Loop]
    rw [ih (x + x)]
    have hdbl : x + x = x <<< 1 := by bv_decide
    rw [hdbl, ← BitVec.shiftLeft_add, Nat.add_comm]

/-- For non-negative shift count `0 ≤ k < 32768`, `sll16` computes `x <<< k`. -/
theorem sll16_correct (x : BitVec 16) (k : Nat) (hk : k < 32768) :
    sll16 x (BitVec.ofNat 16 k) = x <<< k := by
  unfold sll16
  by_cases h0 : k = 0
  · subst h0; simp
  · have hne : (BitVec.ofNat 16 k == 0#16) = false := by
      rw [beq_eq_false_iff_ne]
      intro h
      have htn := congrArg BitVec.toNat h
      simp [Nat.mod_eq_of_lt (Nat.lt_trans hk (by decide : 32768 < 65536))] at htn
      exact h0 htn
    have hmsb : (BitVec.ofNat 16 k).msb = false := by
      simp [BitVec.msb_eq_decide, Nat.mod_eq_of_lt (Nat.lt_trans hk (by decide : 32768 < 65536))]
      omega
    have htonat : (BitVec.ofNat 16 k).toNat = k := by
      simp [Nat.mod_eq_of_lt (Nat.lt_trans hk (by decide : 32768 < 65536))]
    simp [hne, hmsb, htonat, sll16Loop_correct]

/-- Empty symbol set links no runtime routines. -/
theorem requiredRuntimeGroups_empty :
    requiredRuntimeGroups [] = [] := by
  decide

end HackToolsFormal.M2h
