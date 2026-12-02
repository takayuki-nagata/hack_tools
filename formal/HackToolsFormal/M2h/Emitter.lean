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
    with full 16-bit immediate range support (`[-32768, 65535]`) and `.b` byte masking. -/
def emitLoadOperand (op : Operand) (width : OpWidth := .word) : List String :=
  match op.opType with
  | .register =>
    let sym := regToHackSymbol op.value
    [s!"@{sym}", "D=M"] ++ maskByteLines width
  | .immediate =>
    let valStr := trimAscii op.value
    match parseSignedInt valStr with
    | some n =>
      let w := width.mask (BitVec.ofInt 16 n)
      emitImm16 w
    | none =>
      match parseSymOffset valStr with
      | some (baseSym, isAdd, off) =>
        let opLine := if isAdd then "D=D+A" else "D=D-A"
        [s!"@{baseSym}", "D=A", s!"@{off}", opLine] ++ maskByteLines width
      | none =>
        let sym := sanitizeSymbol valStr
        [s!"@{sym}", "D=A"] ++ maskByteLines width
  | .indirect =>
    let sym := regToHackSymbol op.value
    [s!"@{sym}", "A=M", "D=M"] ++ maskByteLines width
  | .indirectAutoinc =>
    let sym := regToHackSymbol op.value
    match width with
    | .byte => [s!"@{sym}", "A=M", "D=M", s!"@{sym}", "M=M+1", "@255", "D=D&A"]
    | .word => [s!"@{sym}", "A=M", "D=M", s!"@{sym}", "M=M+1", s!"@{sym}", "M=M+1"]
  | .indexed =>
    let sym := regToHackSymbol (op.reg.getD "r0")
    if op.value == "0" then
      [s!"@{sym}", "A=M", "D=M"] ++ maskByteLines width
    else
      let loadOffset :=
        match parseSignedInt op.value with
        | some n => emitImm16 (BitVec.ofInt 16 n)
        | none => [s!"@{sanitizeSymbol op.value}", "D=A"]
      loadOffset ++ [s!"@{sym}", "A=D+M", "D=M"] ++ maskByteLines width
  | .absolute =>
    let valStr := trimAscii op.value
    match parseSymOffset valStr with
    | some (baseSym, isAdd, off) =>
      let addrLine := if isAdd then "A=D+A" else "A=D-A"
      [s!"@{baseSym}", "D=A", s!"@{off}", addrLine, "D=M"] ++ maskByteLines width
    | none =>
      let sym := sanitizeSymbol valStr
      [s!"@{sym}", "D=M"] ++ maskByteLines width

/-- Pure specification of `HackEmitter.emit_store_operand` (`m2h/src/m2h/emitter.py`). -/
def emitStoreOperand (op : Operand) : Option (List String) :=
  match op.opType with
  | .register =>
    let sym := regToHackSymbol op.value
    some [s!"@{sym}", "M=D"]
  | .indirect =>
    let sym := regToHackSymbol op.value
    some [s!"@{sym}", "A=M", "M=D"]
  | .indexed =>
    let sym := regToHackSymbol (op.reg.getD "r0")
    if op.value == "0" then
      some [s!"@{sym}", "A=M", "M=D"]
    else
      let loadOffset :=
        match parseSignedInt op.value with
        | some n => emitImm16 (BitVec.ofInt 16 n)
        | none => [s!"@{sanitizeSymbol op.value}", "D=A"]
      some (["@__M2H_TMP_VAL", "M=D"] ++ loadOffset ++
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
    let st ← emitStoreOperand dst
    return (emitLoadOperand src width ++ st, callCounter)
  | "add", [src, dst] => do
    if width == .word && src.opType == .immediate && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      if src.value == "1" then return ([s!"@{sym}", "M=M+1"], callCounter)
      if src.value == "-1" then return ([s!"@{sym}", "M=M-1"], callCounter)
    let ld := emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D+M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst width ++
              ["@__M2H_TMP_VAL", "D=D+M"] ++ maskByteLines width ++ st, callCounter)
  | "sub", [src, dst] => do
    if width == .word && src.opType == .immediate && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      if src.value == "1" then return ([s!"@{sym}", "M=M-1"], callCounter)
      if src.value == "-1" then return ([s!"@{sym}", "M=M+1"], callCounter)
    let ld := emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=M-D"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst width ++
              ["@__M2H_TMP_VAL", "D=D-M"] ++ maskByteLines width ++ st, callCounter)
  | "and", [src, dst] => do
    let ld := emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D&M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst width ++
              ["@__M2H_TMP_VAL", "D=D&M"] ++ maskByteLines width ++ st, callCounter)
  | "bis", [src, dst] => do
    let ld := emitLoadOperand src width
    if width == .word && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D|M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst width ++
              ["@__M2H_TMP_VAL", "D=D|M"] ++ maskByteLines width ++ st, callCounter)
  | "bic", [src, dst] => do
    let ld := emitLoadOperand src width ++ ["D=!D"]
    if width == .word && dst.opType == .register then
      let sym := regToHackSymbol dst.value
      return (ld ++ [s!"@{sym}", "M=D&M"], callCounter)
    else
      let st ← emitStoreOperand dst
      return (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst width ++
              ["@__M2H_TMP_VAL", "D=D&M"] ++ maskByteLines width ++ st, callCounter)
  | "xor", [src, dst] => do
    let st ← emitStoreOperand dst
    return (emitLoadOperand src width ++ ["@__M2H_TMP_A", "M=D"] ++
            emitLoadOperand dst width ++ ["@__M2H_TMP_B", "M=D"] ++
            ["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D|M", "@__M2H_TMP_OR", "M=D"] ++
            ["@__M2H_TMP_A", "D=M", "@__M2H_TMP_B", "D=D&M", "D=!D"] ++
            ["@__M2H_TMP_OR", "D=D&M"] ++ maskByteLines width ++ st, callCounter)
  | "clr", [dst] => do
    let st ← emitStoreOperand dst
    return (["@0", "D=A"] ++ st, callCounter)
  | "inc", [dst] => do
    if width == .word && dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=M+1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["D=D+1"] ++ maskByteLines width ++ st, callCounter)
  | "incd", [dst] => do
    if width == .word && dst.opType == .register then
      let s := regToHackSymbol dst.value
      return ([s!"@{s}", "M=M+1", s!"@{s}", "M=M+1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["D=D+1", "D=D+1"] ++ maskByteLines width ++ st, callCounter)
  | "dec", [dst] => do
    if width == .word && dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=M-1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["D=D-1"] ++ maskByteLines width ++ st, callCounter)
  | "decd", [dst] => do
    if width == .word && dst.opType == .register then
      let s := regToHackSymbol dst.value
      return ([s!"@{s}", "M=M-1", s!"@{s}", "M=M-1"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["D=D-1", "D=D-1"] ++ maskByteLines width ++ st, callCounter)
  | "inv", [dst] => do
    if width == .word && dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=!M"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["D=!D"] ++ maskByteLines width ++ st, callCounter)
  | "neg", [dst] => do
    if width == .word && dst.opType == .register then
      return ([s!"@{regToHackSymbol dst.value}", "M=-M"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["D=-D"] ++ maskByteLines width ++ st, callCounter)
  | "tst", [dst] =>
    some (emitLoadOperand dst width ++
      [ "@__M2H_CMP_DST", "M=D"
      , "@__M2H_CMP_DIFF", "M=D"
      , "@__M2H_CMP_SRC", "M=0"
      , "@__M2H_CMP_DIFF", "D=M" ], callCounter)
  | "cmp", [src, dst] =>
    some (emitLoadOperand src width ++ ["@__M2H_CMP_SRC", "M=D"] ++
          emitLoadOperand dst width ++
          ["@__M2H_CMP_DST", "M=D", "@__M2H_CMP_SRC", "D=D-M", "@__M2H_CMP_DIFF", "M=D"],
          callCounter)
  | "bit", [src, dst] =>
    let ld := emitLoadOperand src width
    if width == .word && dst.opType == .register then
      some (ld ++ [s!"@{regToHackSymbol dst.value}", "D=D&M"], callCounter)
    else
      some (ld ++ ["@__M2H_TMP_VAL", "M=D"] ++ emitLoadOperand dst width ++ ["@__M2H_TMP_VAL", "D=D&M"], callCounter)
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
  | "push", [src] =>
    some (emitLoadOperand src width ++ ["@SP", "M=M-1", "M=M-1", "A=M", "M=D"], callCounter)
  | "pop", [dst] => do
    let st ← emitStoreOperand dst
    return (["@SP", "A=M", "D=M", "@SP", "M=M+1", "M=M+1"] ++ maskByteLines width ++ st, callCounter)
  | "call", [tgt] =>
    let nextCnt := callCounter + 1
    let retLbl := s!"__RET_LBL_{nextCnt}"
    let pushRet := [s!"@{retLbl}", "D=A", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"]
    match tgt.opType with
    | .register =>
      let sym := regToHackSymbol tgt.value
      some (pushRet ++ [s!"@{sym}", "A=M", "0;JMP", s!"({retLbl})"], nextCnt)
    | .immediate | .absolute =>
      let fnSym := sanitizeSymbol tgt.value
      some (pushRet ++ [s!"@{fnSym}", "0;JMP", s!"({retLbl})"], nextCnt)
    | _ =>
      some (pushRet ++ emitLoadOperand tgt .word ++ ["A=D", "0;JMP", s!"({retLbl})"], nextCnt)
  | "ret", [] =>
    some (["@SP", "A=M", "D=M", "@SP", "M=M+1", "M=M+1", "A=D", "0;JMP"], callCounter)
  | "rla", [dst] => do
    if width == .word && dst.opType == .register then
      let s := regToHackSymbol dst.value
      return ([s!"@{s}", "D=M", s!"@{s}", "M=D+M"], callCounter)
    let st ← emitStoreOperand dst
    return (emitLoadOperand dst width ++ ["@__M2H_TMP_VAL", "M=D", "D=D+M"] ++
            maskByteLines width ++ st, callCounter)
  | "rra", [dst] => do
    let st ← emitStoreOperand dst
    let nextCnt := callCounter + 1
    let retLbl := s!"__RET_LBL_{nextCnt}"
    let helperSym := match width with | .byte => "__m2h_rra_b" | .word => "__m2h_rra"
    return (emitLoadOperand dst width ++
            [ "@__M2H_LIB_IN", "M=D"
            , s!"@{retLbl}", "D=A", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"
            , s!"@{helperSym}", "0;JMP", s!"({retLbl})"
            , "@__M2H_LIB_RES", "D=M" ] ++ maskByteLines width ++ st, nextCnt)
  | "br", [tgt] =>
    match tgt.opType with
    | .register =>
      let sym := regToHackSymbol tgt.value
      some ([s!"@{sym}", "A=M", "0;JMP"], callCounter)
    | .immediate | .absolute =>
      let sym := sanitizeSymbol tgt.value
      some ([s!"@{sym}", "0;JMP"], callCounter)
    | _ =>
      some (emitLoadOperand tgt .word ++ ["A=D", "0;JMP"], callCounter)
  | "nop", [] =>
    some (["// nop"], callCounter)
  | _, _ => none

/-- Emit a 1-bit logical right shift (`rrc` immediately preceded by `clrc`). -/
def emitRrcLogical (dst : Operand) (callCounter : Nat := 0)
    (width : OpWidth := .word) : Option (List String × Nat) := do
  let st ← emitStoreOperand dst
  let nextCnt := callCounter + 1
  let retLbl := s!"__RET_LBL_{nextCnt}"
  return (emitLoadOperand dst width ++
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
    (w.msb = false → (0#1 ++ (w.truncate 15)) = w) ∧
    (~~~(0#1 ++ (32767#15)) = 0x8000#16) ∧
    (w.msb = true → w ≠ 0x8000#16 → (-w).msb = false ∧ -(0#1 ++ ((-w).truncate 15)) = w) := by
  refine ⟨by intro h; bv_decide, by bv_decide, ?_⟩
  intro h1 h2
  refine ⟨by bv_decide, by bv_decide⟩

/-! ### 2. End-to-End Semantics Preservation: `M2h.emitInstr` $\to$ `Has` $\to$ `Hack.Vm` -/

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
theorem emitLoadOperand_reg_word (r : Reg) :
    emitLoadOperand r.toOperand .word = ["@" ++ r.hackSym, "D=M"] := by
  cases r <;> rfl

@[simp]
theorem emitStoreOperand_reg (r : Reg) :
    emitStoreOperand r.toOperand = some ["@" ++ r.hackSym, "M=D"] := by
  cases r <;> rfl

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
    Has.cleanLine "@SP" = "@SP" ∧
    Has.parseCleanCommand "@SP" = some (.aCmd "SP") := by
  decide

/-- Assembling `M2h.emitInstr "mov" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` and produces the exact 4-instruction sequence
    `[@src, D=M, @dst, M=D]`. -/
theorem emit_and_assemble_mov_reg_reg (src dst : Reg) :
    ∃ lines rom,
      emitInstr "mov" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c false .x { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D"], _, ?_, ?_, rfl⟩
  · cases src <;> cases dst <;> rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "add" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` and produces `[@src, D=M, @dst, M=D+M]`. -/
theorem emit_and_assemble_add_reg_reg (src dst : Reg) :
    ∃ lines rom,
      emitInstr "add" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .xPlusY { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D+M"], _, ?_, ?_, rfl⟩
  · cases src <;> cases dst <;> rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "sub" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` and produces `[@src, D=M, @dst, M=M-D]`. -/
theorem emit_and_assemble_sub_reg_reg (src dst : Reg) :
    ∃ lines rom,
      emitInstr "sub" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .yMinusX { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=M-D"], _, ?_, ?_, rfl⟩
  · cases src <;> cases dst <;> rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "and" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` and produces `[@src, D=M, @dst, M=D&M]`. -/
theorem emit_and_assemble_and_reg_reg (src dst : Reg) :
    ∃ lines rom,
      emitInstr "and" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .xAndY { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D&M"], _, ?_, ?_, rfl⟩
  · cases src <;> cases dst <;> rfl
  · unfold assembleEmittedBlock Has.parseSourceLines Has.pass2 Has.pass2Instrs
    simp [Has.pass2InstrGo, Has.encodeCInstr, Has.parseDest, Has.parseComp, Has.parseJump]

/-- Assembling `M2h.emitInstr "bis" [src.toOperand, dst.toOperand]` via `Has`
    succeeds for all `src, dst : Reg` and produces `[@src, D=M, @dst, M=D|M]`. -/
theorem emit_and_assemble_bis_reg_reg (src dst : Reg) :
    ∃ lines rom,
      emitInstr "bis" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some rom ∧
      rom = [ (Instr.a src.ramAddr).encode
            , (Instr.c true .y { d := true } .null).encode
            , (Instr.a dst.ramAddr).encode
            , (Instr.c true .xOrY { m := true } .null).encode ] := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@" ++ dst.hackSym, "M=D|M"], _, ?_, ?_, rfl⟩
  · cases src <;> cases dst <;> rfl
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
    For any registers `src, dst : Reg`, any ROM `fullRom`, and any relocatable offset `basePc`,
    when the assembly output of `M2h.emitInstr "mov" [src.toOperand, dst.toOperand]` is assembled
    by `Has` (`assembleEmittedBlock`) and loaded at `basePc`, executing 4 cycles on `Hack.Vm`
    computes `BinAluOp.mov.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr)` into `RAM[dst]`,
    preserves all other RAM addresses, and advances `PC` to `basePc + 4`. -/
theorem emit_mov_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ lines code,
      emitInstr "mov" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        st'.ram dst.ramAddr = BinAluOp.mov.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_mov_reg_reg src dst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr false .x st hpc hload
  simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun

/-- **End-to-End Semantics Preservation for `add r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_add_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ lines code,
      emitInstr "add" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        st'.ram dst.ramAddr = BinAluOp.add.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_add_reg_reg src dst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .xPlusY st hpc hload
  simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun

/-- **End-to-End Semantics Preservation for `sub r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_sub_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ lines code,
      emitInstr "sub" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        st'.ram dst.ramAddr = BinAluOp.sub.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_sub_reg_reg src dst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .yMinusX st hpc hload
  simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun

/-- **End-to-End Semantics Preservation for `and r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_and_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ lines code,
      emitInstr "and" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        st'.ram dst.ramAddr = BinAluOp.and_.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_and_reg_reg src dst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .xAndY st hpc hload
  simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun

/-- **End-to-End Semantics Preservation for `bis r_src, r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `M2h.Runtime`)**: -/
theorem emit_bis_reg_reg_preserves_semantics (src dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ lines code,
      emitInstr "bis" [src.toOperand, dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        st'.ram dst.ramAddr = BinAluOp.bis.eval .word (st.ram src.ramAddr) (st.ram dst.ramAddr) ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_bis_reg_reg src dst with ⟨lines, code, hem, hasm, rfl⟩
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc src.ramAddr dst.ramAddr true .xOrY st hpc hload
  simpa [BinAluOp.eval, OpWidth.mask, Comp.eval] using hrun

/-- **End-to-End Semantics Preservation for `rla r_dst` (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `dst <<< 1`)**: -/
theorem emit_rla_reg_preserves_semantics (dst : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc) :
    ∃ lines code,
      emitInstr "rla" [dst.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 4 st
        st'.ram dst.ramAddr = (st.ram dst.ramAddr) <<< 1 ∧
        (∀ a, a ≠ dst.ramAddr → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 4)) := by
  rcases emit_and_assemble_add_reg_reg dst dst with ⟨lines, code, hadd, hasm, rfl⟩
  have hem : emitInstr "rla" [dst.toOperand] 0 .word = some (lines, 0) := by
    cases dst <;> exact hadd
  refine ⟨lines, _, hem, hasm, ?_⟩
  intro hload
  have hrun := runVm_relocatable_reg_op fullRom basePc dst.ramAddr dst.ramAddr true .xPlusY st hpc hload
  simp only [Comp.eval, ↓reduceIte, m2h_rla_equiv] at hrun
  exact hrun

/-- **End-to-End Stack `push` Semantics Preservation (`M2h.Emitter` $\to$ `Has` $\to$ `Hack.Vm` = `execPush`)**:
    Assembling `emitInstr "push" [src.toOperand]` via `Has` produces 7 Hack instructions
    `[@src, D=M, @SP, M=M-1, M=M-1, A=M, M=D]` which decrement `RAM[SP]` (`RAM[0]`) by `2`,
    store `RAM[src]` at `RAM[(SP - 2)[14:0]]`, preserve all other RAM addresses (frame condition),
    and agree with `M2h.Runtime.execPush` for any matching `M2h.State`. -/
theorem emit_push_reg_preserves_semantics (src : Reg) (fullRom : Rom) (basePc : Nat)
    (st : VmState) (m2hSt : State)
    (hpc : st.cpu.pcReg = BitVec.ofNat 16 basePc)
    (hsp_match : m2hSt.readReg .r1 = st.ram 0#15)
    (hsrc_match : m2hSt.readReg src = st.ram src.ramAddr)
    (hmem_match : ∀ a, a ≠ 0#15 → m2hSt.mem a = st.ram a)
    (hsp_ne0 : ((st.ram 0#15) - 2#16).truncate 15 ≠ 0#15) :
    ∃ lines code,
      emitInstr "push" [src.toOperand] 0 .word = some (lines, 0) ∧
      assembleEmittedBlock lines = some code ∧
      (RomLoadedAt fullRom basePc code →
        let st' := runVm fullRom 7 st
        let m2hSt' := execPush m2hSt (m2hSt.readReg src)
        let newSp := st.ram 0#15 - 2#16
        st'.ram 0#15 = m2hSt'.readReg .r1 ∧
        st'.ram (newSp.truncate 15) = st.ram src.ramAddr ∧
        (∀ a, a ≠ 0#15 → st'.ram a = m2hSt'.mem a) ∧
        (∀ a, a ≠ 0#15 → a ≠ newSp.truncate 15 → st'.ram a = st.ram a) ∧
        st'.cpu.pcReg = BitVec.ofNat 16 (basePc + 7)) := by
  refine ⟨["@" ++ src.hackSym, "D=M", "@SP", "M=M-1", "M=M-1", "A=M", "M=D"],
          [ (Instr.a src.ramAddr).encode
          , (Instr.c true .y { d := true } .null).encode
          , (Instr.a 0#15).encode
          , (Instr.c true .yMinusOne { m := true } .null).encode
          , (Instr.c true .yMinusOne { m := true } .null).encode
          , (Instr.c true .y { a := true } .null).encode
          , (Instr.c false .x { m := true } .null).encode ],
          ?_, ?_, ?_⟩
  · cases src <;> rfl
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
    change s7.ram 0#15 = (execPush m2hSt (m2hSt.readReg src)).readReg .r1 ∧
           s7.ram ((st.ram 0#15 - 2#16).truncate 15) = st.ram src.ramAddr ∧
           (∀ a, a ≠ 0#15 → s7.ram a = (execPush m2hSt (m2hSt.readReg src)).mem a) ∧
           (∀ a, a ≠ 0#15 → a ≠ (st.ram 0#15 - 2#16).truncate 15 → s7.ram a = st.ram a) ∧
           s7.cpu.pcReg = BitVec.ofNat 16 (basePc + 7)
    rw [hs6]
    dsimp only []
    refine ⟨?_, updateRam_eq _ _ _, ?_, ?_, by simp [Nat.add_assoc]⟩
    · rw [updateRam_ne _ _ 0#15 _ (Ne.symm hsp_ne0), updateRam_eq]
      simp only [execPush, State.readReg, State.writeReg, ↓reduceIte]
      exact congrArg (· - 2#16) hsp_match.symm
    · intro a ha0
      simp only [execPush, State.writeReg, hsp_match, hsrc_match]
      by_cases hasp : a = (st.ram 0#15 - 2#16).truncate 15
      · subst hasp
        rw [updateRam_eq, updateRam_eq]
      · rw [updateRam_ne _ _ a _ hasp, updateRam_ne _ _ a _ ha0, updateRam_ne _ _ a _ ha0,
            updateRam_ne _ _ a _ hasp]
        exact (hmem_match a ha0).symm
    · intro a ha0 hasp
      rw [updateRam_ne _ _ a _ hasp, updateRam_ne _ _ a _ ha0, updateRam_ne _ _ a _ ha0]

/-! ### 3. Whole-Toolchain End-to-End Bridge: `M2h` $\to$ `Has` $\to$ `Hack.Vm` $\to$ `Unified.Machine` -/

/-- Any Hack assembly program starting with `generateCrt0 16384 entry` has `@16384` as its
    first instruction command, which encodes to `(Instr.a 16384#15).encode` (`0x4000#16`)
    and satisfies the Unified processor's boot-detection contract `isHackEntryWord = true`. -/
theorem crt0_entry_word_boots_unified_hack :
    ∃ w0 : BitVec 16,
      Has.encodeA 16384 = some w0 ∧
      w0 = (Instr.a 16384#15).encode ∧
      Unified.isHackEntryWord w0 = true := by
  refine ⟨(Instr.a 16384#15).encode, by decide, rfl, by decide⟩

/-- **Top-Level End-to-End Toolchain-to-Unified-CPU Theorem (`m2h_has_vm_unified_chain`)**:
    For any Hack assembly program `lines : List String` (such as `M2h.emitProgram` output)
    that assembles via `Has.assembleLines lines = some rom` and whose entry instruction at
    `PC = 0` satisfies `Unified.isHackEntryWord (fetchRom rom 0#16) = true` (as guaranteed by
    `generateCrt0 16384`), executing `rom` for any number of cycles `n : Nat` on the dual-ISA
    32-bit `Unified.Machine` (`rtl/unified/unified_cpu.vhd` canonical specification) produces
    the **exact same** projected CPU registers (`A`, `D`, `PC`) and the **exact same**
    $2^{15}$-word Data `RAM` as `Hack.Vm.runVm rom n`, while leaving 32-bit `rvMem` untouched! -/
theorem m2h_has_vm_unified_chain (lines : List String) (rom : Rom)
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

end HackToolsFormal.M2h
