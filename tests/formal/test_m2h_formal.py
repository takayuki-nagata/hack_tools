# SPDX-License-Identifier: MIT
# Copyright (c) 2020-2026 Takayuki Nagata

"""Model-Implementation Differential Tests for `m2h` against Lean 4 golden vectors."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from m2h.crt0 import generate_crt0
from m2h.emitter import HackEmitter, reg_to_hack_symbol, sanitize_symbol
from m2h.parser import (
    Operand,
    OperandType,
    is_register,
    normalize_immediate_expr,
    normalize_register_name,
    parse_assembly,
    parse_line,
    parse_operand,
)
from m2h.runtime import (
    generate_div_routines,
    generate_mpy_routine,
    generate_rra_b_routine,
    generate_shift_routines,
    generate_sll_routine,
    get_required_runtime_routines,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
VEC_DIR = REPO_ROOT / "build_formal"
HAS_BIN = REPO_ROOT / "has" / "has"

OP_TYPE_MAP: dict[str, OperandType] = {
    "REGISTER": OperandType.REGISTER,
    "IMMEDIATE": OperandType.IMMEDIATE,
    "INDIRECT": OperandType.INDIRECT,
    "INDIRECT_AUTOINC": OperandType.INDIRECT_AUTOINC,
    "INDEXED": OperandType.INDEXED,
    "ABSOLUTE": OperandType.ABSOLUTE,
}


def _read_vec_lines(filename: str) -> list[str]:
    path = VEC_DIR / filename
    assert path.exists(), f"Golden vector file missing: {path}. Run `make formal-gen` first."
    return [line for line in path.read_text(encoding="utf-8").splitlines() if line]


# ---------------------------------------------------------------------------
# 1. m2h.parser Differential Test
# ---------------------------------------------------------------------------


def test_m2h_parser_formal_vectors() -> None:
    lines = _read_vec_lines("m2h_parser.vec")
    counts: dict[str, int] = {}
    expected_counts: dict[str, int] = {}
    for line in lines:
        parts = line.split("|")
        kind = parts[0]
        if kind == "REG":
            _, raw, exp_norm, exp_is_reg, exp_hsym = parts
            got_norm = normalize_register_name(raw)
            got_is_reg = is_register(raw)
            assert got_norm == exp_norm, f"normalize_register_name({raw!r})"
            assert got_is_reg == (exp_is_reg == "1"), f"is_register({raw!r})"
            if got_is_reg:
                if exp_hsym == "ERR":
                    with pytest.raises(ValueError):
                        reg_to_hack_symbol(got_norm)
                else:
                    assert reg_to_hack_symbol(got_norm) == exp_hsym
            counts["REG"] = counts.get("REG", 0) + 1
        elif kind == "SYM":
            _, raw, exp_san = parts
            assert sanitize_symbol(raw) == exp_san
            counts["SYM"] = counts.get("SYM", 0) + 1
        elif kind == "IMM":
            _, raw, exp_imm = parts
            assert normalize_immediate_expr(raw) == exp_imm
            counts["IMM"] = counts.get("IMM", 0) + 1
        elif kind == "OP":
            raw = parts[1]
            status = parts[2]
            if status == "ERR":
                with pytest.raises(ValueError):
                    parse_operand(raw)
            else:
                _, _, _, exp_type, exp_val, exp_reg = parts
                got = parse_operand(raw)
                assert got.op_type == OP_TYPE_MAP[exp_type], f"parse_operand({raw!r}) type"
                assert got.value == exp_val, f"parse_operand({raw!r}) value"
                assert (got.reg or "") == exp_reg, f"parse_operand({raw!r}) reg"
            counts["OP"] = counts.get("OP", 0) + 1
        elif kind == "LINE":
            raw = parts[1]
            status = parts[2]
            if status == "NONE":
                assert parse_line(raw) is None, f"parse_line({raw!r}) expected None"
            elif status == "ERR":
                with pytest.raises(ValueError):
                    parse_line(raw)
            else:
                _, _, _, exp_lbl, exp_mn, exp_w, exp_ops = parts
                stmt = parse_line(raw)
                assert stmt is not None, f"parse_line({raw!r}) returned None"
                assert (stmt.label or "") == exp_lbl, f"parse_line({raw!r}) label"
                assert (stmt.mnemonic or "") == exp_mn, f"parse_line({raw!r}) mnemonic"
                if stmt.mnemonic and (".b" in raw or ".w" in raw):
                    got_w = "B" if getattr(stmt, "is_byte", False) else "W"
                    assert got_w == exp_w, f"parse_line({raw!r}) width: got {got_w}, exp {exp_w}"
                got_ops = ",".join(f"{o.op_type.name}:{o.value}" for o in stmt.operands)
                assert got_ops == exp_ops, f"parse_line({raw!r}) operands"
            counts["LINE"] = counts.get("LINE", 0) + 1
        elif kind == "COUNT":
            _, target_kind, exp_n = parts
            expected_counts[target_kind] = int(exp_n)
        else:
            pytest.fail(f"Unknown m2h_parser.vec record kind: {kind!r}")
    assert expected_counts and counts == expected_counts
    assert all(v > 0 for v in counts.values())


# ---------------------------------------------------------------------------
# 2. m2h.emitter & m2h.crt0 Differential Test
# ---------------------------------------------------------------------------


def test_m2h_emitter_formal_vectors() -> None:
    lines = _read_vec_lines("m2h_emitter.vec")
    emitter = HackEmitter(include_crt0=False)
    counts: dict[str, int] = {}
    expected_counts: dict[str, int] = {}
    err_counts: dict[str, int] = {}
    for line in lines:
        parts = line.split("\t")
        kind = parts[0]
        if kind == "LOAD":
            _, op_tag, val, reg, is_byte_bit, status = parts[:6]
            op = Operand(OP_TYPE_MAP[op_tag], val, reg if reg else None)
            if status == "ERR":
                with pytest.raises(ValueError):
                    emitter.emit_load_operand(op, is_byte=(is_byte_bit == "1"))
                err_counts["LOAD"] = err_counts.get("LOAD", 0) + 1
            else:
                exp_joined = parts[6]
                got = emitter.emit_load_operand(op, is_byte=(is_byte_bit == "1"))
                assert got == exp_joined.split("\\n"), f"LOAD {op}"
            counts["LOAD"] = counts.get("LOAD", 0) + 1
        elif kind == "STORE":
            _, op_tag, val, reg, status = parts[:5]
            op = Operand(OP_TYPE_MAP[op_tag], val, reg if reg else None)
            if status == "ERR":
                with pytest.raises(ValueError):
                    emitter.emit_store_operand(op)
                err_counts["STORE"] = err_counts.get("STORE", 0) + 1
            else:
                exp_joined = parts[5]
                got = emitter.emit_store_operand(op)
                assert got == exp_joined.split("\\n"), f"STORE {op}"
            counts["STORE"] = counts.get("STORE", 0) + 1
        elif kind == "INSTR":
            _, asm_line, exp_joined = parts
            stmt = parse_line(asm_line)
            assert stmt is not None
            emitter.call_counter = 0
            got = emitter.emit_statement(stmt)
            assert got == exp_joined.split("\\n"), f"INSTR {asm_line!r}"
            counts["INSTR"] = counts.get("INSTR", 0) + 1
        elif kind == "INSTR_ERR":
            _, asm_line = parts
            stmt = parse_line(asm_line)
            assert stmt is not None
            emitter.call_counter = 0
            with pytest.raises(ValueError):
                emitter.emit_statement(stmt)
            counts["INSTR_ERR"] = counts.get("INSTR_ERR", 0) + 1
        elif kind == "PROG":
            _, name, status, src_joined = parts[:4]
            stmts = parse_assembly("\n".join(src_joined.split("\\n")))
            prog_emitter = HackEmitter(include_crt0=False)
            if status == "ERR":
                with pytest.raises(ValueError):
                    prog_emitter.emit_program(stmts)
                err_counts["PROG"] = err_counts.get("PROG", 0) + 1
            else:
                exp_joined = parts[4]
                got_prog = prog_emitter.emit_program(stmts).splitlines()
                # Split strictly at the runtime library boundary so the entire emitted body
                # is compared for exact equality (not just a prefix slice).
                rt_idx = next(
                    (
                        i
                        for i, ln in enumerate(got_prog)
                        if ln.startswith("// === Runtime Library:")
                    ),
                    len(got_prog),
                )
                got_body = (
                    got_prog[: rt_idx - 1]
                    if (rt_idx > 0 and got_prog[rt_idx - 1] == "")
                    else got_prog[:rt_idx]
                )
                exp_lines = exp_joined.split("\\n")
                assert got_body == exp_lines, f"PROG {name}: got {got_body}, expected {exp_lines}"
            counts["PROG"] = counts.get("PROG", 0) + 1
        elif kind == "CRT0":
            _, stack_start, entry, exp_joined = parts
            got = generate_crt0(int(stack_start), entry)
            assert got == exp_joined.split("\\n")
            counts["CRT0"] = counts.get("CRT0", 0) + 1
        elif kind == "COUNT":
            _, target_kind, exp_n = parts
            expected_counts[target_kind] = int(exp_n)
        else:
            pytest.fail(f"Unknown m2h_emitter.vec record kind: {kind!r}")
    assert expected_counts and counts == expected_counts
    assert all(v > 0 for v in counts.values())
    assert err_counts.get("LOAD", 0) > 0
    assert err_counts.get("STORE", 0) > 0
    assert err_counts.get("PROG", 0) > 0


# ---------------------------------------------------------------------------
# 3. Lightweight Hack CPU Simulator (matching HackCpuFormal.Hack.step)
#    Used to verify actual assembled `libm2h` machine code against Lean 4 proofs!
# ---------------------------------------------------------------------------


def _assemble_hack(asm_lines: list[str], tmp_path: Path) -> list[int]:
    asm_file = tmp_path / "prog.asm"
    hack_file = tmp_path / "prog.hack"
    asm_file.write_text("\n".join(asm_lines) + "\n", encoding="utf-8")
    res = subprocess.run(
        [str(HAS_BIN), "-o", str(hack_file), str(asm_file)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert res.returncode == 0, f"has failed: {res.stderr}"
    return [int(w, 2) for w in hack_file.read_text(encoding="utf-8").splitlines() if w.strip()]


def _run_hack_vm(
    rom: list[int],
    init_ram: dict[int, int],
    max_cycles: int = 20000,
) -> dict[int, int]:
    """Execute Hack machine code until PC reaches a self-loop (`__HALT`)."""
    a_reg = 0
    d_reg = 0
    pc = 0
    ram: dict[int, int] = dict(init_ram)
    rom_len = len(rom)
    halted = False

    for _ in range(max_cycles):
        # Match Lean HackCpuFormal.Hack.fetchRom: out-of-bounds ROM reads return 0 (@0)
        instr = rom[pc] if 0 <= pc < rom_len else 0
        if (instr & 0x8000) == 0:
            a_reg = instr & 0x7FFF
            pc = (pc + 1) & 0xFFFF
            continue

        a_bit = (instr >> 12) & 1
        c_bits = (instr >> 6) & 0x3F
        d_bits = (instr >> 3) & 0x7
        j_bits = instr & 0x7

        x = d_reg
        y = ram.get(a_reg & 0x7FFF, 0) if a_bit else a_reg

        if c_bits & 0x20:
            x = 0
        if c_bits & 0x10:
            x = (~x) & 0xFFFF
        if c_bits & 0x08:
            y = 0
        if c_bits & 0x04:
            y = (~y) & 0xFFFF
        out = ((x + y) & 0xFFFF) if (c_bits & 0x02) else (x & y)
        if c_bits & 0x01:
            out = (~out) & 0xFFFF

        zr = out == 0
        ng = bool(out & 0x8000)

        old_a = a_reg
        if d_bits & 0x1:
            ram[old_a & 0x7FFF] = out
        if d_bits & 0x2:
            d_reg = out
        if d_bits & 0x4:
            a_reg = out

        jump = (
            (bool(j_bits & 0x4) and ng)
            or (bool(j_bits & 0x2) and zr)
            or (bool(j_bits & 0x1) and (not ng) and (not zr))
        )
        next_pc = old_a if jump else ((pc + 1) & 0xFFFF)
        # Detect canonical __HALT self-loop: @haltAddr; 0;JMP (0xEA87) matching
        # HackToolsFormal.Hack.runVm_halt_two_step_invariant
        if (
            instr == 0xEA87
            and next_pc == pc - 1
            and 0 <= next_pc < rom_len
            and rom[next_pc] == next_pc
        ):
            halted = True
            break
        pc = next_pc

    assert halted, f"Hack VM did not reach __HALT within {max_cycles} cycles (pc={pc})"
    return ram


def _build_routine_rom(entry: str, routine_lines: list[str], tmp_path: Path) -> list[int]:
    harness = [
        "@16384",
        "D=A",
        "@SP",
        "M=D",
        "@__HALT",
        "D=A",
        "@SP",
        "M=M-1",
        "M=M-1",
        "A=M",
        "M=D",
        f"@{entry}",
        "0;JMP",
        "(__HALT)",
        "@__HALT",
        "0;JMP",
    ] + routine_lines
    return _assemble_hack(harness, tmp_path)


def test_m2h_runtime_formal_vectors(tmp_path: Path) -> None:
    lines = _read_vec_lines("m2h_runtime.vec")

    # Pre-assemble each actual Python libm2h routine with C `has`
    mpy_rom = _build_routine_rom("__mspabi_mpyi", generate_mpy_routine(), tmp_path)
    divu_rom = _build_routine_rom("__mspabi_divu", generate_div_routines(), tmp_path)
    remu_rom = _build_routine_rom("__mspabi_remu", generate_div_routines(), tmp_path)
    divi_rom = _build_routine_rom("__mspabi_divi", generate_div_routines(), tmp_path)
    remi_rom = _build_routine_rom("__mspabi_remi", generate_div_routines(), tmp_path)
    sll_rom = _build_routine_rom("__mspabi_slli", generate_sll_routine(), tmp_path)

    # For rrc/rra/rra.b, pass input via R12 -> __M2H_LIB_IN and read __M2H_LIB_RES -> R12
    def _build_shift_rom(entry: str, routine_lines: list[str]) -> list[int]:
        harness = [
            "@16384",
            "D=A",
            "@SP",
            "M=D",
            "@R12",
            "D=M",
            "@__M2H_LIB_IN",
            "M=D",
            "@__SHIFT_DONE",
            "D=A",
            "@SP",
            "M=M-1",
            "M=M-1",
            "A=M",
            "M=D",
            f"@{entry}",
            "0;JMP",
            "(__SHIFT_DONE)",
            "@__M2H_LIB_RES",
            "D=M",
            "@R12",
            "M=D",
            "(__HALT)",
            "@__HALT",
            "0;JMP",
        ] + routine_lines
        return _assemble_hack(harness, tmp_path)

    rrc_rom = _build_shift_rom("__m2h_rrc", generate_shift_routines())
    rra_rom = _build_shift_rom("__m2h_rra", generate_shift_routines())
    rra8_rom = _build_shift_rom("__m2h_rra_b", generate_rra_b_routine())

    counts: dict[str, int] = {}
    expected_counts: dict[str, int] = {}
    for line in lines:
        parts = line.split("|")
        kind = parts[0]

        if kind == "REQ":
            syms = {s for s in parts[1].split(",") if s}
            exp_groups = [g for g in parts[2].split(",") if g]
            routine_lines = get_required_runtime_routines(syms)
            got_groups: list[str] = []
            if "(__mspabi_mpyi)" in routine_lines:
                got_groups.append("mpy")
            if "(__m2h_udivmod)" in routine_lines:
                got_groups.append("div")
            if "(__mspabi_func_epilog_1)" in routine_lines:
                got_groups.append("epilog")
            if "(__m2h_rrc)" in routine_lines:
                got_groups.append("shift")
            if "(__m2h_rra_b)" in routine_lines:
                got_groups.append("rra_b")
            if "(__mspabi_slli)" in routine_lines:
                got_groups.append("sll")
            assert got_groups == exp_groups, f"REQ {syms}"
            counts["REQ"] = counts.get("REQ", 0) + 1

        elif kind == "MPY":
            a, b, exp = int(parts[1], 16), int(parts[2], 16), int(parts[3], 16)
            ram = _run_hack_vm(mpy_rom, {12: a, 13: b})
            assert ram.get(12, 0) == exp, f"MPY {a:#06x} * {b:#06x}"
            counts["MPY"] = counts.get("MPY", 0) + 1

        elif kind == "UDIV":
            a, b = int(parts[1], 16), int(parts[2], 16)
            exp_q, exp_r = int(parts[3], 16), int(parts[4], 16)
            ram_q = _run_hack_vm(divu_rom, {12: a, 13: b})
            ram_r = _run_hack_vm(remu_rom, {12: a, 13: b})
            assert ram_q.get(12, 0) == exp_q, f"UDIV {a:#06x} / {b:#06x}"
            assert ram_r.get(12, 0) == exp_r, f"UREM {a:#06x} % {b:#06x}"
            counts["UDIV"] = counts.get("UDIV", 0) + 1

        elif kind == "SDIV":
            a, b = int(parts[1], 16), int(parts[2], 16)
            exp_q, exp_r = int(parts[3], 16), int(parts[4], 16)
            ram_q = _run_hack_vm(divi_rom, {12: a, 13: b})
            ram_r = _run_hack_vm(remi_rom, {12: a, 13: b})
            assert ram_q.get(12, 0) == exp_q, f"SDIV {a:#06x} / {b:#06x}"
            assert ram_r.get(12, 0) == exp_r, f"SREM {a:#06x} % {b:#06x}"
            counts["SDIV"] = counts.get("SDIV", 0) + 1

        elif kind == "RRC":
            x, exp = int(parts[1], 16), int(parts[2], 16)
            ram = _run_hack_vm(rrc_rom, {12: x})
            assert ram.get(12, 0) == exp, f"RRC {x:#06x}"
            counts["RRC"] = counts.get("RRC", 0) + 1

        elif kind == "RRA":
            x, exp = int(parts[1], 16), int(parts[2], 16)
            ram = _run_hack_vm(rra_rom, {12: x})
            assert ram.get(12, 0) == exp, f"RRA {x:#06x}"
            counts["RRA"] = counts.get("RRA", 0) + 1

        elif kind == "RRA8":
            x, exp = int(parts[1], 16), int(parts[2], 16)
            ram = _run_hack_vm(rra8_rom, {12: x})
            assert ram.get(12, 0) == exp, f"RRA8 {x:#06x}"
            counts["RRA8"] = counts.get("RRA8", 0) + 1

        elif kind == "SLL":
            x, n, exp = int(parts[1], 16), int(parts[2], 16), int(parts[3], 16)
            ram = _run_hack_vm(sll_rom, {12: x, 13: n})
            assert ram.get(12, 0) == exp, f"SLL {x:#06x} << {n:#06x}"
            counts["SLL"] = counts.get("SLL", 0) + 1

        elif kind == "E2E":
            _, name, exp_hex, joined_asm = parts
            exp_r12 = int(exp_hex, 16)
            msp_source = "\n".join(joined_asm.split("\\n")) + "\n"
            emitter = HackEmitter(include_crt0=True)
            hack_asm = emitter.emit_program(parse_assembly(msp_source)).splitlines()
            rom = _assemble_hack(hack_asm, tmp_path)
            ram = _run_hack_vm(rom, {})
            assert ram.get(12, 0) == exp_r12, (
                f"E2E {name}: got R12={ram.get(12, 0):#06x}, expected {exp_r12:#06x}"
            )
            counts["E2E"] = counts.get("E2E", 0) + 1

        elif kind == "COUNT":
            _, target_kind, exp_n = parts
            expected_counts[target_kind] = int(exp_n)

        else:
            pytest.fail(f"Unknown m2h_runtime.vec record kind: {kind!r}")

    assert expected_counts and counts == expected_counts
    assert all(v > 0 for v in counts.values())


# ---------------------------------------------------------------------------
# 4. End-to-End Regression Tests for Bugs Previously Discovered by Formal Spec
# ---------------------------------------------------------------------------


def test_rla_non_register_assembles_and_executes(tmp_path: Path) -> None:
    emitter = HackEmitter(include_crt0=False)
    stmt = parse_line("rla @r4")
    assert stmt is not None
    body = emitter.emit_statement(stmt)
    harness = body + ["(__HALT)", "@__HALT", "0;JMP"]
    rom = _assemble_hack(harness, tmp_path)
    # Place pointer 100 in R4, value 0x1234 at RAM[100]; expect RAM[100] == 0x2468
    ram = _run_hack_vm(rom, {4: 100, 100: 0x1234})
    assert ram.get(100, 0) == 0x2468


def test_same_line_label_preserved_on_all_paths() -> None:
    emitter = HackEmitter(include_crt0=False)
    for asm_line, exp_label in [
        ("L1: jmp L2", "(L1)"),
        (".L2: add #1, r12", "(DOT_L2)"),
        ("L3: ret", "(L3)"),
        ("L4: rla r12", "(L4)"),
    ]:
        stmt = parse_line(asm_line)
        assert stmt is not None
        lines = emitter.emit_statement(stmt)
        assert lines[0] == exp_label, f"Missing label for {asm_line!r}"
