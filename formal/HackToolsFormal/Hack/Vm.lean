import Std.Tactic.BVDecide
import HackCpuFormal.Hack.Alu
import HackCpuFormal.Hack.Decode
import HackCpuFormal.Hack.Cpu
import HackCpuFormal.Unified.ModeDetector
import HackCpuFormal.Unified.Cpu
import HackCpuFormal.Unified.Refinement

namespace HackToolsFormal.Hack

open HackCpuFormal
open HackCpuFormal.Hack

/-! ### Canonical Target Reference VM (`HackCpuFormal.Hack.Machine`) -/

/-- Full Hack machine state shared directly with `HackCpuFormal.Hack.Machine`
    (combining 16-bit CPU registers `A`, `D`, `PC` with 32K×16-bit Data `RAM`). -/
abbrev VmState := HackCpuFormal.Hack.Machine

/-- Execute a single Hack CPU cycle against a ROM image and functional RAM. -/
abbrev stepVm := HackCpuFormal.Hack.stepMachine

/-- Execute `n` cycles of the Hack VM starting from state `st`. -/
abbrev runVm := HackCpuFormal.Hack.runMachine

export HackCpuFormal.Hack (updateRam fetchRom updateRam_eq updateRam_ne
  RomFits15Bit fetchRom_eq_pin_when_in_15bit)

/-! ### Fundamental RAM & Single-Step Invariants -/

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
  · simpa [stepVm, HackCpuFormal.Hack.stepMachine] using hA
  · simpa [stepVm, HackCpuFormal.Hack.stepMachine] using hD
  · simpa [stepVm, HackCpuFormal.Hack.stepMachine] using hPC
  · simp [stepVm, HackCpuFormal.Hack.stepMachine, hW]

/-- A cycle with `writeM = false` leaves RAM completely unchanged. -/
theorem stepVm_no_write_preserves_ram (rom : List (BitVec 16)) (st : VmState)
    (hw : (HackCpuFormal.Hack.evalComb st.cpu
      { inM := st.ram (st.cpu.aReg.truncate 15)
        instruction := fetchRom rom st.cpu.pcReg
        reset := false }).writeM = false) :
    (stepVm rom st).ram = st.ram := by
  simp [stepVm, HackCpuFormal.Hack.stepMachine, hw]

/-- Any cycle updates at most `RAM[A[14:0]]` and preserves all other RAM addresses. -/
theorem stepVm_write_frame (rom : List (BitVec 16)) (st : VmState) (other : BitVec 15)
    (hne : other ≠ st.cpu.aReg.truncate 15) :
    (stepVm rom st).ram other = st.ram other :=
  HackCpuFormal.Hack.stepMachine_write_frame rom st other hne

theorem runVm_add (rom : List (BitVec 16)) (m n : Nat) (st : VmState) :
    runVm rom (m + n) st = runVm rom n (runVm rom m st) :=
  HackCpuFormal.Hack.runMachine_add rom m n st

/-! ### Relocatable Code-Block Loading & Compositional Execution Logic -/

/-- Predicate stating that `code` is loaded contiguously in `rom` starting at word address `base`
    within the 15-bit addressable Hack ROM space (`0..32767`). -/
def RomLoadedAt (rom : Rom) (base : Nat) (code : List (BitVec 16)) : Prop :=
  base + code.length ≤ 32768 ∧
  ∀ k (hk : k < code.length),
    fetchRom rom (BitVec.ofNat 16 (base + k)) = code[k]

theorem RomLoadedAt_nil (rom : Rom) (base : Nat) (hb : base ≤ 32768) :
    RomLoadedAt rom base [] := by
  refine ⟨by simpa using hb, ?_⟩
  intro k hk
  cases hk

theorem RomLoadedAt_root (rom : Rom) (hlen : rom.length ≤ 32768) :
    RomLoadedAt rom 0 rom := by
  refine ⟨by simpa using hlen, ?_⟩
  intro k hk
  have hk65 : k < 65536 := by omega
  simp [fetchRom, HackCpuFormal.Hack.fetchRom, Nat.mod_eq_of_lt hk65, hk]

theorem RomLoadedAt_head_tail (rom : Rom) (base : Nat) (w : BitVec 16) (rest : List (BitVec 16))
    (h : RomLoadedAt rom base (w :: rest)) :
    base < 32768 ∧
    fetchRom rom (BitVec.ofNat 16 base) = w ∧
    RomLoadedAt rom (base + 1) rest := by
  rcases h with ⟨hbound, hfetch⟩
  have hlt : base < 32768 := by simp at hbound; omega
  have h0 := hfetch 0 (by simp)
  simp only [Nat.add_zero, List.getElem_cons_zero] at h0
  refine ⟨hlt, h0, ⟨by simp at hbound ⊢; omega, ?_⟩⟩
  intro k hk
  have hk' : k + 1 < (w :: rest).length := by simp; omega
  have hstep := hfetch (k + 1) hk'
  have hadd : base + (k + 1) = (base + 1) + k := by omega
  rw [← hadd]
  simpa using hstep

theorem RomLoadedAt_append (rom : Rom) (base : Nat) (c1 c2 : List (BitVec 16)) :
    RomLoadedAt rom base (c1 ++ c2) ↔
      RomLoadedAt rom base c1 ∧ RomLoadedAt rom (base + c1.length) c2 := by
  constructor
  · intro ⟨hbound, hfetch⟩
    refine ⟨⟨by simp at hbound; omega, ?_⟩, ⟨by simp at hbound; omega, ?_⟩⟩
    · intro k hk
      have hk' : k < (c1 ++ c2).length := by simp; omega
      have hf := hfetch k hk'
      rw [List.getElem_append_left hk] at hf
      exact hf
    · intro k hk
      have hk' : c1.length + k < (c1 ++ c2).length := by simp; omega
      have hf := hfetch (c1.length + k) hk'
      have hge : c1.length ≤ c1.length + k := Nat.le_add_right _ _
      rw [List.getElem_append_right hge] at hf
      have hadd : base + (c1.length + k) = (base + c1.length) + k := by omega
      rw [← hadd]
      simpa using hf
  · rintro ⟨⟨hb1, hf1⟩, ⟨hb2, hf2⟩⟩
    refine ⟨by simp; omega, ?_⟩
    intro k hk
    by_cases hlt : k < c1.length
    · rw [List.getElem_append_left hlt]
      exact hf1 k hlt
    · have hge : c1.length ≤ k := Nat.le_of_not_lt hlt
      rw [List.getElem_append_right hge]
      have hk2 : k - c1.length < c2.length := by simp at hk; omega
      have hf := hf2 (k - c1.length) hk2
      have hadd : (base + c1.length) + (k - c1.length) = base + k := by omega
      rw [hadd] at hf
      exact hf

/-- Helper: incrementing a 16-bit PC `BitVec.ofNat 16 pc` advances to `BitVec.ofNat 16 (pc + 1)`. -/
theorem pc_ofNat_succ (pc : Nat) :
    BitVec.ofNat 16 pc + 1#16 = BitVec.ofNat 16 (pc + 1) := by
  apply BitVec.eq_of_toNat_eq
  simp [BitVec.toNat_add, Nat.add_mod]

/-- Execute a single canonical `Instr.a v` loaded at `pc` (`st.cpu.pcReg = BitVec.ofNat 16 pc`). -/
theorem stepVm_at_a (rom : Rom) (st : VmState) (pc : Nat) (v : BitVec 15)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 pc)
    (hf : fetchRom rom (BitVec.ofNat 16 pc) = (Instr.a v).encode) :
    stepVm rom st =
      { cpu :=
          { aReg  := 0#1 ++ v
            dReg  := st.cpu.dReg
            pcReg := BitVec.ofNat 16 (pc + 1) }
        ram := st.ram } := by
  have h := stepMachine_instr_a rom st v (by rw [hpc]; exact hf)
  rw [hpc, pc_ofNat_succ] at h
  exact h

/-- Execute a single canonical `Instr.c useM comp dest jump` loaded at `pc`. -/
theorem stepVm_at_c (rom : Rom) (st : VmState) (pc : Nat)
    (useM : Bool) (comp : Comp) (dest : DestMask) (jump : JumpCond)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 pc)
    (hf : fetchRom rom (BitVec.ofNat 16 pc) = (Instr.c useM comp dest jump).encode) :
    let yIn := if useM then st.ram (st.cpu.aReg.truncate 15) else st.cpu.aReg
    let val := comp.eval st.cpu.dReg yIn
    stepVm rom st =
      { cpu :=
          { aReg  := if dest.a then val else st.cpu.aReg
            dReg  := if dest.d then val else st.cpu.dReg
            pcReg := if jump.eval val then st.cpu.aReg else BitVec.ofNat 16 (pc + 1) }
        ram := if dest.m then updateRam st.ram (st.cpu.aReg.truncate 15) val else st.ram } := by
  have h := stepMachine_instr_c rom st useM comp dest jump (by rw [hpc]; exact hf)
  rw [hpc, pc_ofNat_succ] at h
  exact h

/-- Executing the 2-instruction `(__HALT)` self-loop (`@haltAddr; 0;JMP` at `haltAddr`)
    for 2 cycles returns to the exact same `pcReg` and preserves `dReg` and all of `RAM`. -/
theorem runVm_halt_two_step_invariant (rom : Rom) (st : VmState) (haltAddr : BitVec 15)
    (hbound : haltAddr.toNat + 2 ≤ 32768)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 haltAddr.toNat)
    (hf0 : fetchRom rom (BitVec.ofNat 16 haltAddr.toNat) = (Instr.a haltAddr).encode)
    (hf1 : fetchRom rom (BitVec.ofNat 16 (haltAddr.toNat + 1)) =
             (Instr.c false .zero {} .jmp).encode) :
    let st2 := runVm rom 2 st
    st2.cpu.pcReg = BitVec.ofNat 16 haltAddr.toNat ∧
    st2.cpu.dReg = st.cpu.dReg ∧
    st2.ram = st.ram := by
  have _ := hbound
  have hs1 := stepVm_at_a rom st haltAddr.toNat haltAddr hpc hf0
  have hs2 := stepVm_at_c rom (stepVm rom st) (haltAddr.toNat + 1) false .zero {} .jmp
    (by simp [hs1]) hf1
  dsimp only [] at hs2
  have hj : ∀ v : BitVec 16, JumpCond.jmp.eval v = true := fun v => jump_jmp v
  have ha_eq : (0#1 ++ haltAddr) = BitVec.ofNat 16 haltAddr.toNat := by
    apply BitVec.eq_of_toNat_eq
    have hlt : haltAddr.toNat < 65536 := Nat.lt_trans haltAddr.isLt (by decide)
    simp [BitVec.toNat_append, Nat.mod_eq_of_lt hlt]
  change (stepVm rom (stepVm rom st)).cpu.pcReg = BitVec.ofNat 16 haltAddr.toNat ∧
         (stepVm rom (stepVm rom st)).cpu.dReg = st.cpu.dReg ∧
         (stepVm rom (stepVm rom st)).ram = st.ram
  rw [hs2, hs1]
  simp only [hj, Bool.false_eq_true, ↓reduceIte]
  exact ⟨ha_eq, trivial, trivial⟩

/-! ### Cross-Project Bridge to Dual-ISA `HackCpuFormal.Unified.Machine` -/

/-- Every instruction in `rom` is a valid canonical 16-bit Hack instruction (`isValidInstr`). -/
def IsValidRom (rom : Rom) : Prop :=
  ∀ w ∈ rom, isValidInstr w = true

/-- If every instruction in `rom` satisfies `isValidInstr`, then `fetchRom rom pc`
    satisfies the `Unified` bisimulation validity condition for ALL `pc : BitVec 16`
    (out-of-bounds fetches default to `0#16 = @0`, which has `msb = false`). -/
theorem isValidRom_fetchRom_valid (rom : Rom) (hValid : IsValidRom rom) (pc : BitVec 16) :
    (fetchRom rom pc).msb = false ∨
    isStandardComp ((fetchRom rom pc).extractLsb' 6 6) = true := by
  unfold fetchRom
  by_cases hlt : pc.toNat < rom.length
  · have hget : rom[pc.toNat]? = some rom[pc.toNat] := List.getElem?_eq_getElem hlt
    rw [hget, Option.getD_some]
    have hmem : rom[pc.toNat] ∈ rom := List.getElem_mem hlt
    have hv := (isValidInstr_iff rom[pc.toNat]).mp (hValid rom[pc.toNat] hmem)
    rcases hv with hA | ⟨_, hStd⟩
    · exact Or.inl hA
    · exact Or.inr hStd
  · have hnone : rom[pc.toNat]? = none := List.getElem?_eq_none (Nat.le_of_not_lt hlt)
    rw [hnone, Option.getD_none]
    exact Or.inl rfl

/-- **Toolchain-to-Hardware Whole-Program Bisimulation Bridge Theorem**:
    Any valid Hack ROM image `rom` (`IsValidRom rom`, as guaranteed for every binary emitted by `Has`)
    whose first instruction word at `PC = 0` satisfies the Unified boot contract
    `Unified.isHackEntryWord (fetchRom rom 0#16) = true` (such as `M2h`'s `crt0` starting with `@16384`)
    executes on the dual-ISA 32-bit `Unified.Machine` (`rtl/unified/unified_cpu.vhd` specification)
    with the **exact same** projected CPU registers (`A`, `D`, `PC`) and the **exact same**
    $2^{15}$-word Data `RAM` at every cycle `n` as the reference VM `runVm rom n`! -/
theorem vm_rom_runs_identically_on_unified (rom : Rom)
    (ram0 : Ram) (mem0 : Rv32i.Mem) (n : Nat)
    (hEntry : Unified.isHackEntryWord (fetchRom rom 0#16) = true)
    (hValid : IsValidRom rom) :
    let m0 : Unified.Machine := { cpu := {}, rvMem := mem0, hackRam := ram0 }
    let uFinal := Unified.runMachine (Unified.embedHackRom rom) n m0
    let vFinal := runVm rom n { cpu := {}, ram := ram0 }
    Unified.projHackState uFinal.cpu = vFinal.cpu ∧
    uFinal.hackRam = vFinal.ram ∧
    uFinal.rvMem = mem0 :=
  Unified.unified_runs_hack_rom_identically rom ram0 mem0 n hEntry
    (isValidRom_fetchRom_valid rom hValid)

end HackToolsFormal.Hack
