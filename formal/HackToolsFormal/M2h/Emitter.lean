import Std.Tactic.BVDecide
import HackCpuFormal.Hack.Decode
import HackCpuFormal.Hack.Alu
import HackCpuFormal.Hack.Cpu
import HackCpuFormal.Unified.ModeDetector
import HackCpuFormal.Unified.Cpu
import HackCpuFormal.Unified.Refinement
import HackToolsFormal.Hack.Vm
import HackToolsFormal.Has.Code
import HackToolsFormal.Has.Assembler
import HackToolsFormal.M2h.Parser
import HackToolsFormal.M2h.Runtime

namespace HackToolsFormal.M2h

open HackCpuFormal
open HackCpuFormal.Hack
open HackToolsFormal.Hack
open HackToolsFormal.Has

/-! ### Canonical Startup Runtime (`crt0`) with MSP430 2-Word Stack Stride -/

/-- Startup sequence (`m2h/src/m2h/crt0.py`) using canonical `-2` stack pointer decrement
    so the initial frame aligns with `msp430-gcc`'s 2-word stack ABI. -/
def generateCrt0 (stackStart : Nat := 16384) (entryPoint : String := "main") : List String :=
  [ "// === Runtime Startup (crt0) ==="
  , s!"@{stackStart}"
  , "D=A"
  , "@SP"
  , "M=D"
  , "// Call entry point"
  , "@__HALT"
  , "D=A"
  , "@SP"
  , "M=M-1"
  , "M=M-1"
  , "A=M"
  , "M=D"
  , s!"@{entryPoint}"
  , "0;JMP"
  , "(__HALT)"
  , "@__HALT"
  , "0;JMP"
  , "// === End of Startup ===" ]

/-! ### Integer & Hex Literal Parsing and Complete 16-Bit Immediate Materialization -/

private def hexDigitVal? (c : Char) : Option Nat :=
  if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

private def parseHexNatChars (cs : List Char) : Option Nat :=
  if cs.isEmpty then none
  else
    cs.foldlM (fun acc c => do
      let d ← hexDigitVal? c
      return acc * 16 + d) 0

private def parseUnsignedNatLiteral (s : String) : Option Nat :=
  match s.toList with
  | '0' :: 'x' :: rest => parseHexNatChars rest
  | '0' :: 'X' :: rest => parseHexNatChars rest
  | _ => parseDecimalNat s

/-- Parse a decimal or hexadecimal signed integer literal (matching Python `int(s, 0)`). -/
def parseSignedInt (s : String) : Option Int :=
  let t := trimAscii s
  match t.toList with
  | [] => none
  | '-' :: rest =>
    match parseUnsignedNatLiteral (String.ofList rest) with
    | some n => some (-(n : Int))
    | none => none
  | '+' :: rest =>
    match parseUnsignedNatLiteral (String.ofList rest) with
    | some n => some (n : Int)
    | none => none
  | _ =>
    match parseUnsignedNatLiteral t with
    | some n => some (n : Int)
    | none => none

/-- Materialize any 16-bit two's-complement constant `w : BitVec 16` into Hack's `D` register
    using only valid 15-bit Hack A-instructions (`@0..@32767`):
    - `0x0000` (`0`): `["@0", "D=A"]`
    - `0x0001` (`1`): `["@1", "D=A"]`
    - `0xFFFF` (`-1`): `["D=-1"]`
    - `0x8000` (`-32768`): `["@32767", "D=!A"]` (`~~~0x7FFF = 0x8000`)
    - `0x8001..0xFFFE` (`-32767..-2`): `[s!"@{(-w).toNat}", "D=-A"]`
    - `0x0002..0x7FFF` (`2..32767`): `[s!"@{w.toNat}", "D=A"]` -/
def emitImm16 (w : BitVec 16) : List String :=
  if w == 0#16 then ["@0", "D=A"]
  else if w == 1#16 then ["@1", "D=A"]
  else if w == -1#16 then ["D=-1"]
  else if w == 0x8000#16 then ["@32767", "D=!A"]
  else if w.msb then [s!"@{(-w).toNat}", "D=-A"]
  else [s!"@{w.toNat}", "D=A"]

/-- Parse a symbolic offset expression `sym+k` or `sym-k` (where `k` is a decimal constant). -/
def parseSymOffset (s : String) : Option (String × Bool × Nat) :=
  let t := trimAscii s
  let rec go (acc : List Char) : List Char → Option (String × Bool × Nat)
    | [] => none
    | '+' :: rest =>
      let base := trimAscii (String.ofList acc.reverse)
      let offStr := trimAscii (String.ofList rest)
      if base.isEmpty then none
      else
        match parseDecimalNat offStr with
        | some k => some (sanitizeSymbol base, true, k)
        | none => none
    | '-' :: rest =>
      let base := trimAscii (String.ofList acc.reverse)
      let offStr := trimAscii (String.ofList rest)
      if base.isEmpty then none
      else
        match parseDecimalNat offStr with
        | some k => some (sanitizeSymbol base, false, k)
        | none => none
    | c :: rest => go (c :: acc) rest
  go [] t.toList

private def maskByteLines (width : OpWidth) : List String :=
  match width with
  | .word => []
  | .byte => ["@255", "D=D&A"]

/-! ### Canonical Operand Load & Store Emission -/

/-- Pure specification of `HackEmitter.emit_load_operand` (`m2h/src/m2h/emitter.py`)
    with full 16-bit immediate range support (`[-32768, 65535]`), `.b` byte masking,
    and `none` rejection on unsupported `r0`/`pc` register operands. -/
def emitLoadOperand (op : Operand) (width : OpWidth := .word) : Option (List String) :=
  match op.opType with
  | .register => do
    let sym ← regToHackSymbol op.value
    return [s!"@{sym}", "D=M"] ++ maskByteLines width
  | .immediate =>
    let valStr := trimAscii op.value
    match parseSignedInt valStr with
    | some n =>
      let w := width.mask (BitVec.ofInt 16 n)
      some (emitImm16 w)
    | none =>
      match parseSymOffset valStr with
      | some (baseSym, isAdd, off) =>
        let opLine := if isAdd then "D=D+A" else "D=D-A"
        some ([s!"@{baseSym}", "D=A", s!"@{off}", opLine] ++ maskByteLines width)
      | none =>
        let sym := sanitizeSymbol valStr
        some ([s!"@{sym}", "D=A"] ++ maskByteLines width)
  | .indirect => do
    let sym ← regToHackSymbol op.value
    return [s!"@{sym}", "A=M", "D=M"] ++ maskByteLines width
  | .indirectAutoinc => do
    let sym ← regToHackSymbol op.value
    match width with
    | .byte => return [s!"@{sym}", "A=M", "D=M", s!"@{sym}", "M=M+1", "@255", "D=D&A"]
    | .word => return [s!"@{sym}", "A=M", "D=M", s!"@{sym}", "M=M+1", s!"@{sym}", "M=M+1"]
  | .indexed => do
    let r ← op.reg
    let sym ← regToHackSymbol r
    if op.value == "0" then
      return [s!"@{sym}", "A=M", "D=M"] ++ maskByteLines width
    else
      let loadOffset :=
        match parseSignedInt op.value with
        | some n => emitImm16 (BitVec.ofInt 16 n)
        | none => [s!"@{sanitizeSymbol op.value}", "D=A"]
      return loadOffset ++ [s!"@{sym}", "A=D+M", "D=M"] ++ maskByteLines width
  | .absolute =>
    let valStr := trimAscii op.value
    match parseSymOffset valStr with
    | some (baseSym, isAdd, off) =>
      let addrLine := if isAdd then "A=D+A" else "A=D-A"
      some ([s!"@{baseSym}", "D=A", s!"@{off}", addrLine, "D=M"] ++ maskByteLines width)
    | none =>
      let sym := sanitizeSymbol valStr
      some ([s!"@{sym}", "D=M"] ++ maskByteLines width)

/-- Pure specification of `HackEmitter.emit_store_operand` (`m2h/src/m2h/emitter.py`). -/
def emitStoreOperand (op : Operand) : Option (List String) :=
  match op.opType with
  | .register => do
    let sym ← regToHackSymbol op.value
    return [s!"@{sym}", "M=D"]
  | .indirect => do
    let sym ← regToHackSymbol op.value
    return [s!"@{sym}", "A=M", "M=D"]
  | .indexed => do
    let r ← op.reg
    let sym ← regToHackSymbol r
    if op.value == "0" then
      return [s!"@{sym}", "A=M", "M=D"]
    else
      let loadOffset :=
        match parseSignedInt op.value with
        | some n => emitImm16 (BitVec.ofInt 16 n)
        | none => [s!"@{sanitizeSymbol op.value}", "D=A"]
      return (["@__M2H_TMP_VAL", "M=D"] ++ loadOffset ++
        [ s!"@{sym}", "D=D+M", "@__M2H_TMP_ADDR", "M=D"
        , "@__M2H_TMP_VAL", "D=M", "@__M2H_TMP_ADDR", "A=M", "M=D" ])
  | .absolute =>
    let valStr := trimAscii op.value
    match parseSymOffset valStr with
    | some (baseSym, isAdd, off) =>
      let opLine := if isAdd then "D=D+A" else "D=D-A"
      some (["@__M2H_TMP_VAL", "M=D", s!"@{baseSym}", "D=A", s!"@{off}", opLine,
             "@__M2H_TMP_ADDR", "M=D", "@__M2H_TMP_VAL", "D=M", "@__M2H_TMP_ADDR", "A=M", "M=D"])
    | none =>
      let sym := sanitizeSymbol valStr
      some [s!"@{sym}", "M=D"]
  | _ => none

/-! ### Branchless 16-Bit Signed & Unsigned Comparison Sequences (*Hacker's Delight*, Ch. 2-12) -/

/-- Straight-line 14-instruction sequence computing
    `D = (dst &&& ~~~src) ||| ((dst ||| ~~~src) &&& (dst - src))`,
    whose sign bit `D.msb` equals `BitVec.slt dst src` (`dst <s src`) without signed overflow! -/
def emitSignedCmpEval : List String :=
  [ "@__M2H_CMP_SRC", "D=!M"
  , "@__M2H_CMP_DST", "D=D|M"
  , "@__M2H_CMP_DIFF", "D=D&M"
  , "@__M2H_CMP_TMP", "M=D"
  , "@__M2H_CMP_SRC", "D=!M"
  , "@__M2H_CMP_DST", "D=D&M"
  , "@__M2H_CMP_TMP", "D=D|M" ]

/-- Straight-line 14-instruction sequence computing
    `D = (~~~dst &&& src) ||| ((~~~dst ||| src) &&& (dst - src))`,
    whose sign bit `D.msb` equals `BitVec.ult dst src` (`dst <u src`)! -/
def emitUnsignedCmpEval : List String :=
  [ "@__M2H_CMP_DST", "D=!M"
  , "@__M2H_CMP_SRC", "D=D|M"
  , "@__M2H_CMP_DIFF", "D=D&M"
  , "@__M2H_CMP_TMP", "M=D"
  , "@__M2H_CMP_DST", "D=!M"
  , "@__M2H_CMP_SRC", "D=D&M"
  , "@__M2H_CMP_TMP", "D=D|M" ]

/-! ### Canonical MSP430 Instruction Emission (`emitInstr`, `emitStatement`, `emitStmt`) -/

/-- Pure specification of core MSP430 instruction emission (without label prefix). -/
def emitInstr (mn : String) (ops : List Operand) (callCounter : Nat := 0)
    (width : OpWidth := .word) : Option (List String × Nat) :=
  match mn, ops with
  | "mov", [src, dst] => do
    let ld ← emitLoadOperand src width
    let st ← emitStoreOperand dst
    return (ld ++ st, callCounter)
  | "add", [src, dst] => do
    if width == .word && src.opType == .immediate && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      if src.value == "1" then return ([s!"@{sym}", "M=M+1"], callCounter)
      if src.value == "-1" then return ([s!"@{sym}", "M=M-1"], callCounter)
    let ld ← emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D+M"], callCounter)
    else
      let ldDst ← emitLoadOperand dst width
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ ldDst ++
              ["@__M2H_TMP_VAL", "D=D+M"] ++ maskByteLines width ++ st, callCounter)
  | "sub", [src, dst] => do
    if width == .word && src.opType == .immediate && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      if src.value == "1" then return ([s!"@{sym}", "M=M-1"], callCounter)
      if src.value == "-1" then return ([s!"@{sym}", "M=M+1"], callCounter)
    let ld ← emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=M-D"], callCounter)
    else
      let ldDst ← emitLoadOperand dst width
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ ldDst ++
              ["@__M2H_TMP_VAL", "D=D-M"] ++ maskByteLines width ++ st, callCounter)
  | "and", [src, dst] => do
    let ld ← emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D&M"], callCounter)
    else
      let ldDst ← emitLoadOperand dst width
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ ldDst ++
              ["@__M2H_TMP_VAL", "D=D&M"] ++ maskByteLines width ++ st, callCounter)
  | "bis", [src, dst] => do
    let ld ← emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D|M"], callCounter)
    else
      let ldDst ← emitLoadOperand dst width
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ ldDst ++
              ["@__M2H_TMP_VAL", "D=D|M"] ++ maskByteLines width ++ st, callCounter)
  | "bic", [src, dst] => do
    let ldSrc ← emitLoadOperand src width
    let ld := ldSrc ++ ["D=!D"]
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D&M"], callCounter)
    else
      let ldDst ← emitLoadOperand dst width
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ ldDst ++
              ["@__M2H_TMP_VAL", "D=D&M"] ++ maskByteLines width ++ st, callCounter)
  | "xor", [src, dst] => do
    let ldSrc ← emitLoadOperand src width
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldSrc ++ ["@__M2H_TMP_A", "M=D"] ++
            ldDst ++ ["@__M2H_TMP_B", "M=D"] ++
            ["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D|M", "@__M2H_TMP_OR", "M=D"] ++
            ["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D&M", "D=!D"] ++
            ["@__M2H_TMP_OR", "D=D&M"] ++ maskByteLines width ++ st, callCounter)
  | "clr", [dst] => do
    let st ← emitStoreOperand dst
    return (["@0", "D=A"] ++ st, callCounter)
  | "inc", [dst] => do
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return ([s!"@{sym}", "M=M+1"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["D=D+1"] ++ maskByteLines width ++ st, callCounter)
  | "incd", [dst] => do
    if width == .word && dst.opType == .register then
      let s ← regToHackSymbol dst.value
      return ([s!"@{s}", "M=M+1", s!"@{s}", "M=M+1"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["D=D+1", "D=D+1"] ++ maskByteLines width ++ st, callCounter)
  | "dec", [dst] => do
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return ([s!"@{sym}", "M=M-1"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["D=D-1"] ++ maskByteLines width ++ st, callCounter)
  | "decd", [dst] => do
    if width == .word && dst.opType == .register then
      let s ← regToHackSymbol dst.value
      return ([s!"@{s}", "M=M-1", s!"@{s}", "M=M-1"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["D=D-1", "D=D-1"] ++ maskByteLines width ++ st, callCounter)
  | "inv", [dst] => do
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return ([s!"@{sym}", "M=!M"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["D=!D"] ++ maskByteLines width ++ st, callCounter)
  | "neg", [dst] => do
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return ([s!"@{sym}", "M=-M"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["D=-D"] ++ maskByteLines width ++ st, callCounter)
  | "tst", [dst] => do
    let ldDst ← emitLoadOperand dst width
    return (ldDst ++
      [ "@__M2H_CMP_DST", "M=D"
      , "@__M2H_CMP_DIFF", "M=D"
      , "@__M2H_CMP_SRC", "M=0"
      , "@__M2H_CMP_DIFF", "D=M" ], callCounter)
  | "cmp", [src, dst] => do
    let ldSrc ← emitLoadOperand src width
    let ldDst ← emitLoadOperand dst width
    return (ldSrc ++ ["@__M2H_CMP_SRC", "M=D"] ++
            ldDst ++
            ["@__M2H_CMP_DST", "M=D", "@__M2H_CMP_SRC", "D=D-M", "@__M2H_CMP_DIFF", "M=D"],
            callCounter)
  | "bit", [src, dst] => do
    let ld ← emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym ← regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "D=D&M"], callCounter)
    else
      let ldDst ← emitLoadOperand dst width
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ ldDst ++ ["@__M2H_TMP_VAL", "D=D&M"], callCounter)
  | "jeq", [tgt] | "jz", [tgt] =>
    some ([s!"@{sanitizeSymbol tgt.value}", "D;JEQ"], callCounter)
  | "jne", [tgt] | "jnz", [tgt] =>
    some ([s!"@{sanitizeSymbol tgt.value}", "D;JNE"], callCounter)
  | "jn", [tgt] =>
    some ([s!"@{sanitizeSymbol tgt.value}", "D;JLT"], callCounter)
  | "jge", [tgt] =>
    some (emitSignedCmpEval ++ [s!"@{sanitizeSymbol tgt.value}", "D;JGE"], callCounter)
  | "jl", [tgt] =>
    some (emitSignedCmpEval ++ [s!"@{sanitizeSymbol tgt.value}", "D;JLT"], callCounter)
  | "jhs", [tgt] | "jc", [tgt] =>
    some (emitUnsignedCmpEval ++ [s!"@{sanitizeSymbol tgt.value}", "D;JGE"], callCounter)
  | "jlo", [tgt] | "jnc", [tgt] =>
    some (emitUnsignedCmpEval ++ [s!"@{sanitizeSymbol tgt.value}", "D;JLT"], callCounter)
  | "jmp", [tgt] =>
    some ([s!"@{sanitizeSymbol tgt.value}", "0;JMP"], callCounter)
  | "push", [src] => do
    let ldSrc ← emitLoadOperand src width
    return (ldSrc ++ ["@SP", "M=M-1", "M=M-1", "A=M", "M=D"], callCounter)
  | "pop", [dst] => do
    let st ← emitStoreOperand dst
    return (["@SP", "A=M", "D=M", "@SP", "M=M+1", "M=M+1"] ++ maskByteLines width ++ st, callCounter)
  | "call", [tgt] => do
    let nextCnt := callCounter + 1
    let retLbl := s!"__RET_LBL_{nextCnt}"
    let pushRet := [s!"@{retLbl}", "D=A", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"]
    match tgt.opType with
    | .register =>
      let sym ← regToHackSymbol tgt.value
      return (pushRet ++ [s!"@{sym}", "A=M", "0;JMP", s!"({retLbl})"], nextCnt)
    | .immediate | .absolute =>
      let fnSym := sanitizeSymbol tgt.value
      return (pushRet ++ [s!"@{fnSym}", "0;JMP", s!"({retLbl})"], nextCnt)
    | _ =>
      let ldTgt ← emitLoadOperand tgt .word
      return (pushRet ++ ldTgt ++ ["A=D", "0;JMP", s!"({retLbl})"], nextCnt)
  | "ret", [] =>
    some (["@SP", "A=M", "D=M", "@SP", "M=M+1", "M=M+1", "A=D", "0;JMP"], callCounter)
  | "rla", [dst] => do
    if width == .word && dst.opType == .register then
      let s ← regToHackSymbol dst.value
      return ([s!"@{s}", "D=M", s!"@{s}", "M=D+M"], callCounter)
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    return (ldDst ++ ["@__M2H_TMP_VAL", "M=D", "D=D+M"] ++
            maskByteLines width ++ st, callCounter)
  | "rra", [dst] => do
    let ldDst ← emitLoadOperand dst width
    let st ← emitStoreOperand dst
    let nextCnt := callCounter + 1
    let retLbl := s!"__RET_LBL_{nextCnt}"
    let helperSym := match width with | .byte => "__m2h_rra_b" | .word => "__m2h_rra"
    return (ldDst ++
            [ "@__M2H_LIB_IN", "M=D"
            , s!"@{retLbl}", "D=A", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"
            , s!"@{helperSym}", "0;JMP", s!"({retLbl})"
            , "@__M2H_LIB_RES", "D=M" ] ++ maskByteLines width ++ st, nextCnt)
  | "br", [tgt] => do
    match tgt.opType with
    | .register =>
      let sym ← regToHackSymbol tgt.value
      return ([s!"@{sym}", "A=M", "0;JMP"], callCounter)
    | .immediate | .absolute =>
      let sym := sanitizeSymbol tgt.value
      return ([s!"@{sym}", "0;JMP"], callCounter)
    | _ =>
      let ldTgt ← emitLoadOperand tgt .word
      return (ldTgt ++ ["A=D", "0;JMP"], callCounter)
  | "nop", [] =>
    some (["// nop"], callCounter)
  | _, _ => none

/-- Emit a 1-bit logical right shift (`rrc` immediately preceded by `clrc`). -/
def emitRrcLogical (dst : Operand) (callCounter : Nat := 0)
    (width : OpWidth := .word) : Option (List String × Nat) := do
  let ldDst ← emitLoadOperand dst width
  let st ← emitStoreOperand dst
  let nextCnt := callCounter + 1
  let retLbl := s!"__RET_LBL_{nextCnt}"
  return (ldDst ++
          [ "@__M2H_LIB_IN", "M=D"
          , s!"@{retLbl}", "D=A", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"
          , "@__m2h_rrc", "0;JMP", s!"({retLbl})"
          , "@__M2H_LIB_RES", "D=M" ] ++ maskByteLines width ++ st, nextCnt)

/-- Pure specification of `emit_statement` with optional same-line label prefix. -/
def emitStatement (label : Option String) (mn : String) (ops : List Operand)
    (callCounter : Nat := 0) (width : OpWidth := .word) : Option (List String × Nat) := do
  let (body, nextCnt) ← emitInstr mn ops callCounter width
  let prefixLines := match label with
    | some l => [s!"({sanitizeSymbol l})"]
    | none => []
  return (prefixLines ++ body, nextCnt)

/-- Stateful statement-list transpiler matching `HackEmitter.emit_program` (`m2h/src/m2h/emitter.py`).
    Enforces that:
    - `clrc` is only accepted when immediately followed by an unlabeled `rrc` (logical right shift).
    - `jeq`/`jz`/`jne`/`jnz`/`jn` require valid `D` from a preceding `cmp`/`tst`/`bit`.
    - `jge`/`jl`/`jhs`/`jc`/`jlo`/`jnc` require valid `__M2H_CMP_*` from a preceding `cmp`/`tst`
      and invalidate `D` (since their evaluation overwrites `D`).
    - Any label invalidates comparison state (incoming control flow). -/
def emitStatements (stmts : List Stmt) (callCounter : Nat := 0) : Option (List String) :=
  let rec go (cnt : Nat) (carryCleared cmpVarsValid dHasDiff : Bool) (acc : List String) :
      List Stmt → Option (List String)
    | [] => if carryCleared then none else some acc
    | s :: rest => do
      let (cmpVarsValid, dHasDiff) ←
        match s.label with
        | some _ =>
          if carryCleared then none
          else some (false, false)
        | none => some (cmpVarsValid, dHasDiff)
      match s.mnemonic with
      | none =>
        let lblLines := match s.label with
          | some l => [s!"({sanitizeSymbol l})"]
          | none => []
        go cnt carryCleared cmpVarsValid dHasDiff (acc ++ lblLines) rest
      | some mn =>
        if carryCleared then
          if mn != "rrc" then none
          else
            match s.operands with
            | [dst] =>
              let (body, nextCnt) ← emitRrcLogical dst cnt s.width
              go nextCnt false false false (acc ++ body) rest
            | _ => none
        else if mn == "clrc" then
          if !s.operands.isEmpty then none
          else
            let lblLines := match s.label with
              | some l => [s!"({sanitizeSymbol l})"]
              | none => []
            go cnt true false false (acc ++ lblLines ++ ["// clrc"]) rest
        else if mn == "jeq" || mn == "jz" || mn == "jne" || mn == "jnz" || mn == "jn" then
          if !dHasDiff then none
          else
            let (body, nextCnt) ← emitStatement s.label mn s.operands cnt s.width
            go nextCnt false cmpVarsValid dHasDiff (acc ++ body) rest
        else if mn == "jge" || mn == "jl" || mn == "jhs" || mn == "jc" || mn == "jlo" || mn == "jnc" then
          if !cmpVarsValid then none
          else
            let (body, nextCnt) ← emitStatement s.label mn s.operands cnt s.width
            go nextCnt false cmpVarsValid false (acc ++ body) rest
        else
          let (body, nextCnt) ← emitStatement s.label mn s.operands cnt s.width
          let (nextCmp, nextDiff) :=
            if mn == "cmp" || mn == "tst" then (true, true)
            else if mn == "bit" then (false, true)
            else (false, false)
          go nextCnt false nextCmp nextDiff (acc ++ body) rest
  go callCounter false false false [] stmts

/-- Every emitted statement with a same-line label preserves `(sanitized_label)` as its first line. -/
theorem emitStatement_preserves_label (lbl mn : String) (ops : List Operand)
    (cnt : Nat) (w : OpWidth) (out : List String) (nextCnt : Nat)
    (h : emitStatement (some lbl) mn ops cnt w = some (out, nextCnt)) :
    out.head? = some s!"({sanitizeSymbol lbl})" := by
  unfold emitStatement at h
  cases hinst : emitInstr mn ops cnt w with
  | none => simp [hinst] at h
  | some res =>
    simp [hinst] at h
    rcases h with ⟨rfl, _⟩
    rfl

/-! ### 1. Algebraic & Branchless Comparison Formula Soundness (`bv_decide` over all $2^{32}$ inputs) -/

/-- `xor` decomposition used by `m2h`: `(a | b) & ~(a & b) = a ^ b` for all 16-bit values. -/
theorem m2h_xor_equiv (a b : BitVec 16) :
    (a ||| b) &&& (~~~(a &&& b)) = a ^^^ b := by
  bv_decide

/-- `bic` (Bit Clear) equivalence: `(~src) & dst = dst & ~src`. -/
theorem m2h_bic_equiv (dst src : BitVec 16) :
    (~~~src) &&& dst = dst &&& (~~~src) := by
  bv_decide

/-- `rla` (1-bit left shift) via `D+M` doubling: `x + x = x <<< 1` for all 16-bit values. -/
theorem m2h_rla_equiv (x : BitVec 16) :
    x + x = x <<< 1 := by
  bv_decide

/-- `.b` byte width mask `@255; D=D&A` computes exact 8-bit zero-extension `OpWidth.byte.mask`. -/
theorem m2h_byte_mask_equiv (v : BitVec 16) :
    v &&& (0#1 ++ (255#15)) = OpWidth.byte.mask v := by
  simp only [OpWidth.mask]
  bv_decide

/-- Closed-form expression computed in `D` by `emitSignedCmpEval`. -/
def sltFormula (dst src : BitVec 16) : BitVec 16 :=
  (dst &&& ~~~src) ||| ((dst ||| ~~~src) &&& (dst - src))

/-- Closed-form expression computed in `D` by `emitUnsignedCmpEval`. -/
def ultFormula (dst src : BitVec 16) : BitVec 16 :=
  (~~~dst &&& src) ||| ((~~~dst ||| src) &&& (dst - src))

/-- **Overflow-Safe Signed `<` (`jl`) Soundness Theorem**:
    For ALL $2^{32}$ pairs `(dst, src : BitVec 16)` (including extreme signed-overflow cases such
    as `dst = -30000`, `src = 10000`), evaluating Hack `D;JLT` on `sltFormula dst src`
    is bit-exact with `BranchKind.jl.eval (evalCmp .word src dst)` (`BitVec.slt dst src`). -/
theorem cmp_jl_formula_sound (dst src : BitVec 16) :
    JumpCond.jlt.eval (sltFormula dst src) =
      BranchKind.jl.eval (evalCmp .word src dst) := by
  simp only [JumpCond.eval, JumpCond.toBits, shouldJump, sltFormula,
             BranchKind.eval, evalCmp, OpWidth.mask]
  bv_decide

/-- **Overflow-Safe Signed `≥` (`jge`) Soundness Theorem**:
    For ALL $2^{32}$ pairs `(dst, src : BitVec 16)`, evaluating Hack `D;JGE` on `sltFormula dst src`
    is bit-exact with `BranchKind.jge.eval (evalCmp .word src dst)` (`BitVec.sle src dst`). -/
theorem cmp_jge_formula_sound (dst src : BitVec 16) :
    JumpCond.jge.eval (sltFormula dst src) =
      BranchKind.jge.eval (evalCmp .word src dst) := by
  simp only [JumpCond.eval, JumpCond.toBits, shouldJump, sltFormula,
             BranchKind.eval, evalCmp, OpWidth.mask]
  bv_decide

/-- **Unsigned `<u` (`jlo` / `jnc`) Soundness Theorem**:
    For ALL $2^{32}$ pairs `(dst, src : BitVec 16)` (including `dst = 0xFFFF`, `src = 1`),
    evaluating Hack `D;JLT` on `ultFormula dst src` is bit-exact with
    `BranchKind.jlo.eval (evalCmp .word src dst)` (`BitVec.ult dst src`). -/
theorem cmp_jlo_formula_sound (dst src : BitVec 16) :
    JumpCond.jlt.eval (ultFormula dst src) =
      BranchKind.jlo.eval (evalCmp .word src dst) := by
  simp only [JumpCond.eval, JumpCond.toBits, shouldJump, ultFormula,
             BranchKind.eval, evalCmp, OpWidth.mask]
  bv_decide

/-- **Unsigned `≥u` (`jhs` / `jc`) Soundness Theorem**:
    For ALL $2^{32}$ pairs `(dst, src : BitVec 16)` (including `dst = 0xFFFF`, `src = 1`),
    evaluating Hack `D;JGE` on `ultFormula dst src` is bit-exact with
    `BranchKind.jhs.eval (evalCmp .word src dst)` (`BitVec.ule src dst`). -/
theorem cmp_jhs_formula_sound (dst src : BitVec 16) :
    JumpCond.jge.eval (ultFormula dst src) =
      BranchKind.jhs.eval (evalCmp .word src dst) := by
  simp only [JumpCond.eval, JumpCond.toBits, shouldJump, ultFormula,
             BranchKind.eval, evalCmp, OpWidth.mask]
  bv_decide

/-- Equality (`jeq`/`jz`), Inequality (`jne`/`jnz`), and Sign (`jn`) branch conditions on
    `D = dst - src` match `BranchKind.eval` for all $2^{32}$ pairs `(dst, src : BitVec 16)`. -/
theorem cmp_eq_ne_jn_sound (dst src : BitVec 16) :
    let diff := dst - src
    JumpCond.jeq.eval diff = BranchKind.jeq.eval (evalCmp .word src dst) ∧
    JumpCond.jne.eval diff = BranchKind.jne.eval (evalCmp .word src dst) ∧
    JumpCond.jlt.eval diff = BranchKind.jn.eval  (evalCmp .word src dst) := by
  simp only [JumpCond.eval, JumpCond.toBits, shouldJump, BranchKind.eval, evalCmp, OpWidth.mask]
  bv_decide

/-- **Complete 16-Bit Immediate Materialization Boundary Soundness**:
    For any 16-bit word `w : BitVec 16`:
    - If `w.msb = false`, `w.toNat < 32768` and `0#1 ++ BitVec.ofNat 15 w.toNat = w`.
    - If `w = 0x8000#16` (`-32768`), `~~~(0#1 ++ 32767#15) = 0x8000#16`.
    - If `w.msb = true` and `w ≠ 0x8000#16`, `(-w).toNat < 32768` and `-(0#1 ++ BitVec.ofNat 15 (-w).toNat) = w`. -/
theorem emitImm16_algebraic_sound (w : BitVec 16) :
    (w.msb = false → w.toNat < 32768 ∧ (0#1 ++ (w.truncate 15)) = w) ∧
    (~~~(0#1 ++ (32767#15)) = 0x8000#16) ∧
    (w.msb = true → w ≠ 0x8000#16 →
      (-w).msb = false ∧ (-w).toNat < 32768 ∧ -(0#1 ++ ((-w).truncate 15)) = w) := by
  have hlt : ∀ x : BitVec 16, x.msb = false → x.toNat < 32768 := by
    intro x hx
    rw [BitVec.msb_eq_decide] at hx
    simp only [decide_eq_false_iff_not, Nat.not_le] at hx
    exact hx
  refine ⟨fun h => ⟨hlt w h, by bv_decide⟩, by bv_decide, ?_⟩
  intro h1 h2
  have hneg : (-w).msb = false := by bv_decide
  exact ⟨hneg, hlt (-w) hneg, by bv_decide⟩

/-! ### 2. End-to-End Semantics Preservation: `M2h.emitInstr` $\to$ `Has` $\to$ `Hack.Vm` -/

/-- Canonical state-correspondence predicate between source-level `M2h.State` and target
    `Hack.Vm` Data `RAM`:
    - Architectural register slots (`r1` = `SP` = `RAM[0]`, `r2..r15` = `RAM[2..15]`) match `s.readReg r`.
    - Data/stack memory addresses (`16 ≤ a.toNat`) match `s.mem a` (disjoint from register slots). -/
def StateMatchesRam (s : State) (ram : Ram) : Prop :=
  (∀ r : Reg, r ≠ .r0 → ram r.ramAddr = s.readReg r) ∧
  (∀ a : BitVec 15, 16 ≤ a.toNat → ram a = s.mem a)

theorem Reg.ramAddr_lt_16 (r : Reg) : r.ramAddr.toNat < 16 := by
  cases r <;> decide

theorem Reg.ramAddr_inj (ra rb : Reg) (h1 : ra ≠ .r0) (h2 : rb ≠ .r0)
    (heq : ra.ramAddr = rb.ramAddr) : ra = rb := by
  cases ra <;> cases rb <;> simp_all [Reg.ramAddr]

/-- Updating `RAM[dst.ramAddr]` to `v` (preserving all other RAM addresses) preserves
    `StateMatchesRam` for `s.writeReg dst v` whenever `dst ≠ .r0`. -/
theorem StateMatchesRam_writeReg (s : State) (ram ram' : Ram) (dst : Reg) (v : BitVec 16)
    (hdst : dst ≠ .r0) (hmatch : StateMatchesRam s ram)
    (hupd : ram' dst.ramAddr = v) (hframe : ∀ a, a ≠ dst.ramAddr → ram' a = ram a) :
    StateMatchesRam (s.writeReg dst v) ram' := by
  refine ⟨?_, ?_⟩
  · intro r hr0
    by_cases hrd : r = dst
    · subst hrd
      rw [hupd, State.readReg_writeReg_self]
    · have hne : r.ramAddr ≠ dst.ramAddr := fun heq => hrd (Reg.ramAddr_inj r dst hr0 hdst heq)
      rw [hframe r.ramAddr hne, hmatch.1 r hr0, State.readReg_writeReg_ne s dst r v hrd]
  · intro a ha16
    have hne : a ≠ dst.ramAddr := by
      intro heq
      have hlt := Reg.ramAddr_lt_16 dst
      rw [← heq] at hlt
      omega
    rw [hframe a hne, hmatch.2 a ha16]
    rfl

/-- Assemble a basic block of emitted Hack assembly lines using `Has.parseSourceLines`
    and `Has.pass2` under symbol table `tbl` (defaulting to `Has.predefinedSymbols`). -/
def assembleEmittedBlock (lines : List String)
    (tbl : SymTable := Has.predefinedSymbols) : Option (List (BitVec 16)) := do
  let cmds ← Has.parseSourceLines lines
  Has.pass2 cmds tbl

@[simp]
private theorem toString_string_id (s : String) : toString s = s := rfl

@[simp]
private theorem Reg.at_isEmpty_false (r : Reg) :
    ("@" ++ r.hackSym).isEmpty = false ∧ ("@" ++ r.hackSym = "") = False := by
  cases r <;> decide

@[simp]
theorem emitLoadOperand_reg_word (r : Reg) (hr : r ≠ .r0) :
    emitLoadOperand r.toOperand .word = some ["@" ++ r.hackSym, "D=M"] := by
  cases r with
  | r0 => exact absurd rfl hr
  | _ => rfl

@[simp]
theorem emitStoreOperand_reg (r : Reg) (hr : r ≠ .r0) :
    emitStoreOperand r.toOperand = some ["@" ++ r.hackSym, "M=D"] := by
  cases r with
  | r0 => exact absurd rfl hr
  | _ => rfl

@[simp]
private theorem parseSourceLines_go_cons (acc : List Command) (l : String) (ls : List String) :
    Has.parseSourceLines.go acc (l :: ls) =
      let cleaned := Has.cleanLine l
      if cleaned.isEmpty then Has.parseSourceLines.go acc ls
      else
        match Has.parseCleanCommand cleaned with
        | some cmd => Has.parseSourceLines.go (cmd :: acc) ls
        | none => none := rfl

@[simp]
private theorem parseSourceLines_go_nil (acc : List Command) :
    Has.parseSourceLines.go acc [] = some acc.reverse := rfl

@[simp]
private theorem clean_and_parse_c_lines :
    Has.cleanLine "D=M" = "D=M" ∧
    Has.parseCleanCommand "D=M" = some (.cCmd "D" "M" "") ∧
    Has.cleanLine "M=D" = "M=D" ∧
    Has.parseCleanCommand "M=D" = some (.cCmd "M" "D" "") ∧
    Has.cleanLine "M=D+M" = "M=D+M" ∧
    Has.parseCleanCommand "M=D+M" = some (.cCmd "M" "D+M" "") ∧
    Has.cleanLine "M=M-D" = "M=M-D" ∧
    Has.parseCleanCommand "M=M-D" = some (.cCmd "M" "M-D" "") ∧
    Has.cleanLine "M=D&M" = "M=D&M" ∧
    Has.parseCleanCommand "M=D&M" = some (.cCmd "M" "D&M" "") ∧
    Has.cleanLine "M=D|M" = "M=D|M" ∧
    Has.parseCleanCommand "M=D|M" = some (.cCmd "M" "D|M" "") ∧
    Has.cleanLine "D=!D" = "D=!D" ∧
    Has.parseCleanCommand "D=!D" = some (.cCmd "D" "!D" "") ∧
    Has.cleanLine "M=M-1" = "M=M-1" ∧
    Has.parseCleanCommand "M=M-1" = some (.cCmd "M" "M-1" "") ∧
    Has.cleanLine "M=M+1" = "M=M+1" ∧
    Has.parseCleanCommand "M=M+1" = some (.cCmd "M" "M+1" "") ∧
    Has.cleanLine "A=M" = "A=M" ∧
    Has.parseCleanCommand "A=M" = some (.cCmd "A" "M" "") ∧
    Has.cleanLine "D=A" = "D=A" ∧
    Has.parseCleanCommand "D=A" = some (.cCmd "D" "A" "") ∧
    Has.cleanLine "D=-1" = "D=-1" ∧
    Has.parseCleanCommand "D=-1" = some (.cCmd "D" "-1" "") ∧
    Has.cleanLine "D=!A" = "D=!A" ∧
    Has.parseCleanCommand "D=!A" = some (.cCmd "D" "!A" "") ∧
    Has.cleanLine "D=-A" = "D=-A" ∧
    Has.parseCleanCommand "D=-A" = some (.cCmd "D" "-A" "") ∧
    Has.cleanLine "D=!M" = "D=!M" ∧
    Has.parseCleanCommand "D=!M" = some (.cCmd "D" "!M" "") ∧
    Has.cleanLine "D=D|M" = "D=D|M" ∧
    Has.parseCleanCommand "D=D|M" = some (.cCmd "D" "D|M" "") ∧
    Has.cleanLine "D=D&M" = "D=D&M" ∧
    Has.parseCleanCommand "D=D&M" = some (.cCmd "D" "D&M" "") ∧
    Has.cleanLine "@SP" = "@SP" ∧
    Has.parseCleanCommand "@SP" = some (.aCmd "SP") := by
  decide

/-- Assembling `M2h.emitInstr "mov" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` (`src ≠ .r0`, `dst ≠ .r0`) and produces the exact
    4-instruction sequence `[@src, D=M, @dst, M=D]`. -/
theorem emit_and_assemble_mov_reg_reg (src dst : Reg) (hsrc : src ≠ .r0) (hdst : dst ≠ .r0) :
    ∃ lines rom,
      emitInstr "mov" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c false .x { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D"], _, ?_, ?_, rfl⟩
  · cases src with
    | r0 => exact absurd rfl hsrc
    | _ =>
      cases dst with
      | r0 => exact absurd rfl hdst
      | _ => rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "add" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` (`src ≠ .r0`, `dst ≠ .r0`) and produces `[@src, D=M, @dst, M=D+M]`. -/
theorem emit_and_assemble_add_reg_reg (src dst : Reg) (hsrc : src ≠ .r0) (hdst : dst ≠ .r0) :
    ∃ lines rom,
      emitInstr "add" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .xPlusY { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D+M"], _, ?_, ?_, rfl⟩
  · cases src with
    | r0 => exact absurd rfl hsrc
    | _ =>
      cases dst with
      | r0 => exact absurd rfl hdst
      | _ => rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "sub" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` (`src ≠ .r0`, `dst ≠ .r0`) and produces `[@src, D=M, @dst, M=M-D]`. -/
theorem emit_and_assemble_sub_reg_reg (src dst : Reg) (hsrc : src ≠ .r0) (hdst : dst ≠ .r0) :
    ∃ lines rom,
      emitInstr "sub" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .yMinusX { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=M-D"], _, ?_, ?_, rfl⟩
  · cases src with
    | r0 => exact absurd rfl hsrc
    | _ =>
      cases dst with
      | r0 => exact absurd rfl hdst
      | _ => rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "and" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` (`src ≠ .r0`, `dst ≠ .r0`) and produces `[@src, D=M, @dst, M=D&M]`. -/
theorem emit_and_assemble_and_reg_reg (src dst : Reg) (hsrc : src ≠ .r0) (hdst : dst ≠ .r0) :
    ∃ lines rom,
      emitInstr "and" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .xAndY { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D&M"], _, ?_, ?_, rfl⟩
  · cases src with
    | r0 => exact absurd rfl hsrc
    | _ =>
      cases dst with
      | r0 => exact absurd rfl hdst
      | _ => rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "bis" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` (`src ≠ .r0`, `dst ≠ .r0`) and produces `[@src, D=M, @dst, M=D|M]`. -/
theorem emit_and_assemble_bis_reg_reg (src dst : Reg) (hsrc : src ≠ .r0) (hdst : dst ≠ .r0) :
    ∃ lines rom,
      emitInstr "bis" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .xOrY { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D|M"], _, ?_, ?_, rfl⟩
  · cases src with
    | r0 => exact absurd rfl hsrc
    | _ =>
      cases dst with
      | r0 => exact absurd rfl hdst
      | _ => rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- General Relocatable 4-Cycle Register-to-Register Binary Execution Lemma on `Hack.Vm`:
    For any ROM `fullRom` containing `[Instr.a src, Instr.c true .y {d:=true} .null, Instr.a dst, Instr.c useM op {m:=true} .null]`
    loaded at arbitrary word offset `basePc` (`RomLoadedAt fullRom basePc code`),
    executing 4 cycles of `runVm` from `st.cpu.pcReg = BitVec.ofNat 16 basePc` sets
    `RAM[dst] = op.eval (st.ram src) (if useM then st.ram dst else 0#1 ++ dst)`,
    preserves all other `RAM` addresses, and advances `pcReg` to `BitVec.ofNat 16 (basePc + 4)`. -/
theorem runVm_relocatable_reg_op (fullRom : Rom) (basePc : Nat)
    (src dst : BitVec 15) (useM : Bool) (op : Comp) (st : VmState)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hload : RomLoadedAt fullRom basePc
      [ (Instr.a src).encode
      , (Instr.c true .y { d := true } .null).encode
      , (Instr.a dst).encode
      , (Instr.c useM op { m := true } .null).encode ]) :
    let st' := runVm fullRom 4 st
    let yVal := if useM then st.ram dst else (0#1 ++ dst)
    st'.ram dst = op.eval (st.ram src) yVal ∧
    (∀ a, a ≠ dst → st'.ram a = st.ram a) ∧
    st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4) := by
  rcases RomLoadedAt_head_tail _ _ _ _ hload with ⟨_, hf0, h1⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h1 with ⟨_, hf1, h2⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h2 with ⟨_, hf2, h3⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h3 with ⟨_, hf3, _⟩
  have htr : ∀ v : BitVec 15, (0#1 ++ v).truncate 15 = v := by intro v; bv_decide
  have hj0 : ∀ v : BitVec 16, JumpCond.null.eval v = false := fun v => jump_null v
  let s1 := stepVm fullRom st
  let s2 := stepVm fullRom s1
  let s3 := stepVm fullRom s2
  let s4 := stepVm fullRom s3
  have hs0 : s1 = { cpu := { aReg := 0#1 ++ src, dReg := st.cpu.dReg, pcReg := BitVec.ofNat 16 (basePc + 1) }, ram := st.ram } :=
    stepVm_at_a fullRom st basePc src hpc hf0
  have hs1 : s2 = { cpu := { aReg := 0#1 ++ src, dReg := st.ram src, pcReg := BitVec.ofNat 16 (basePc + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_c fullRom s1 (basePc + 1) true .y { d := true } .null (by rw [hs0]) hf1
    change s2 = _ at h
    rw [hs0] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h
    exact h
  have hs2 : s3 = { cpu := { aReg := 0#1 ++ dst, dReg := st.ram src, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_a fullRom s2 (basePc + 1 + 1) dst (by rw [hs1]) hf2
    change s3 = _ at h
    rw [hs1] at h
    exact h
  have hs3 : s4 = { cpu := { aReg := 0#1 ++ dst, dReg := st.ram src, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1) }, ram := updateRam st.ram dst (op.eval (st.ram src) (if useM then st.ram dst else 0#1 ++ dst)) } := by
    have h := stepVm_at_c fullRom s3 (basePc + 1 + 1 + 1) useM op { m := true } .null (by rw [hs2]) hf3
    change s4 = _ at h
    rw [hs2] at h
    simp only [htr, hj0, Bool.false_eq_true, ↓reduceIte] at h
    exact h
  change s4.ram dst = _ ∧
         (∀ a, a ≠ dst → s4.ram a = st.ram a) ∧
         s4.cpu.pcReg = _
  rw [hs3]
  dsimp only []
  refine ⟨updateRam_eq _ _ _, fun a hne => updateRam_ne _ _ _ _ hne, ?_⟩
  simp [Nat.add_assoc]

/-- **End-to-End Semantics Preservation for `mov r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**:
    For any registers `src, dst : Reg` (`src ≠ .r0`, `dst ≠ .r0`), any ROM `fullRom`,
    and any relocatable offset `basePc`, when the assembly output of
    `M2h.emitInstr "mov" [src.toOperand, dst.toOperand]` is assembled by `Has`
    (`assembleEmittedBlock`) and loaded at `basePc`, executing 4 cycles on `Hack.Vm`
    preserves `StateMatchesRam` with `m2hSt.writeReg dst (BinAluOp.mov.eval .word (m2hSt.readReg src) (m2hSt.readReg dst))`,
    preserves all other RAM addresses, and advances `PC` to `basePc + 4`. -/
theorem emit_mov_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hsrc : src ≠ .r0) (hdst : dst ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    ∃ lines code,
      emitInstr "mov" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        let res := BinAluOp.mov.eval .word (m2hSt.readReg src) (m2hSt.readReg dst)
        StateMatchesRam (m2hSt.writeReg dst res) st'.ram ∧
        st'.ram dst.ramAddr = BinAluOp.mov.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_mov_reg_reg src dst hsrc hdst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr false .x st hpc hload
  have hcore :
      (runVm fullRom 4 st).ram dst.ramAddr =
        BinAluOp.mov.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
      (∀ a, a ≠ dst.ramAddr → (runVm fullRom 4 st).ram a = st.ram a) ∧
      (runVm fullRom 4 st).cpu.pcReg = BitVec.ofNat 16 (basePc + 4) := by
    simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun
  have hupd : (runVm fullRom 4 st).ram dst.ramAddr =
      BinAluOp.mov.eval .word (m2hSt.readReg src) (m2hSt.readReg dst) := by
    rw [hcore.1, hmatch.1 src hsrc, hmatch.1 dst hdst]
  exact ⟨StateMatchesRam_writeReg m2hSt st.ram (runVm fullRom 4 st).ram dst _ hdst hmatch hupd hcore.2.1, hcore⟩

/-- **End-to-End Semantics Preservation for `add r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_add_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hsrc : src ≠ .r0) (hdst : dst ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    ∃ lines code,
      emitInstr "add" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        let res := BinAluOp.add.eval .word (m2hSt.readReg src) (m2hSt.readReg dst)
        StateMatchesRam (m2hSt.writeReg dst res) st'.ram ∧
        st'.ram dst.ramAddr = BinAluOp.add.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_add_reg_reg src dst hsrc hdst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .xPlusY st hpc hload
  have hcore :
      (runVm fullRom 4 st).ram dst.ramAddr =
        BinAluOp.add.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
      (∀ a, a ≠ dst.ramAddr → (runVm fullRom 4 st).ram a = st.ram a) ∧
      (runVm fullRom 4 st).cpu.pcReg = BitVec.ofNat 16 (basePc + 4) := by
    simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun
  have hupd : (runVm fullRom 4 st).ram dst.ramAddr =
      BinAluOp.add.eval .word (m2hSt.readReg src) (m2hSt.readReg dst) := by
    rw [hcore.1, hmatch.1 src hsrc, hmatch.1 dst hdst]
  exact ⟨StateMatchesRam_writeReg m2hSt st.ram (runVm fullRom 4 st).ram dst _ hdst hmatch hupd hcore.2.1, hcore⟩

/-- **End-to-End Semantics Preservation for `sub r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_sub_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hsrc : src ≠ .r0) (hdst : dst ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    ∃ lines code,
      emitInstr "sub" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        let res := BinAluOp.sub.eval .word (m2hSt.readReg src) (m2hSt.readReg dst)
        StateMatchesRam (m2hSt.writeReg dst res) st'.ram ∧
        st'.ram dst.ramAddr = BinAluOp.sub.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_sub_reg_reg src dst hsrc hdst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .yMinusX st hpc hload
  have hcore :
      (runVm fullRom 4 st).ram dst.ramAddr =
        BinAluOp.sub.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
      (∀ a, a ≠ dst.ramAddr → (runVm fullRom 4 st).ram a = st.ram a) ∧
      (runVm fullRom 4 st).cpu.pcReg = BitVec.ofNat 16 (basePc + 4) := by
    simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun
  have hupd : (runVm fullRom 4 st).ram dst.ramAddr =
      BinAluOp.sub.eval .word (m2hSt.readReg src) (m2hSt.readReg dst) := by
    rw [hcore.1, hmatch.1 src hsrc, hmatch.1 dst hdst]
  exact ⟨StateMatchesRam_writeReg m2hSt st.ram (runVm fullRom 4 st).ram dst _ hdst hmatch hupd hcore.2.1, hcore⟩

/-- **End-to-End Semantics Preservation for `and r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_and_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hsrc : src ≠ .r0) (hdst : dst ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    ∃ lines code,
      emitInstr "and" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        let res := BinAluOp.and_.eval .word (m2hSt.readReg src) (m2hSt.readReg dst)
        StateMatchesRam (m2hSt.writeReg dst res) st'.ram ∧
        st'.ram dst.ramAddr = BinAluOp.and_.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_and_reg_reg src dst hsrc hdst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .xAndY st hpc hload
  have hcore :
      (runVm fullRom 4 st).ram dst.ramAddr =
        BinAluOp.and_.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
      (∀ a, a ≠ dst.ramAddr → (runVm fullRom 4 st).ram a = st.ram a) ∧
      (runVm fullRom 4 st).cpu.pcReg = BitVec.ofNat 16 (basePc + 4) := by
    simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun
  have hupd : (runVm fullRom 4 st).ram dst.ramAddr =
      BinAluOp.and_.eval .word (m2hSt.readReg src) (m2hSt.readReg dst) := by
    rw [hcore.1, hmatch.1 src hsrc, hmatch.1 dst hdst]
  exact ⟨StateMatchesRam_writeReg m2hSt st.ram (runVm fullRom 4 st).ram dst _ hdst hmatch hupd hcore.2.1, hcore⟩

/-- **End-to-End Semantics Preservation for `bis r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_bis_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hsrc : src ≠ .r0) (hdst : dst ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    ∃ lines code,
      emitInstr "bis" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        let res := BinAluOp.bis.eval .word (m2hSt.readReg src) (m2hSt.readReg dst)
        StateMatchesRam (m2hSt.writeReg dst res) st'.ram ∧
        st'.ram dst.ramAddr = BinAluOp.bis.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_bis_reg_reg src dst hsrc hdst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .xOrY st hpc hload
  have hcore :
      (runVm fullRom 4 st).ram dst.ramAddr =
        BinAluOp.bis.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
      (∀ a, a ≠ dst.ramAddr → (runVm fullRom 4 st).ram a = st.ram a) ∧
      (runVm fullRom 4 st).cpu.pcReg = BitVec.ofNat 16 (basePc + 4) := by
    simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun
  have hupd : (runVm fullRom 4 st).ram dst.ramAddr =
      BinAluOp.bis.eval .word (m2hSt.readReg src) (m2hSt.readReg dst) := by
    rw [hcore.1, hmatch.1 src hsrc, hmatch.1 dst hdst]
  exact ⟨StateMatchesRam_writeReg m2hSt st.ram (runVm fullRom 4 st).ram dst _ hdst hmatch hupd hcore.2.1, hcore⟩

/-- **End-to-End Semantics Preservation for `rla r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `dst <<< 1`)**: -/
theorem emit_rla_reg_preserves_semantics (dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hdst : dst ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    ∃ lines code,
      emitInstr "rla" [dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        StateMatchesRam (m2hSt.writeReg dst ((m2hSt.readReg dst) <<< 1)) st'.ram ∧
        st'.ram dst.ramAddr = (st.ram dst.ramAddr) <<< 1 ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_add_reg_reg dst dst hdst hdst with ⟨lines, code, hadd, hasm, rfl⟩
  have hem : emitInstr "rla" [dst.toOperand] 0 .word = some (lines, 0) := by
    cases dst with
    | r0 => exact absurd rfl hdst
    | _ => exact hadd
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc dst.ramAddr dst.ramAddr true .xPlusY st hpc hload
  simp only [Comp.eval, ↓reduceIte, m2h_rla_equiv] at hrun
  have hupd : (runVm fullRom 4 st).ram dst.ramAddr = (m2hSt.readReg dst) <<< 1 := by
    rw [hrun.1, hmatch.1 dst hdst]
  exact ⟨StateMatchesRam_writeReg m2hSt st.ram (runVm fullRom 4 st).ram dst _ hdst hmatch hupd hrun.2.1, hrun⟩

/-- **End-to-End Stack `push` Semantics Preservation (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `execPush`)**:
    Assembling `emitInstr "push" [src.toOperand]` via `Has` produces 7 Hack instructions
    `[@src, D=M, @SP, M=M-1, M=M-1, A=M, M=D]` which decrement `RAM[SP]` (`RAM[0]`) by `2`,
    store `RAM[src]` at `RAM[(SP - 2)[14:0]]`, preserve all other RAM addresses (frame condition),
    and preserve `StateMatchesRam` with `M2h.Runtime.execPush` whenever the new stack slot lies
    in the data/stack memory region (`16 ≤ (SP - 2)[14:0]`). -/
theorem emit_push_reg_preserves_semantics (src : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hsrc : src ≠ .r0)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram)
    (hsp_mem : 16 ≤ (((st.ram 0#15) - 2#16).truncate 15).toNat) :
    ∃ lines code,
      emitInstr "push" [src.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 7 st
        let m2hSt' := execPush m2hSt (m2hSt.readReg src)
        let newSp := st.ram 0#15 - 2#16
        StateMatchesRam m2hSt' st'.ram ∧
        st'.ram 0#15 = newSp ∧
        st'.ram (newSp.truncate 15) = st.ram src.ramAddr ∧
        (∀ a, a ≠ 0#15 → a ≠ newSp.truncate 15 → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 7)) := by
  have hsp_ne0 : ((st.ram 0#15) - 2#16).truncate 15 ≠ 0#15 := by
    intro heq
    rw [heq] at hsp_mem
    simp at hsp_mem
  have hsp_match : m2hSt.readReg .r1 = st.ram 0#15 := (hmatch.1 .r1 (by decide)).symm
  have hsrc_match : m2hSt.readReg src = st.ram src.ramAddr := (hmatch.1 src hsrc).symm
  refine ⟨["@" ++ src.hackSym, "D=M", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"],
          [ (Instr.a src.ramAddr).encode
          , (Instr.c true .y { d := true } .null).encode
          , (Instr.a 0#15).encode
          , (Instr.c true .yMinusOne { m := true } .null).encode
          , (Instr.c true .yMinusOne { m := true } .null).encode
          , (Instr.c true .y { a := true } .null).encode
          , (Instr.c false .x { m := true } .null).encode ],
          ?_, ?_, ?_⟩
  · cases src with
    | r0 => exact absurd rfl hsrc
    | _ => rfl
  · cases src <;> decide
  · intro hload
    rcases RomLoadedAt_head_tail _ _ _ _ hload with ⟨_, hf0, h1⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h1 with ⟨_, hf1, h2⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h2 with ⟨_, hf2, h3⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h3 with ⟨_, hf3, h4⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h4 with ⟨_, hf4, h5⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h5 with ⟨_, hf5, h6⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h6 with ⟨_, hf6, _⟩
    have htr : ∀ v : BitVec 15, (0#1 ++ v).truncate 15 = v := by intro v; bv_decide
    have hj0 : ∀ v : BitVec 16, JumpCond.null.eval v = false := fun v => jump_null v
    have hsub2 : ∀ x : BitVec 16, (x - 1#16) - 1#16 = x - 2#16 := by intro x; bv_decide
    let s1 := stepVm fullRom st
    let s2 := stepVm fullRom s1
    let s3 := stepVm fullRom s2
    let s4 := stepVm fullRom s3
    let s5 := stepVm fullRom s4
    let s6 := stepVm fullRom s5
    let s7 := stepVm fullRom s6
    have hs0 : s1 = { cpu := { aReg := 0#1 ++ src.ramAddr, dReg := st.cpu.dReg, pcReg := BitVec.ofNat 16 (basePc + 1) }, ram := st.ram } :=
      stepVm_at_a fullRom st basePc src.ramAddr hpc hf0
    have hs1 : s2 = { cpu := { aReg := 0#1 ++ src.ramAddr, dReg := st.ram src.ramAddr, pcReg := BitVec.ofNat 16 (basePc + 1 + 1) }, ram := st.ram } := by
      have h := stepVm_at_c fullRom s1 (basePc + 1) true .y { d := true } .null (by rw [hs0]) hf1
      change s2 = _ at h
      rw [hs0] at h
      simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h
      exact h
    have hs2 : s3 = { cpu := { aReg := 0#1 ++ 0#15, dReg := st.ram src.ramAddr, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1) }, ram := st.ram } := by
      have h := stepVm_at_a fullRom s2 (basePc + 1 + 1) 0#15 (by rw [hs1]) hf2
      change s3 = _ at h
      rw [hs1] at h
      exact h
    have hs3 : s4 = { cpu := { aReg := 0#1 ++ 0#15, dReg := st.ram src.ramAddr, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1) }, ram := updateRam st.ram 0#15 (st.ram 0#15 - 1#16) } := by
      have h := stepVm_at_c fullRom s3 (basePc + 1 + 1 + 1) true .yMinusOne { m := true } .null (by rw [hs2]) hf3
      change s4 = _ at h
      rw [hs2] at h
      simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h
      exact h
    have hs4 : s5 = { cpu := { aReg := 0#1 ++ 0#15, dReg := st.ram src.ramAddr, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1) }, ram := updateRam (updateRam st.ram 0#15 (st.ram 0#15 - 1#16)) 0#15 (st.ram 0#15 - 2#16) } := by
      have h := stepVm_at_c fullRom s4 (basePc + 1 + 1 + 1 + 1) true .yMinusOne { m := true } .null (by rw [hs3]) hf4
      change s5 = _ at h
      rw [hs3] at h
      simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, updateRam_eq, hsub2] at h
      exact h
    have hs5 : s6 = { cpu := { aReg := st.ram 0#15 - 2#16, dReg := st.ram src.ramAddr, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1) }, ram := updateRam (updateRam st.ram 0#15 (st.ram 0#15 - 1#16)) 0#15 (st.ram 0#15 - 2#16) } := by
      have h := stepVm_at_c fullRom s5 (basePc + 1 + 1 + 1 + 1 + 1) true .y { a := true } .null (by rw [hs4]) hf5
      change s6 = _ at h
      rw [hs4] at h
      simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, updateRam_eq] at h
      exact h
    have hs6 : s7 = { cpu := { aReg := st.ram 0#15 - 2#16, dReg := st.ram src.ramAddr, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := updateRam (updateRam (updateRam st.ram 0#15 (st.ram 0#15 - 1#16)) 0#15 (st.ram 0#15 - 2#16)) ((st.ram 0#15 - 2#16).truncate 15) (st.ram src.ramAddr) } := by
      have h := stepVm_at_c fullRom s6 (basePc + 1 + 1 + 1 + 1 + 1 + 1) false .x { m := true } .null (by rw [hs5]) hf6
      change s7 = _ at h
      rw [hs5] at h
      simp only [Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h
      exact h
    have hram0 : s7.ram 0#15 = st.ram 0#15 - 2#16 := by
      rw [hs6]; dsimp only []
      rw [updateRam_ne _ _ 0#15 _ (Ne.symm hsp_ne0), updateRam_eq]
    have hram_sp : s7.ram ((st.ram 0#15 - 2#16).truncate 15) = st.ram src.ramAddr := by
      rw [hs6]; dsimp only []; exact updateRam_eq _ _ _
    have hframe : ∀ a, a ≠ 0#15 → a ≠ (st.ram 0#15 - 2#16).truncate 15 → s7.ram a = st.ram a := by
      intro a ha0 hasp
      rw [hs6]; dsimp only []
      rw [updateRam_ne _ _ a _ hasp, updateRam_ne _ _ a _ ha0, updateRam_ne _ _ a _ ha0]
    have hmatch' : StateMatchesRam (execPush m2hSt (m2hSt.readReg src)) s7.ram := by
      refine ⟨?_, ?_⟩
      · intro r hr0
        by_cases hr1 : r = .r1
        · subst hr1
          simp only [Reg.ramAddr]
          rw [hram0, ← hsp_match]
          simp [execPush, State.readReg, State.writeReg]
        · have hne0 : r.ramAddr ≠ 0#15 := by
            intro heq; exact hr1 (Reg.ramAddr_inj r .r1 hr0 (by decide) heq)
          have hne_sp : r.ramAddr ≠ ((st.ram 0#15) - 2#16).truncate 15 := by
            intro heq
            have hlt := Reg.ramAddr_lt_16 r
            rw [heq] at hlt
            omega
          rw [hframe r.ramAddr hne0 hne_sp, hmatch.1 r hr0]
          simp [execPush, State.readReg, State.writeReg, hr1]
      · intro a ha16
        have ha0 : a ≠ 0#15 := by intro heq; rw [heq] at ha16; simp at ha16
        simp only [execPush, State.writeReg, hsp_match, hsrc_match]
        by_cases hasp : a = (st.ram 0#15 - 2#16).truncate 15
        · subst hasp
          rw [hram_sp, updateRam_eq]
        · rw [hframe a ha0 hasp, updateRam_ne _ _ a _ hasp, hmatch.2 a ha16]
    change StateMatchesRam (execPush m2hSt (m2hSt.readReg src)) s7.ram ∧
           s7.ram 0#15 = st.ram 0#15 - 2#16 ∧
           s7.ram ((st.ram 0#15 - 2#16).truncate 15) = st.ram src.ramAddr ∧
           (∀ a, a ≠ 0#15 → a ≠ (st.ram 0#15 - 2#16).truncate 15 → s7.ram a = st.ram a) ∧
           s7.cpu.pcReg = BitVec.ofNat 16 (basePc + 7)
    refine ⟨hmatch', hram0, hram_sp, hframe, ?_⟩
    rw [hs6]

/-! ### 2b. Sequential Block Composition, `emitImm16`, and Comparison Sequence VM Execution -/

/-- **Relocatable Sequential Code Composition (`runVm_seq_compose`)**:
    Given two contiguous Hack machine-code blocks `c1 ++ c2` loaded at `basePc`,
    if executing `c1` for `k1` cycles advances `PC` to `basePc + c1.length` and satisfies `P1`,
    and executing `c2` for `k2` cycles from that intermediate state satisfies `P2`,
    then executing `c1 ++ c2` for `k1 + k2` cycles satisfies `P2` on the final state. -/
theorem runVm_seq_compose (fullRom : Rom) (basePc k1 k2 : Nat)
    (c1 c2 : List (BitVec 16)) (st : VmState)
    (P1 : VmState → Prop) (P2 : VmState → VmState → Prop)
    (hload : RomLoadedAt fullRom basePc (c1 ++ c2))
    (h1 : RomLoadedAt fullRom basePc c1 →
      let st1 := runVm fullRom k1 st
      st1.cpu.pcReg = BitVec.ofNat 16 (basePc + c1.length) ∧ P1 st1)
    (h2 : ∀ st1,
      st1.cpu.pcReg = BitVec.ofNat 16 (basePc + c1.length) →
      P1 st1 →
      RomLoadedAt fullRom (basePc + c1.length) c2 →
      P2 st1 (runVm fullRom k2 st1)) :
    P2 (runVm fullRom k1 st) (runVm fullRom (k1 + k2) st) := by
  have ⟨hl1, hl2⟩ := (RomLoadedAt_append fullRom basePc c1 c2).mp hload
  have ⟨hpc1, hp1⟩ := h1 hl1
  rw [runVm_add]
  exact h2 (runVm fullRom k1 st) hpc1 hp1 hl2

/-- Helper: assemble `[s!"@{n}", cLine]` for any `n < 32768` and valid C-instruction line. -/
private theorem assemble_atNat_cLine (n : Nat) (hn : n < 32768)
    (cLine dStr cStr jStr : String) (cInst : Instr)
    (hclean : Has.cleanLine cLine = cLine)
    (hneC : cLine.isEmpty = false)
    (hparse : Has.parseCleanCommand cLine = some (.cCmd dStr cStr jStr))
    (henc : Has.encodeCInstr dStr cStr jStr = some cInst) :
    assembleEmittedBlock [s!"@{n}", cLine] =
      some [(Instr.a (BitVec.ofNat 15 n)).encode, cInst.encode] := by
  have ⟨hcN, hpN, hnumN, hdecN⟩ := Has.parseDecimalNat_toString n hn
  have hneN : ("@" ++ toString n).isEmpty = false := by
    cases h : ("@" ++ toString n).isEmpty
    · rfl
    · exfalso
      have heq := congrArg String.toList (String.isEmpty_iff.mp h)
      simp [String.toList_append] at heq
  have hencA : Has.encodeAInstr n = some (.a (BitVec.ofNat 15 n)) := by
    simp [Has.encodeAInstr, hn]
  have hparse2 : Has.parseSourceLines ["@" ++ toString n, cLine] =
      some [.aCmd (toString n), .cCmd dStr cStr jStr] := by
    unfold Has.parseSourceLines
    rw [parseSourceLines_go_cons]; dsimp only []; rw [hcN, hneN]
    simp only [Bool.false_eq_true, ↓reduceIte, hpN]
    rw [parseSourceLines_go_cons]; dsimp only []; rw [hclean, hneC]
    simp only [Bool.false_eq_true, ↓reduceIte, hparse, parseSourceLines_go_nil]
    rfl
  unfold assembleEmittedBlock
  have hstr : [s!"@{n}", cLine] = ["@" ++ toString n, cLine] := rfl
  rw [hstr, hparse2]
  change Has.pass2 [.aCmd (toString n), .cCmd dStr cStr jStr] Has.predefinedSymbols = _
  unfold Has.pass2 Has.pass2Instrs
  simp only [Has.pass2InstrGo, hnumN, ↓reduceIte, hdecN, hencA, henc]
  rfl

/-- **End-to-End `emitImm16` Execution Soundness (`runVm_emitImm16`)**:
    For ALL $2^{16}$ constants `w : BitVec 16`, assembling `emitImm16 w` via `Has` succeeds
    (producing 1 instruction for `-1#16`, 2 instructions otherwise), and executing `code.length`
    cycles on `Hack.Vm` materializes exact `w` in `D`, preserves all of `RAM`, and advances
    `PC` to `basePc + code.length`. -/
theorem runVm_emitImm16 (w : BitVec 16) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ code,
      assembleEmittedBlock (emitImm16 w) = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom code.length st
        st'.cpu.dReg = w ∧
        st'.ram = st.ram ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + code.length)) := by
  have hj0 : ∀ v : BitVec 16, JumpCond.null.eval v = false := fun v => jump_null v
  have ⟨hpos, hmin, hneg⟩ := emitImm16_algebraic_sound w
  -- Helper for 2-instruction `@v; D=op(A)` execution
  have hrun2 : ∀ (v : BitVec 15) (op : Comp)
      (hload : RomLoadedAt fullRom basePc [(Instr.a v).encode, (Instr.c false op { d := true } .null).encode]),
      let st' := runVm fullRom 2 st
      st'.cpu.dReg = op.eval st.cpu.dReg (0#1 ++ v) ∧
      st'.ram = st.ram ∧
      st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 2) := by
    intro v op hload
    rcases RomLoadedAt_head_tail _ _ _ _ hload with ⟨_, hf0, h1⟩
    rcases RomLoadedAt_head_tail _ _ _ _ h1 with ⟨_, hf1, _⟩
    have hs0 := stepVm_at_a fullRom st basePc v hpc hf0
    have hs1 := stepVm_at_c fullRom (stepVm fullRom st) (basePc + 1) false op { d := true } .null
      (by simp [hs0]) hf1
    change (stepVm fullRom (stepVm fullRom st)).cpu.dReg = _ ∧
           (stepVm fullRom (stepVm fullRom st)).ram = _ ∧
           (stepVm fullRom (stepVm fullRom st)).cpu.pcReg = _
    rw [hs1, hs0]
    simp only [hj0, Bool.false_eq_true, ↓reduceIte, Nat.add_assoc]
    exact ⟨trivial, trivial, trivial⟩
  unfold emitImm16
  by_cases h0 : w == 0#16
  · have hw : w = 0#16 := beq_iff_eq.mp h0
    subst hw
    refine ⟨[(Instr.a 0#15).encode, (Instr.c false .y { d := true } .null).encode], by decide, ?_⟩
    intro hload
    have hr := hrun2 0#15 .y hload
    simpa [Comp.eval] using hr
  · simp only [h0, Bool.false_eq_true, ↓reduceIte]
    by_cases h1 : w == 1#16
    · have hw : w = 1#16 := beq_iff_eq.mp h1
      subst hw
      refine ⟨[(Instr.a 1#15).encode, (Instr.c false .y { d := true } .null).encode], by decide, ?_⟩
      intro hload
      have hr := hrun2 1#15 .y hload
      simpa [Comp.eval] using hr
    · simp only [h1, Bool.false_eq_true, ↓reduceIte]
      by_cases hm1 : w == -1#16
      · have hw : w = -1#16 := beq_iff_eq.mp hm1
        subst hw
        refine ⟨[(Instr.c false .negOne { d := true } .null).encode], by decide, ?_⟩
        intro hload
        rcases RomLoadedAt_head_tail _ _ _ _ hload with ⟨_, hf0, _⟩
        have hs0 := stepVm_at_c fullRom st basePc false .negOne { d := true } .null hpc hf0
        change (stepVm fullRom st).cpu.dReg = _ ∧
               (stepVm fullRom st).ram = _ ∧
               (stepVm fullRom st).cpu.pcReg = _
        rw [hs0]
        simp only [Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, List.length_singleton]
        exact ⟨trivial, trivial, trivial⟩
      · simp only [hm1, Bool.false_eq_true, ↓reduceIte]
        by_cases hmin_eq : w == 0x8000#16
        · have hw : w = 0x8000#16 := beq_iff_eq.mp hmin_eq
          subst hw
          refine ⟨[(Instr.a 32767#15).encode, (Instr.c false .notY { d := true } .null).encode], by decide, ?_⟩
          intro hload
          have hr := hrun2 32767#15 .notY hload
          simpa [Comp.eval, hmin] using hr
        · simp only [hmin_eq, Bool.false_eq_true, ↓reduceIte]
          have hw_ne_min : w ≠ 0x8000#16 := fun heq => hmin_eq (beq_iff_eq.mpr heq)
          cases hmsb : w.msb with
          | true =>
            simp only [↓reduceIte]
            have ⟨_, hlt, hval⟩ := hneg hmsb hw_ne_min
            have hasm := assemble_atNat_cLine (-w).toNat hlt "D=-A" "D" "-A" ""
              (.c false .negY { d := true } .null) (by decide) (by decide) (by decide) (by decide)
            refine ⟨[(Instr.a (BitVec.ofNat 15 (-w).toNat)).encode,
                     (Instr.c false .negY { d := true } .null).encode], hasm, ?_⟩
            intro hload
            have hr := hrun2 (BitVec.ofNat 15 (-w).toNat) .negY hload
            have htr : BitVec.ofNat 15 (-w).toNat = (-w).truncate 15 := by
              apply BitVec.eq_of_toNat_eq
              simp only [BitVec.toNat_ofNat, BitVec.truncate, BitVec.toNat_setWidth]
            dsimp only [] at hr ⊢
            rw [htr] at hr
            simp only [Comp.eval] at hr
            rw [hval] at hr
            exact hr
          | false =>
            simp only [Bool.false_eq_true, ↓reduceIte]
            have ⟨hlt, hval⟩ := hpos hmsb
            have hasm := assemble_atNat_cLine w.toNat hlt "D=A" "D" "A" ""
              (.c false .y { d := true } .null) (by decide) (by decide) (by decide) (by decide)
            refine ⟨[(Instr.a (BitVec.ofNat 15 w.toNat)).encode,
                     (Instr.c false .y { d := true } .null).encode], hasm, ?_⟩
            intro hload
            have hr := hrun2 (BitVec.ofNat 15 w.toNat) .y hload
            have htr : BitVec.ofNat 15 w.toNat = w.truncate 15 := by
              apply BitVec.eq_of_toNat_eq
              simp only [BitVec.toNat_ofNat, BitVec.truncate, BitVec.toNat_setWidth]
            rw [htr] at hr
            simpa [Comp.eval, hval] using hr

/-- Helper: 2-cycle register store `[@dst, M=D]` on `Hack.Vm`:
    stores `st.cpu.dReg` into `RAM[dst.ramAddr]`, preserves all other RAM addresses,
    and advances `PC` by 2. -/
theorem runVm_store_reg (dst : Reg) (fullRom : Rom) (basePc : Nat) (st : VmState)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hload : RomLoadedAt fullRom basePc
      [(Instr.a dst.ramAddr).encode, (Instr.c false .x { m := true } .null).encode]) :
    let st' := runVm fullRom 2 st
    st'.ram dst.ramAddr = st.cpu.dReg ∧
    (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
    st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 2) := by
  rcases RomLoadedAt_head_tail _ _ _ _ hload with ⟨_, hf0, h1⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h1 with ⟨_, hf1, _⟩
  have htr : ∀ v : BitVec 15, (0#1 ++ v).truncate 15 = v := by intro v; bv_decide
  have hj0 : ∀ v : BitVec 16, JumpCond.null.eval v = false := fun v => jump_null v
  have hs0 := stepVm_at_a fullRom st basePc dst.ramAddr hpc hf0
  have hs1 := stepVm_at_c fullRom (stepVm fullRom st) (basePc + 1) false .x { m := true } .null
    (by simp [hs0]) hf1
  change (stepVm fullRom (stepVm fullRom st)).ram dst.ramAddr = st.cpu.dReg ∧
         (∀ a, a ≠ dst.ramAddr → (stepVm fullRom (stepVm fullRom st)).ram a = st.ram a) ∧
         (stepVm fullRom (stepVm fullRom st)).cpu.pcReg = BitVec.ofNat 16 (basePc + 2)
  rw [hs1, hs0]
  simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, Nat.add_assoc]
  exact ⟨updateRam_eq _ _ _, fun a hne => updateRam_ne _ _ _ _ hne, trivial⟩

/-- Helper: assemble `emitImm16 w ++ ["@" ++ dst.hackSym, "M=D"]` as `code1 ++ code2`
    where `assembleEmittedBlock (emitImm16 w) = some code1` and `code2` is `[@dst, M=D]`. -/
private theorem assemble_imm16_append_store_reg (w : BitVec 16) (dst : Reg) :
    ∃ code1,
      assembleEmittedBlock (emitImm16 w) = some code1 ∧
      assembleEmittedBlock (emitImm16 w ++ ["@" ++ dst.hackSym, "M=D"]) =
        some (code1 ++ [(Instr.a dst.ramAddr).encode, (Instr.c false .x { m := true } .null).encode]) := by
  have hstore_parse : ∀ (pre : List String) (preCmds : List Command),
      Has.parseSourceLines pre = some preCmds →
      Has.parseSourceLines (pre ++ ["@" ++ dst.hackSym, "M=D"]) =
        some (preCmds ++ [.aCmd dst.hackSym, .cCmd "M" "D" ""]) := by
    intro pre preCmds hpre
    have hgo : ∀ (acc : List Command) (xs : List String) (out : List Command),
        Has.parseSourceLines.go acc xs = some out →
        Has.parseSourceLines.go acc (xs ++ ["@" ++ dst.hackSym, "M=D"]) =
          some (out ++ [.aCmd dst.hackSym, .cCmd "M" "D" ""]) := by
      intro acc xs
      induction xs generalizing acc with
      | nil =>
        intro out hout
        simp only [parseSourceLines_go_nil, Option.some.injEq] at hout
        subst hout
        have hd_clean : Has.cleanLine ("@" ++ dst.hackSym) = "@" ++ dst.hackSym := by cases dst <;> decide
        have hd_ne : ("@" ++ dst.hackSym).isEmpty = false := by cases dst <;> decide
        have hd_parse : Has.parseCleanCommand ("@" ++ dst.hackSym) = some (.aCmd dst.hackSym) := by
          cases dst <;> decide
        have hm_clean : Has.cleanLine "M=D" = "M=D" := by decide
        have hm_ne : ("M=D").isEmpty = false := by decide
        have hm_parse : Has.parseCleanCommand "M=D" = some (.cCmd "M" "D" "") := by decide
        simp only [List.nil_append]
        rw [parseSourceLines_go_cons]; dsimp only []; rw [hd_clean, hd_ne]
        simp only [Bool.false_eq_true, ↓reduceIte, hd_parse]
        rw [parseSourceLines_go_cons]; dsimp only []; rw [hm_clean, hm_ne]
        simp only [Bool.false_eq_true, ↓reduceIte, hm_parse, parseSourceLines_go_nil,
                   List.reverse_cons, List.append_assoc, List.cons_append, List.nil_append]
      | cons x xs ih =>
        intro out hout
        simp only [List.cons_append]
        rw [parseSourceLines_go_cons] at hout ⊢
        dsimp only [] at hout ⊢
        cases hcond : (Has.cleanLine x).isEmpty with
        | true =>
          simp only [hcond, ↓reduceIte] at hout ⊢
          exact ih acc out hout
        | false =>
          simp only [hcond, Bool.false_eq_true, ↓reduceIte] at hout ⊢
          cases hcmd : Has.parseCleanCommand (Has.cleanLine x) with
          | none => simp [hcmd] at hout
          | some cmd =>
            simp only [hcmd] at hout ⊢
            exact ih (cmd :: acc) out hout
    exact hgo [] pre preCmds hpre
  have hstore_pass2 : ∀ (preCmds : List Command) (preInstrs : List Instr),
      Has.pass2InstrGo 16 Has.predefinedSymbols [] preCmds = some (preInstrs, Has.predefinedSymbols, 16) →
      Has.pass2InstrGo 16 Has.predefinedSymbols [] (preCmds ++ [.aCmd dst.hackSym, .cCmd "M" "D" ""]) =
        some (preInstrs ++ [.a dst.ramAddr, .c false .x { m := true } .null], Has.predefinedSymbols, 16) := by
    intro preCmds preInstrs hpre
    have hgo : ∀ (acc : List Instr) (cmds : List Command) (out : List Instr),
        Has.pass2InstrGo 16 Has.predefinedSymbols acc cmds = some (out, Has.predefinedSymbols, 16) →
        Has.pass2InstrGo 16 Has.predefinedSymbols acc (cmds ++ [.aCmd dst.hackSym, .cCmd "M" "D" ""]) =
          some (out ++ [.a dst.ramAddr, .c false .x { m := true } .null], Has.predefinedSymbols, 16) := by
      intro acc cmds
      induction cmds generalizing acc with
      | nil =>
        intro out hout
        simp only [Has.pass2InstrGo, Option.some.injEq, Prod.mk.injEq] at hout
        rcases hout with ⟨rfl, _, _⟩
        have hnum : Has.isNumericValue dst.hackSym = false := by cases dst <;> decide
        have hlook : Has.symLookup Has.predefinedSymbols dst.hackSym = some dst.ramAddr := by
          cases dst <;> decide
        have henc : Has.encodeCInstr "M" "D" "" = some (.c false .x { m := true } .null) := by decide
        simp only [List.nil_append, Has.pass2InstrGo, hnum, Bool.false_eq_true, ↓reduceIte,
                   hlook, henc, List.reverse_cons, List.append_assoc, List.cons_append, List.nil_append]
      | cons cmd rest ih =>
        intro out hout
        simp only [List.cons_append]
        cases cmd with
        | lCmd sym =>
          simp only [Has.pass2InstrGo] at hout ⊢
          exact ih acc out hout
        | cCmd d c j =>
          simp only [Has.pass2InstrGo] at hout ⊢
          cases henc : Has.encodeCInstr d c j with
          | none => simp [henc] at hout
          | some inst =>
            simp only [henc] at hout ⊢
            exact ih (inst :: acc) out hout
        | aCmd sym =>
          simp only [Has.pass2InstrGo] at hout ⊢
          cases hnum : Has.isNumericValue sym with
          | true =>
            simp only [hnum, ↓reduceIte] at hout ⊢
            cases hdec : Has.parseDecimalNat sym with
            | none => simp [hdec] at hout
            | some val =>
              simp only [hdec] at hout ⊢
              cases henc : Has.encodeAInstr val with
              | none => simp [henc] at hout
              | some inst =>
                simp only [henc] at hout ⊢
                exact ih (inst :: acc) out hout
          | false =>
            simp only [hnum, Bool.false_eq_true, ↓reduceIte] at hout ⊢
            cases hlook : Has.symLookup Has.predefinedSymbols sym with
            | some addr =>
              simp only [hlook] at hout ⊢
              exact ih (.a addr :: acc) out hout
            | none =>
              simp only [hlook] at hout ⊢
              split at hout
              · have hbd := Has.pass2InstrGo_preserves_and_bounds 17 16 _ _ _ _ rest hout (by decide)
                omega
              · cases hout
    exact hgo [] preCmds preInstrs hpre
  have hcombine : ∀ (n : Nat) (hn : n < 32768) (cLine dStr cStr jStr : String) (cInst : Instr),
      Has.cleanLine cLine = cLine →
      cLine.isEmpty = false →
      Has.parseCleanCommand cLine = some (.cCmd dStr cStr jStr) →
      Has.encodeCInstr dStr cStr jStr = some cInst →
      assembleEmittedBlock ([s!"@{n}", cLine] ++ ["@" ++ dst.hackSym, "M=D"]) =
        some ([(Instr.a (BitVec.ofNat 15 n)).encode, cInst.encode] ++
              [(Instr.a dst.ramAddr).encode, (Instr.c false .x { m := true } .null).encode]) := by
    intro n hn cLine dStr cStr jStr cInst hclean hneC hparse henc
    have ⟨hcN, hpN, hnumN, hdecN⟩ := Has.parseDecimalNat_toString n hn
    have hneN : ("@" ++ toString n).isEmpty = false := by
      cases h : ("@" ++ toString n).isEmpty
      · rfl
      · exfalso
        have heq := congrArg String.toList (String.isEmpty_iff.mp h)
        simp [String.toList_append] at heq
    have hencA : Has.encodeAInstr n = some (.a (BitVec.ofNat 15 n)) := by simp [Has.encodeAInstr, hn]
    have hp1 : Has.parseSourceLines ["@" ++ toString n, cLine] =
        some [.aCmd (toString n), .cCmd dStr cStr jStr] := by
      unfold Has.parseSourceLines
      rw [parseSourceLines_go_cons]; dsimp only []; rw [hcN, hneN]
      simp only [Bool.false_eq_true, ↓reduceIte, hpN]
      rw [parseSourceLines_go_cons]; dsimp only []; rw [hclean, hneC]
      simp only [Bool.false_eq_true, ↓reduceIte, hparse, parseSourceLines_go_nil]
      rfl
    have hp2 := hstore_parse ["@" ++ toString n, cLine] [.aCmd (toString n), .cCmd dStr cStr jStr] hp1
    have hpass1 : Has.pass2InstrGo 16 Has.predefinedSymbols [] [.aCmd (toString n), .cCmd dStr cStr jStr] =
        some ([.a (BitVec.ofNat 15 n), cInst], Has.predefinedSymbols, 16) := by
      simp only [Has.pass2InstrGo, hnumN, ↓reduceIte, hdecN, hencA, henc]
      rfl
    have hpass2 := hstore_pass2 [.aCmd (toString n), .cCmd dStr cStr jStr] [.a (BitVec.ofNat 15 n), cInst] hpass1
    unfold assembleEmittedBlock
    have hstr : [s!"@{n}", cLine] = ["@" ++ toString n, cLine] := rfl
    rw [hstr, hp2]
    change Has.pass2 _ Has.predefinedSymbols = _
    unfold Has.pass2 Has.pass2Instrs
    rw [hpass2]
    simp only [Option.map_some, List.map_append, List.map_cons, List.map_nil]
  have ⟨hpos, _, hneg⟩ := emitImm16_algebraic_sound w
  unfold emitImm16
  by_cases h0 : w == 0#16
  · simp only [h0, ↓reduceIte]
    refine ⟨[(Instr.a 0#15).encode, (Instr.c false .y { d := true } .null).encode], by decide, ?_⟩
    cases dst <;> decide
  · simp only [h0, Bool.false_eq_true, ↓reduceIte]
    by_cases h1 : w == 1#16
    · simp only [h1, ↓reduceIte]
      refine ⟨[(Instr.a 1#15).encode, (Instr.c false .y { d := true } .null).encode], by decide, ?_⟩
      cases dst <;> decide
    · simp only [h1, Bool.false_eq_true, ↓reduceIte]
      by_cases hm1 : w == -1#16
      · simp only [hm1, ↓reduceIte]
        refine ⟨[(Instr.c false .negOne { d := true } .null).encode], by decide, ?_⟩
        cases dst <;> decide
      · simp only [hm1, Bool.false_eq_true, ↓reduceIte]
        by_cases hmin_eq : w == 0x8000#16
        · simp only [hmin_eq, ↓reduceIte]
          refine ⟨[(Instr.a 32767#15).encode, (Instr.c false .notY { d := true } .null).encode], by decide, ?_⟩
          cases dst <;> decide
        · simp only [hmin_eq, Bool.false_eq_true, ↓reduceIte]
          have hw_ne_min : w ≠ 0x8000#16 := fun heq => hmin_eq (beq_iff_eq.mpr heq)
          cases hmsb : w.msb with
          | true =>
            simp only [↓reduceIte]
            have ⟨_, hlt, _⟩ := hneg hmsb hw_ne_min
            exact ⟨_, assemble_atNat_cLine (-w).toNat hlt "D=-A" "D" "-A" ""
                        (.c false .negY { d := true } .null) (by decide) (by decide) (by decide) (by decide),
                   hcombine (-w).toNat hlt "D=-A" "D" "-A" ""
                        (.c false .negY { d := true } .null) (by decide) (by decide) (by decide) (by decide)⟩
          | false =>
            simp only [Bool.false_eq_true, ↓reduceIte]
            have ⟨hlt, _⟩ := hpos hmsb
            exact ⟨_, assemble_atNat_cLine w.toNat hlt "D=A" "D" "A" ""
                        (.c false .y { d := true } .null) (by decide) (by decide) (by decide) (by decide),
                   hcombine w.toNat hlt "D=A" "D" "A" ""
                        (.c false .y { d := true } .null) (by decide) (by decide) (by decide) (by decide)⟩

/-- **End-to-End Semantics Preservation for Immediate `mov #imm, r_dst` via `runVm_seq_compose`**:
    For ANY integer immediate literal `immStr` parsing to `n : Int` (`w := BitVec.ofInt 16 n`)
    and ANY destination register `dst ≠ .r0`, assembling `emitInstr "mov" [{opType := .immediate, value := immStr}, dst.toOperand]`
    via `Has` produces `c1 ++ c2` (`emitImm16 w` followed by `[@dst, M=D]`), and executing
    `c1.length + 2` cycles on `Hack.Vm` (composed via `runVm_seq_compose`) sets `RAM[dst] = w`,
    preserves all other RAM addresses, preserves `StateMatchesRam (m2hSt.writeReg dst w)`,
    and advances `PC` by `c1.length + 2`. -/
theorem emit_mov_imm_reg_preserves_semantics (immStr : String) (n : Int) (dst : Reg)
    (fullRom : Rom) (basePc : Nat) (st : VmState) (m2hSt : State)
    (hdst : dst ≠ .r0)
    (himm : parseSignedInt (trimAscii immStr) = some n)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hmatch : StateMatchesRam m2hSt st.ram) :
    let w := BitVec.ofInt 16 n
    ∃ lines c1 c2,
      emitInstr "mov" [{ opType := .immediate, value := immStr }, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some (c1 ++ c2) ∧
      c2.length = 2 ∧
      (RomLoadedAt fullRom basePc (c1 ++ c2) →
        let st' := runVm fullRom (c1.length + 2) st
        StateMatchesRam (m2hSt.writeReg dst w) st'.ram ∧
        st'.ram dst.ramAddr = w ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + (c1.length + 2))) := by
  let w := BitVec.ofInt 16 n
  have hmov : emitInstr "mov" [{ opType := .immediate, value := immStr }, dst.toOperand] 0 .word =
      (do let ld ← emitLoadOperand { opType := .immediate, value := immStr } .word
          let st ← emitStoreOperand dst.toOperand
          return (ld ++ st, 0)) := rfl
  have hem : emitInstr "mov" [{ opType := .immediate, value := immStr }, dst.toOperand] 0 .word =
      some (emitImm16 w ++ ["@" ++ dst.hackSym, "M=D"], 0) := by
    have hst : emitStoreOperand dst.toOperand = some ["@" ++ dst.hackSym, "M=D"] :=
      emitStoreOperand_reg dst hdst
    have hld : emitLoadOperand { opType := .immediate, value := immStr } .word = some (emitImm16 w) := by
      unfold emitLoadOperand
      simp only [himm, OpWidth.mask, w]
    rw [hmov, hld, hst]
    rfl
  rcases runVm_emitImm16 w fullRom basePc st hpc with ⟨c1, hasm1, hrun1⟩
  rcases assemble_imm16_append_store_reg w dst with ⟨c1', hasm1', hasm12⟩
  rw [hasm1] at hasm1'
  injection hasm1' with hc1eq
  subst hc1eq
  refine ⟨emitImm16 w ++ ["@" ++ dst.hackSym, "M=D"], c1,
          [(Instr.a dst.ramAddr).encode, (Instr.c false .x { m := true } .null).encode],
          hem, hasm12, rfl, ?_⟩
  intro hload
  have hcomp := runVm_seq_compose fullRom basePc c1.length 2 c1
    [(Instr.a dst.ramAddr).encode, (Instr.c false .x { m := true } .null).encode] st
    (fun s1 => s1.cpu.dReg = w ∧ s1.ram = st.ram)
    (fun _ s2 =>
      StateMatchesRam (m2hSt.writeReg dst w) s2.ram ∧
      s2.ram dst.ramAddr = w ∧
      (∀ a, a ≠ dst.ramAddr → s2.ram a = st.ram a) ∧
      s2.cpu.pcReg = BitVec.ofNat 16 (basePc + (c1.length + 2)))
    hload
    (fun hl1 => by
      have ⟨hd, hram, hpc1⟩ := hrun1 hl1
      exact ⟨hpc1, hd, hram⟩)
    (fun s1 hpc1 ⟨hd1, hram1⟩ hl2 => by
      have ⟨hupd, hfr, hpc2⟩ := runVm_store_reg dst fullRom (basePc + c1.length) s1 hpc1 hl2
      rw [hd1] at hupd
      have hfr' : ∀ a, a ≠ dst.ramAddr → (runVm fullRom 2 s1).ram a = st.ram a := by
        intro a hne; rw [hfr a hne, hram1]
      refine ⟨StateMatchesRam_writeReg m2hSt st.ram _ dst w hdst hmatch hupd hfr', hupd, hfr', ?_⟩
      simpa [Nat.add_assoc] using hpc2)
  exact hcomp

/-- General 14-cycle VM execution lemma shared by `emitSignedCmpEval` and `emitUnsignedCmpEval`:
    executing `[@a1, D=!M, @a2, D=D|M, @aDiff, D=D&M, @aTmp, M=D, @a1, D=!M, @a2, D=D&M, @aTmp, D=D|M]`
    sets `D = (~~~ram[a1] &&& ram[a2]) ||| ((~~~ram[a1] ||| ram[a2]) &&& ram[aDiff])`,
    preserves all RAM except `aTmp`, and advances `PC` by 14. -/
private theorem runVm_cmp_eval_14 (fullRom : Rom) (basePc : Nat)
    (a1 a2 aDiff aTmp : BitVec 15) (st : VmState)
    (h1ne : a1 ≠ aTmp) (h2ne : a2 ≠ aTmp)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hload : RomLoadedAt fullRom basePc
      [ (Instr.a a1).encode
      , (Instr.c true .notY { d := true } .null).encode
      , (Instr.a a2).encode
      , (Instr.c true .xOrY { d := true } .null).encode
      , (Instr.a aDiff).encode
      , (Instr.c true .xAndY { d := true } .null).encode
      , (Instr.a aTmp).encode
      , (Instr.c false .x { m := true } .null).encode
      , (Instr.a a1).encode
      , (Instr.c true .notY { d := true } .null).encode
      , (Instr.a a2).encode
      , (Instr.c true .xAndY { d := true } .null).encode
      , (Instr.a aTmp).encode
      , (Instr.c true .xOrY { d := true } .null).encode ]) :
    let st' := runVm fullRom 14 st
    let v1 := st.ram a1
    let v2 := st.ram a2
    let vd := st.ram aDiff
    st'.cpu.dReg = (~~~v1 &&& v2) ||| ((~~~v1 ||| v2) &&& vd) ∧
    (∀ a, a ≠ aTmp → st'.ram a = st.ram a) ∧
    st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 14) := by
  rcases RomLoadedAt_head_tail _ _ _ _ hload with ⟨_, hf0, h1⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h1 with ⟨_, hf1, h2⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h2 with ⟨_, hf2, h3⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h3 with ⟨_, hf3, h4⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h4 with ⟨_, hf4, h5⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h5 with ⟨_, hf5, h6⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h6 with ⟨_, hf6, h7⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h7 with ⟨_, hf7, h8⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h8 with ⟨_, hf8, h9⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h9 with ⟨_, hf9, h10⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h10 with ⟨_, hf10, h11⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h11 with ⟨_, hf11, h12⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h12 with ⟨_, hf12, h13⟩
  rcases RomLoadedAt_head_tail _ _ _ _ h13 with ⟨_, hf13, _⟩
  have htr : ∀ v : BitVec 15, (0#1 ++ v).truncate 15 = v := by intro v; bv_decide
  have hj0 : ∀ v : BitVec 16, JumpCond.null.eval v = false := fun v => jump_null v
  let s1 := stepVm fullRom st
  let s2 := stepVm fullRom s1
  let s3 := stepVm fullRom s2
  let s4 := stepVm fullRom s3
  let s5 := stepVm fullRom s4
  let s6 := stepVm fullRom s5
  let s7 := stepVm fullRom s6
  let s8 := stepVm fullRom s7
  let s9 := stepVm fullRom s8
  let s10 := stepVm fullRom s9
  let s11 := stepVm fullRom s10
  let s12 := stepVm fullRom s11
  let s13 := stepVm fullRom s12
  let s14 := stepVm fullRom s13
  let tmpVal := (~~~st.ram a1 ||| st.ram a2) &&& st.ram aDiff
  let ram1 := updateRam st.ram aTmp tmpVal
  have hs0 : s1 = { cpu := { aReg := 0#1 ++ a1, dReg := st.cpu.dReg, pcReg := BitVec.ofNat 16 (basePc + 1) }, ram := st.ram } :=
    stepVm_at_a fullRom st basePc a1 hpc hf0
  have hs1 : s2 = { cpu := { aReg := 0#1 ++ a1, dReg := ~~~st.ram a1, pcReg := BitVec.ofNat 16 (basePc + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_c fullRom s1 (basePc + 1) true .notY { d := true } .null (by rw [hs0]) hf1
    change s2 = _ at h; rw [hs0] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h; exact h
  have hs2 : s3 = { cpu := { aReg := 0#1 ++ a2, dReg := ~~~st.ram a1, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_a fullRom s2 (basePc + 1 + 1) a2 (by rw [hs1]) hf2
    change s3 = _ at h; rw [hs1] at h; exact h
  have hs3 : s4 = { cpu := { aReg := 0#1 ++ a2, dReg := ~~~st.ram a1 ||| st.ram a2, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_c fullRom s3 (basePc + 1 + 1 + 1) true .xOrY { d := true } .null (by rw [hs2]) hf3
    change s4 = _ at h; rw [hs2] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h; exact h
  have hs4 : s5 = { cpu := { aReg := 0#1 ++ aDiff, dReg := ~~~st.ram a1 ||| st.ram a2, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_a fullRom s4 (basePc + 1 + 1 + 1 + 1) aDiff (by rw [hs3]) hf4
    change s5 = _ at h; rw [hs3] at h; exact h
  have hs5 : s6 = { cpu := { aReg := 0#1 ++ aDiff, dReg := tmpVal, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_c fullRom s5 (basePc + 1 + 1 + 1 + 1 + 1) true .xAndY { d := true } .null (by rw [hs4]) hf5
    change s6 = _ at h; rw [hs4] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h; exact h
  have hs6 : s7 = { cpu := { aReg := 0#1 ++ aTmp, dReg := tmpVal, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := st.ram } := by
    have h := stepVm_at_a fullRom s6 (basePc + 1 + 1 + 1 + 1 + 1 + 1) aTmp (by rw [hs5]) hf6
    change s7 = _ at h; rw [hs5] at h; exact h
  have hs7 : s8 = { cpu := { aReg := 0#1 ++ aTmp, dReg := tmpVal, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_c fullRom s7 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1) false .x { m := true } .null (by rw [hs6]) hf7
    change s8 = _ at h; rw [hs6] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte] at h; exact h
  have hs8 : s9 = { cpu := { aReg := 0#1 ++ a1, dReg := tmpVal, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_a fullRom s8 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) a1 (by rw [hs7]) hf8
    change s9 = _ at h; rw [hs7] at h; exact h
  have hs9 : s10 = { cpu := { aReg := 0#1 ++ a1, dReg := ~~~st.ram a1, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_c fullRom s9 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) true .notY { d := true } .null (by rw [hs8]) hf9
    change s10 = _ at h; rw [hs8] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, ram1, updateRam_ne _ _ _ _ h1ne] at h; exact h
  have hs10 : s11 = { cpu := { aReg := 0#1 ++ a2, dReg := ~~~st.ram a1, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_a fullRom s10 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) a2 (by rw [hs9]) hf10
    change s11 = _ at h; rw [hs9] at h; exact h
  have hs11 : s12 = { cpu := { aReg := 0#1 ++ a2, dReg := ~~~st.ram a1 &&& st.ram a2, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_c fullRom s11 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) true .xAndY { d := true } .null (by rw [hs10]) hf11
    change s12 = _ at h; rw [hs10] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, ram1, updateRam_ne _ _ _ _ h2ne] at h; exact h
  have hs12 : s13 = { cpu := { aReg := 0#1 ++ aTmp, dReg := ~~~st.ram a1 &&& st.ram a2, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_a fullRom s12 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) aTmp (by rw [hs11]) hf12
    change s13 = _ at h; rw [hs11] at h; exact h
  have hs13 : s14 = { cpu := { aReg := 0#1 ++ aTmp, dReg := (~~~st.ram a1 &&& st.ram a2) ||| tmpVal, pcReg := BitVec.ofNat 16 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) }, ram := ram1 } := by
    have h := stepVm_at_c fullRom s13 (basePc + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1) true .xOrY { d := true } .null (by rw [hs12]) hf13
    change s14 = _ at h; rw [hs12] at h
    simp only [htr, Comp.eval, hj0, Bool.false_eq_true, ↓reduceIte, ram1, updateRam_eq] at h; exact h
  change s14.cpu.dReg = _ ∧ (∀ a, a ≠ aTmp → s14.ram a = st.ram a) ∧ s14.cpu.pcReg = _
  rw [hs13]
  refine ⟨rfl, fun a hne => updateRam_ne _ _ _ _ hne, by simp [Nat.add_assoc]⟩

/-- **End-to-End `emitSignedCmpEval` Execution Soundness (`runVm_emitSignedCmpEval`)**:
    Assembling the 14-instruction `emitSignedCmpEval` block via `Has` under any symbol table
    mapping `__M2H_CMP_SRC`, `__M2H_CMP_DST`, `__M2H_CMP_DIFF`, `__M2H_CMP_TMP` to RAM addresses
    `aSrc, aDst, aDiff, aTmp` (with `aSrc, aDst ≠ aTmp`) and executing 14 cycles on `Hack.Vm`
    places `sltFormula (st.ram aDst) (st.ram aSrc)` in `D` (whose sign bit equals `BitVec.slt`),
    preserves all RAM except `aTmp`, and advances `PC` by 14. -/
theorem runVm_emitSignedCmpEval (tbl : SymTable) (aSrc aDst aDiff aTmp : BitVec 15)
    (hSrc : symLookup tbl "__M2H_CMP_SRC" = some aSrc)
    (hDst : symLookup tbl "__M2H_CMP_DST" = some aDst)
    (hDiff : symLookup tbl "__M2H_CMP_DIFF" = some aDiff)
    (hTmp : symLookup tbl "__M2H_CMP_TMP" = some aTmp)
    (hSrcNe : aSrc ≠ aTmp) (hDstNe : aDst ≠ aTmp)
    (fullRom : Rom) (basePc : Nat) (st : VmState)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hdiff_eq : st.ram aDiff = st.ram aDst - st.ram aSrc) :
    ∃ code,
      assembleEmittedBlock emitSignedCmpEval tbl = some code ∧
      code.length = 14 ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 14 st
        st'.cpu.dReg = sltFormula (st.ram aDst) (st.ram aSrc) ∧
        JumpCond.jlt.eval st'.cpu.dReg = BranchKind.jl.eval (evalCmp .word (st.ram aSrc) (st.ram aDst)) ∧
        JumpCond.jge.eval st'.cpu.dReg = BranchKind.jge.eval (evalCmp .word (st.ram aSrc) (st.ram aDst)) ∧
        (∀ a, a ≠ aTmp → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 14)) := by
  have hparse : Has.parseSourceLines emitSignedCmpEval = some
      [ .aCmd "__M2H_CMP_SRC", .cCmd "D" "!M" ""
      , .aCmd "__M2H_CMP_DST", .cCmd "D" "D|M" ""
      , .aCmd "__M2H_CMP_DIFF", .cCmd "D" "D&M" ""
      , .aCmd "__M2H_CMP_TMP", .cCmd "M" "D" ""
      , .aCmd "__M2H_CMP_SRC", .cCmd "D" "!M" ""
      , .aCmd "__M2H_CMP_DST", .cCmd "D" "D&M" ""
      , .aCmd "__M2H_CMP_TMP", .cCmd "D" "D|M" "" ] := by decide
  have hnums :
      Has.isNumericValue "__M2H_CMP_SRC" = false ∧
      Has.isNumericValue "__M2H_CMP_DST" = false ∧
      Has.isNumericValue "__M2H_CMP_DIFF" = false ∧
      Has.isNumericValue "__M2H_CMP_TMP" = false := by decide
  have hasm : assembleEmittedBlock emitSignedCmpEval tbl = some
      [ (Instr.a aSrc).encode, (Instr.c true .notY { d := true } .null).encode
      , (Instr.a aDst).encode, (Instr.c true .xOrY { d := true } .null).encode
      , (Instr.a aDiff).encode, (Instr.c true .xAndY { d := true } .null).encode
      , (Instr.a aTmp).encode, (Instr.c false .x { m := true } .null).encode
      , (Instr.a aSrc).encode, (Instr.c true .notY { d := true } .null).encode
      , (Instr.a aDst).encode, (Instr.c true .xAndY { d := true } .null).encode
      , (Instr.a aTmp).encode, (Instr.c true .xOrY { d := true } .null).encode ] := by
    unfold assembleEmittedBlock Has.pass2 Has.pass2Instrs
    rw [hparse]
    simp [Has.pass2InstrGo, hnums, Has.encodeCInstr, Has.parseDest, Has.parseComp,
          Has.parseJump, hSrc, hDst, hDiff, hTmp]
  refine ⟨_, hasm, rfl, ?_⟩
  intro hload
  have ⟨hd, hram, hpc'⟩ := runVm_cmp_eval_14 fullRom basePc aSrc aDst aDiff aTmp st hSrcNe hDstNe hpc hload
  have hcomm : (~~~st.ram aSrc &&& st.ram aDst) ||| ((~~~st.ram aSrc ||| st.ram aDst) &&& st.ram aDiff) =
      sltFormula (st.ram aDst) (st.ram aSrc) := by
    rw [hdiff_eq]; unfold sltFormula; bv_decide
  rw [hcomm] at hd
  refine ⟨hd, ?_, ?_, hram, hpc'⟩
  · rw [hd]; exact cmp_jl_formula_sound (st.ram aDst) (st.ram aSrc)
  · rw [hd]; exact cmp_jge_formula_sound (st.ram aDst) (st.ram aSrc)

/-- **End-to-End `emitUnsignedCmpEval` Execution Soundness (`runVm_emitUnsignedCmpEval`)**:
    Assembling the 14-instruction `emitUnsignedCmpEval` block via `Has` and executing 14 cycles
    on `Hack.Vm` places `ultFormula (st.ram aDst) (st.ram aSrc)` in `D` (whose sign bit equals
    `BitVec.ult`), preserves all RAM except `aTmp`, and advances `PC` by 14. -/
theorem runVm_emitUnsignedCmpEval (tbl : SymTable) (aSrc aDst aDiff aTmp : BitVec 15)
    (hSrc : symLookup tbl "__M2H_CMP_SRC" = some aSrc)
    (hDst : symLookup tbl "__M2H_CMP_DST" = some aDst)
    (hDiff : symLookup tbl "__M2H_CMP_DIFF" = some aDiff)
    (hTmp : symLookup tbl "__M2H_CMP_TMP" = some aTmp)
    (hSrcNe : aSrc ≠ aTmp) (hDstNe : aDst ≠ aTmp)
    (fullRom : Rom) (basePc : Nat) (st : VmState)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hdiff_eq : st.ram aDiff = st.ram aDst - st.ram aSrc) :
    ∃ code,
      assembleEmittedBlock emitUnsignedCmpEval tbl = some code ∧
      code.length = 14 ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 14 st
        st'.cpu.dReg = ultFormula (st.ram aDst) (st.ram aSrc) ∧
        JumpCond.jlt.eval st'.cpu.dReg = BranchKind.jlo.eval (evalCmp .word (st.ram aSrc) (st.ram aDst)) ∧
        JumpCond.jge.eval st'.cpu.dReg = BranchKind.jhs.eval (evalCmp .word (st.ram aSrc) (st.ram aDst)) ∧
        (∀ a, a ≠ aTmp → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 14)) := by
  have hparse : Has.parseSourceLines emitUnsignedCmpEval = some
      [ .aCmd "__M2H_CMP_DST", .cCmd "D" "!M" ""
      , .aCmd "__M2H_CMP_SRC", .cCmd "D" "D|M" ""
      , .aCmd "__M2H_CMP_DIFF", .cCmd "D" "D&M" ""
      , .aCmd "__M2H_CMP_TMP", .cCmd "M" "D" ""
      , .aCmd "__M2H_CMP_DST", .cCmd "D" "!M" ""
      , .aCmd "__M2H_CMP_SRC", .cCmd "D" "D&M" ""
      , .aCmd "__M2H_CMP_TMP", .cCmd "D" "D|M" "" ] := by decide
  have hnums :
      Has.isNumericValue "__M2H_CMP_SRC" = false ∧
      Has.isNumericValue "__M2H_CMP_DST" = false ∧
      Has.isNumericValue "__M2H_CMP_DIFF" = false ∧
      Has.isNumericValue "__M2H_CMP_TMP" = false := by decide
  have hasm : assembleEmittedBlock emitUnsignedCmpEval tbl = some
      [ (Instr.a aDst).encode, (Instr.c true .notY { d := true } .null).encode
      , (Instr.a aSrc).encode, (Instr.c true .xOrY { d := true } .null).encode
      , (Instr.a aDiff).encode, (Instr.c true .xAndY { d := true } .null).encode
      , (Instr.a aTmp).encode, (Instr.c false .x { m := true } .null).encode
      , (Instr.a aDst).encode, (Instr.c true .notY { d := true } .null).encode
      , (Instr.a aSrc).encode, (Instr.c true .xAndY { d := true } .null).encode
      , (Instr.a aTmp).encode, (Instr.c true .xOrY { d := true } .null).encode ] := by
    unfold assembleEmittedBlock Has.pass2 Has.pass2Instrs
    rw [hparse]
    simp [Has.pass2InstrGo, hnums, Has.encodeCInstr, Has.parseDest, Has.parseComp,
          Has.parseJump, hSrc, hDst, hDiff, hTmp]
  refine ⟨_, hasm, rfl, ?_⟩
  intro hload
  have ⟨hd, hram, hpc'⟩ := runVm_cmp_eval_14 fullRom basePc aDst aSrc aDiff aTmp st hDstNe hSrcNe hpc hload
  rw [hdiff_eq] at hd
  refine ⟨hd, ?_, ?_, hram, hpc'⟩
  · rw [hd]; exact cmp_jlo_formula_sound (st.ram aDst) (st.ram aSrc)
  · rw [hd]; exact cmp_jhs_formula_sound (st.ram aDst) (st.ram aSrc)

/-! ### 3. Whole-Toolchain End-to-End Bridge: `M2h.generateCrt0` $\to$ `Has` $\to$ `Hack.Vm` $\to$ `Unified.Machine` -/

/-- The constant `@16384` encodes to `(Instr.a 16384#15).encode` (`0x4000#16`)
    and satisfies the Unified processor's boot-detection contract `isHackEntryWord = true`. -/
theorem crt0_entry_word_boots_unified_hack :
    ∃ w0 : BitVec 16,
      Has.encodeA 16384 = some w0 ∧
      w0 = (Instr.a 16384#15).encode ∧
      Unified.isHackEntryWord w0 = true := by
  refine ⟨(Instr.a 16384#15).encode, by decide, rfl, by decide⟩

/-- **Generic `Has` $\to$ `Hack.Vm` $\to$ `Unified.Machine` Bridge (`has_vm_unified_chain`)**:
    For any Hack assembly program `lines : List String` that assembles via `Has.assembleLines`
    to `rom` and whose word at `PC = 0` satisfies `Unified.isHackEntryWord`, executing `rom`
    on `Unified.Machine` from reset state `{ cpu := {}, rvMem := mem0, hackRam := ram0 }`
    produces identical projected Hack registers and RAM to `Hack.Vm.runVm`. -/
theorem has_vm_unified_chain (lines : List String) (rom : Rom)
    (ram0 : Ram) (mem0 : Rv32i.Mem) (n : Nat)
    (hAsm : Has.assembleLines lines = some rom)
    (hEntry : Unified.isHackEntryWord (fetchRom rom 0#16) = true) :
    let m0 : Unified.Machine := { cpu := {}, rvMem := mem0, hackRam := ram0 }
    let uFinal := Unified.runMachine (Unified.embedHackRom rom) n m0
    let vFinal := runVm rom n { cpu := {}, ram := ram0 }
    Unified.projHackState uFinal.cpu = vFinal.cpu ∧
    uFinal.hackRam = vFinal.ram ∧
    uFinal.rvMem = mem0 :=
  vm_rom_runs_identically_on_unified rom ram0 mem0 n hEntry
    (Has.assembleLines_all_valid lines rom hAsm)

private theorem parseSourceLines_go_prefix (acc : List Command) (lines : List String) (out : List Command)
    (h : Has.parseSourceLines.go acc lines = some out) :
    ∃ tail, out = acc.reverse ++ tail := by
  induction lines generalizing acc with
  | nil =>
    simp only [parseSourceLines_go_nil, Option.some.injEq] at h
    exact ⟨[], by simpa using h.symm⟩
  | cons l ls ih =>
    simp only [parseSourceLines_go_cons] at h
    split at h
    · exact ih acc h
    · split at h
      · rename_i cmd _
        rcases ih (cmd :: acc) h with ⟨tail, hout⟩
        refine ⟨cmd :: tail, ?_⟩
        simpa [List.reverse_cons, List.append_assoc] using hout
      · cases h

/-- **`M2h` `crt0` Entry Boot Theorem (`crt0_program_entry_is_hack`)**:
    For ANY entry symbol `entry` and ANY body lines `body`, if `generateCrt0 16384 entry ++ body`
    assembles via `Has.assembleLines` to `rom`, then the first machine word `fetchRom rom 0#16`
    is guaranteed to be `(Instr.a 16384#15).encode` and satisfies `Unified.isHackEntryWord = true`. -/
theorem crt0_program_entry_is_hack (entry : String) (body : List String) (rom : Rom)
    (hAsm : Has.assembleLines (generateCrt0 16384 entry ++ body) = some rom) :
    fetchRom rom 0#16 = (Instr.a 16384#15).encode ∧
    Unified.isHackEntryWord (fetchRom rom 0#16) = true := by
  unfold Has.assembleLines Has.assembleToInstrs at hAsm
  cases hp : Has.parseSourceLines (generateCrt0 16384 entry ++ body) with
  | none => simp [hp] at hAsm
  | some cmds =>
    simp [hp] at hAsm
    cases h1 : Has.pass1 cmds with
    | none => simp [h1] at hAsm
    | some tbl =>
      simp [h1] at hAsm
      cases h2 : Has.pass2Instrs cmds tbl with
      | none => simp [h2] at hAsm
      | some instrs =>
        simp [h2] at hAsm
        subst hAsm
        -- First two lines of `generateCrt0 16384 entry ++ body` are comment then `"@16384"`
        have hclean0 : Has.cleanLine "// === Runtime Startup (crt0) ===" = "" := by decide
        have hemp0 : ("").isEmpty = true := by decide
        have hclean1 : Has.cleanLine "@16384" = "@16384" := by decide
        have hne16384 : ("@16384").isEmpty = false := by decide
        have hparse1 : Has.parseCleanCommand "@16384" = some (.aCmd "16384") := by decide
        unfold Has.parseSourceLines generateCrt0 at hp
        simp only [List.cons_append] at hp
        rw [parseSourceLines_go_cons] at hp
        dsimp only [] at hp
        rw [hclean0, hemp0] at hp
        simp only [↓reduceIte] at hp
        have h16384 : s!"@{16384}" = "@16384" := by decide
        rw [h16384, parseSourceLines_go_cons] at hp
        dsimp only [] at hp
        rw [hclean1, hne16384] at hp
        simp only [Bool.false_eq_true, ↓reduceIte, hparse1] at hp
        rcases parseSourceLines_go_prefix [.aCmd "16384"] _ cmds hp with ⟨restCmds, rfl⟩
        simp only [List.reverse_cons, List.reverse_nil, List.nil_append, List.singleton_append] at h2
        unfold Has.pass2Instrs at h2
        cases hg : Has.pass2InstrGo 16 tbl [] (.aCmd "16384" :: restCmds) with
        | none => simp [hg] at h2
        | some res =>
          rcases res with ⟨outInstrs, tbl', varAddr'⟩
          simp only [hg, Option.map_some, Option.some.injEq] at h2
          subst h2
          have hsound := Has.pass2_cmds_sound (.aCmd "16384" :: restCmds) tbl tbl' outInstrs varAddr' hg
          cases hsound with
          | aCmdNum _ val inst _ hdec henc _ =>
            have hval : val = 16384 := by
              have : Has.parseDecimalNat "16384" = some 16384 := by decide
              rw [this] at hdec; injection hdec with h; exact h.symm
            subst hval
            have hinst : inst = .a 16384#15 := by
              have : Has.encodeAInstr 16384 = some (.a 16384#15) := by decide
              rw [this] at henc; injection henc with h; exact h.symm
            subst hinst
            refine ⟨by simp [fetchRom, HackCpuFormal.Hack.fetchRom], ?_⟩
            simp [fetchRom, HackCpuFormal.Hack.fetchRom]
            decide
          | aCmdSym _ _ hnum _ _ =>
            have : Has.isNumericValue "16384" = true := by decide
            simp [this] at hnum

/-- **Top-Level `M2h.generateCrt0` $\to$ `Has` $\to$ `Hack.Vm` $\to$ `Unified.Machine` Theorem**:
    For ANY program prefixed with `M2h.generateCrt0 16384 entry` that assembles via
    `Has.assembleLines` to `rom` (with NO manual `hEntry` assumption required!), executing `rom`
    for `n` cycles on `Unified.Machine` from reset state `{ cpu := {}, rvMem := mem0, hackRam := ram0 }`
    matches `Hack.Vm.runVm` identically on all projected Hack registers and Data RAM. -/
theorem m2h_crt0_has_vm_unified_chain (entry : String) (body : List String) (rom : Rom)
    (ram0 : Ram) (mem0 : Rv32i.Mem) (n : Nat)
    (hAsm : Has.assembleLines (generateCrt0 16384 entry ++ body) = some rom) :
    let m0 : Unified.Machine := { cpu := {}, rvMem := mem0, hackRam := ram0 }
    let uFinal := Unified.runMachine (Unified.embedHackRom rom) n m0
    let vFinal := runVm rom n { cpu := {}, ram := ram0 }
    Unified.projHackState uFinal.cpu = vFinal.cpu ∧
    uFinal.hackRam = vFinal.ram ∧
    uFinal.rvMem = mem0 :=
  has_vm_unified_chain (generateCrt0 16384 entry ++ body) rom ram0 mem0 n hAsm
    (crt0_program_entry_is_hack entry body rom hAsm).2

end HackToolsFormal.M2h
