# hack_tools

[![CI](https://github.com/takayuki-nagata/hack_tools/actions/workflows/ci.yml/badge.svg)](https://github.com/takayuki-nagata/hack_tools/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)
[![Language: C99](https://img.shields.io/badge/Language-C99-orange.svg)](https://en.wikipedia.org/wiki/C99)
[![Python: 3.9+](https://img.shields.io/badge/Python-3.9%2B-blue.svg)](https://www.python.org/)
[![uv: Managed](https://img.shields.io/badge/Package_Manager-uv-purple.svg)](https://docs.astral.sh/uv/)

A lightweight, formally specified toolchain for the **Hack CPU** architecture (from the *Nand2Tetris* / *The Elements of Computing Systems* project), built for [takayuki-nagata/hack_cpu](https://github.com/takayuki-nagata/hack_cpu).

---

## Tools

### 1. `has` (Hack Assembler)
An optimizing 2-pass Hack Assembler written in standard C99.
- Translates Hack assembly source files (`.asm`) into binary machine instructions.
- Supports multiple output formats:
  - **Hack binary text** (`.hack`): standard 16-character `'0'`/`'1'` ASCII strings per instruction.
  - **Raw binary** (`.bin`): 16-bit big-endian binary image.
  - **Xilinx COE** (`.coe`): Memory initialization file format for FPGA synthesis and ROM generation.
- Supports predefined symbols (`SP`, `LCL`, `ARG`, `THIS`, `THAT`, `R0`..`R15`, `SCREEN`, `KBD`), forward/backward labels (`(LABEL)`), and variable allocation (`RAM[16..16383]`).

### 2. `hcc` (Hack C Compiler Frontend)
An integrated compiler frontend that compiles C99 code directly into Hack machine code (`.hack`, `.bin`, `.coe`) with a single command.
- Orchestrates `msp430-gcc` $\to$ `m2h` $\to$ `has` in a seamless pipeline.
- Automatically selects optimal compilation flags (`-std=c99 -O2 -ffreestanding -fno-exceptions -nostdlib`).

### 3. `m2h` (MSP430 to Hack Transpiler)
A zero-runtime-dependency transpiler written in Python (managed with `uv`) that maps GCC-generated 16-bit MSP430 assembly (`.s`) into Hack assembly (`.asm`).
- For detailed ABI, memory maps, and instruction mappings, see [**`m2h/docs/SPECIFICATION.md`**](m2h/docs/SPECIFICATION.md).

---

## Pipeline

```text
[ C Source: file.c ]
        │
        ▼ (msp430-gcc -S -O2 -ffreestanding ...)
[ MSP430 Asm: file.s ]
        │
        ▼ (m2h)
[ Hack Asm: file.asm ]
        │
        ▼ (has)
[ Hack Binary: .hack / .bin / .coe ]
```

---

## Lean 4 Formal Specification & Verification Architecture

In `hack_tools`, **Lean 4 (`formal/HackToolsFormal`)** serves as a **canonical language-translation specification model (a mini-CompCert foundation)** that mathematically closes the entire semantics chain:

$$\text{High-Level / MSP430 Code (\texttt{M2h})} \longrightarrow \text{Hack Assembly (\texttt{Has})} \longrightarrow \text{Machine Code} \longrightarrow \text{CPU Execution (\texttt{Hack/Vm} / \texttt{Unified.Machine})}$$

while binding the production C (`has/`) and Python (`m2h/`) implementations to the Lean 4 specification via deterministic golden-vector differential testing.

### 1. Layered Formal Architecture (`formal/HackToolsFormal/`)
- **`Hack/Vm.lean`**: Target reference virtual machine directly unified with `HackCpuFormal.Hack.Machine` (`vendor/hack_cpu`), including relocatable ROM code-slice lemmas (`RomLoadedAt`) and the cross-architecture theorem (`vm_rom_runs_identically_on_unified`) guaranteeing that any valid Hack binary executes identically on the dual-ISA Unified Hack+RV32I hardware state machine.
- **`Has/` (`Parser.lean`, `Code.lean`, `Assembler.lean`)**: Formal grammar, algebraic C-instruction mnemonic parsers (`parseDest`, `parseComp`, `parseJump`), type-safe 15-bit symbol table (`SymTable := List (String × BitVec 15)`), 2-pass symbol resolution, and `.hack` / `.bin` / `.coe` output formatters.
- **`M2h/` (`Parser.lean`, `Runtime.lean`, `Emitter.lean`)**: 16-register MSP430 ADT (`Reg`), operation width (`OpWidth`), stack ABI & `libm2h` software arithmetic semantics (`mpy16`, `udivmod16`, `divi16`, `remi16`, `rrc16`, `rra16`, `sll16`), and Hack assembly emission rules (`emitImm16`, `emitLoadOperand`, `emitStoreOperand`, `emitInstr`, `generateCrt0`).
- **`Vectors.lean` / `Main.lean` (`gen-vectors`)**: Deterministic executable oracle that evaluates the proven Lean 4 functions to emit golden test vectors (`build_formal/*.vec`) for C and Python differential testing.

### 2. What Lean 4 Mathematically Guarantees (Zero `sorry`, Zero `axiom`)
- **`Has` Determinism, Injectivity & 2-Pass Resolution Soundness**:
  - Total determinism and injectivity of `parseDest`, `parseJump`, `parseComp`, and 16-bit instruction word encoding (`encodeCInstr_word_injective`, `encodeAInstr_disjoint_encodeCInstr`).
  - Master ALU semantic soundness (`parseComp_alu_sound`) proving every parsed Hack mnemonic computes its exact 16-bit `BitVec` expression on the Hack ALU.
  - 2-pass symbol table monotonicity (`pass1_preserves_predefined`), label-to-PC exactness (`pass1_label_pc_correct`), variable allocation bounds below `SCREEN = 0x4000` (`pass2InstrGo_preserves_and_bounds`), and valid MSB=0 / C-instruction encoding for every assembled program (`assembleLines_all_valid`).
- **`M2h` Semantics Preservation & `libm2h` Arithmetic Correctness**:
  - End-to-end semantics preservation (`emit_mov_reg_reg_preserves_semantics`, `emit_add_reg_reg_preserves_semantics`, `emit_sub_reg_reg_preserves_semantics`, `emit_and_reg_reg_preserves_semantics`, `emit_bis_reg_reg_preserves_semantics`, `emit_rla_reg_preserves_semantics`, `emit_push_reg_preserves_semantics`): assembling `M2h.Emitter` output via `Has` and executing the resulting machine words on `Hack/Vm` produces the exact state transition specified by `M2h/Runtime`.
  - Overflow-safe signed (`jl`, `jge`) and unsigned (`jlo`/`jnc`, `jhs`/`jc`) comparison equivalence via *Hacker's Delight* branchless bitwise formulas (`cmp_jl_formula_sound`, `cmp_jge_formula_sound`, `cmp_jlo_formula_sound`, `cmp_jhs_formula_sound`).
  - Complete 16-bit `BitVec` proofs for `libm2h` multiplication (`mpy16_correct`), 16-iteration restoring unsigned & signed Euclidean division/modulo (`divu16_mul_add_remu16`, `remu16_lt_divisor`, `divi16_mul_add_remi16`), shifts (`rrc16_correct`, `rra16_correct`, `sll16_correct`), and 2-word stack frame operations (`execPush_execPop_roundtrip`).
  - Whole-toolchain boot compatibility (`crt0_entry_word_boots_unified_hack`, `m2h_crt0_has_vm_unified_chain`) proving `crt0` (`@16384`) automatically boots `HackCpuFormal.Unified.Machine` into `ArchMode.hack`.

### 3. Implementation Trust Boundary (Differential Testing)
- **`tests/formal/has_diff_test.c`**: Feeds `build_formal/has_code.vec` and `build_formal/has_assembler.vec` into the C99 `has` implementation and verifies bit-identical outputs across `.hack`, `.bin`, and `.coe` formats as well as exact error rejection on malformed or out-of-range inputs.
- **`tests/formal/test_m2h_formal.py`**: Feeds `build_formal/m2h_parser.vec`, `m2h_emitter.vec`, and `m2h_runtime.vec` into the Python `m2h` implementation, assembles generated routines with `has`, and executes the resulting machine code on a cycle-accurate Hack VM against the Lean 4 oracle.

### 4. Explicit Non-Goals of the Lean 4 Formal Model
To maintain a clean separation of concerns, the Lean 4 specification intentionally does **not** verify:
- **C implementation (`has/`) memory safety, buffer overflows, or undefined behavior (UB)** — these are verified via C compiler warnings (`-Wall -Wextra -Wpedantic -Wconversion -Werror`), sanitizers (ASan/UBSan), and C unit tests (`tests/unit_test.c`).
- **Python implementation (`m2h/`) CLI argument parsing, file I/O, or runtime exception handling** — these are verified via `mypy` strict type checking, `ruff` static analysis, `pytest` unit/coverage suites (`100%` line/branch target), and `mutmut` mutation testing.

---

## Building and Installation

### Requirements
- C99 C compiler (`gcc` or `clang`)
- Python 3.9+ and [`uv`](https://docs.astral.sh/uv/)
- MSP430 GCC (TI MSP430 GCC 9.3.1+ recommended for C compilation via `hcc`)

### Build
```bash
make
```

### Install MSP430 GCC Toolchain (Optional, for C compilation)
```bash
# Downloads and installs TI MSP430 GCC 9.3.1.11 into ~/.local/msp430-gcc
make install-msp430-gcc
```

### Install `has`
```bash
sudo make install PREFIX=/usr/local
```

---

## Usage

### 1. Compile C Code with `hcc`

```bash
# Compile main.c directly to main.hack
cd m2h && uv run hcc ../tests/c/sum.c -o sum.hack

# Output as raw binary (.bin) or Xilinx COE (.coe)
cd m2h && uv run hcc -r -o sum.bin ../tests/c/sum.c
cd m2h && uv run hcc -c -o sum.coe ../tests/c/sum.c

# Stop after generating Hack assembly (.asm)
cd m2h && uv run hcc -S ../tests/c/sum.c -o sum.asm
```

### 2. Assemble Hack Assembly with `has`

```bash
# Assemble Prog.asm -> Prog.hack
has Prog.asm

# Output raw binary (.bin) or Xilinx COE (.coe)
has -r -o rom.bin Prog.asm
has -c -o rom.coe Prog.asm
```

### 3. Transpile MSP430 Assembly with `m2h`

```bash
cd m2h && uv run m2h input.s -o output.asm
```

---

## Testing & Quality Assurance

### Run All Tests
```bash
make test
```

### Code Coverage (100% Target)
```bash
# Measures C coverage (gcov) and Python coverage (pytest-cov)
make coverage
```

### Type Checking & Linting
```bash
# Run mypy strict type check, ruff lint, and clang-format check
make lint
make format-check
```

### Mutation Testing (`mutmut`)
```bash
make m2h-mutation
```

### Lean 4 Formal Verification & Differential Testing
Requires [Lean 4 (`elan`)](https://lean-lang.org/) matching `formal/lean-toolchain` and the `vendor/hack_cpu` submodule (`git submodule update --init`):
```bash
make test-formal      # Verify Lean 4 proofs, generate golden vectors, and run C/Python diff tests
make formal-build     # Check all Lean 4 proofs, run axiom/sorry & README audit, and build gen-vectors
make formal-gen       # Generate golden test vectors from proven Lean 4 models
make test-formal-has  # Run has (C99) differential test against Lean 4 model
make test-formal-m2h  # Run m2h (Python) & libm2h execution differential tests against Lean 4 model
```

### End-to-End C Compilation Tests
```bash
make e2e-test
```
Runs comprehensive verification against 16 real-world C benchmarks in `tests/c/`:
- **RTOS & Concurrency**: Cooperative task scheduler (`rtos_scheduler.c`) with TCBs and function pointer dispatch.
- **Data Structures**: Linked lists with reversal (`struct_list.c`), binary search trees (`recursion_tree.c`), circular queues (`ring_buffer.c`).
- **Algorithms**: In-place QuickSort & binary search (`quicksort.c`), matrix multiplication & 3x3 determinant (`matrix_ops.c`).
- **String & Expression Parsing**: Integer conversion (`atoi`/`itoa`) & arithmetic expression parser (`string_parser.c`).
- **Bitwise & Arithmetic Boundaries**: Popcount, byte swap, power-of-two, sign extension, negative division/modulo (`bit_twiddling.c`, `math.c`).
- **Control Flow**: Short-circuit logic, nested loop break/continue/goto, finite state machines (`control_flow.c`, `switch_dispatch.c`).
- **Hardware I/O & Graphics**: Direct memory-mapped Screen RAM bitmap drawing (`screen_graphics.c`).
- **Core Benchmarks**: Recursion (`fib.c`), arrays (`array.c`), comparisons (`max.c`), loops (`sum.c`).

---

## Related Projects

- [takayuki-nagata/hack_cpu](https://github.com/takayuki-nagata/hack_cpu): Formally verified VHDL hardware implementation of the dual-ISA Unified Hack + RISC-V (`RV32I`) CPU (`HackCpuFormal`).

---

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

SPDX-License-Identifier: MIT  
Copyright (c) 2020-2026 Takayuki Nagata
