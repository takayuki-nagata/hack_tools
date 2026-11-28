namespace HackToolsFormal.Has

/-- ASCII whitespace check matching C's `isspace`. -/
def isAsciiSpace (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r' || c.toNat == 0x0b || c.toNat == 0x0c

/-- ASCII digit check matching C's `isdigit`. -/
def isAsciiDigit (c : Char) : Bool :=
  '0' ≤ c && c ≤ '9'

/-- ASCII alphabetic check matching C's `isalpha`. -/
def isAsciiAlpha (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z')

/-- Strip `//` line comments from a character list. -/
def stripCommentChars : List Char → List Char
  | [] => []
  | '/' :: '/' :: _ => []
  | c :: rest => c :: stripCommentChars rest

/-- Strip `//` line comments and all ASCII whitespace (matching `has/parser.c`). -/
def cleanLine (line : String) : String :=
  String.ofList ((stripCommentChars line.toList).filter (fun c => !isAsciiSpace c))

/-- Check if a string is a non-empty decimal integer literal (matching `is_numeric_value`). -/
def isNumericValue (s : String) : Bool :=
  !s.isEmpty && s.toList.all isAsciiDigit

/-- Check if a character is valid in a Hack symbol name (matching `is_valid_symbol_char`). -/
def isValidSymbolChar (c : Char) (isFirst : Bool) : Bool :=
  isAsciiAlpha c || c == '_' || c == '.' || c == '$' || c == ':' || (!isFirst && isAsciiDigit c)

/-- Check if a string is a valid Hack symbol name (matching `is_valid_symbol_name`). -/
def isValidSymbolName (s : String) : Bool :=
  match s.toList with
  | [] => false
  | c :: rest => isValidSymbolChar c true && rest.all (fun ch => isValidSymbolChar ch false)

/-- Parse a non-empty decimal string into `Nat`. -/
def parseDecimalNat (s : String) : Option Nat :=
  if isNumericValue s then
    some (s.toList.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat)) 0)
  else
    none

/-- Parsed Hack assembly command AST. -/
inductive Command where
  | aCmd (symbol : String)
  | lCmd (symbol : String)
  | cCmd (dest : String) (comp : String) (jump : String)
  deriving Repr, BEq, DecidableEq

/-- Render a `Command` back into its canonical cleaned Hack assembly string. -/
def Command.toAsm : Command → String
  | .aCmd sym => "@" ++ sym
  | .lCmd sym => "(" ++ sym ++ ")"
  | .cCmd dest comp jump =>
    let dPart := if dest.isEmpty then "" else dest ++ "="
    let jPart := if jump.isEmpty then "" else ";" ++ jump
    dPart ++ comp ++ jPart

/-- Split a character list at the first occurrence of `sep`. -/
def splitOnce (cs : List Char) (sep : Char) : Option (List Char × List Char) :=
  let rec go (acc : List Char) : List Char → Option (List Char × List Char)
    | [] => none
    | c :: rest =>
      if c == sep then some (acc.reverse, rest)
      else go (c :: acc) rest
  go [] cs

/-- Parse a cleaned non-empty Hack assembly command.
    Canonical grammar rule: label declarations `(SYMBOL)` must not have trailing
    characters after the closing parenthesis `)`. -/
def parseCleanCommand (cmd : String) : Option Command :=
  match cmd.toList with
  | [] => none
  | '@' :: rest =>
    if rest.isEmpty || rest.length ≥ 256 then none
    else some (.aCmd (String.ofList rest))
  | '(' :: rest =>
    match splitOnce rest ')' with
    | none => none
    | some (lbl, trailing) =>
      if lbl.isEmpty || lbl.length ≥ 256 || !trailing.isEmpty then none
      else some (.lCmd (String.ofList lbl))
  | cs =>
    let (destChars, afterEq) :=
      match splitOnce cs '=' with
      | some (d, r) => (some d, r)
      | none => (none, cs)
    let destOk :=
      match destChars with
      | none => true
      | some d => !d.isEmpty && d.length < 16
    if !destOk then none
    else
      let (compChars, jumpOpt) :=
        match splitOnce afterEq ';' with
        | some (c, j) => (c, some j)
        | none => (afterEq, none)
      let jumpOk :=
        match jumpOpt with
        | none => true
        | some j => !j.isEmpty && j.length < 16
      if compChars.isEmpty || compChars.length ≥ 16 || !jumpOk then
        none
      else
        let destStr := match destChars with | some d => String.ofList d | none => ""
        let jumpStr := match jumpOpt with | some j => String.ofList j | none => ""
        some (.cCmd destStr (String.ofList compChars) jumpStr)

/-! ### Parser Invariants & Roundtrip Theorems -/

/-- A digit character is never a valid first character of a Hack symbol. -/
theorem digit_not_valid_first_symbol_char (c : Char) (h : isAsciiDigit c = true) :
    isValidSymbolChar c true = false := by
  have hlo : 48 ≤ c.toNat := by
    simp [isAsciiDigit, Char.le_def, UInt32.le_iff_toNat_le] at h; exact h.1
  have hhi : c.toNat ≤ 57 := by
    simp [isAsciiDigit, Char.le_def, UInt32.le_iff_toNat_le] at h; exact h.2
  simp only [isValidSymbolChar, isAsciiAlpha, Bool.not_true, Bool.false_and, Bool.or_false]
  have hn1 : ('a' ≤ c && c ≤ 'z') = false := by
    rw [Bool.eq_false_iff]; intro hx
    simp [Char.le_def, UInt32.le_iff_toNat_le] at hx; omega
  have hn2 : ('A' ≤ c && c ≤ 'Z') = false := by
    rw [Bool.eq_false_iff]; intro hx
    simp [Char.le_def, UInt32.le_iff_toNat_le] at hx; omega
  have hne : ∀ ch : Char, ch.toNat ≠ c.toNat → (c == ch) = false := by
    intro ch hch
    rw [beq_eq_false_iff_ne]
    intro heq; subst heq; exact hch rfl
  rw [hn1, hn2,
      hne '_' (by change 95 ≠ c.toNat; omega),
      hne '.' (by change 46 ≠ c.toNat; omega),
      hne '$' (by change 36 ≠ c.toNat; omega),
      hne ':' (by change 58 ≠ c.toNat; omega)]
  rfl

/-- Numeric literals and valid Hack symbol names are strictly disjoint. -/
theorem isNumericValue_disjoint_validSymbol (s : String) (h : isNumericValue s = true) :
    isValidSymbolName s = false := by
  unfold isNumericValue at h
  unfold isValidSymbolName
  cases hlist : s.toList with
  | nil => rfl
  | cons c rest =>
    rw [hlist] at h
    simp only [Bool.and_eq_true, List.all_cons] at h
    have hfirst := digit_not_valid_first_symbol_char c h.2.1
    simp [hfirst]

/-- `cleanLine` ignores everything after `//`. -/
theorem cleanLine_comment_only (rest : String) :
    cleanLine ("//" ++ rest) = "" := by
  simp [cleanLine, stripCommentChars]

/-- `stripCommentChars` is idempotent. -/
theorem stripCommentChars_idempotent (cs : List Char) :
    stripCommentChars (stripCommentChars cs) = stripCommentChars cs := by
  induction cs with
  | nil => rfl
  | cons c rest ih =>
    cases rest with
    | nil => simp [stripCommentChars]
    | cons c2 rest2 =>
      by_cases hc : c = '/'
      · subst hc
        by_cases hc2 : c2 = '/'
        · subst hc2; simp [stripCommentChars]
        · have hstep : stripCommentChars ('/' :: c2 :: rest2) = '/' :: stripCommentChars (c2 :: rest2) := by
            cases c2 <;> simp_all [stripCommentChars]
          rw [hstep]
          cases rest2 with
          | nil =>
            have h1 : stripCommentChars [c2] = [c2] := by simp [stripCommentChars]
            rw [h1]
            cases c2 <;> simp_all [stripCommentChars]
          | cons c3 rest3 =>
            have h2 : stripCommentChars (c2 :: c3 :: rest3) = c2 :: stripCommentChars (c3 :: rest3) := by
              cases c2 <;> simp_all [stripCommentChars]
            rw [h2]
            have h3 : stripCommentChars ('/' :: c2 :: stripCommentChars (c3 :: rest3)) =
                '/' :: stripCommentChars (c2 :: stripCommentChars (c3 :: rest3)) := by
              cases c2 <;> simp_all [stripCommentChars]
            rw [h3, ← h2, ih]
      · have hstep : stripCommentChars (c :: c2 :: rest2) = c :: stripCommentChars (c2 :: rest2) := by
          cases c <;> simp_all [stripCommentChars]
        rw [hstep]
        cases hrem : stripCommentChars (c2 :: rest2) with
        | nil => simp [stripCommentChars]
        | cons x xs =>
          have hstep2 : stripCommentChars (c :: x :: xs) = c :: stripCommentChars (x :: xs) := by
            cases c <;> simp_all [stripCommentChars]
          rw [hstep2, ← hrem, ih]

/-- General specification of `splitOnce.go` when `sep` does not occur in `pre`. -/
theorem splitOnceGo_append_sep (sep : Char) (acc pre post : List Char)
    (h : ∀ x ∈ pre, x ≠ sep) :
    splitOnce.go sep acc (pre ++ sep :: post) = some (acc.reverse ++ pre, post) := by
  induction pre generalizing acc with
  | nil => simp [splitOnce.go]
  | cons x xs ih =>
    have hx : (x == sep) = false := beq_eq_false_iff_ne.mpr (h x List.mem_cons_self)
    simp only [List.cons_append, splitOnce.go, hx, Bool.false_eq_true, ↓reduceIte]
    have ih' := ih (x :: acc) (fun y hy => h y (List.mem_cons_of_mem x hy))
    simpa [List.append_assoc] using ih'

/-- General specification of `splitOnce` when `sep` does not occur in `pre`. -/
theorem splitOnce_append_sep (pre post : List Char) (sep : Char)
    (h : ∀ x ∈ pre, x ≠ sep) :
    splitOnce (pre ++ sep :: post) sep = some (pre, post) := by
  unfold splitOnce
  simpa using splitOnceGo_append_sep sep [] pre post h

/-- Any label line `(lbl)extra` with non-empty trailing characters after `)` is rejected. -/
theorem parseCleanCommand_lCmd_rejects_trailing (lbl : List Char) (c : Char) (extra : List Char)
    (hno : ∀ x ∈ lbl, x ≠ ')') :
    parseCleanCommand (String.ofList ('(' :: (lbl ++ ')' :: c :: extra))) = none := by
  unfold parseCleanCommand
  simp [splitOnce_append_sep lbl (c :: extra) ')' hno]

/-- Roundtrip theorem for A-commands: formatting `@sym` and parsing recovers `.aCmd sym`. -/
theorem parseCleanCommand_aCmd_roundtrip (sym : String)
    (hne : sym.toList ≠ []) (hlen : sym.toList.length < 256) :
    parseCleanCommand (Command.aCmd sym).toAsm = some (.aCmd sym) := by
  have hlist : ("@" ++ sym).toList = '@' :: sym.toList := by simp [String.toList_append]
  have hemp : sym.toList.isEmpty = false := List.isEmpty_eq_false_iff.mpr hne
  have hge : decide (sym.toList.length ≥ 256) = false := decide_eq_false (Nat.not_le.mpr hlen)
  unfold Command.toAsm parseCleanCommand
  simp [hlist, hemp, hge]

/-- Roundtrip theorem for L-commands: formatting `(sym)` and parsing recovers `.lCmd sym`. -/
theorem parseCleanCommand_lCmd_roundtrip (sym : String)
    (hne : sym.toList ≠ []) (hlen : sym.toList.length < 256)
    (hno : ∀ x ∈ sym.toList, x ≠ ')') :
    parseCleanCommand (Command.lCmd sym).toAsm = some (.lCmd sym) := by
  have hlist : ("(" ++ sym ++ ")").toList = '(' :: (sym.toList ++ [')']) := by
    simp [String.toList_append]
  have hemp : sym.toList.isEmpty = false := List.isEmpty_eq_false_iff.mpr hne
  have hge : decide (sym.toList.length ≥ 256) = false := decide_eq_false (Nat.not_le.mpr hlen)
  unfold Command.toAsm parseCleanCommand
  rw [hlist]
  simp [splitOnce_append_sep sym.toList [] ')' hno, hemp, hge]

end HackToolsFormal.Has
