import HackCpuFormal.Common.Prng
import HackToolsFormal.Has.Code
import HackToolsFormal.Has.Parser
import HackToolsFormal.Has.Assembler
import HackToolsFormal.M2h.Parser
import HackToolsFormal.M2h.Emitter
import HackToolsFormal.M2h.Runtime

namespace HackToolsFormal.Vectors

open HackCpuFormal.Common
open HackToolsFormal.Has
open HackToolsFormal.M2h

private def hex2 (n : Nat) : String :=
  bvToHex (BitVec.ofNat 8 n)

private def hex4 (w : BitVec 16) : String :=
  bvToHex w

/-! ### 1. `has` Code Encoder Vectors (`has_code.vec`) -/

def genHasCodeVectors : Except String (List String) := do
  let mut out : List String := []
  let invalidDests := ["DM", "DA", "MA", "MDA", "X", "INVALID", "a", "m"]
  for d in allValidDests ++ invalidDests do
    let b := match codeDest d with | some v => v.toNat | none => 0xFF
    out := out ++ [s!"DEST\t{d}\t{hex2 b}"]

  let invalidComps := ["", "A+D", "M+D", "D+D", "1+D", "2", "0+1", "INVALID", "d", "a"]
  for c in allValidComps ++ invalidComps do
    let b := match codeComp c with | some v => v.toNat | none => 0xFF
    out := out ++ [s!"COMP\t{c}\t{hex2 b}"]

  let invalidJumps := ["JNZ", "JZ", "J", "jmp", "JINVALID", "JE"]
  for j in allValidJumps ++ invalidJumps do
    let b := match codeJump j with | some v => v.toNat | none => 0xFF
    out := out ++ [s!"JUMP\t{j}\t{hex2 b}"]

  -- Exhaustive 8 * 28 * 8 = 1792 valid CODE_COMPOSE combinations
  for dStr in allValidDests do
    for cStr in allValidComps do
      for jStr in allValidJumps do
        match codeDest dStr, codeComp cStr, codeJump jStr with
        | some d, some c, some j =>
          let w := codeCompose d c j
          out := out ++ [s!"COMPOSE\t{hex2 d.toNat}\t{hex2 c.toNat}\t{hex2 j.toNat}\t{hex4 w}"]
        | _, _, _ =>
          throw s!"genHasCodeVectors: unexpected none for ({dStr}, {cStr}, {jStr})"
  out := out ++
    [ s!"COUNT\tDEST\t{(allValidDests ++ invalidDests).length}"
    , s!"COUNT\tCOMP\t{(allValidComps ++ invalidComps).length}"
    , s!"COUNT\tJUMP\t{(allValidJumps ++ invalidJumps).length}"
    , s!"COUNT\tCOMPOSE\t{allValidDests.length * allValidComps.length * allValidJumps.length}" ]
  return out

/-! ### 2. `has` 2-Pass Assembler & Formatter Vectors (`has_assembler.vec`) -/

private def mkAsmCase (name : String) (lines : List String) : List String :=
  match assembleLines lines with
  | none =>
    [s!"CASE|{name}|ERR"] ++
    lines.map (fun l => s!"ASM|{l}") ++
    ["END"]
  | some words =>
    [s!"CASE|{name}|OK"] ++
    lines.map (fun l => s!"ASM|{l}") ++
    words.map (fun w =>
      let (hi, lo) := formatRawWord w
      s!"WORD|{formatHackWord w}|{hex2 hi.toNat}{hex2 lo.toNat}|{formatCoeWord w}") ++
    ["END"]

private def genRandomProgram (seed : UInt32) (numLines : Nat) : List String := Id.run do
  let mut g := Prng.init seed
  let mut lines : List String := ["(ENTRY)"]
  let syms := ["SP", "LCL", "ARG", "THIS", "THAT", "R0", "R5", "R12", "R15", "SCREEN", "KBD",
               "v_alpha", "v_beta", "v_gamma", "ENTRY", "LOOP_END"]
  for i in List.range numLines do
    let (kind, g1) := g.nextNat 5
    g := g1
    if kind == 0 then
      let (imm, g2) := g.nextNat 32768
      g := g2
      lines := lines ++ [s!"  @{imm}  // const {i}"]
    else if kind == 1 then
      let (idx, g2) := g.nextNat syms.length
      g := g2
      let sym := syms[idx]?.getD "R0"
      lines := lines ++ [s!"@{sym}"]
    else if kind == 2 then
      let (dIdx, g2) := g.nextNat allValidDests.length
      let (cIdx, g3) := g2.nextNat allValidComps.length
      let (jIdx, g4) := g3.nextNat allValidJumps.length
      g := g4
      let d := allValidDests[dIdx]?.getD ""
      let c := allValidComps[cIdx]?.getD "0"
      let j := allValidJumps[jIdx]?.getD ""
      let dPart := if d.isEmpty then "" else s!"{d}="
      let jPart := if j.isEmpty then "" else s!";{j}"
      lines := lines ++ [s!"  {dPart}{c}{jPart}"]
    else if kind == 3 then
      lines := lines ++ [s!"(LBL_{i})"]
    else
      lines := lines ++ ["   // blank comment line", ""]
  lines := lines ++ ["(LOOP_END)", "@LOOP_END", "0;JMP"]
  return lines

def genHasAssemblerVectors : List String :=
  let varOverflowLines : List String :=
    (List.range 16369).map (fun i => s!"@v_{i}")
  let romOverflowLines : List String :=
    (List.range 32769).map (fun _ => "@0")
  let cases : List (String × List String) :=
    [ ("predefined_symbols",
        ["@SP", "@LCL", "@ARG", "@THIS", "@THAT",
         "@R0", "@R1", "@R7", "@R15", "@SCREEN", "@KBD"])
    , ("numeric_boundaries",
        ["@0", "@1", "@16", "@255", "@16384", "@24576", "@32767"])
    , ("labels_and_variables",
        ["// Forward & backward labels",
         "@END", "0;JMP",
         "(START)", "@var_a", "M=1", "@var_b", "M=D+1", "@var_a", "D=M",
         "(MID1)", "(MID2)", "@START", "D;JGT",
         "(END)", "@var_c", "M=0"])
    , ("comments_and_whitespace",
        ["   // leading comment",
         "   @ 42 // inline comment",
         "\t D = A + 1 ; JGE // spaces inside C-instr",
         "  (  MY_LBL  )  ",
         "  @MY_LBL"])
    , ("prng_prog_1", genRandomProgram 0x13572468 40)
    , ("prng_prog_2", genRandomProgram 0x9ABCDEF1 60)
    , ("err_const_oob", ["@32768"])
    , ("err_negative_const", ["@-1"])
    , ("err_empty_a", ["@"])
    , ("err_empty_label", ["()"])
    , ("err_unclosed_label", ["(UNCLOSED"])
    , ("err_digit_label", ["(1BAD)"])
    , ("err_digit_symbol", ["@1BAD"])
    , ("err_bad_comp", ["D=D+D"])
    , ("err_bad_dest", ["DM=0"])
    , ("err_bad_jump", ["0;JNZ"])
    , ("err_missing_comp", ["D="])
    , ("err_label_trailing", ["(LOOP)extra"])
    , ("err_duplicate_label", ["(DUP)", "@0", "(DUP)"])
    , ("err_redefine_predefined", ["(SP)", "@0"])
    , ("err_var_overflow_screen", varOverflowLines)
    , ("err_rom_overflow_32768", romOverflowLines) ]
  (cases.map (fun (n, ls) => mkAsmCase n ls)).flatten ++ [s!"COUNT|CASE|{cases.length}"]

/-! ### 3. `m2h` Parser Vectors (`m2h_parser.vec`) -/

def genM2hParserVectors : List String := Id.run do
  let mut out : List String := []
  let regs := ["r0", "r1", "r2", "r3", "r4", "r12", "r15", "sp", "SP", "pc", "PC", "sr", "cg",
               "r16", "foo", "  r10  "]
  for r in regs do
    let norm := normalizeRegisterName r
    let isR := isRegister r
    let hsym := if isR then (regToHackSymbol norm).getD "ERR" else "-"
    out := out ++ [s!"REG|{r}|{norm}|{boolToBit isR}|{hsym}"]

  let syms := ["", ".L2", ".LC0", "main", "__mspabi_mpyi", "_foo_bar"]
  for s in syms do
    out := out ++ [s!"SYM|{s}|{sanitizeSymbol s}"]

  let imms := ["0", "42", "-1", "-32768", "0x8000", "0xFFFF", "(-1)", "llo(-1)", "%lo(foo)", "hlo(123)", "%hi(bar)", "((7))"]
  for im in imms do
    out := out ++ [s!"IMM|{im}|{normalizeImmediateExpr im}"]

  let ops :=
    [ "r4", "sp", "SP", "r12", "r15"
    , "#0", "#1", "#-1", "#-32768", "#0x8000", "#42", "#llo(-1)", "#%lo(main)"
    , "@r4", "@sp", "@r12+", "@sp+"
    , "0(r1)", "4(sp)", "-2(r4)", "arr(r5)"
    , "&g_var", "my_symbol"
    , "", "@badreg", "@badreg+", "4(badreg)" ]
  for opStr in ops do
    match parseOperand opStr with
    | some op =>
      out := out ++ [s!"OP|{opStr}|OK|{op.opType.toTag}|{op.value}|{op.reg.getD ""}"]
    | none =>
      out := out ++ [s!"OP|{opStr}|ERR"]

  let lineCases :=
    [ "   ; comment only"
    , "main:"
    , "\t.text"
    , "\tmov.w\t#42, r12"
    , "\tmov.b\t@r5+, r12"
    , "\tadd.b\t#1, r12"
    , ".L2:\tadd.w\t#1, r12"
    , "\tret" ]
  for rawLine in lineCases do
    match parseLine rawLine with
    | none =>
      out := out ++ [s!"LINE|{rawLine}|ERR"]
    | some none =>
      out := out ++ [s!"LINE|{rawLine}|NONE"]
    | some (some stmt) =>
      let lbl := stmt.label.getD ""
      let mn := stmt.mnemonic.getD ""
      let wTag := match stmt.width with | .word => "W" | .byte => "B"
      let opTags := String.intercalate "," (stmt.operands.map (fun o => s!"{o.opType.toTag}:{o.value}"))
      out := out ++ [s!"LINE|{rawLine}|OK|{lbl}|{mn}|{wTag}|{opTags}"]
  out := out ++
    [ s!"COUNT|REG|{regs.length}"
    , s!"COUNT|SYM|{syms.length}"
    , s!"COUNT|IMM|{imms.length}"
    , s!"COUNT|OP|{ops.length}"
    , s!"COUNT|LINE|{lineCases.length}" ]
  return out

/-! ### 4. `m2h` Emitter Vectors (`m2h_emitter.vec`) -/

private def joinLines (ls : List String) : String :=
  String.intercalate "\\n" ls

def genM2hEmitterVectors : Except String (List String) := do
  let mut out : List String := []

  let loadOps : List (Operand × Bool) :=
    [ ({ opType := .register, value := "r4" }, false)
    , ({ opType := .register, value := "r1" }, false)
    , ({ opType := .immediate, value := "0" }, false)
    , ({ opType := .immediate, value := "1" }, false)
    , ({ opType := .immediate, value := "-1" }, false)
    , ({ opType := .immediate, value := "-5" }, false)
    , ({ opType := .immediate, value := "-32768" }, false)
    , ({ opType := .immediate, value := "0x8000" }, false)
    , ({ opType := .immediate, value := "0xFF00" }, false)
    , ({ opType := .immediate, value := "42" }, false)
    , ({ opType := .immediate, value := ".L1" }, false)
    , ({ opType := .indirect, value := "r5" }, false)
    , ({ opType := .indirectAutoinc, value := "r5" }, false)
    , ({ opType := .indirectAutoinc, value := "r5" }, true)
    , ({ opType := .indexed, value := "0", reg := some "r1" }, false)
    , ({ opType := .indexed, value := "4", reg := some "r1" }, false)
    , ({ opType := .indexed, value := "-1", reg := some "r4" }, false)
    , ({ opType := .indexed, value := "-4", reg := some "r4" }, false)
    , ({ opType := .indexed, value := "-32768", reg := some "r4" }, false)
    , ({ opType := .absolute, value := "g_var" }, false)
    , ({ opType := .register, value := "r0" }, false)
    , ({ opType := .indexed, value := "0", reg := some "r0" }, false) ]
  for (op, isByte) in loadOps do
    match emitLoadOperand op (if isByte then .byte else .word) with
    | some lines =>
      out := out ++ [s!"LOAD\t{op.opType.toTag}\t{op.value}\t{op.reg.getD ""}\t{boolToBit isByte}\tOK\t{joinLines lines}"]
    | none =>
      out := out ++ [s!"LOAD\t{op.opType.toTag}\t{op.value}\t{op.reg.getD ""}\t{boolToBit isByte}\tERR"]

  let storeOps : List Operand :=
    [ { opType := .register, value := "r12" }
    , { opType := .indirect, value := "r5" }
    , { opType := .indexed, value := "0", reg := some "r1" }
    , { opType := .indexed, value := "4", reg := some "r1" }
    , { opType := .indexed, value := "-32768", reg := some "r4" }
    , { opType := .absolute, value := "g_var" }
    , { opType := .immediate, value := "42" }
    , { opType := .register, value := "r0" }
    , { opType := .indexed, value := "0", reg := some "r0" } ]
  for op in storeOps do
    match emitStoreOperand op with
    | some lines =>
      out := out ++ [s!"STORE\t{op.opType.toTag}\t{op.value}\t{op.reg.getD ""}\tOK\t{joinLines lines}"]
    | none =>
      out := out ++ [s!"STORE\t{op.opType.toTag}\t{op.value}\t{op.reg.getD ""}\tERR"]

  let instrCases : List (String × String × OpWidth × List Operand) :=
    [ ("mov #42, r12", "mov", .word, [{ opType := .immediate, value := "42" }, { opType := .register, value := "r12" }])
    , ("mov #-32768, r12", "mov", .word, [{ opType := .immediate, value := "-32768" }, { opType := .register, value := "r12" }])
    , ("mov #0x8000, r12", "mov", .word, [{ opType := .immediate, value := "0x8000" }, { opType := .register, value := "r12" }])
    , ("mov.b @r5+, r12", "mov", .byte, [{ opType := .indirectAutoinc, value := "r5" }, { opType := .register, value := "r12" }])
    , ("mov r13, r12", "mov", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("add #1, r12", "add", .word, [{ opType := .immediate, value := "1" }, { opType := .register, value := "r12" }])
    , ("add #-1, r12", "add", .word, [{ opType := .immediate, value := "-1" }, { opType := .register, value := "r12" }])
    , ("add r13, r12", "add", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("sub #1, r12", "sub", .word, [{ opType := .immediate, value := "1" }, { opType := .register, value := "r12" }])
    , ("sub #-1, r12", "sub", .word, [{ opType := .immediate, value := "-1" }, { opType := .register, value := "r12" }])
    , ("sub r13, r12", "sub", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("and r13, r12", "and", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("bis r13, r12", "bis", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("bic r13, r12", "bic", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("xor r13, r12", "xor", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("clr r12", "clr", .word, [{ opType := .register, value := "r12" }])
    , ("inc r12", "inc", .word, [{ opType := .register, value := "r12" }])
    , ("incd r12", "incd", .word, [{ opType := .register, value := "r12" }])
    , ("dec r12", "dec", .word, [{ opType := .register, value := "r12" }])
    , ("decd r12", "decd", .word, [{ opType := .register, value := "r12" }])
    , ("inv r12", "inv", .word, [{ opType := .register, value := "r12" }])
    , ("neg r12", "neg", .word, [{ opType := .register, value := "r12" }])
    , ("tst r12", "tst", .word, [{ opType := .register, value := "r12" }])
    , ("cmp r13, r12", "cmp", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("bit r13, r12", "bit", .word, [{ opType := .register, value := "r13" }, { opType := .register, value := "r12" }])
    , ("jeq .L2", "jeq", .word, [{ opType := .absolute, value := ".L2" }])
    , ("jne .L2", "jne", .word, [{ opType := .absolute, value := ".L2" }])
    , ("jge .L2", "jge", .word, [{ opType := .absolute, value := ".L2" }])
    , ("jl .L2", "jl", .word, [{ opType := .absolute, value := ".L2" }])
    , ("jhs .L2", "jhs", .word, [{ opType := .absolute, value := ".L2" }])
    , ("jlo .L2", "jlo", .word, [{ opType := .absolute, value := ".L2" }])
    , ("jmp .L2", "jmp", .word, [{ opType := .absolute, value := ".L2" }])
    , ("push r12", "push", .word, [{ opType := .register, value := "r12" }])
    , ("pop r12", "pop", .word, [{ opType := .register, value := "r12" }])
    , ("call #foo", "call", .word, [{ opType := .immediate, value := "foo" }])
    , ("call r12", "call", .word, [{ opType := .register, value := "r12" }])
    , ("br #foo", "br", .word, [{ opType := .immediate, value := "foo" }])
    , ("br r12", "br", .word, [{ opType := .register, value := "r12" }])
    , ("ret", "ret", .word, [])
    , ("rla r12", "rla", .word, [{ opType := .register, value := "r12" }])
    , ("rla @r4", "rla", .word, [{ opType := .indirect, value := "r4" }])
    , ("rra r12", "rra", .word, [{ opType := .register, value := "r12" }])
    , ("rra.b r12", "rra", .byte, [{ opType := .register, value := "r12" }])
    , ("nop", "nop", .word, []) ]
  for (asmLine, mn, w, ops) in instrCases do
    match emitInstr mn ops 0 w with
    | some (lines, _) => out := out ++ [s!"INSTR\t{asmLine}\t{joinLines lines}"]
    | none => throw s!"genM2hEmitterVectors: expected some for instrCase '{asmLine}'"

  let rejectedInstrCases : List (String × String × OpWidth × List Operand) :=
    [ ("rlc r12", "rlc", .word, [{ opType := .register, value := "r12" }])
    , ("rrc r12", "rrc", .word, [{ opType := .register, value := "r12" }])
    , ("clrc", "clrc", .word, [])
    , ("setc", "setc", .word, [])
    , ("clrn", "clrn", .word, [])
    , ("setn", "setn", .word, [])
    , ("clrz", "clrz", .word, [])
    , ("setz", "setz", .word, [])
    , ("dint", "dint", .word, [])
    , ("eint", "eint", .word, [])
    , ("mov r0, r4", "mov", .word, [{ opType := .register, value := "r0" }, { opType := .register, value := "r4" }])
    , ("mov r4, pc", "mov", .word, [{ opType := .register, value := "r4" }, { opType := .register, value := "r0" }])
    , ("mov 0(r0), r4", "mov", .word, [{ opType := .indexed, value := "0", reg := some "r0" }, { opType := .register, value := "r4" }]) ]
  for (asmLine, mn, w, ops) in rejectedInstrCases do
    match emitInstr mn ops 0 w with
    | none => out := out ++ [s!"INSTR_ERR\t{asmLine}"]
    | some _ => throw s!"genM2hEmitterVectors: expected none for rejectedInstrCase '{asmLine}'"

  let parseProgramLines (ls : List String) : Option (List Stmt) :=
    ls.foldlM (fun acc l =>
      match parseLine l with
      | none => none
      | some none => some acc
      | some (some s) => some (acc ++ [s])) []
  let progCases : List (String × List String) :=
    [ ("clrc_rrc_ok", ["clrc", "rrc.w r12"])
    , ("clrc_labeled_rrc_ok", ["L0: clrc", "rrc.w r12"])
    , ("clrc_directive_rrc_ok", ["clrc", ".balign 2", "rrc.w r12"])
    , ("rrc_standalone_err", ["rrc.w r12"])
    , ("clrc_standalone_err", ["clrc", "mov.w r12, r13"])
    , ("clrc_trailing_err", ["clrc"])
    , ("clrc_label_inline_rrc_err", ["clrc", ".L0: rrc.w r12"])
    , ("clrc_label_line_rrc_err", ["clrc", ".L0:", "rrc.w r12"])
    , ("bit_jeq_ok", ["bit.w #1, r12", "jeq .L1"])
    , ("bit_jc_err", ["bit.w #1, r12", "jc .L1"])
    , ("tst_jge_ok", ["tst.w r12", "jge .L1"])
    , ("tst_jl_jge_ok", ["tst.w r12", "jl .L1", "jge .L2"])
    , ("cmp_jl_jge_ok", ["cmp.w r13, r12", "jl .L1", "jge .L2"])
    , ("cmp_jeq_jl_ok", ["cmp.w r13, r12", "jeq .L1", "jl .L2"])
    , ("cmp_directive_jeq_ok", [".text", "cmp.w r13, r12", ".balign 2", "jeq .L1"])
    , ("cmp_label_jeq_err", ["cmp.w r13, r12", ".L0:", "jeq .L1"])
    , ("cmp_jl_jeq_err", ["cmp.w r13, r12", "jl .L1", "jeq .L2"])
    , ("add_jc_err", ["add.w r13, r12", "jc .L1"])
    , ("dec_jnz_err", ["dec.w r12", "jnz .L1"]) ]
  for (name, srcLines) in progCases do
    match parseProgramLines srcLines with
    | none => out := out ++ [s!"PROG\t{name}\tERR\t{joinLines srcLines}"]
    | some parsed =>
      match emitStatements parsed 0 with
      | some lines => out := out ++ [s!"PROG\t{name}\tOK\t{joinLines srcLines}\t{joinLines lines}"]
      | none => out := out ++ [s!"PROG\t{name}\tERR\t{joinLines srcLines}"]

  let labeledCases : List (String × String × String × List Operand) :=
    [ ("L1: jmp L2", "L1", "jmp", [{ opType := .absolute, value := "L2" }])
    , (".L2: add #1, r12", ".L2", "add", [{ opType := .immediate, value := "1" }, { opType := .register, value := "r12" }])
    , ("L3: ret", "L3", "ret", [])
    , ("L4: rla r12", "L4", "rla", [{ opType := .register, value := "r12" }]) ]
  for (asmLine, lbl, mn, ops) in labeledCases do
    match emitStatement (some lbl) mn ops 0 .word with
    | some (lines, _) => out := out ++ [s!"INSTR\t{asmLine}\t{joinLines lines}"]
    | none => throw s!"genM2hEmitterVectors: expected some for labeledCase '{asmLine}'"

  out := out ++ [s!"CRT0\t16384\tmain\t{joinLines (generateCrt0 16384 "main")}"]
  out := out ++
    [ s!"COUNT\tLOAD\t{loadOps.length}"
    , s!"COUNT\tSTORE\t{storeOps.length}"
    , s!"COUNT\tINSTR\t{instrCases.length + labeledCases.length}"
    , s!"COUNT\tINSTR_ERR\t{rejectedInstrCases.length}"
    , s!"COUNT\tPROG\t{progCases.length}"
    , "COUNT\tCRT0\t1" ]
  return out

/-! ### 5. `m2h` Runtime Library & End-to-End Execution Vectors (`m2h_runtime.vec`) -/

def genM2hRuntimeVectors : List String := Id.run do
  let mut out : List String := []

  let reqSets : List (List String) :=
    [ [], ["main", "foo"], ["__mspabi_mpyi"], ["__divhi3"],
      ["__mspabi_func_epilog_3"], ["__m2h_rra"], ["__m2h_rra_b"], ["__ashlhi3"],
      ["__mulhi3", "__umodhi3", "__mspabi_func_epilog_1", "__m2h_rrc", "__m2h_rra_b", "__mspabi_slli"] ]
  for rs in reqSets do
    let groups := requiredRuntimeGroups rs
    out := out ++ [s!"REQ|{String.intercalate "," rs}|{String.intercalate "," groups}"]

  let mut g := Prng.init 0xCAFEBABE
  let nRandMpy := 25
  let nRandUdiv := 25
  let nRandSdiv := 25
  let nRandShift := 20
  let nRandSll := 15

  -- Multiplication (boundary pairs + PRNG pairs)
  let mpyPairs : List (BitVec 16 × BitVec 16) :=
    [ (0#16, 0#16), (0#16, 12345#16), (1#16, 0xFFFF#16), (6#16, 7#16),
      (0x7FFF#16, 2#16), (0x8000#16, 2#16), (0xFFFF#16, 0xFFFF#16),
      (0x0100#16, 0x0100#16), (0x1234#16, 0x5678#16) ]
  for (a, b) in mpyPairs do
    out := out ++ [s!"MPY|{hex4 a}|{hex4 b}|{hex4 (mpy16 a b)}"]
  for _ in List.range nRandMpy do
    let (a, g1) := g.nextBv16
    let (b, g2) := g1.nextBv16
    g := g2
    out := out ++ [s!"MPY|{hex4 a}|{hex4 b}|{hex4 (mpy16 a b)}"]

  -- Unsigned division & modulo (boundaries + PRNG)
  let udivPairs : List (BitVec 16 × BitVec 16) :=
    [ (0#16, 1#16), (42#16, 0#16), (42#16, 6#16), (43#16, 6#16),
      (0xFFFF#16, 1#16), (0xFFFF#16, 0xFFFF#16), (0xFFFF#16, 2#16),
      (0x8000#16, 3#16), (0x8001#16, 3#16), (0x8000#16, 0x8000#16), (100#16, 1000#16) ]
  for (a, b) in udivPairs do
    let (q, r) := udivmod16 a b
    out := out ++ [s!"UDIV|{hex4 a}|{hex4 b}|{hex4 q}|{hex4 r}"]
  for _ in List.range nRandUdiv do
    let (a, g1) := g.nextBv16
    let (b, g2) := g1.nextBv16
    g := g2
    let (q, r) := udivmod16 a b
    out := out ++ [s!"UDIV|{hex4 a}|{hex4 b}|{hex4 q}|{hex4 r}"]

  -- Signed division & modulo (boundaries + PRNG, including -32768 = 0x8000)
  let sdivPairs : List (BitVec 16 × BitVec 16) :=
    [ (42#16, 6#16), (-42#16, 6#16), (42#16, -6#16), (-42#16, -6#16),
      (43#16, 6#16), (-43#16, 6#16), (43#16, -6#16), (-43#16, -6#16),
      (0#16, 5#16), (10#16, 0#16), (32767#16, 1#16), (-32767#16, 2#16),
      (0x8000#16, 2#16), (0x8000#16, -2#16), (0x8000#16, 1#16), (0x8000#16, 7#16) ]
  for (a, b) in sdivPairs do
    out := out ++ [s!"SDIV|{hex4 a}|{hex4 b}|{hex4 (divi16 a b)}|{hex4 (remi16 a b)}"]
  for _ in List.range nRandSdiv do
    let (a, g1) := g.nextBv16
    let (b, g2) := g1.nextBv16
    g := g2
    out := out ++ [s!"SDIV|{hex4 a}|{hex4 b}|{hex4 (divi16 a b)}|{hex4 (remi16 a b)}"]

  -- 1-bit right shifts (rrc, rra, & rra.b)
  for x in boundary16 do
    out := out ++ [s!"RRC|{hex4 x}|{hex4 (rrc16 x)}"]
    out := out ++ [s!"RRA|{hex4 x}|{hex4 (rra16 x)}"]
    out := out ++ [s!"RRA8|{hex4 x}|{hex4 (rra8 x)}"]
  for _ in List.range nRandShift do
    let (x, g1) := g.nextBv16
    g := g1
    out := out ++ [s!"RRC|{hex4 x}|{hex4 (rrc16 x)}"]
    out := out ++ [s!"RRA|{hex4 x}|{hex4 (rra16 x)}"]
    out := out ++ [s!"RRA8|{hex4 x}|{hex4 (rra8 x)}"]

  -- Variable logical left shift (sll)
  let sllCases : List (BitVec 16 × BitVec 16) :=
    [ (0x0001#16, 0#16), (0x0001#16, 1#16), (0x0001#16, 15#16), (0x0001#16, 16#16),
      (0x1234#16, 4#16), (0xABCD#16, 0#16), (0xABCD#16, 0xFFFF#16), (0x8001#16, 1#16) ]
  for (x, n) in sllCases do
    out := out ++ [s!"SLL|{hex4 x}|{hex4 n}|{hex4 (sll16 x n)}"]
  for _ in List.range nRandSll do
    let (x, g1) := g.nextBv16
    let (shiftN, g2) := g1.nextNat 18
    g := g2
    let n := BitVec.ofNat 16 shiftN
    out := out ++ [s!"SLL|{hex4 x}|{hex4 n}|{hex4 (sll16 x n)}"]

  -- End-to-End Transpiled Snippet Execution Vectors (`E2E|<name>|<exp_r12_hex>|<msp430_asm_joined>`)
  let stack5thExp : BitVec 16 :=
    let s0 : M2h.State := ({} : M2h.State).writeReg .r1 16384#16
    let s1 := execPush s0 5#16          -- push.w #5
    let s2 := execPush s1 0#16          -- call #add5 pushes return address at SP-2
    let arg5 := s2.mem ((s2.readReg .r1 + 2#16).truncate 15) -- 2(r1)
    let r12 := BinAluOp.add.eval .word 2#16 1#16
    let r12 := BinAluOp.add.eval .word 3#16 r12
    let r12 := BinAluOp.add.eval .word 4#16 r12
    BinAluOp.add.eval .word arg5 r12
  let e2eCases : List (String × BitVec 16 × List String) :=
    [ ("ucmp_ffff_gt_1_jhs",
       if BranchKind.jhs.eval (evalCmp .word 0x0001#16 0xFFFF#16) then 1#16 else 0#16,
       ["main:", "mov.w #0xFFFF, r12", "mov.w #1, r13", "cmp.w r13, r12", "jhs .L_UOK", "mov.w #0, r12", "ret", ".L_UOK:", "mov.w #1, r12", "ret"])
    , ("scmp_neg30000_lt_10000_jl",
       if BranchKind.jl.eval (evalCmp .word 10000#16 (-30000#16)) then 1#16 else 0#16,
       ["main:", "mov.w #-30000, r12", "mov.w #10000, r13", "cmp.w r13, r12", "jl .L_SOK", "mov.w #0, r12", "ret", ".L_SOK:", "mov.w #1, r12", "ret"])
    , ("stack_5th_arg_stride2",
       stack5thExp,
       ["add5:", "add.w r13, r12", "add.w r14, r12", "add.w r15, r12", "add.w 2(r1), r12", "ret",
        "main:", "push.w #5", "mov.w #1, r12", "mov.w #2, r13", "mov.w #3, r14", "mov.w #4, r15", "call #add5", "add.w #2, r1", "ret"])
    , ("rra_byte_sign_extend_0x80",
       rra8 0x0080#16,
       ["main:", "mov.w #0x0080, r12", "rra.b r12", "ret"])
    , ("clrc_rrc_logical_shift",
       rrc16 0x8001#16,
       ["main:", "mov.w #0x8001, r12", "clrc", "rrc.w r12", "ret"]) ]
  for (name, expR12, asmLines) in e2eCases do
    out := out ++ [s!"E2E|{name}|{hex4 expR12}|{joinLines asmLines}"]

  out := out ++
    [ s!"COUNT|REQ|{reqSets.length}"
    , s!"COUNT|MPY|{mpyPairs.length + nRandMpy}"
    , s!"COUNT|UDIV|{udivPairs.length + nRandUdiv}"
    , s!"COUNT|SDIV|{sdivPairs.length + nRandSdiv}"
    , s!"COUNT|RRC|{boundary16.length + nRandShift}"
    , s!"COUNT|RRA|{boundary16.length + nRandShift}"
    , s!"COUNT|RRA8|{boundary16.length + nRandShift}"
    , s!"COUNT|SLL|{sllCases.length + nRandSll}"
    , s!"COUNT|E2E|{e2eCases.length}" ]
  return out

end HackToolsFormal.Vectors
