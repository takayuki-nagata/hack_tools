import Lean
import HackToolsFormal
import HackToolsFormal.Main

open Lean

namespace HackToolsFormal.Audit

private def isProjectModule (m : Name) : Bool :=
  m == `HackToolsFormal || m.getRoot == `HackToolsFormal

private def isAuditedModule (m : Name) : Bool :=
  isProjectModule m || m == `HackCpuFormal || m.getRoot == `HackCpuFormal

private def isProjectDecl (env : Environment) (name : Name) : Bool :=
  match env.getModuleIdxFor? name with
  | some idx =>
    match env.header.moduleNames[idx.toNat]? with
    | some modName => isProjectModule modName
    | none => false
  | none =>
    -- Declaration defined in the current module (`Audit`)
    true

private def isAuditedDecl (env : Environment) (name : Name) : Bool :=
  match env.getModuleIdxFor? name with
  | some idx =>
    match env.header.moduleNames[idx.toNat]? with
    | some modName => isAuditedModule modName
    | none => false
  | none =>
    true

/--
Extract the LHS `verifyBVExpr e c` expression from a `bv_decide` native axiom if:
1. Its name has the shape `<parent>._native.bv_decide.ax_<suffix>` where `<parent>`
   is an existing declaration in the environment, AND
2. Its type is an equality `Std.Tactic.BVDecide.Reflect.verifyBVExpr _ _ = true`.
-/
private def getBvDecideVerifyExpr? (env : Environment) (ax : Name) : Option Expr :=
  let parts := ax.toString.splitOn "._native.bv_decide.ax_"
  if parts.length != 2 then
    none
  else
    let parentStr := parts[0]!
    if !env.contains parentStr.toName then
      none
    else
      match env.find? ax with
      | some (.axiomInfo val) =>
        match val.type with
        | .app (.app (.app (.const ``Eq _) (.const ``Bool _)) lhs) (.const ``Bool.true _) =>
          if lhs.isAppOf ``Std.Tactic.BVDecide.Reflect.verifyBVExpr then
            some lhs
          else
            none
        | _ => none
      | _ => none

private def isStdAxiom (ax : Name) : Bool :=
  ax == ``propext ||
  ax == ``Classical.choice ||
  ax == ``Quot.sound

/--
Transitively inspect every project and vendor (`HackToolsFormal` / `HackCpuFormal`) constant
reachable from `e` and return `true` if any such constant uses `@[implemented_by]`, `@[extern]`,
`unsafe`/`partial`, or is not a safe definition, theorem, or inductive/constructor/recursor.
Closes the `@[implemented_by]` bypass against `Lean.Meta.evalExpr`.
-/
private partial def hasUntrustedProjectDeps (env : Environment) (e : Expr)
    (visited : Std.HashSet Name := {}) : Bool × Std.HashSet Name := Id.run do
  let mut vis := visited
  for c in e.getUsedConstants do
    if vis.contains c then
      continue
    vis := vis.insert c
    if isAuditedDecl env c then
      if (Lean.Compiler.getImplementedBy? env c).isSome then
        return (true, vis)
      if isExtern env c then
        return (true, vis)
      match env.find? c with
      | some (.defnInfo val) =>
        if val.safety != .safe then
          return (true, vis)
        let (bad, vis') := hasUntrustedProjectDeps env val.value vis
        vis := vis'
        if bad then
          return (true, vis)
      | some (.thmInfo val) =>
        let (bad, vis') := hasUntrustedProjectDeps env val.value vis
        vis := vis'
        if bad then
          return (true, vis)
      | some (.inductInfo _) | some (.ctorInfo _) | some (.recInfo _) =>
        continue
      | _ =>
        return (true, vis)
  return (false, vis)

/-- Resolve `(pkgDir, formalDir, repoRoot)` from `formal/Audit.lean`'s canonical real path
    so `lake env lean -DwarningAsError=true Audit.lean` works independent of working directory. -/
private def resolveAuditPaths : CoreM (System.FilePath × System.FilePath × System.FilePath) := do
  let rawPath := System.FilePath.mk (← getFileName)
  let auditFile ← IO.FS.realPath rawPath
  let some formalDir := auditFile.parent
    | throwError s!"[audit] Could not determine formal/ directory from {auditFile}"
  let pkgDir := formalDir / "HackToolsFormal"
  let some repoRoot := formalDir.parent
    | throwError s!"[audit] Could not determine repository root from {formalDir}"
  return (pkgDir, formalDir, repoRoot)

/-- Convert a `.lean` file path under `formal/` into its Lean module `Name`. -/
private def pathToModuleName (formalDir : System.FilePath) (filePath : System.FilePath) : Option Name :=
  let base := formalDir.toString
  let full := filePath.toString
  let prefixWithSep := if base.endsWith "/" then base else base ++ "/"
  if !full.startsWith prefixWithSep || !full.endsWith ".lean" then
    none
  else
    let rel := (full.drop prefixWithSep.length).dropEnd 5 |>.toString
    let parts := rel.splitOn "/"
    some (parts.foldl (init := Name.anonymous) fun acc seg => acc.str seg)

-- Compile-time axiom, `sorry`, and unimported-module audit over every declaration
-- in `HackToolsFormal`.
-- 1. Verifies that every `.lean` file under `formal/HackToolsFormal/` is imported into
--    the audited environment.
-- 2. Verifies that no project constant reachable from a `bv_decide` axiom's LHS uses
--    `@[implemented_by]`, `@[extern]`, `unsafe`, or `opaque`, then evaluates
--    `verifyBVExpr e c` to `true` at audit time.
-- 3. Fails the build if any declaration depends on `sorryAx` or any disallowed axiom.
#eval show MetaM Unit from do
  let env ← getEnv
  -- Step 1: Check that every `.lean` file under `formal/HackToolsFormal/` is imported
  let (pkgDir, formalDir, _) ← resolveAuditPaths
  let allFiles ← pkgDir.walkDir
  let importedMods := env.header.moduleNames
  let mut unimported : Array Name := #[]
  for f in allFiles do
    if f.extension == some "lean" then
      if let some modName := pathToModuleName formalDir f then
        if !importedMods.contains modName then
          unimported := unimported.push modName
  if !unimported.isEmpty then
    let msg := String.intercalate "\n  " (unimported.toList.map toString)
    throwError s!"Module coverage audit FAILED ({unimported.size} unimported module(s) under {pkgDir}):\n  {msg}"

  -- Step 2: Audit all declarations in project modules and evaluate every `bv_decide` axiom
  let mut violations : Array String := #[]
  let mut stdOnlyCount : Nat := 0
  let mut bvDecideCount : Nat := 0
  let mut bvCache : Std.HashMap Name Bool := {}
  let names : Array Name := env.constants.fold (init := #[]) fun acc name _ =>
    if isProjectDecl env name then
      acc.push name
    else
      acc
  for name in names do
    let axioms ← Lean.collectAxioms name
    let mut usesBvDecide := false
    for ax in axioms do
      if isStdAxiom ax then
        continue
      let ok ←
        match bvCache[ax]? with
        | some b => pure b
        | none =>
          match getBvDecideVerifyExpr? env ax with
          | none => pure false
          | some lhs =>
            let evaluated ←
              if (hasUntrustedProjectDeps env lhs).1 then
                pure false
              else
                try
                  unsafe Lean.Meta.evalExpr Bool (mkConst ``Bool) lhs
                catch _ =>
                  pure false
            bvCache := bvCache.insert ax evaluated
            pure evaluated
      if ok then
        usesBvDecide := true
      else
        violations := violations.push s!"{name} depends on disallowed or invalid axiom: {ax}"
    if usesBvDecide then
      bvDecideCount := bvDecideCount + 1
    else
      stdOnlyCount := stdOnlyCount + 1
  if !violations.isEmpty then
    let preview := violations.toList.take 20
    let msg := String.intercalate "\n  " preview
    throwError s!"Axiom audit FAILED ({violations.size} violation(s)):\n  {msg}"
  IO.println s!"[audit-axioms] OK: {stdOnlyCount} decls (std axioms only), {bvDecideCount} decls (+{bvCache.size} verified bv_decide axioms), 0 sorryAx, 0 disallowed axioms, 0 unimported modules."

/-- Strip fenced code blocks (``` ... ```) so shell commands / directory trees are ignored. -/
private def stripFencedBlocks (s : String) : String :=
  let parts := s.splitOn "```"
  let rec go (xs : List String) (isCode : Bool) (acc : List String) : String :=
    match xs with
    | [] => String.intercalate "\n" acc.reverse
    | x :: rest =>
      if isCode then
        go rest false acc
      else
        go rest true (x :: acc)
  go parts false []

private def extractBackticks (s : String) : List String :=
  let parts := s.splitOn "`"
  let rec go (xs : List String) (isInside : Bool) (acc : List String) : List String :=
    match xs with
    | [] => acc.reverse
    | x :: rest =>
      if isInside then
        go rest false (x :: acc)
      else
        go rest true acc
  go parts false []

private def resolveLeanIdent (env : Environment) (tok : String) : Option Name :=
  let candidates : List String := [
    tok,
    s!"HackToolsFormal.{tok}",
    s!"HackToolsFormal.Hack.{tok}",
    s!"HackToolsFormal.Has.{tok}",
    s!"HackToolsFormal.M2h.{tok}",
    s!"HackCpuFormal.{tok}",
    s!"HackCpuFormal.Hack.{tok}",
    s!"HackCpuFormal.Unified.{tok}"
  ]
  candidates.findSome? fun s =>
    let n := s.toName
    if env.contains n then some n else none

private def isIdentChar (c : Char) : Bool :=
  c.isAlphanum || c == '_' || c == '.' || c == '?'

private def hasNonIdentPunct (tok : String) : Bool :=
  tok.any fun c =>
    c.isWhitespace || c == '/' || c == '=' || c == '(' || c == ')' ||
    c == '[' || c == ']' || c == ':' || c == '<' || c == '>' ||
    c == '+' || c == '"' || c == '\'' || c == ';' || c == '@' || c == '-'

private def isFileName (tok : String) : Bool :=
  tok.endsWith ".c" || tok.endsWith ".h" || tok.endsWith ".py" ||
  tok.endsWith ".asm" || tok.endsWith ".s" || tok.endsWith ".hack" ||
  tok.endsWith ".bin" || tok.endsWith ".coe" || tok.endsWith ".vec" ||
  tok.endsWith ".lean" || tok.endsWith ".md" || tok.endsWith ".toml" ||
  tok.endsWith ".yml" || tok.endsWith ".sh"

private def isGlobOrBraceShorthand (tok : String) : Bool :=
  !tok.isEmpty &&
  !hasNonIdentPunct tok &&
  !isFileName tok &&
  (tok.contains '{' || tok.contains '}' || tok.contains '*')

private def looksLikeLeanIdent (tok : String) : Bool :=
  if tok.isEmpty then false
  else if tok.any (fun c => !isIdentChar c) then false
  else if tok.startsWith "." || tok.endsWith "." then false
  else if tok.startsWith "0x" || tok.startsWith "0b" then false
  else if isFileName tok then false
  else if tok.all (fun c => c.isDigit) then false
  else true

-- Non-Lean tooling/ISA/runtime terms that legitimately appear in backticks in README.md.
private def nonLeanTerms : List String := [
  "has", "hcc", "m2h", "uv", "gcc", "clang", "elan", "lake",
  "mypy", "ruff", "pytest", "mutmut", "gcov",
  "crt0", "libm2h", "atoi", "itoa",
  "SP", "LCL", "ARG", "THIS", "THAT", "R0", "R15", "SCREEN", "KBD",
  "RV32I", "BitVec", "sorry", "axiom", "bv_decide", "__HALT",
  "jl", "jge", "jlo", "jnc", "jhs", "jc",
  "hack_tools", "HackToolsFormal", "HackCpuFormal", "Has", "M2h",
  "Hack.Vm", "M2h.Emitter", "M2h.Runtime"
]

-- Dynamically parse `<repoRoot>/README.md` (resolved from Audit.lean's source path,
-- independent of working directory) across the ENTIRE document and verify that every
-- Lean identifier exists in the environment and no `{a,b}` / `*` shorthand is used.
#eval show CoreM Unit from do
  let env ← getEnv
  let (_, _, repoRoot) ← resolveAuditPaths
  let readmePath := repoRoot / "README.md"
  let content ← IO.FS.readFile readmePath
  let prose := stripFencedBlocks content
  let rawTokens := extractBackticks prose
  let mut matched : Array Name := #[]
  let mut unknown : Array String := #[]
  for tok in rawTokens do
    if nonLeanTerms.contains tok then
      continue
    if isGlobOrBraceShorthand tok then
      if !unknown.contains tok then
        unknown := unknown.push s!"{tok} (glob/brace shorthand not allowed in README.md)"
    else if looksLikeLeanIdent tok then
      match resolveLeanIdent env tok with
      | some n =>
        if !matched.contains n then
          matched := matched.push n
      | none =>
        if !unknown.contains tok then
          unknown := unknown.push tok
  if !unknown.isEmpty then
    let msg := String.intercalate "\n  " unknown.toList
    throwError s!"README identifier check FAILED ({unknown.size} unresolved identifier(s) in {readmePath}):\n  {msg}"
  if matched.size < 30 then
    throwError s!"README identifier check FAILED: expected >= 30 resolved Lean identifiers, found only {matched.size}"
  IO.println s!"[audit-readme] OK: all {matched.size} Lean identifiers extracted from {readmePath} exist."

end HackToolsFormal.Audit
