import HackToolsFormal.Vectors

private def writeLines (path : System.FilePath) (lines : List String) : IO Unit := do
  let content := String.intercalate "\n" lines ++ "\n"
  IO.FS.writeFile path content
  IO.println s!"  wrote {path} ({lines.length} lines)"

def main (args : List String) : IO Unit := do
  let outDir : System.FilePath := args.headD "build_formal"
  let target := (args.drop 1).headD "all"
  IO.FS.createDirAll outDir
  if target == "all" || target == "has" then
    IO.println "[gen-vectors] Generating has (Hack Assembler) golden vectors..."
    writeLines (outDir / "has_code.vec") HackToolsFormal.Vectors.genHasCodeVectors
    writeLines (outDir / "has_assembler.vec") HackToolsFormal.Vectors.genHasAssemblerVectors
  if target == "all" || target == "m2h" then
    IO.println "[gen-vectors] Generating m2h (MSP430->Hack Transpiler & Runtime) golden vectors..."
    writeLines (outDir / "m2h_parser.vec") HackToolsFormal.Vectors.genM2hParserVectors
    writeLines (outDir / "m2h_emitter.vec") HackToolsFormal.Vectors.genM2hEmitterVectors
    writeLines (outDir / "m2h_runtime.vec") HackToolsFormal.Vectors.genM2hRuntimeVectors
