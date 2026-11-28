import Std.Tactic.BVDecide
import HackCpuFormal.Hack.Types
import HackCpuFormal.Hack.Decode
import HackCpuFormal.Hack.Alu
import HackCpuFormal.Hack.Cpu

namespace HackToolsFormal.Hack

open HackCpuFormal.Hack

/-- Full Hack machine state combining CPU registers (`HackCpuFormal.Hack.HackState`)
    with 32 KW Data RAM (`BitVec 15 → BitVec 16`). -/
structure VmState where
  cpu : HackState := {}
  ram : BitVec 15 → BitVec 16 := fun _ => 0#16

/-- Update a single RAM address in a functional memory map. -/
def updateRam (ram : BitVec 15 → BitVec 16) (addr : BitVec 15) (val : BitVec 16) :
    BitVec 15 → BitVec 16 :=
  fun a => if a == addr then val else ram a

/-- Read the ROM instruction at `pc`, defaulting to `0#16` (`@0`) if out of bounds. -/
def fetchRom (rom : List (BitVec 16)) (pc : BitVec 16) : BitVec 16 :=
  rom[pc.toNat]?.getD 0#16

/-- Execute a single Hack CPU cycle against a ROM image and functional RAM. -/
def stepVm (rom : List (BitVec 16)) (st : VmState) : VmState :=
  let instr := fetchRom rom st.cpu.pcReg
  let inp : HackInput :=
    { inM := st.ram (st.cpu.aReg.truncate 15)
      instruction := instr
      reset := false }
  let comb := evalComb st.cpu inp
  let cpu' := step st.cpu inp
  let ram' := if comb.writeM then updateRam st.ram comb.addressM comb.outM else st.ram
  { cpu := cpu', ram := ram' }

/-- Execute `n` cycles of the Hack VM starting from state `st`. -/
def runVm (rom : List (BitVec 16)) : Nat → VmState → VmState
  | 0, st => st
  | n + 1, st => runVm rom n (stepVm rom st)

/-! ### VM Invariants Grounded in `HackCpuFormal.Hack` -/

theorem updateRam_eq (ram : BitVec 15 → BitVec 16) (addr : BitVec 15) (val : BitVec 16) :
    updateRam ram addr val addr = val := by
  simp [updateRam]

theorem updateRam_ne (ram : BitVec 15 → BitVec 16) (addr other : BitVec 15) (val : BitVec 16)
    (h : other ≠ addr) :
    updateRam ram addr val other = ram other := by
  simp [updateRam, h]

/-- Executing an A-instruction in `stepVm` loads the 15-bit immediate into `A`,
    preserves `D` and all of RAM, and increments `PC` by 1. -/
theorem stepVm_a_instr (rom : List (BitVec 16)) (st : VmState)
    (ha : (fetchRom rom st.cpu.pcReg).msb = false) :
    (stepVm rom st).cpu.aReg = fetchRom rom st.cpu.pcReg ∧
    (stepVm rom st).cpu.dReg = st.cpu.dReg ∧
    (stepVm rom st).cpu.pcReg = st.cpu.pcReg + 1#16 ∧
    (stepVm rom st).ram = st.ram := by
  have hspec := step_a_instr_spec st.cpu
    { inM := st.ram (st.cpu.aReg.truncate 15)
      instruction := fetchRom rom st.cpu.pcReg
      reset := false } rfl ha
  rcases hspec with ⟨hA, _, hD, hPC, hW⟩
  refine ⟨?_, ?_, ?_, ?_⟩
  · simpa [stepVm] using hA
  · simpa [stepVm] using hD
  · simpa [stepVm] using hPC
  · simp [stepVm, hW]

/-- A C-instruction with `writeM = false` leaves RAM completely unchanged. -/
theorem stepVm_no_write_preserves_ram (rom : List (BitVec 16)) (st : VmState)
    (hw : (evalComb st.cpu
      { inM := st.ram (st.cpu.aReg.truncate 15)
        instruction := fetchRom rom st.cpu.pcReg
        reset := false }).writeM = false) :
    (stepVm rom st).ram = st.ram := by
  simp [stepVm, hw]

/-- A C-instruction with `writeM = true` updates only `RAM[A[14:0]]` and preserves all other addresses. -/
theorem stepVm_write_frame (rom : List (BitVec 16)) (st : VmState) (other : BitVec 15)
    (hne : other ≠ st.cpu.aReg.truncate 15) :
    (stepVm rom st).ram other = st.ram other := by
  simp only [stepVm, evalComb]
  split
  · exact updateRam_ne st.ram (st.cpu.aReg.truncate 15) other _ hne
  · rfl

theorem runVm_add (rom : List (BitVec 16)) (m n : Nat) (st : VmState) :
    runVm rom (m + n) st = runVm rom n (runVm rom m st) := by
  induction m generalizing st with
  | zero => simp [runVm]
  | succ k ih =>
    rw [Nat.succ_add]
    simp only [runVm]
    exact ih (stepVm rom st)

end HackToolsFormal.Hack
