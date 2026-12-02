import Std.Tactic.BVDecide
import HackToolsFormal.Hack.Vm
import HackToolsFormal.M2h.Parser

namespace HackToolsFormal.M2h

open HackCpuFormal.Hack
open HackToolsFormal.Hack

/-! ### Source-Level `M2h` Architectural State, Comparison, and Stack ABI Semantics -/

/-- MSP430 comparison state captured by `cmp src, dst` / `tst dst`. -/
structure CmpState where
  diff : BitVec 16 := 0#16
  dst  : BitVec 16 := 0#16
  src  : BitVec 16 := 0#16
  deriving Repr, BEq, DecidableEq

/-- Source-level `M2h` architectural state:
    - `regs`: 16 MSP430 registers (`r0..r15`, with `r1 = SP`)
    - `cmp`: most recent comparison state
    - `mem`: 32K×16-bit data/stack memory space -/
structure State where
  regs : Reg → BitVec 16 := fun _ => 0#16
  cmp  : CmpState := {}
  mem  : Ram := fun _ => 0#16

def State.readReg (s : State) (r : Reg) : BitVec 16 :=
  s.regs r

def State.writeReg (s : State) (r : Reg) (v : BitVec 16) : State :=
  { s with regs := fun r' => if r' = r then v else s.regs r' }

@[simp]
theorem State.readReg_writeReg_self (s : State) (r : Reg) (v : BitVec 16) :
    (s.writeReg r v).readReg r = v := by
  simp [State.readReg, State.writeReg]

@[simp]
theorem State.readReg_writeReg_ne (s : State) (r other : Reg) (v : BitVec 16)
    (h : other ≠ r) :
    (s.writeReg r v).readReg other = s.readReg other := by
  simp [State.readReg, State.writeReg, h]

/-- Apply `.w` (16-bit identity) or `.b` (8-bit zero-extension `v & 0x00FF`) width mask. -/
def OpWidth.mask (w : OpWidth) (v : BitVec 16) : BitVec 16 :=
  match w with
  | .word => v
  | .byte => v &&& 0x00FF#16

/-- Pointer increment stride for `@Rn+` indirect autoincrement (`+2` for `.w`, `+1` for `.b`). -/
def OpWidth.autoIncStride (w : OpWidth) : BitVec 16 :=
  match w with
  | .word => 2#16
  | .byte => 1#16

/-- Canonical binary ALU operations in `M2h`. -/
inductive BinAluOp where
  | mov | add | sub | and_ | bis | bic | xor
  deriving Repr, BEq, DecidableEq

/-- Evaluate a binary ALU operation on `(srcVal, dstVal)` with operand width `w`. -/
def BinAluOp.eval (op : BinAluOp) (w : OpWidth) (srcVal dstVal : BitVec 16) : BitVec 16 :=
  let s := w.mask srcVal
  let d := w.mask dstVal
  let raw :=
    match op with
    | .mov  => s
    | .add  => s + d
    | .sub  => d - s
    | .and_ => s &&& d
    | .bis  => s ||| d
    | .bic  => (~~~s) &&& d
    | .xor  => s ^^^ d
  w.mask raw

/-- Evaluate `cmp src, dst` (`dst - src`) into a `CmpState`. -/
def evalCmp (w : OpWidth) (srcVal dstVal : BitVec 16) : CmpState :=
  let s := w.mask srcVal
  let d := w.mask dstVal
  { diff := d - s, dst := d, src := s }

/-- Canonical conditional and unconditional jump kinds in `M2h`. -/
inductive BranchKind where
  | jeq  -- `jeq` / `jz`  (`dst == src`)
  | jne  -- `jne` / `jnz` (`dst != src`)
  | jn   -- `jn`          (`(dst - src) <s 0`, i.e., `diff.msb`)
  | jl   -- `jl`          (signed `dst <s src`, overflow-safe `BitVec.slt dst src`)
  | jge  -- `jge`         (signed `dst >=s src`, overflow-safe `BitVec.sle src dst`)
  | jlo  -- `jlo` / `jnc` (unsigned `dst <u src`, `BitVec.ult dst src`)
  | jhs  -- `jhs` / `jc`  (unsigned `dst >=u src`, `BitVec.ule src dst`)
  | jmp  -- `jmp`         (unconditional)
  deriving Repr, BEq, DecidableEq

/-- Mathematical specification of branch condition evaluation on `CmpState`. -/
def BranchKind.eval (bk : BranchKind) (c : CmpState) : Bool :=
  match bk with
  | .jeq => c.diff == 0#16
  | .jne => c.diff != 0#16
  | .jn  => c.diff.msb
  | .jl  => BitVec.slt c.dst c.src
  | .jge => BitVec.sle c.src c.dst
  | .jlo => BitVec.ult c.dst c.src
  | .jhs => BitVec.ule c.src c.dst
  | .jmp => true

/-- MSP430 GCC ABI 2-word downward stack push (`SP := SP - 2; Mem[SP] := val`). -/
def execPush (s : State) (val : BitVec 16) : State :=
  let sp' := s.readReg .r1 - 2#16
  let s1 := s.writeReg .r1 sp'
  { s1 with mem := updateRam s1.mem (sp'.truncate 15) val }

/-- MSP430 GCC ABI 2-word downward stack pop (`val := Mem[SP]; SP := SP + 2; dst := val`). -/
def execPop (s : State) (dst : Reg) : State :=
  let sp := s.readReg .r1
  let val := s.mem (sp.truncate 15)
  let s1 := s.writeReg .r1 (sp + 2#16)
  s1.writeReg dst val

/-- Callee-saved register pop sequence for `__mspabi_func_epilog_k` (`k ∈ 1..7`). -/
def epilogPopRegs (k : Nat) : List Reg :=
  ([.r4, .r5, .r6, .r7, .r8, .r9, .r10]).drop (7 - min k 7)

/-- Execute `__mspabi_func_epilog_k`: pop `k` callee-saved registers (`R(11-k)..R10`)
    followed by the return address at `+2` stack stride. -/
def execEpilog (k : Nat) (s : State) : State × BitVec 16 :=
  let sAfterRegs := (epilogPopRegs k).foldl execPop s
  let sp := sAfterRegs.readReg .r1
  let retAddr := sAfterRegs.mem (sp.truncate 15)
  let sFinal := sAfterRegs.writeReg .r1 (sp + 2#16)
  (sFinal, retAddr)

theorem execPush_execPop_roundtrip (s : State) (dst : Reg) (val : BitVec 16)
    (hdst : dst ≠ .r1) :
    let s' := execPop (execPush s val) dst
    s'.readReg .r1 = s.readReg .r1 ∧
    s'.readReg dst = val ∧
    (∀ r, r ≠ .r1 → r ≠ dst → s'.readReg r = s.readReg r) := by
  have hsp : (s.readReg .r1 - 2#16) + 2#16 = s.readReg .r1 := by bv_decide
  have hmem : (execPush s val).mem (((execPush s val).readReg .r1).truncate 15) = val := by
    simp [execPush, State.readReg, State.writeReg]
  have hsp1 : (execPush s val).readReg .r1 + 2#16 = s.readReg .r1 := by
    simpa [execPush, State.readReg, State.writeReg] using hsp
  refine ⟨?_, ?_, ?_⟩
  · dsimp only [execPop]
    rw [State.readReg_writeReg_ne _ dst .r1 _ (Ne.symm hdst),
        State.readReg_writeReg_self, hsp1]
  · dsimp only [execPop]
    rw [State.readReg_writeReg_self, hmem]
  · intro r hr1 hrd
    dsimp only [execPop]
    rw [State.readReg_writeReg_ne _ dst r _ hrd,
        State.readReg_writeReg_ne _ .r1 r _ hr1]
    simp [execPush, State.readReg, State.writeReg, hr1]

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
def rraBSymbols : List String := ["__m2h_rra_b"]
def sllSymbols : List String := ["__mspabi_slli", "__ashlhi3"]

/-- Pure specification of which runtime routine groups are linked for a symbol set. -/
def requiredRuntimeGroups (used : List String) : List String :=
  let g1 := if mpySymbols.any (fun s => used.contains s) then ["mpy"] else []
  let g2 := if divSymbols.any (fun s => used.contains s) then ["div"] else []
  let g3 := if epilogSymbols.any (fun s => used.contains s) then ["epilog"] else []
  let g4 := if shiftSymbols.any (fun s => used.contains s) then ["shift"] else []
  let g5 := if rraBSymbols.any (fun s => used.contains s) then ["rra_b"] else []
  let g6 := if sllSymbols.any (fun s => used.contains s) then ["sll"] else []
  g1 ++ g2 ++ g3 ++ g4 ++ g5 ++ g6

/-! ### 16-bit Software Arithmetic Algorithms (`libm2h`) -/

/-- Exact 16-iteration shift-and-add multiplication matching `__mspabi_mpyi` (`runtime.py`). -/
def mpy16Loop : Nat → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16
  | 0, _, _, _, res => res
  | n + 1, a, b, mask, res =>
    let res' := if (mask &&& b) != 0#16 then res + a else res
    mpy16Loop n (a + a) b (mask + mask) res'

def mpy16 (a b : BitVec 16) : BitVec 16 :=
  mpy16Loop 16 a b 1#16 0#16

/-- Unsigned comparison `r2 ≥u b` implemented via signed checks in `__m2h_udivmod` (`runtime.py`). -/
def udivGe (r2 b : BitVec 16) : Bool :=
  if r2.msb then
    if !b.msb then true
    else !(r2 - b).msb
  else
    if b.msb then false
    else !(r2 - b).msb

/-- Next remainder after shifting the MSB of `a` into `r` (`2*r + a[15]`) and trial-subtracting `b`. -/
def udivStepR (a b r : BitVec 16) : BitVec 16 :=
  let r1 := r + r
  let r2 := if a.msb then r1 + 1#16 else r1
  if udivGe r2 b then r2 - b else r2

/-- Next quotient after shifting the comparison bit `udivGe r2 b` into `q`. -/
def udivStepQ (a b q r : BitVec 16) : BitVec 16 :=
  let r1 := r + r
  let r2 := if a.msb then r1 + 1#16 else r1
  let q1 := q + q
  if udivGe r2 b then q1 + 1#16 else q1

/-- Exact 16-iteration unsigned restoring binary long division matching `__m2h_udivmod` (`runtime.py`). -/
def udivmod16Loop : Nat → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 × BitVec 16
  | 0, _, _, q, r => (q, r)
  | n + 1, a, b, q, r =>
    udivmod16Loop n (a + a) b (udivStepQ a b q r) (udivStepR a b r)

def udivmod16 (a b : BitVec 16) : BitVec 16 × BitVec 16 :=
  if b == 0#16 then (0#16, 0#16)
  else udivmod16Loop 16 a b 0#16 0#16

def divu16 (a b : BitVec 16) : BitVec 16 := (udivmod16 a b).1
def remu16 (a b : BitVec 16) : BitVec 16 := (udivmod16 a b).2

/-- Signed 16-bit division matching `__mspabi_divi` (`runtime.py`). -/
def divi16 (a b : BitVec 16) : BitVec 16 :=
  let aAbs := if a.msb then -a else a
  let bAbs := if b.msb then -b else b
  let sgnQ := if b.msb then !a.msb else a.msb
  let q := (udivmod16 aAbs bAbs).1
  if sgnQ then -q else q

/-- Signed 16-bit remainder matching `__mspabi_remi` (`runtime.py`). -/
def remi16 (a b : BitVec 16) : BitVec 16 :=
  let aAbs := if a.msb then -a else a
  let bAbs := if b.msb then -b else b
  let r := (udivmod16 aAbs bAbs).2
  if a.msb then -r else r

/-- Exact 15-iteration logical right shift 1 bit matching `__m2h_rrc` (`runtime.py`),
    used exclusively for the MSP430 GCC `clrc; rrc` logical-right-shift idiom (NOT carry-in rotate). -/
def rrc16Loop : Nat → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16 → BitVec 16
  | 0, _, _, _, res => res
  | n + 1, x, dmask, smask, res =>
    let res' := if (smask &&& x) != 0#16 then res + dmask else res
    rrc16Loop n x (dmask + dmask) (smask + smask) res'

def rrc16 (x : BitVec 16) : BitVec 16 :=
  rrc16Loop 15 x 1#16 2#16 0#16

/-- Exact 15-iteration 16-bit arithmetic right shift 1 bit matching `__m2h_rra` (`runtime.py`). -/
def rra16 (x : BitVec 16) : BitVec 16 :=
  let base := rrc16Loop 15 x 1#16 2#16 0#16
  if x.msb then base ||| (~~~(32767#16)) else base

/-- Exact 8-bit arithmetic right shift 1 bit (zero-extended to 16 bits) matching `__m2h_rra_b` (`runtime.py`). -/
def rra8 (x : BitVec 16) : BitVec 16 :=
  let b := x &&& 0x00FF#16
  let base := rrc16Loop 15 b 1#16 2#16 0#16
  if (b &&& 0x0080#16) != 0#16 then base ||| 0x0080#16 else base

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
    udivGe r2 b = BitVec.ule b r2 := by
  simp only [udivGe]
  bv_decide

/-- Division by zero returns `(0, 0)` in `__m2h_udivmod`. -/
theorem udivmod16_div_zero (a : BitVec 16) :
    udivmod16 a 0#16 = (0#16, 0#16) := by
  simp [udivmod16]

/-! #### Inductive Invariant Proof of 16-Bit Restoring Division (`__m2h_udivmod`) -/

/-- Auxiliary bit-shift accumulator: shifts the top `k` bits of `a` into `acc`. -/
def shiftInLoop : Nat → BitVec 16 → BitVec 16 → BitVec 16
  | 0, _, acc => acc
  | n + 1, a, acc =>
    shiftInLoop n (a + a) ((acc + acc) + (if a.msb then 1#16 else 0#16))

/-- Shifting all 16 bits of `a` into `0#16` reconstructs `a` identically. -/
theorem shiftInLoop_16_zero (a : BitVec 16) :
    shiftInLoop 16 a 0#16 = a := by
  simp only [shiftInLoop]
  bv_decide

/-- Single-step algebraic division invariant:
    Whether trial subtraction succeeds (`udivGe = true`) or not (`udivGe = false`),
    `b * q' + r' = 2 * (b * q + r) + a[15]`. -/
theorem udivStep_mul_add (a b q r : BitVec 16) :
    b * udivStepQ a b q r + udivStepR a b r =
      ((b * q + r) + (b * q + r)) + (if a.msb then 1#16 else 0#16) := by
  unfold udivStepQ udivStepR
  dsimp only []
  have h1 : ∀ (bq r2 : BitVec 16), bq + b * 1#16 + (r2 - b) = bq + r2 := by
    intro bq r2; bv_decide
  have h2 : ∀ (x y z : BitVec 16), (x + x) + ((y + y) + z) = ((x + y) + (x + y)) + z := by
    intro x y z; bv_decide
  have h3 : ∀ (x y : BitVec 16), (x + x) + (y + y) = ((x + y) + (x + y)) + 0#16 := by
    intro x y; bv_decide
  split <;> split
  · rw [BitVec.mul_add, BitVec.mul_add, h1, h2]
  · rw [BitVec.mul_add, h2]
  · rw [BitVec.mul_add, BitVec.mul_add, h1, h3]
  · rw [BitVec.mul_add, h3]

/-- Multi-step algebraic invariant for `udivmod16Loop`:
    After `k` restoring division steps, `b * q_final + r_final = shiftInLoop k a (b * q + r)`. -/
theorem udivmod16Loop_mul_add (k : Nat) (a b q r : BitVec 16) :
    let res := udivmod16Loop k a b q r
    b * res.1 + res.2 = shiftInLoop k a (b * q + r) := by
  induction k generalizing a q r with
  | zero => simp [udivmod16Loop, shiftInLoop]
  | succ n ih =>
    simp only [udivmod16Loop, shiftInLoop]
    have hstep := ih (a + a) (udivStepQ a b q r) (udivStepR a b r)
    dsimp only [] at hstep
    rw [hstep, udivStep_mul_add]

/-- **Theorem 1 (Modular Unsigned Division Identity for `divu16` & `remu16`)**:
    For all $2^{32}$ pairs `(a, b : BitVec 16)` with `b ≠ 0#16`, the quotient `divu16 a b`
    and remainder `remu16 a b` satisfy `b * divu16 a b + remu16 a b = a`.
    See `divu16_eq_udiv` and `remu16_eq_umod` below for the exact non-modular characterization. -/
theorem divu16_mul_add_remu16 (a b : BitVec 16) (hb : b ≠ 0#16) :
    b * divu16 a b + remu16 a b = a := by
  have hne : (b == 0#16) = false := beq_eq_false_iff_ne.mpr hb
  unfold divu16 remu16 udivmod16
  simp only [hne, Bool.false_eq_true, ↓reduceIte]
  have halg := udivmod16Loop_mul_add 16 a b 0#16 0#16
  dsimp only [] at halg
  have hzero : b * 0#16 + 0#16 = 0#16 := by simp
  rw [hzero, shiftInLoop_16_zero] at halg
  exact halg

/-- Single-step remainder bound preservation:
    Whenever `r <u b` and `r < 32768` (`r.msb = false`, so `2*r + a[15]` does not wrap 16 bits),
    the next remainder `udivStepR a b r` satisfies `udivStepR a b r <u b`. -/
theorem udivStepR_lt_b (a b r : BitVec 16)
    (hmsb : r.msb = false) (hlt : BitVec.ult r b = true) :
    BitVec.ult (udivStepR a b r) b = true := by
  simp only [udivStepR, udivGe]
  bv_decide

/-- Single-step bit-width growth bound on the remainder:
    Because `udivStepR a b r ≤u 2*r + a[15]`, if `r ≤u maxR` and `maxR.msb = false`,
    then `udivStepR a b r ≤u (maxR + maxR) + 1#16`. -/
theorem udivStepR_width_bound (a b r maxR : BitVec 16)
    (hmsb : maxR.msb = false) (hr : BitVec.ule r maxR = true) :
    BitVec.ule (udivStepR a b r) ((maxR + maxR) + 1#16) = true := by
  simp only [udivStepR, udivGe]
  bv_decide

private theorem maxR_msb_implies_r_msb_false (r maxR : BitVec 16)
    (hmax : maxR.msb = false) (hr : BitVec.ule r maxR = true) :
    r.msb = false := by
  bv_decide

/-- Iterate `m ↦ 2*m + 1` (`j` steps) to track the maximum possible remainder width at step `j`. -/
def iterMaxR : Nat → BitVec 16 → BitVec 16
  | 0, m => m
  | j + 1, m => iterMaxR j ((m + m) + 1#16)

/-- Multi-step remainder bound invariant over `k` steps with upper bound `maxR`:
    If `r <u b`, `r ≤u maxR`, and `iterMaxR j maxR` has `msb = false` for all `j < k`,
    then after `k` steps of `udivmod16Loop`, the final remainder is strictly less than `b`. -/
theorem udivmod16Loop_rem_lt (k : Nat) (a b q r maxR : BitVec 16)
    (hlt : BitVec.ult r b = true)
    (hr : BitVec.ule r maxR = true)
    (hmax : ∀ j < k, (iterMaxR j maxR).msb = false) :
    BitVec.ult (udivmod16Loop k a b q r).2 b = true := by
  induction k generalizing a q r maxR with
  | zero => exact hlt
  | succ n ih =>
    have hm0 : maxR.msb = false := hmax 0 (Nat.zero_lt_succ n)
    have hrmsb : r.msb = false := maxR_msb_implies_r_msb_false r maxR hm0 hr
    have hlt' := udivStepR_lt_b a b r hrmsb hlt
    have hr' := udivStepR_width_bound a b r maxR hm0 hr
    have hmax' : ∀ j < n, (iterMaxR j ((maxR + maxR) + 1#16)).msb = false := by
      intro j hj
      exact hmax (j + 1) (by omega)
    simp only [udivmod16Loop]
    exact ih (a + a) (udivStepQ a b q r) (udivStepR a b r) ((maxR + maxR) + 1#16) hlt' hr' hmax'

/-- **Theorem 2 (Strict Remainder Upper Bound for `remu16`)**:
    For all $2^{32}$ pairs `(a, b : BitVec 16)` with `b ≠ 0#16`, the remainder produced by
    `__m2h_udivmod` is strictly less than the divisor (`BitVec.ult (remu16 a b) b = true`). -/
theorem remu16_lt_divisor (a b : BitVec 16) (hb : b ≠ 0#16) :
    BitVec.ult (remu16 a b) b = true := by
  have hne : (b == 0#16) = false := beq_eq_false_iff_ne.mpr hb
  have h0lt : BitVec.ult 0#16 b = true := by bv_decide
  have h0le : BitVec.ule 0#16 0#16 = true := by decide
  have hmax16 : ∀ j < 16, (iterMaxR j 0#16).msb = false := by decide
  unfold remu16 udivmod16
  simp only [hne, Bool.false_eq_true, ↓reduceIte]
  exact udivmod16Loop_rem_lt 16 a b 0#16 0#16 0#16 h0lt h0le hmax16

/-- Division by 1 returns `(a, 0)` for all `a : BitVec 16`. -/
theorem udivmod16_div_one (a : BitVec 16) :
    divu16 a 1#16 = a ∧ remu16 a 1#16 = 0#16 := by
  have hmul := divu16_mul_add_remu16 a 1#16 (by decide)
  have hlt := remu16_lt_divisor a 1#16 (by decide)
  have hr0 : remu16 a 1#16 = 0#16 := by revert hlt; generalize remu16 a 1#16 = r; bv_decide
  refine ⟨?_, hr0⟩
  rw [hr0] at hmul
  simpa using hmul

private theorem signed_div_rem_alg (a b q r : BitVec 16)
    (halg : (if b.msb then -b else b) * q + r = (if a.msb then -a else a)) :
    b * (if (if b.msb then !a.msb else a.msb) then -q else q) + (if a.msb then -r else r) = a := by
  have hlin : ∀ (sa sb : Bool) (bq r a : BitVec 16),
      (if sb then -bq else bq) + r = (if sa then -a else a) →
      (if (if sb then !sa else sa) then -bq else bq) + (if sa then -r else r) = a := by
    intro sa sb bq r' a'; bv_decide
  have hlhs : (if b.msb then -b else b) * q = (if b.msb then -(b * q) else b * q) := by
    cases b.msb <;> simp [BitVec.neg_mul]
  have hrhs : b * (if (if b.msb then !a.msb else a.msb) then -q else q) =
      (if (if b.msb then !a.msb else a.msb) then -(b * q) else b * q) := by
    cases (if b.msb then !a.msb else a.msb) <;> simp [BitVec.mul_neg]
  rw [hrhs]
  apply hlin a.msb b.msb (b * q) r a
  rw [← hlhs]
  exact halg

/-- **Theorem 3 (Modular Signed Division Identity for `divi16` & `remi16`)**:
    For all $2^{32}$ signed 16-bit pairs `(a, b : BitVec 16)` with `b ≠ 0#16`,
    `__mspabi_divi` (`divi16 a b`) and `__mspabi_remi` (`remi16 a b`) satisfy
    `b * divi16 a b + remi16 a b = a`. See `divi16_eq_sdiv` and `remi16_eq_srem` below
    for exact C99 truncated-division equivalence. -/
theorem divi16_mul_add_remi16 (a b : BitVec 16) (hb : b ≠ 0#16) :
    b * divi16 a b + remi16 a b = a := by
  have hbAbs : (if b.msb then -b else b) ≠ 0#16 := by bv_decide
  exact signed_div_rem_alg a b _ _
    (divu16_mul_add_remu16 (if a.msb then -a else a) (if b.msb then -b else b) hbAbs)

/-! #### Exact Non-Modular Characterization (`divu16 = a / b`, `divi16 = a.sdiv b`, C99 Truncated Division) -/

private theorem udivStepQ_width_bound (a b q r maxR : BitVec 16)
    (hmsb : maxR.msb = false) (hq : BitVec.ule q maxR = true) :
    BitVec.ule (udivStepQ a b q r) ((maxR + maxR) + 1#16) = true := by
  simp only [udivStepQ, udivGe]
  bv_decide

private theorem msb_false_toNat_lt (x : BitVec 16) (h : x.msb = false) :
    x.toNat < 32768 := by
  rw [BitVec.msb_eq_decide] at h
  simp only [decide_eq_false_iff_not, Nat.not_le] at h
  exact h

private theorem toNat_add_self_of_msb_false (x : BitVec 16) (h : x.msb = false) :
    (x + x).toNat = 2 * x.toNat := by
  have hlt := msb_false_toNat_lt x h
  rw [BitVec.toNat_add]
  omega

private theorem toNat_add_self_add_one_of_msb_false (x : BitVec 16) (h : x.msb = false) :
    ((x + x) + 1#16).toNat = 2 * x.toNat + 1 := by
  have hlt := msb_false_toNat_lt x h
  rw [BitVec.toNat_add, toNat_add_self_of_msb_false x h]
  simp only [BitVec.toNat_ofNat]
  omega

/-- Exact `Nat`-level single-step division invariant (no mod $2^{16}$ wraparound when `q, r < 32768`). -/
private theorem udivStep_mul_add_nat (a b q r : BitVec 16)
    (hq : q.msb = false) (hr : r.msb = false) :
    b.toNat * (udivStepQ a b q r).toNat + (udivStepR a b r).toNat =
      2 * (b.toNat * q.toNat + r.toNat) + (if a.msb then 1 else 0) := by
  unfold udivStepQ udivStepR
  dsimp only []
  have hr2 : (if a.msb then (r + r) + 1#16 else r + r).toNat =
      2 * r.toNat + (if a.msb then 1 else 0) := by
    cases a.msb
    · simp [toNat_add_self_of_msb_false r hr]
    · simp [toNat_add_self_add_one_of_msb_false r hr]
  generalize hr2_eq : (if a.msb then (r + r) + 1#16 else r + r) = r2 at hr2 ⊢
  have hq0 : (q + q).toNat = 2 * q.toNat := toNat_add_self_of_msb_false q hq
  have hq1 : ((q + q) + 1#16).toNat = 2 * q.toNat + 1 := toNat_add_self_add_one_of_msb_false q hq
  cases hge : udivGe r2 b with
  | false =>
    simp only [Bool.false_eq_true, ↓reduceIte, hq0, hr2]
    have hmul : b.toNat * (2 * q.toNat) = 2 * (b.toNat * q.toNat) := Nat.mul_left_comm _ _ _
    omega
  | true =>
    have hule : BitVec.ule b r2 = true := by rw [← udivmod_cmp_equiv]; exact hge
    have hble : b.toNat ≤ r2.toNat := by
      simpa [BitVec.ule] using hule
    have hsub : (r2 - b).toNat = r2.toNat - b.toNat := by
      have hr2lt : r2.toNat < 65536 := r2.isLt
      rw [BitVec.toNat_sub]
      omega
    simp only [↓reduceIte, hq1, hsub, hr2]
    have hmul : b.toNat * (2 * q.toNat + 1) = 2 * (b.toNat * q.toNat) + b.toNat := by
      rw [Nat.mul_add, Nat.mul_one, Nat.mul_left_comm]
    omega

/-- `Nat`-level bit-shift accumulator matching `shiftInLoop` without modular truncation. -/
private def shiftInNat : Nat → BitVec 16 → Nat → Nat
  | 0, _, acc => acc
  | n + 1, a, acc => shiftInNat n (a + a) (2 * acc + (if a.msb then 1 else 0))

private theorem shiftInNat_eq_shiftInLoop_toNat (k : Nat) (a acc maxR : BitVec 16)
    (hacc : BitVec.ule acc maxR = true)
    (hmax : ∀ j < k, (iterMaxR j maxR).msb = false) :
    shiftInNat k a acc.toNat = (shiftInLoop k a acc).toNat := by
  induction k generalizing a acc maxR with
  | zero => simp [shiftInNat, shiftInLoop]
  | succ n ih =>
    have hm0 : maxR.msb = false := hmax 0 (Nat.zero_lt_succ n)
    have hamsb : acc.msb = false := maxR_msb_implies_r_msb_false acc maxR hm0 hacc
    have hnext_toNat :
        ((acc + acc) + (if a.msb then 1#16 else 0#16)).toNat =
          2 * acc.toNat + (if a.msb then 1 else 0) := by
      cases a.msb
      · simp [toNat_add_self_of_msb_false acc hamsb]
      · simp [toNat_add_self_add_one_of_msb_false acc hamsb]
    have hnext_le :
        BitVec.ule ((acc + acc) + (if a.msb then 1#16 else 0#16)) ((maxR + maxR) + 1#16) = true := by
      cases a.msb <;> (simp only [Bool.false_eq_true, ↓reduceIte]; bv_decide)
    have hmax' : ∀ j < n, (iterMaxR j ((maxR + maxR) + 1#16)).msb = false :=
      fun j hj => hmax (j + 1) (by omega)
    simp only [shiftInNat, shiftInLoop]
    rw [← hnext_toNat]
    exact ih (a + a) ((acc + acc) + (if a.msb then 1#16 else 0#16)) ((maxR + maxR) + 1#16) hnext_le hmax'

private theorem udivmod16Loop_mul_add_nat (k : Nat) (a b q r maxR : BitVec 16)
    (hq : BitVec.ule q maxR = true)
    (hr : BitVec.ule r maxR = true)
    (hmax : ∀ j < k, (iterMaxR j maxR).msb = false) :
    let res := udivmod16Loop k a b q r
    b.toNat * res.1.toNat + res.2.toNat = shiftInNat k a (b.toNat * q.toNat + r.toNat) := by
  induction k generalizing a q r maxR with
  | zero => simp [udivmod16Loop, shiftInNat]
  | succ n ih =>
    have hm0 : maxR.msb = false := hmax 0 (Nat.zero_lt_succ n)
    have hqmsb : q.msb = false := maxR_msb_implies_r_msb_false q maxR hm0 hq
    have hrmsb : r.msb = false := maxR_msb_implies_r_msb_false r maxR hm0 hr
    have hq' := udivStepQ_width_bound a b q r maxR hm0 hq
    have hr' := udivStepR_width_bound a b r maxR hm0 hr
    have hmax' : ∀ j < n, (iterMaxR j ((maxR + maxR) + 1#16)).msb = false :=
      fun j hj => hmax (j + 1) (by omega)
    have hstep := udivStep_mul_add_nat a b q r hqmsb hrmsb
    simp only [udivmod16Loop, shiftInNat]
    rw [← hstep]
    exact ih (a + a) (udivStepQ a b q r) (udivStepR a b r) ((maxR + maxR) + 1#16) hq' hr' hmax'

/-- Exact non-modular `Nat` division identity for `divu16` and `remu16` (`b ≠ 0#16`). -/
theorem divu16_mul_add_remu16_nat (a b : BitVec 16) (hb : b ≠ 0#16) :
    b.toNat * (divu16 a b).toNat + (remu16 a b).toNat = a.toNat := by
  have hne : (b == 0#16) = false := beq_eq_false_iff_ne.mpr hb
  have h0le : BitVec.ule 0#16 0#16 = true := by decide
  have hmax16 : ∀ j < 16, (iterMaxR j 0#16).msb = false := by decide
  unfold divu16 remu16 udivmod16
  simp only [hne, Bool.false_eq_true, ↓reduceIte]
  have halg := udivmod16Loop_mul_add_nat 16 a b 0#16 0#16 0#16 h0le h0le hmax16
  dsimp only [] at halg
  have hzero : b.toNat * (0#16).toNat + (0#16).toNat = (0#16).toNat := by simp
  rw [hzero, shiftInNat_eq_shiftInLoop_toNat 16 a 0#16 0#16 h0le hmax16, shiftInLoop_16_zero] at halg
  exact halg

/-- **Exact Unsigned Division Theorem (`divu16 = a / b`)**:
    For all $2^{32}$ pairs `(a, b : BitVec 16)` with `b ≠ 0#16`, `divu16 a b` equals
    exact unsigned `BitVec` division `a / b` (uniquely determining the quotient). -/
theorem divu16_eq_udiv (a b : BitVec 16) (hb : b ≠ 0#16) :
    divu16 a b = a / b := by
  have halg := divu16_mul_add_remu16_nat a b hb
  have hlt : (remu16 a b).toNat < b.toNat := by
    simpa [BitVec.ult] using remu16_lt_divisor a b hb
  apply BitVec.eq_of_toNat_eq
  rw [BitVec.toNat_udiv]
  have hbpos : 0 < b.toNat := Nat.lt_of_le_of_lt (Nat.zero_le _) hlt
  have hdiv : a.toNat / b.toNat = (divu16 a b).toNat := by
    rw [← halg, Nat.mul_add_div hbpos, Nat.div_eq_of_lt hlt, Nat.add_zero]
  exact hdiv.symm

/-- **Exact Unsigned Remainder Theorem (`remu16 = a % b`)**:
    For all $2^{32}$ pairs `(a, b : BitVec 16)` with `b ≠ 0#16`, `remu16 a b` equals
    exact unsigned `BitVec` modulo `a % b`. -/
theorem remu16_eq_umod (a b : BitVec 16) (hb : b ≠ 0#16) :
    remu16 a b = a % b := by
  have halg := divu16_mul_add_remu16_nat a b hb
  have hlt : (remu16 a b).toNat < b.toNat := by
    simpa [BitVec.ult] using remu16_lt_divisor a b hb
  apply BitVec.eq_of_toNat_eq
  rw [BitVec.toNat_umod]
  have hmod : a.toNat % b.toNat = (remu16 a b).toNat := by
    rw [← halg, Nat.mul_add_mod, Nat.mod_eq_of_lt hlt]
  exact hmod.symm

/-- **Exact Signed C99 Truncated Division Theorem (`divi16 = a.sdiv b`)**:
    For all $2^{32}$ pairs `(a, b : BitVec 16)` with `b ≠ 0#16` (including `INT_MIN / -1`,
    which wraps to `0x8000 = INT_MIN`), `divi16 a b` equals exact C99 truncated signed
    division `BitVec.sdiv a b`. -/
theorem divi16_eq_sdiv (a b : BitVec 16) (hb : b ≠ 0#16) :
    divi16 a b = a.sdiv b := by
  have hbAbs : (if b.msb then -b else b) ≠ 0#16 := by bv_decide
  have hq : (udivmod16 (if a.msb then -a else a) (if b.msb then -b else b)).1 =
      (if a.msb then -a else a) / (if b.msb then -b else b) :=
    divu16_eq_udiv (if a.msb then -a else a) (if b.msb then -b else b) hbAbs
  unfold divi16
  dsimp only []
  rw [hq]
  unfold BitVec.sdiv
  cases ha : a.msb <;> cases hbm : b.msb <;> rfl

/-- **Exact Signed C99 Truncated Remainder Theorem (`remi16 = a.srem b`)**:
    For all $2^{32}$ pairs `(a, b : BitVec 16)` with `b ≠ 0#16` (including `INT_MIN % -1 = 0`),
    `remi16 a b` equals exact C99 truncated signed remainder `BitVec.srem a b` (sign matches
    dividend `a` and `|r| < |b|`). -/
theorem remi16_eq_srem (a b : BitVec 16) (hb : b ≠ 0#16) :
    remi16 a b = a.srem b := by
  have hbAbs : (if b.msb then -b else b) ≠ 0#16 := by bv_decide
  have hr : (udivmod16 (if a.msb then -a else a) (if b.msb then -b else b)).2 =
      (if a.msb then -a else a) % (if b.msb then -b else b) :=
    remu16_eq_umod (if a.msb then -a else a) (if b.msb then -b else b) hbAbs
  unfold remi16
  dsimp only []
  rw [hr]
  unfold BitVec.srem
  cases ha : a.msb <;> cases hbm : b.msb <;> rfl

/-- Explicit `INT_MIN / -1` boundary behavior: `divi16 0x8000 (-1) = 0x8000` and `remi16 0x8000 (-1) = 0`. -/
theorem divi16_intMin_negOne :
    divi16 0x8000#16 (-1#16) = 0x8000#16 ∧ remi16 0x8000#16 (-1#16) = 0#16 := by
  rw [divi16_eq_sdiv _ _ (by decide), remi16_eq_srem _ _ (by decide)]
  decide

/-- For non-negative signed 16-bit operands (`a.msb = false`, `b.msb = false`),
    `divi16` and `remi16` agree identically with unsigned `divu16` and `remu16`. -/
theorem divi16_remi16_nonneg_eq (a b : BitVec 16)
    (ha : a.msb = false) (hb : b.msb = false) :
    divi16 a b = divu16 a b ∧ remi16 a b = remu16 a b := by
  simp [divi16, remi16, divu16, remu16, ha, hb]

/-- `__m2h_rrc` computes exact 1-bit logical right shift `x >>> 1` for all `x : BitVec 16`. -/
theorem rrc16_correct (x : BitVec 16) :
    rrc16 x = x >>> 1 := by
  simp only [rrc16, rrc16Loop]
  bv_decide

/-- `__m2h_rra` computes exact 1-bit 16-bit arithmetic right shift `x.sshiftRight 1` for all `x : BitVec 16`. -/
theorem rra16_correct (x : BitVec 16) :
    rra16 x = x.sshiftRight 1 := by
  simp only [rra16, rrc16Loop]
  bv_decide

/-- `__m2h_rra_b` computes exact 1-bit 8-bit arithmetic right shift (zero-extended to 16 bits)
    for all `x : BitVec 16`. -/
theorem rra8_correct (x : BitVec 16) :
    rra8 x = ((x.truncate 8).sshiftRight 1).zeroExtend 16 := by
  simp only [rra8, rrc16Loop]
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
