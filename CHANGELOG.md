# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- **Updated `vendor/hack_cpu` Submodule (`53acbf1`)** (`vendor/hack_cpu`, `formal/HackToolsFormal/Hack/Vm.lean`, `.github/workflows/ci.yml`):
  - Updated `vendor/hack_cpu` from `b47d4f4` to `53acbf1`, re-exporting `RomFits15Bit` and `fetchRom_eq_pin_when_in_15bit` in `Hack/Vm.lean`.
  - Added `vendor/hack_cpu/formal/lakefile.toml` to the Lean 4 CI cache key.
- **Strict Lean 4 Formal Verification Audit** (`formal/lakefile.toml`, `formal/HackToolsFormal/Audit.lean`):
  - Enabled `-DwarningAsError=true` across `HackToolsFormal`.
  - Added compile-time `HackToolsFormal.Audit` verifying zero `sorryAx`, zero disallowed axioms (with runtime evaluation of `bv_decide` verification expressions and untrusted dependency checks), zero unimported modules, and 100% Lean identifier consistency in `README.md`.

### Fixed
- **Formal Theorem Names in `README.md`**:
  - Synchronized documented theorem names with `formal/HackToolsFormal/` (`emit_*_preserves_semantics`, `cmp_{jl,jge,jlo,jhs}_formula_sound`, `crt0_entry_word_boots_unified_hack`, `m2h_has_vm_unified_chain`).

## [0.2.2] - 2026-11-29

### Changed
- **Mini-CompCert Lean 4 Formal Specification Refactoring** (`formal/HackToolsFormal/`):
  - Updated `vendor/hack_cpu` submodule (`b47d4f4`) and unified `Hack/Vm.lean` directly with `HackCpuFormal.Hack.Machine`, proving relocatable code-slice lemmas (`RomLoadedAt`) and the cross-ISA bridge theorem (`vm_rom_runs_identically_on_unified`) for the dual-ISA Unified Hack+RV32I CPU.
  - Strengthened `Has/{Parser,Code,Assembler}.lean` with algebraic mnemonic parsers, master ALU soundness (`parseComp_alu_sound`), type-safe 15-bit symbol tables (`SymTable := List (String × BitVec 15)`), duplicate/predefined-shadowing rejection, and 15-bit ROM/RAM bounds.
  - Strengthened `M2h/{Parser,Runtime,Emitter}.lean` with 16-register `Reg` ADT, `OpWidth` (`.word`/`.byte`), 2-word stack ABI proofs, complete 16-bit unsigned/signed restoring division proofs, relocatable end-to-end semantics preservation theorems, and `crt0` Unified CPU boot verification (`crt0_first_word_triggers_hack_mode`) with zero `sorry` and zero `axiom`.
  - Synchronized `README.md` and `m2h/docs/SPECIFICATION.md` with the canonical Lean 4 specification and trust boundary.
- **`has` Symbol Table Hash Index** (`has/symbol_table.c`):
  - Replaced linked-list linear scan with a 4096-bucket chained hash table for $O(1)$ symbol lookup on large programs.

### Fixed
- **`has` Strict Label Parsing** (`has/parser.c`):
  - Rejected trailing characters after `')'` in `(LABEL)` declarations (e.g., `(LOOP)extra`).
- **`has` Duplicate Labels, Predefined Shadowing & 15-Bit Bounds** (`has/assembler.c`):
  - Rejected duplicate `(LABEL)` definitions and redefinitions of predefined symbols (e.g., `(SP)`).
  - Enforced 15-bit ROM address limit (`pc < 32768`) in pass 1 and RAM variable allocation limit below `SCREEN` (`0x4000`) in pass 2.
- **`m2h` Full 16-Bit Immediate & Offset Materialization** (`m2h/src/m2h/emitter.py`):
  - Normalized integer immediates and indexed offsets in `[-32768, 65535]` modulo $2^{16}$ (`emitImm16`), emitting `@32767; D=!A` for `-32768` / `0x8000` and avoiding illegal `@32768..@65535` A-instructions.
- **`m2h` Overflow-Safe Signed & Unsigned Comparisons** (`m2h/src/m2h/emitter.py`):
  - Replaced naive `D = dst - src` conditional jumps with formally verified *Hacker's Delight* branchless bitwise formulas for `jl`/`jge` (signed) and `jlo`/`jnc`/`jhs`/`jc` (unsigned).
- **`m2h` Uniform $\pm 2$ Stack ABI Stride & `.b` Byte Width Support** (`m2h/src/m2h/{parser,emitter,runtime,crt0}.py`):
  - Standardized `SP` adjustments to $\pm 2$ words across `push`, `pop`, `call`, `ret`, `crt0`, and all `libm2h` routines to align with `msp430-gcc` stack frame offsets.
  - Recorded `.b` byte operation width in `Statement.is_byte`, applying `+1` autoincrement on `@Rn+` and 8-bit zero-extension (`@255; D=D&A`).

## [0.2.1] - 2026-11-28

### Added
- **Lean 4 Formal Verification & Model-Implementation Differential Testing** (`formal/`, `tests/formal/`):
  - Integrated `vendor/hack_cpu` git submodule to directly reuse the proven Hack 16-bit ISA specification (`HackCpuFormal.Hack.{Types,Decode,Alu,Cpu}`) and PRNG as a single source of truth.
  - Formally modeled and proved `has` (Hack Assembler) encoding/decoding roundtrips, semantic soundness of all 28 `comp` mnemonics against the Hack ALU, 2-pass assembly invariants, and output formatter (`HACK` / `RAW` / `COE`) invertibility.
  - Formally modeled and proved `m2h` (MSP430-to-Hack Transpiler) operand/register normalization, Hack VM semantic correctness of transpiled instructions, and 16-bit mathematical correctness of `libm2h` software arithmetic routines (`mpy`, `udivmod`, `rrc`, `rra`, `sll`).
  - Added deterministic golden vector generator (`gen-vectors`), C differential test (`tests/formal/has_diff_test.c`), Python differential & VM execution test (`tests/formal/test_m2h_formal.py`), `Makefile` targets (`make test-formal`), and a dedicated GitHub Actions CI job.

### Fixed
- **`m2h` Non-register `rla` / `rlc` Invalid Hack Instruction**:
  - Fixed `HackEmitter.emit_statement` emitting invalid Hack instruction `D=D+D` for non-register `rla`/`rlc` operands (e.g., `rla @r4`), which failed to assemble in `has`. Now routes through `@__M2H_TMP_VAL; M=D; D=D+M` and is formally verified on the Hack VM.
- **`m2h` Same-Line Label Preservation**:
  - Fixed `HackEmitter.emit_statement` dropping same-line labels (`(LABEL)`) across early-return instruction paths (`add`/`sub` `#1`/`#-1`, `inc`/`dec`, `inv`/`neg`, conditional/unconditional jumps, `call`, `ret`, `rla`/`rlc`, `br`, and status/NOP instructions).

## [0.2.0] - 2026-08-24

### Added
- **`libm2h` Built-in Software Runtime Helper Library** (`m2h/src/m2h/runtime.py`):
  - 16-bit integer multiplication (`__mspabi_mpyi`, `__mulhi3`) using software shift-and-add.
  - 16-bit signed/unsigned integer division and modulo (`__m2h_udivmod`, `__mspabi_divi`, `__divhi3`, `__mspabi_divu`, `__udivhi3`, `__mspabi_remi`, `__modhi3`, `__mspabi_remu`, `__umodhi3`).
  - Function epilogue callee-saved register restoration helpers (`__mspabi_func_epilog_1` through `__mspabi_func_epilog_7`) to support GCC `-O2` space optimization.
  - 1-bit right shift helpers (`__m2h_rrc` for logical shift, `__m2h_rra` for arithmetic shift) and dynamic left shift (`__mspabi_slli`, `__ashlhi3`).
- **16 Real-World End-to-End C Benchmark Suite** (`tests/c/`):
  - Cooperative Mini-RTOS task scheduler (`rtos_scheduler.c`) with TCBs and function pointer dispatch.
  - Data structures: Singly-linked list reversal (`struct_list.c`), Binary Search Tree (`recursion_tree.c`), Circular FIFO ring buffer (`ring_buffer.c`).
  - Algorithms: In-place recursive QuickSort and binary search (`quicksort.c`), 2D matrix multiplication and 3x3 determinant (`matrix_ops.c`).
  - String parsing: `my_atoi`, `my_itoa`, and tokenized arithmetic expression evaluator (`string_parser.c`).
  - Bit manipulation & arithmetic boundary edge cases: Popcount, byte swap, power of two, sign extension, negative division/modulo (`bit_twiddling.c`, `math.c`).
  - Control flow: Short-circuit evaluations (`&&`, `||`), nested loop `break`/`continue`/`goto`, and finite state machine (`control_flow.c`, `switch_dispatch.c`).
  - Memory-mapped hardware I/O: Screen graphics and pixel bitmap manipulation (`screen_graphics.c`).
- **Instruction Support in `m2h`**:
  - Unsigned conditional jump instructions (`jlo`, `jhs`, `jc`, `jnc`).
  - Indirect function call via registers (`call Rn`).
  - Status flag manipulation and NOP instructions (`clrc`, `setc`, `clrn`, `setn`, `clrz`, `setz`, `dint`, `eint`, `nop`).
- **Compiler Toolchain Integration**:
  - `make install-msp430-gcc` target to download and install official TI MSP430 GCC 9.3.1.11 to `~/.local/msp430-gcc`.
  - Automatic toolchain detection and version verification in `hcc` with warnings for outdated compilers.
  - Automatic injection of optimal compilation flags (`-mmax-inline-shift=64`, `-fno-jump-tables`).

### Changed
- **Unified Downward Stack Growth**:
  - Converted `push`, `pop`, `call`, `ret`, `crt0`, and epilogue helpers to downward stack growth (`RAM[16384]` downward) to match MSP430 GCC native frame layout (`0(SP)`).
- **CI/CD Modernization**:
  - Upgraded CI runners to `ubuntu-latest` with cached TI MSP430 GCC toolchain.

## [0.1.0] - 2026-08-22

### Added
- **`has` (Hack Assembler in C99)**:
  - Supports three output formats: Hack ASCII (`.hack`), raw binary (`.bin`), and Xilinx memory initialization COE (`.coe`).
  - Implements complete two-pass symbol resolution for predefined symbols (`R0`-`R15`, `SP`, `LCL`, `ARG`, `THIS`, `THAT`, `SCREEN`, `KBD`), user labels (`(LABEL)`), and variables (`@var`).
  - Comprehensive test suite with 94%+ line coverage (`gcov`), verified with AddressSanitizer (ASan), UndefinedBehaviorSanitizer (UBSan), and Valgrind (zero memory leaks).
- **`m2h` (MSP430 to Hack Transpiler in Python)**:
  - Zero runtime dependencies (standard library only), managed with `uv`.
  - Robust parser supporting comments (including C-style block comments `/* ... */`), directives, and all 6 MSP430 addressing modes (Register, Immediate with negative/expression support, Indirect, Autoincrement, Indexed, Absolute).
  - Code emitter mapping arithmetic/logic (`mov`, `add`, `sub`, `and`, `bis`, `bic`, `xor`, `clr`, `inv`, `neg`), shifts (`rla`, `rlc`), bit test (`bit`), conditional jumps (`jeq`, `jne`, `jge`, `jl`, `jmp`, `br`), and call/return (`push`, `pop`, `call`, `ret`).
  - Standard runtime startup (`crt0.py`) initializing stack pointer (`RAM[256]`) and halting on completion.
  - 100.00% Pytest test coverage (`pytest-cov`), strict type safety (`mypy --strict`), and strict linting (`ruff`).
- **`hcc` (Hack C Compiler Frontend)**:
  - One-command compiler pipeline compiling standard C99 source files directly to `.hack`, `.bin`, or `.coe` formats.
  - Automatic freestanding compilation flags orchestration (`-std=c99 -O2 -ffreestanding -fno-exceptions -nostdlib`).
- **Documentation & CI/CD**:
  - Detailed architectural, memory layout, ABI, and instruction mapping specification ([`m2h/docs/SPECIFICATION.md`](m2h/docs/SPECIFICATION.md)).
  - Comprehensive continuous integration (`.github/workflows/ci.yml`) covering Linux/macOS build matrices, C sanitizers, Valgrind, coverage, and end-to-end C compilation.
  - Continuous delivery workflow (`.github/workflows/cd.yml`) for automated multi-platform binary packaging and GitHub Releases.
