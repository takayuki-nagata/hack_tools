# SPDX-License-Identifier: MIT
# Copyright (c) 2020-2026 Takayuki Nagata

"""Hack assembly emitter for MSP430 statements."""

import re

from m2h.parser import Operand, OperandType, Statement

# Branchless 16-bit signed comparison sequence (Hacker's Delight, Ch. 2-12):
# Computes D = (dst & ~src) | ((dst | ~src) & (dst - src)), whose sign bit == (dst <s src).
_EMIT_SIGNED_CMP_EVAL: list[str] = [
    "@__M2H_CMP_SRC",
    "D=!M",
    "@__M2H_CMP_DST",
    "D=D|M",
    "@__M2H_CMP_DIFF",
    "D=D&M",
    "@__M2H_CMP_TMP",
    "M=D",
    "@__M2H_CMP_SRC",
    "D=!M",
    "@__M2H_CMP_DST",
    "D=D&M",
    "@__M2H_CMP_TMP",
    "D=D|M",
]

# Branchless 16-bit unsigned comparison sequence (Hacker's Delight, Ch. 2-12):
# Computes D = (~dst & src) | ((~dst | src) & (dst - src)), whose sign bit == (dst <u src).
_EMIT_UNSIGNED_CMP_EVAL: list[str] = [
    "@__M2H_CMP_DST",
    "D=!M",
    "@__M2H_CMP_SRC",
    "D=D|M",
    "@__M2H_CMP_DIFF",
    "D=D&M",
    "@__M2H_CMP_TMP",
    "M=D",
    "@__M2H_CMP_DST",
    "D=!M",
    "@__M2H_CMP_SRC",
    "D=D&M",
    "@__M2H_CMP_TMP",
    "D=D|M",
]


def sanitize_symbol(name: str) -> str:
    """Sanitize symbols and labels for Hack Assembler compatibility."""
    if not name:
        return ""
    # Replace leading dot with DOT_ if needed, keep valid chars
    if name.startswith("."):
        return f"DOT_{name[1:]}"
    return name


def reg_to_hack_symbol(reg_name: str) -> str:
    """Map normalized MSP430 register name (r1..r15) to Hack predefined symbol.

    r0 (pc) is rejected because Hack RAM[0] is reserved for SP (r1) and control
    flow is handled via labels/jumps rather than PC data-operand manipulation.
    """
    reg = reg_name.lower()
    if reg in ("r0", "pc"):
        raise ValueError(
            "Register r0 (pc) is not supported as a data operand (aliases Hack RAM[0]/SP)"
        )
    if reg in ("r1", "sp"):
        return "SP"
    if reg in ("r2", "sr"):
        return "R2"
    if reg in ("r3", "cg"):
        return "R3"
    # r4..r15 -> R4..R15
    num = reg[1:]
    return f"R{num}"


def _emit_imm16(value: int) -> list[str]:
    """Materialize any 16-bit two's-complement constant into D using valid 15-bit @imm."""
    w = value & 0xFFFF
    if w == 0:
        return ["@0", "D=A"]
    if w == 1:
        return ["@1", "D=A"]
    if w == 0xFFFF:
        return ["D=-1"]
    if w == 0x8000:
        return ["@32767", "D=!A"]
    if w & 0x8000:
        return [f"@{0x10000 - w}", "D=-A"]
    return [f"@{w}", "D=A"]


def _mask_byte_lines(is_byte: bool) -> list[str]:
    """Return 8-bit zero-extension mask instructions when operating in byte (.b) width."""
    return ["@255", "D=D&A"] if is_byte else []


class HackEmitter:
    """Emits Hack assembly instructions from MSP430 statements."""

    def __init__(self, include_crt0: bool = True) -> None:
        self.include_crt0 = include_crt0
        self.call_counter = 0

    def next_return_label(self) -> str:
        """Generate a unique return label for call instructions."""
        self.call_counter += 1
        return f"__RET_LBL_{self.call_counter}"

    def emit_load_operand(self, op: Operand, is_byte: bool = False) -> list[str]:
        """Load the value of an operand into the Hack D register."""
        mask = _mask_byte_lines(is_byte)

        if op.op_type == OperandType.REGISTER:
            sym = reg_to_hack_symbol(op.value)
            return [f"@{sym}", "D=M"] + mask

        if op.op_type == OperandType.IMMEDIATE:
            val_str = op.value.strip()
            try:
                num = int(val_str, 0)
                w = (num & 0xFF) if is_byte else (num & 0xFFFF)
                return _emit_imm16(w)
            except ValueError:
                offset_m = re.match(r"^([a-zA-Z0-9_$.]+)\s*([+-])\s*(\d+)$", val_str)
                if offset_m:
                    base_sym = sanitize_symbol(offset_m.group(1))
                    sign = offset_m.group(2)
                    offset = int(offset_m.group(3))
                    if sign == "+":
                        return [f"@{base_sym}", "D=A", f"@{offset}", "D=D+A"] + mask
                    else:
                        return [f"@{base_sym}", "D=A", f"@{offset}", "D=D-A"] + mask
                sym = sanitize_symbol(val_str)
                return [f"@{sym}", "D=A"] + mask

        if op.op_type == OperandType.INDIRECT:
            sym = reg_to_hack_symbol(op.value)
            return [f"@{sym}", "A=M", "D=M"] + mask

        if op.op_type == OperandType.INDIRECT_AUTOINC:
            sym = reg_to_hack_symbol(op.value)
            if is_byte:
                return [f"@{sym}", "A=M", "D=M", f"@{sym}", "M=M+1", "@255", "D=D&A"]
            return [f"@{sym}", "A=M", "D=M", f"@{sym}", "M=M+1", f"@{sym}", "M=M+1"]

        if op.op_type == OperandType.INDEXED:
            assert op.reg is not None
            sym = reg_to_hack_symbol(op.reg)
            if op.value == "0":
                return [f"@{sym}", "A=M", "D=M"] + mask
            try:
                num = int(op.value, 0)
                load_offset = _emit_imm16(num)
            except ValueError:
                offset_sym = sanitize_symbol(op.value)
                load_offset = [f"@{offset_sym}", "D=A"]
            return load_offset + [f"@{sym}", "A=D+M", "D=M"] + mask

        if op.op_type == OperandType.ABSOLUTE:
            val_str = op.value.strip()
            offset_m = re.match(r"^([a-zA-Z0-9_$.]+)\s*([+-])\s*(\d+)$", val_str)
            if offset_m:
                base_sym = sanitize_symbol(offset_m.group(1))
                sign = offset_m.group(2)
                offset = int(offset_m.group(3))
                if sign == "+":
                    return [f"@{base_sym}", "D=A", f"@{offset}", "A=D+A", "D=M"] + mask
                else:
                    return [f"@{base_sym}", "D=A", f"@{offset}", "A=D-A", "D=M"] + mask
            sym = sanitize_symbol(val_str)
            return [f"@{sym}", "D=M"] + mask

        raise ValueError(f"Unsupported operand type: {op.op_type}")

    def emit_store_operand(self, op: Operand) -> list[str]:
        """Store the value from the Hack D register into the destination operand."""
        if op.op_type == OperandType.REGISTER:
            sym = reg_to_hack_symbol(op.value)
            return [f"@{sym}", "M=D"]

        if op.op_type == OperandType.INDIRECT:
            sym = reg_to_hack_symbol(op.value)
            return [f"@{sym}", "A=M", "M=D"]

        if op.op_type == OperandType.INDEXED:
            assert op.reg is not None
            sym = reg_to_hack_symbol(op.reg)
            if op.value == "0":
                return [f"@{sym}", "A=M", "M=D"]
            try:
                num = int(op.value, 0)
                load_offset = _emit_imm16(num)
            except ValueError:
                offset_sym = sanitize_symbol(op.value)
                load_offset = [f"@{offset_sym}", "D=A"]
            return (
                ["@__M2H_TMP_VAL", "M=D"]
                + load_offset
                + [
                    f"@{sym}",
                    "D=D+M",
                    "@__M2H_TMP_ADDR",
                    "M=D",
                    "@__M2H_TMP_VAL",
                    "D=M",
                    "@__M2H_TMP_ADDR",
                    "A=M",
                    "M=D",
                ]
            )

        if op.op_type == OperandType.ABSOLUTE:
            val_str = op.value.strip()
            offset_m = re.match(r"^([a-zA-Z0-9_$.]+)\s*([+-])\s*(\d+)$", val_str)
            if offset_m:
                base_sym = sanitize_symbol(offset_m.group(1))
                sign = offset_m.group(2)
                offset = int(offset_m.group(3))
                if sign == "+":
                    addr_calc = [f"@{base_sym}", "D=A", f"@{offset}", "D=D+A"]
                else:
                    addr_calc = [f"@{base_sym}", "D=A", f"@{offset}", "D=D-A"]
                return (
                    ["@__M2H_TMP_VAL", "M=D"]
                    + addr_calc
                    + [
                        "@__M2H_TMP_ADDR",
                        "M=D",
                        "@__M2H_TMP_VAL",
                        "D=M",
                        "@__M2H_TMP_ADDR",
                        "A=M",
                        "M=D",
                    ]
                )
            sym = sanitize_symbol(val_str)
            return [f"@{sym}", "M=D"]

        raise ValueError(f"Cannot store into operand type: {op.op_type}")

    def emit_statement(self, stmt: Statement, *, allow_rrc: bool = False) -> list[str]:
        """Translate a single Statement into Hack assembly instructions."""
        out: list[str] = []

        if stmt.label:
            lbl = sanitize_symbol(stmt.label)
            out.append(f"({lbl})")

        if stmt.directive:
            # Handle .word / .short data directives
            if stmt.directive in (".word", ".short") and stmt.directive_args:
                for val in stmt.directive_args:
                    clean_val = sanitize_symbol(val)
                    out.extend([f"// .word {val}", f"@{clean_val}", "D=A"])
            return out

        if not stmt.mnemonic:
            return out

        mn = stmt.mnemonic
        ops = stmt.operands
        is_byte = stmt.is_byte
        mask = _mask_byte_lines(is_byte)

        # 1. mov src, dst
        if mn == "mov":
            if len(ops) != 2:
                raise ValueError(f"mov requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            out.extend(self.emit_store_operand(dst))
            return out

        # 2. add src, dst
        if mn == "add":
            if len(ops) != 2:
                raise ValueError(f"add requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            if (
                not is_byte
                and src.op_type == OperandType.IMMEDIATE
                and dst.op_type == OperandType.REGISTER
            ):
                sym = reg_to_hack_symbol(dst.value)
                if src.value == "1":
                    out.extend([f"@{sym}", "M=M+1"])
                    return out
                if src.value == "-1":
                    out.extend([f"@{sym}", "M=M-1"])
                    return out
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=D+M"])
            else:
                out.extend(["@__M2H_TMP_VAL", "M=D"])
                out.extend(self.emit_load_operand(dst, is_byte=is_byte))
                out.extend(["@__M2H_TMP_VAL", "D=D+M"])
                out.extend(mask)
                out.extend(self.emit_store_operand(dst))
            return out

        # 3. sub src, dst (dst = dst - src)
        if mn == "sub":
            if len(ops) != 2:
                raise ValueError(f"sub requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            if (
                not is_byte
                and src.op_type == OperandType.IMMEDIATE
                and dst.op_type == OperandType.REGISTER
            ):
                sym = reg_to_hack_symbol(dst.value)
                if src.value == "1":
                    out.extend([f"@{sym}", "M=M-1"])
                    return out
                if src.value == "-1":
                    out.extend([f"@{sym}", "M=M+1"])
                    return out
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=M-D"])
            else:
                out.extend(["@__M2H_TMP_VAL", "M=D"])
                out.extend(self.emit_load_operand(dst, is_byte=is_byte))
                out.extend(["@__M2H_TMP_VAL", "D=D-M"])
                out.extend(mask)
                out.extend(self.emit_store_operand(dst))
            return out

        # 4. and src, dst
        if mn == "and":
            if len(ops) != 2:
                raise ValueError(f"and requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=D&M"])
            else:
                out.extend(["@__M2H_TMP_VAL", "M=D"])
                out.extend(self.emit_load_operand(dst, is_byte=is_byte))
                out.extend(["@__M2H_TMP_VAL", "D=D&M"])
                out.extend(mask)
                out.extend(self.emit_store_operand(dst))
            return out

        # 5. bis src, dst (Bit Set / OR)
        if mn == "bis":
            if len(ops) != 2:
                raise ValueError(f"bis requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=D|M"])
            else:
                out.extend(["@__M2H_TMP_VAL", "M=D"])
                out.extend(self.emit_load_operand(dst, is_byte=is_byte))
                out.extend(["@__M2H_TMP_VAL", "D=D|M"])
                out.extend(mask)
                out.extend(self.emit_store_operand(dst))
            return out

        # 6. bic src, dst (Bit Clear: dst = dst & ~src)
        if mn == "bic":
            if len(ops) != 2:
                raise ValueError(f"bic requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            out.append("D=!D")
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=D&M"])
            else:
                out.extend(["@__M2H_TMP_VAL", "M=D"])
                out.extend(self.emit_load_operand(dst, is_byte=is_byte))
                out.extend(["@__M2H_TMP_VAL", "D=D&M"])
                out.extend(mask)
                out.extend(self.emit_store_operand(dst))
            return out

        # 7. xor src, dst (dst = dst ^ src = (src | dst) & ~(src & dst))
        if mn == "xor":
            if len(ops) != 2:
                raise ValueError(f"xor requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            # Load src into __M2H_TMP_A, dst into __M2H_TMP_B
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            out.extend(["@__M2H_TMP_A", "M=D"])
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["@__M2H_TMP_B", "M=D"])
            # OR part in __M2H_TMP_OR = A | B
            out.extend(["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D|M", "@__M2H_TMP_OR", "M=D"])
            # NAND part in D = !(A & B)
            out.extend(["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D&M", "D=!D"])
            # Result = OR & NAND
            out.extend(["@__M2H_TMP_OR", "D=D&M"])
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 8. clr dst
        if mn == "clr":
            if len(ops) != 1:
                raise ValueError(f"clr requires 1 operand, got {len(ops)}")
            dst = ops[0]
            out.extend(["@0", "D=A"])
            out.extend(self.emit_store_operand(dst))
            return out

        # 9. inc / incd dst
        if mn in ("inc", "incd"):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 operand, got {len(ops)}")
            dst = ops[0]
            step = 2 if mn == "incd" else 1
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=M+1"] * step)
                return out
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["D=D+1"] * step)
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 10. dec / decd dst
        if mn in ("dec", "decd"):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 operand, got {len(ops)}")
            dst = ops[0]
            step = 2 if mn == "decd" else 1
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=M-1"] * step)
                return out
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["D=D-1"] * step)
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 10.5. bit src, dst (Bit Test: dst & src)
        if mn == "bit":
            if len(ops) != 2:
                raise ValueError(f"bit requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "D=D&M"])
            else:
                out.extend(["@__M2H_TMP_VAL", "M=D"])
                out.extend(self.emit_load_operand(dst, is_byte=is_byte))
                out.extend(["@__M2H_TMP_VAL", "D=D&M"])
            return out

        # 11. inv dst (~dst)
        if mn == "inv":
            if len(ops) != 1:
                raise ValueError(f"inv requires 1 operand, got {len(ops)}")
            dst = ops[0]
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=!M"])
                return out
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["D=!D"])
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 12. neg dst (-dst)
        if mn == "neg":
            if len(ops) != 1:
                raise ValueError(f"neg requires 1 operand, got {len(ops)}")
            dst = ops[0]
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "M=-M"])
                return out
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["D=-D"])
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 13. tst dst (dst - 0)
        if mn == "tst":
            if len(ops) != 1:
                raise ValueError(f"tst requires 1 operand, got {len(ops)}")
            dst = ops[0]
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(
                [
                    "@__M2H_CMP_DST",
                    "M=D",
                    "@__M2H_CMP_DIFF",
                    "M=D",
                    "@__M2H_CMP_SRC",
                    "M=0",
                    "@__M2H_CMP_DIFF",
                    "D=M",
                ]
            )
            return out

        # 14. cmp src, dst (dst - src, recording operands for overflow-safe signed/unsigned jumps)
        if mn == "cmp":
            if len(ops) != 2:
                raise ValueError(f"cmp requires 2 operands, got {len(ops)}")
            src, dst = ops[0], ops[1]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            out.extend(["@__M2H_CMP_SRC", "M=D"])
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(
                [
                    "@__M2H_CMP_DST",
                    "M=D",
                    "@__M2H_CMP_SRC",
                    "D=D-M",
                    "@__M2H_CMP_DIFF",
                    "M=D",
                ]
            )
            return out

        # 15. Conditional Jumps (jeq, jz, jne, jnz, jn, jge, jl, jhs, jc, jlo, jnc, jmp)
        if mn in ("jeq", "jz"):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend([f"@{target}", "D;JEQ"])
            return out

        if mn in ("jne", "jnz"):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend([f"@{target}", "D;JNE"])
            return out

        if mn == "jn":
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend([f"@{target}", "D;JLT"])
            return out

        if mn == "jge":
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend(_EMIT_SIGNED_CMP_EVAL + [f"@{target}", "D;JGE"])
            return out

        if mn == "jl":
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend(_EMIT_SIGNED_CMP_EVAL + [f"@{target}", "D;JLT"])
            return out

        if mn in ("jhs", "jc"):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend(_EMIT_UNSIGNED_CMP_EVAL + [f"@{target}", "D;JGE"])
            return out

        if mn in ("jlo", "jnc"):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend(_EMIT_UNSIGNED_CMP_EVAL + [f"@{target}", "D;JLT"])
            return out

        if mn == "jmp":
            if len(ops) != 1:
                raise ValueError("jmp requires 1 target operand")
            target = sanitize_symbol(ops[0].value)
            out.extend([f"@{target}", "0;JMP"])
            return out

        # 16. push src (2-word downward stack stride)
        if mn == "push":
            if len(ops) != 1:
                raise ValueError("push requires 1 operand")
            src = ops[0]
            out.extend(self.emit_load_operand(src, is_byte=is_byte))
            out.extend(["@SP", "M=M-1", "M=M-1", "A=M", "M=D"])
            return out

        # 17. pop dst (2-word downward stack stride)
        if mn == "pop":
            if len(ops) != 1:
                raise ValueError("pop requires 1 operand")
            dst = ops[0]
            out.extend(["@SP", "A=M", "D=M", "@SP", "M=M+1", "M=M+1"])
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 18. call fn (2-word downward stack stride)
        if mn == "call":
            if len(ops) != 1:
                raise ValueError("call requires 1 target operand")
            target_op = ops[0]
            ret_lbl = self.next_return_label()
            push_ret = [
                f"@{ret_lbl}",
                "D=A",
                "@SP",
                "M=M-1",
                "M=M-1",
                "A=M",
                "M=D",
            ]
            if target_op.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(target_op.value)
                out.extend(push_ret + [f"@{sym}", "A=M", "0;JMP", f"({ret_lbl})"])
                return out
            if target_op.op_type in (OperandType.ABSOLUTE, OperandType.IMMEDIATE):
                fn_target = sanitize_symbol(target_op.value)
                out.extend(push_ret + [f"@{fn_target}", "0;JMP", f"({ret_lbl})"])
                return out
            out.extend(
                push_ret + self.emit_load_operand(target_op) + ["A=D", "0;JMP", f"({ret_lbl})"]
            )
            return out

        # 19. ret (2-word downward stack stride)
        if mn == "ret":
            out.extend(["@SP", "A=M", "D=M", "@SP", "M=M+1", "M=M+1", "A=D", "0;JMP"])
            return out

        # 20. rla dst (dst = dst + dst / arithmetic left shift 1 bit)
        if mn == "rla":
            if len(ops) != 1:
                raise ValueError(f"rla requires 1 operand, got {len(ops)}")
            dst = ops[0]
            if not is_byte and dst.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(dst.value)
                out.extend([f"@{sym}", "D=M", f"@{sym}", "M=D+M"])
                return out
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["@__M2H_TMP_VAL", "M=D", "D=D+M"])
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 21. rra dst (arithmetic right shift 1 bit) and clrc+rrc (logical right shift 1 bit)
        if mn == "rra" or (mn == "rrc" and allow_rrc):
            if len(ops) != 1:
                raise ValueError(f"{mn} requires 1 operand, got {len(ops)}")
            dst = ops[0]
            helper_sym = "__m2h_rra_b" if (mn == "rra" and is_byte) else f"__m2h_{mn}"
            ret_label = self.next_return_label()
            out.extend(self.emit_load_operand(dst, is_byte=is_byte))
            out.extend(["@__M2H_LIB_IN", "M=D"])
            out.extend(
                [
                    f"@{ret_label}",
                    "D=A",
                    "@SP",
                    "M=M-1",
                    "M=M-1",
                    "A=M",
                    "M=D",
                    f"@{helper_sym}",
                    "0;JMP",
                    f"({ret_label})",
                    "@__M2H_LIB_RES",
                    "D=M",
                ]
            )
            out.extend(mask)
            out.extend(self.emit_store_operand(dst))
            return out

        # 22. br target (branch)
        if mn == "br":
            if len(ops) != 1:
                raise ValueError("br requires 1 target operand")
            target_op = ops[0]
            if target_op.op_type == OperandType.REGISTER:
                sym = reg_to_hack_symbol(target_op.value)
                out.extend([f"@{sym}", "A=M", "0;JMP"])
                return out
            if target_op.op_type in (OperandType.ABSOLUTE, OperandType.IMMEDIATE):
                target_sym = sanitize_symbol(target_op.value)
                out.extend([f"@{target_sym}", "0;JMP"])
                return out
            out.extend(self.emit_load_operand(target_op))
            out.extend(["A=D", "0;JMP"])
            return out

        # 23. NOP (carry/status flag instructions such as clrc/setc/rlc/standalone rrc are rejected)
        if mn == "nop":
            out.append("// nop")
            return out

        raise ValueError(f"Unsupported mnemonic: '{mn}' on line {stmt.line_number}")

    def emit_program(self, statements: list[Statement]) -> str:
        """Transpile a list of Statements into a complete Hack assembly program."""
        lines: list[str] = []

        if self.include_crt0:
            from m2h.crt0 import generate_crt0

            lines.extend(generate_crt0())
            lines.append("")

        referenced_symbols: set[str] = set()
        for stmt in statements:
            if stmt.mnemonic == "rra":
                referenced_symbols.add("__m2h_rra_b" if stmt.is_byte else "__m2h_rra")
            elif stmt.mnemonic == "rrc":
                referenced_symbols.add("__m2h_rrc")
            for op in stmt.operands:
                if op.value:
                    referenced_symbols.add(op.value.strip())
            if stmt.directive_args:
                for arg in stmt.directive_args:
                    referenced_symbols.add(arg.strip())

        carry_cleared = False
        cmp_vars_valid = False
        d_has_diff = False

        for stmt in statements:
            if stmt.label:
                if carry_cleared:
                    raise ValueError(
                        f"Unsupported 'clrc' not immediately followed by 'rrc' "
                        f"on line {stmt.line_number}"
                    )
                cmp_vars_valid = False
                d_has_diff = False

            mn = stmt.mnemonic
            if mn is None:
                emitted = self.emit_statement(stmt)
                if emitted:
                    lines.extend(emitted)
                continue

            if carry_cleared:
                if mn != "rrc":
                    raise ValueError(
                        f"Unsupported standalone 'clrc' not immediately followed by 'rrc' "
                        f"on line {stmt.line_number}"
                    )
                lines.extend(self.emit_statement(stmt, allow_rrc=True))
                carry_cleared = False
                cmp_vars_valid = False
                d_has_diff = False
                continue

            if mn == "clrc":
                if stmt.operands:
                    raise ValueError(f"clrc takes no operands, got {len(stmt.operands)}")
                if stmt.label:
                    lines.append(f"({sanitize_symbol(stmt.label)})")
                lines.append("// clrc")
                carry_cleared = True
                cmp_vars_valid = False
                d_has_diff = False
                continue

            if mn in ("jeq", "jz", "jne", "jnz", "jn"):
                if not d_has_diff:
                    raise ValueError(
                        f"Conditional jump '{mn}' without valid preceding cmp/tst/bit "
                        f"on line {stmt.line_number}"
                    )
                lines.extend(self.emit_statement(stmt))
                continue

            if mn in ("jge", "jl", "jhs", "jc", "jlo", "jnc"):
                if not cmp_vars_valid:
                    raise ValueError(
                        f"Conditional jump '{mn}' without valid preceding cmp/tst "
                        f"on line {stmt.line_number}"
                    )
                lines.extend(self.emit_statement(stmt))
                d_has_diff = False
                continue

            lines.extend(self.emit_statement(stmt))
            if mn in ("cmp", "tst"):
                cmp_vars_valid = True
                d_has_diff = True
            elif mn == "bit":
                cmp_vars_valid = False
                d_has_diff = True
            else:
                cmp_vars_valid = False
                d_has_diff = False

        if carry_cleared:
            raise ValueError("Unsupported trailing 'clrc' without following 'rrc'")

        from m2h.runtime import get_required_runtime_routines

        runtime_lines = get_required_runtime_routines(referenced_symbols)
        if runtime_lines:
            lines.append("")
            lines.extend(runtime_lines)

        return "\n".join(lines) + "\n"
