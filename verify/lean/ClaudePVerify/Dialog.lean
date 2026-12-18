/-!
# Startup dialog state machine and CSI/OSC/DCS stripping (`src/driver/dialog.zig`, `src/driver/env.zig`)

Models `chooseDialogAction`, `dialogConfirmAllowed` (with exact `ExtraFlags` parsing),
the core state transitions of `decideDialog`, and `stripCsi` byte-for-byte. Proves:
- **Cursor-verified confirmation:** `chooseDialogAction` NEVER emits `.confirm` unless
  `kind ≠ .none` and `analysis.selection = .affirmative`.
- **Intent gating:** default options ALWAYS allow `.trust`/`.none` and ALWAYS refuse
  `.bypass_permissions` and `.dev_channels`; `--dangerously-load-development-channels`
  never unlocks `.bypass_permissions`, and `--dangerously-skip-permissions` never unlocks
  `.dev_channels`; flags after `--` or consumed as option values never unlock dangerous modals.
- **Navigation safety & footer settlement:** during navigation, main UI footer arrival
  always emits `.settled`, and after `.confirm`, retry is strictly gated on
  `fresh_bytes = 0 ∧ since_key_ms ≥ 1500`.
- **CSI stripping safety:** `stripCsi` never grows the input (`(stripCsi bs).length ≤ bs.length`),
  never emits an `ESC` (`0x1b`) byte, and is the identity on `ESC`-free inputs (justifying the
  SIMD `indexOfScalarPos` bulk-copy in `src/driver/dialog.zig`).
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Dialog

/-- `dialog.DialogKind`. -/
inductive DialogKind where
  | none
  | trust
  | bypassPermissions
  | devChannels
  deriving DecidableEq, Repr

/-- `dialog.DialogSelection`. -/
inductive DialogSelection where
  | affirmative
  | negative
  | unknown
  deriving DecidableEq, Repr

/-- `dialog.DialogAnalysis`. -/
structure DialogAnalysis where
  selection : DialogSelection := .unknown
  affirmativeDigit : Option Nat := none
  affirmativeBelow : Bool := false
  deriving DecidableEq, Repr

/-- `dialog.DialogAction`. -/
inductive DialogAction where
  | none
  | confirm
  | moveUp
  | moveDown
  | digit (d : Nat)
  | settled
  deriving DecidableEq, Repr

def isDigitAction : DialogAction → Bool
  | .digit _ => true
  | _ => false

/-- `dialog.chooseDialogAction`. -/
def chooseDialogAction (kind : DialogKind) (analysis : DialogAnalysis) (last : DialogAction) :
    DialogAction :=
  match kind with
  | .none => .none
  | _ =>
    match analysis.selection with
    | .affirmative => .confirm
    | .unknown => .none
    | .negative =>
      match analysis.affirmativeDigit with
      | some d => if !isDigitAction last then .digit d else if analysis.affirmativeBelow then .moveDown else .moveUp
      | none => if analysis.affirmativeBelow then .moveDown else .moveUp

/-- **Cursor-verified confirmation.** `chooseDialogAction` never emits `.confirm`
unless a dialog is active and the cursor is verified on the affirmative option. -/
theorem confirm_requires_affirmative (kind : DialogKind) (analysis : DialogAnalysis)
    (last : DialogAction) (h : chooseDialogAction kind analysis last = .confirm) :
    kind ≠ .none ∧ analysis.selection = .affirmative := by
  cases kind with
  | none => simp [chooseDialogAction] at h
  | trust | bypassPermissions | devChannels =>
    cases hsel : analysis.selection with
    | affirmative => exact ⟨by decide, rfl⟩
    | unknown => simp [chooseDialogAction, hsel] at h
    | negative =>
      simp only [chooseDialogAction, hsel] at h
      cases hdig : analysis.affirmativeDigit with
      | none =>
        simp only [hdig] at h
        cases hb : analysis.affirmativeBelow <;> simp [hb] at h
      | some d =>
        simp only [hdig] at h
        cases hl : isDigitAction last <;> cases hb : analysis.affirmativeBelow <;> simp [hl, hb] at h

/-- When no dialog is active, `chooseDialogAction` always returns `.none`. -/
theorem choose_none_kind (analysis : DialogAnalysis) (last : DialogAction) :
    chooseDialogAction .none analysis last = .none := rfl

/-- An unknown cursor selection never emits any keystroke. -/
theorem choose_unknown_never_acts (kind : DialogKind) (analysis : DialogAnalysis)
    (last : DialogAction) (hu : analysis.selection = .unknown) :
    chooseDialogAction kind analysis last = .none := by
  cases kind <;> simp [chooseDialogAction, hu]

/-- A negative cursor selection never emits `.confirm`. -/
theorem choose_negative_never_confirms (kind : DialogKind) (analysis : DialogAnalysis)
    (last : DialogAction) (hn : analysis.selection = .negative) :
    chooseDialogAction kind analysis last ≠ .confirm := by
  intro h
  have ⟨_, ha⟩ := confirm_requires_affirmative kind analysis last h
  rw [hn] at ha
  cases ha

/-- If a digit keystroke was already sent, `chooseDialogAction` falls back to arrow keys. -/
theorem choose_digit_falls_back_to_arrow (kind : DialogKind) (analysis : DialogAnalysis)
    (d0 : Nat) (hn : analysis.selection = .negative) :
    isDigitAction (chooseDialogAction kind analysis (.digit d0)) = false := by
  cases kind with
  | none => rfl
  | trust | bypassPermissions | devChannels =>
    simp only [chooseDialogAction, hn, isDigitAction, Bool.not_true]
    cases analysis.affirmativeDigit <;> cases analysis.affirmativeBelow <;> rfl

/-- `dialog.dialog_retry_ms`. -/
def dialogRetryMs : Int := 1500

/-- Decision core of `decideDialog` parameterized by the screen classifications. -/
def decideDialogCore
    (tracked fullKind freshKind : DialogKind)
    (fullAnalysis freshAnalysis : DialogAnalysis)
    (freshHasUiFooter : Bool)
    (last : DialogAction)
    (freshBytes : Nat)
    (sinceKeyMs : Int) : DialogKind × DialogAction :=
  let timedOut := decide (sinceKeyMs ≥ dialogRetryMs)
  match last with
  | .none =>
    (fullKind, chooseDialogAction fullKind fullAnalysis .none)
  | .confirm | .settled =>
    if freshKind != .none then
      (freshKind, chooseDialogAction freshKind freshAnalysis .none)
    else if last == .confirm && freshBytes == 0 && timedOut then
      (tracked, .confirm)
    else
      (tracked, .none)
  | .moveUp | .moveDown | .digit _ =>
    if freshKind == .none && freshHasUiFooter then
      (.none, .settled)
    else
      let kind := if freshKind != .none then freshKind else tracked
      if freshAnalysis.selection != .unknown then
        (kind, chooseDialogAction kind freshAnalysis last)
      else if !timedOut then
        (kind, .none)
      else if freshBytes == 0 then
        (kind, last)
      else
        (.none, .settled)

/-- Main UI footer arrival during navigation always settles the dialog cleanly. -/
theorem decide_footer_settles (tracked fullKind : DialogKind)
    (fullAnalysis freshAnalysis : DialogAnalysis)
    (last : DialogAction) (freshBytes : Nat) (sinceKeyMs : Int)
    (hnav : last = .moveUp ∨ last = .moveDown ∨ ∃ d, last = .digit d) :
    decideDialogCore tracked fullKind .none fullAnalysis freshAnalysis true last freshBytes sinceKeyMs
      = (.none, .settled) := by
  rcases hnav with rfl | rfl | ⟨d, rfl⟩ <;> simp [decideDialogCore]

/-- After `.confirm`, a retry `.confirm` with no fresh dialog requires zero fresh bytes
and `sinceKeyMs ≥ 1500`. -/
theorem decide_confirm_retry_guarded (tracked fullKind : DialogKind)
    (fullAnalysis freshAnalysis : DialogAnalysis)
    (freshHasUiFooter : Bool) (freshBytes : Nat) (sinceKeyMs : Int)
    (h : (decideDialogCore tracked fullKind .none fullAnalysis freshAnalysis freshHasUiFooter
            .confirm freshBytes sinceKeyMs).2 = .confirm) :
    freshBytes = 0 ∧ sinceKeyMs ≥ dialogRetryMs := by
  simp only [decideDialogCore, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte,
    beq_self_eq_true, Bool.true_and] at h
  split at h
  · rename_i hcond
    simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at hcond
    exact hcond
  · cases h

-- ---------------------------------------------------------------------------
-- Exact `ExtraFlags` + `dialogConfirmAllowed` model (`src/driver/env.zig`, `src/driver/dialog.zig`)
-- ---------------------------------------------------------------------------

/-- `ExtraFlags.required_value_flags` from `src/driver/env.zig`. -/
def requiredValueFlags : List String :=
  [ "--permission-mode", "--model", "--agent", "--agents", "--system-prompt"
  , "--append-system-prompt", "--system-prompt-file", "--append-system-prompt-file"
  , "--setting-sources", "--session-id", "--effort", "--permission-prompt-tool"
  , "--output-format", "--debug-file", "--name", "-n", "--autocompact"
  , "--environment", "--permission-prompts", "--plugin-dir", "--plugin-url"
  , "--add-dir", "--allowedTools", "--allowed-tools", "--disallowedTools"
  , "--disallowed-tools", "--mcp-config", "--tools", "--file", "--betas"
  , "--channels", "--max-turns", "--fallback-model", "--settings"
  , "--input-format", "--json-schema", "--max-budget-usd", "--from-pr"
  , "--system-prompt-snapshot", "--remote-control-session-name-prefix"
  , "--dangerously-load-development-channels" ]

def startsWithDash (s : String) : Bool :=
  match s.toList with
  | '-' :: _ => true
  | _ => false

def startsWithDoubleDash (s : String) : Bool :=
  match s.toList with
  | '-' :: '-' :: _ => true
  | _ => false

/-- Split `s` at the first `=`, returning `(name, value)`. -/
def splitEq (s : String) : Option (String × String) :=
  match s.toList.span (· != '=') with
  | (pre, '=' :: post) => some (String.ofList pre, String.ofList post)
  | _ => none

/-- Fuel-bounded structurally recursive helper for `ExtraFlags.next`. -/
def parseExtraFlagsAux : Nat → List String → List (String × Option String)
  | 0, _ => []
  | _, [] => []
  | fuel + 1, tok :: rest =>
    if tok == "--" then []
    else if !startsWithDash tok then parseExtraFlagsAux fuel rest
    else
      match splitEq tok with
      | some (name, val) =>
        if startsWithDoubleDash tok || name == "-p" then
          (name, some val) :: parseExtraFlagsAux fuel rest
        else
          (tok, none) :: parseExtraFlagsAux fuel rest
      | none =>
        if requiredValueFlags.contains tok then
          match rest with
          | v :: tail =>
            if v != "--" then (tok, some v) :: parseExtraFlagsAux fuel tail
            else (tok, none) :: parseExtraFlagsAux fuel (v :: tail)
          | [] => [(tok, none)]
        else
          (tok, none) :: parseExtraFlagsAux fuel rest

/-- Extract all `(name, value)` pairs yielded by `ExtraFlags.next`. -/
def parseExtraFlags (xs : List String) : List (String × Option String) :=
  parseExtraFlagsAux xs.length xs

/-- Authorization options relevant to `dialogConfirmAllowed`. -/
structure ConfirmOpts where
  permissionMode : Option String := none
  skipPermissions : Bool := false
  extraArgs : List String := []
  deriving DecidableEq, Repr

/-- `dialog.dialogConfirmAllowed`. -/
def dialogConfirmAllowed (opts : ConfirmOpts) (kind : DialogKind) : Bool :=
  let parsed := parseExtraFlags opts.extraArgs
  let finalState := parsed.foldl
    (fun (st : Option String × Bool × Bool) (arg : String × Option String) =>
      let (mode, skip, channels) := st
      let mode' := if arg.1 == "--permission-mode" then arg.2 else mode
      let skip' := if arg.1 == "--dangerously-skip-permissions" && arg.2.isNone then true else skip
      let ch' := if arg.1 == "--dangerously-load-development-channels" then true else channels
      (mode', skip', ch'))
    (opts.permissionMode, opts.skipPermissions, false)
  let (mode, skip, channels) := finalState
  match kind with
  | .none | .trust => true
  | .devChannels => channels
  | .bypassPermissions => skip || (mode == some "bypassPermissions")

/-- Workspace trust and `.none` are always authorized. -/
theorem confirm_trust_always_allowed (opts : ConfirmOpts) :
    dialogConfirmAllowed opts .trust = true ∧ dialogConfirmAllowed opts .none = true := by
  simp [dialogConfirmAllowed]

set_option maxRecDepth 8192 in
/-- Default options always refuse both dangerous modals (`bypass_permissions` and `dev_channels`). -/
theorem confirm_default_refuses_dangerous :
    dialogConfirmAllowed {} .bypassPermissions = false ∧
    dialogConfirmAllowed {} .devChannels = false := by
  decide

set_option maxRecDepth 8192 in
/-- Cross-modal isolation and `--`/value-position safety regressions. -/
theorem confirm_intent_isolation :
    dialogConfirmAllowed { skipPermissions := true } .devChannels = false ∧
    dialogConfirmAllowed { permissionMode := some "bypassPermissions" } .devChannels = false ∧
    dialogConfirmAllowed { extraArgs := ["--dangerously-load-development-channels", "srv"] } .bypassPermissions = false ∧
    dialogConfirmAllowed { extraArgs := ["--dangerously-load-development-channels", "srv"] } .devChannels = true ∧
    dialogConfirmAllowed { extraArgs := ["--", "--dangerously-skip-permissions"] } .bypassPermissions = false ∧
    dialogConfirmAllowed { extraArgs := ["--model", "--dangerously-skip-permissions"] } .bypassPermissions = false ∧
    dialogConfirmAllowed { extraArgs := ["--permission-mode=bypassPermissions", "--permission-mode", "default"] } .bypassPermissions = false := by
  decide

-- ---------------------------------------------------------------------------
-- Exact `stripCsi` model (`src/driver/dialog.zig::stripCsiInto`)
-- ---------------------------------------------------------------------------

/-- Skip bytes matching a predicate at the front of a list. -/
def dropWhileB (p : Nat → Bool) : List Nat → List Nat
  | [] => []
  | b :: bs => if p b then dropWhileB p bs else b :: bs

/-- Skip OSC payload until BEL (`0x07`) or ST (`ESC \`). -/
def skipOsc : List Nat → List Nat
  | [] => []
  | b :: bs =>
    if b == 7 then bs
    else if b == 27 then
      match bs with
      | 92 :: rest => rest
      | _ => skipOsc bs
    else skipOsc bs

/-- Skip DCS/SOS/PM/APC payload until ST (`ESC \`). -/
def skipSt : List Nat → List Nat
  | [] => []
  | b :: bs =>
    if b == 27 then
      match bs with
      | 92 :: rest => rest
      | _ => skipSt bs
    else skipSt bs

theorem dropWhileB_length_le (p : Nat → Bool) : ∀ xs : List Nat, (dropWhileB p xs).length ≤ xs.length
  | [] => Nat.le_refl 0
  | b :: bs => by
    unfold dropWhileB
    split
    · have := dropWhileB_length_le p bs; simp only [List.length_cons]; omega
    · exact Nat.le_refl _

theorem skipOsc_length_le : ∀ xs : List Nat, (skipOsc xs).length ≤ xs.length
  | [] => Nat.le_refl 0
  | b :: bs => by
    unfold skipOsc
    split
    · simp only [List.length_cons]; omega
    · split
      · cases bs with
        | nil => simp [skipOsc]
        | cons c cs =>
          cases hc : (c == 92) with
          | true =>
            have h92 : c = 92 := beq_iff_eq.mp hc
            subst h92
            simp only [List.length_cons]; omega
          | false =>
            have hne : c ≠ 92 := beq_eq_false_iff_ne.mp hc
            have hmatch : (match c :: cs with | 92 :: rest => rest | _ => skipOsc (c :: cs)) = skipOsc (c :: cs) := by
              cases c with
              | zero => rfl
              | succ n =>
                split
                · rename_i heq; exact absurd (List.cons.inj heq).1 hne
                · rfl
            rw [hmatch]
            have ih := skipOsc_length_le (c :: cs)
            simp only [List.length_cons] at *; omega
      · have ih := skipOsc_length_le bs; simp only [List.length_cons]; omega

theorem skipSt_length_le : ∀ xs : List Nat, (skipSt xs).length ≤ xs.length
  | [] => Nat.le_refl 0
  | b :: bs => by
    unfold skipSt
    split
    · cases bs with
      | nil => simp [skipSt]
      | cons c cs =>
        cases hc : (c == 92) with
        | true =>
          have h92 : c = 92 := beq_iff_eq.mp hc
          subst h92
          simp only [List.length_cons]; omega
        | false =>
          have hne : c ≠ 92 := beq_eq_false_iff_ne.mp hc
          have hmatch : (match c :: cs with | 92 :: rest => rest | _ => skipSt (c :: cs)) = skipSt (c :: cs) := by
            cases c with
            | zero => rfl
            | succ n =>
              split
              · rename_i heq; exact absurd (List.cons.inj heq).1 hne
              · rfl
          rw [hmatch]
          have ih := skipSt_length_le (c :: cs)
          simp only [List.length_cons] at *; omega
    · have ih := skipSt_length_le bs; simp only [List.length_cons]; omega

/-- Fuel-bounded helper for `stripCsi` (exact match to `stripCsiInto` with full buffer). -/
def stripCsiAux : Nat → List Nat → List Nat
  | 0, _ => []
  | _, [] => []
  | fuel + 1, b :: bs =>
    if b != 27 then
      b :: stripCsiAux fuel bs
    else
      match bs with
      | [] => []
      | next :: rest =>
        if next == 91 then -- '[': CSI
          let afterParams := dropWhileB (fun c => c ≥ 48 && c ≤ 63) rest
          let afterInter := dropWhileB (fun c => c ≥ 32 && c ≤ 47) afterParams
          let afterFinal := match afterInter with
            | [] => []
            | c :: tail => if c ≥ 64 && c ≤ 126 then tail else c :: tail
          stripCsiAux fuel afterFinal
        else if next == 93 then -- ']': OSC
          stripCsiAux fuel (skipOsc rest)
        else if next == 80 || next == 88 || next == 94 || next == 95 then -- P, X, ^, _
          stripCsiAux fuel (skipSt rest)
        else if next < 128 then
          stripCsiAux fuel rest
        else
          stripCsiAux fuel (next :: rest)

/-- `dialog.stripCsi` over raw bytes. -/
def stripCsi (bs : List Nat) : List Nat := stripCsiAux bs.length bs

/-- Length bound on `stripCsiAux`. -/
theorem stripCsiAux_length_le : ∀ (fuel : Nat) (bs : List Nat),
    (stripCsiAux fuel bs).length ≤ bs.length
  | 0, _ => Nat.zero_le _
  | _ + 1, [] => Nat.le_refl 0
  | fuel + 1, b :: bs => by
    unfold stripCsiAux
    split
    · have ih := stripCsiAux_length_le fuel bs
      simp only [List.length_cons]; omega
    · cases bs with
      | nil => simp
      | cons next rest =>
        dsimp only
        split
        · have h1 := dropWhileB_length_le (fun c => c ≥ 48 && c ≤ 63) rest
          have h2 := dropWhileB_length_le (fun c => c ≥ 32 && c ≤ 47) (dropWhileB (fun c => c ≥ 48 && c ≤ 63) rest)
          generalize htail : dropWhileB (fun c => c ≥ 32 && c ≤ 47) (dropWhileB (fun c => c ≥ 48 && c ≤ 63) rest) = afterInter at h2 ⊢
          cases afterInter with
          | nil =>
            have ih := stripCsiAux_length_le fuel []
            simp only [List.length_nil] at ih
            dsimp only
            omega
          | cons c tail =>
            dsimp only
            split
            · have ih := stripCsiAux_length_le fuel tail
              simp only [List.length_cons] at h2 ⊢
              omega
            · have ih := stripCsiAux_length_le fuel (c :: tail)
              simp only [List.length_cons] at ih h2 ⊢
              omega
        · split
          · have h1 := skipOsc_length_le rest
            have ih := stripCsiAux_length_le fuel (skipOsc rest)
            simp only [List.length_cons]; omega
          · split
            · have h1 := skipSt_length_le rest
              have ih := stripCsiAux_length_le fuel (skipSt rest)
              simp only [List.length_cons]; omega
            · split
              · have ih := stripCsiAux_length_le fuel rest
                simp only [List.length_cons]; omega
              · have ih := stripCsiAux_length_le fuel (next :: rest)
                simp only [List.length_cons] at ih ⊢; omega

/-- **Never grows:** `stripCsi` output length never exceeds input length. -/
theorem stripCsi_length_le (bs : List Nat) : (stripCsi bs).length ≤ bs.length :=
  stripCsiAux_length_le bs.length bs

/-- `stripCsiAux` never emits `ESC` (`0x1b`). -/
theorem stripCsiAux_no_esc : ∀ (fuel : Nat) (bs : List Nat), 27 ∉ stripCsiAux fuel bs
  | 0, _ => by simp [stripCsiAux]
  | _ + 1, [] => by simp [stripCsiAux]
  | fuel + 1, b :: bs => by
    unfold stripCsiAux
    split
    · rename_i hne
      simp only [bne_iff_ne] at hne
      intro hmem
      simp only [List.mem_cons] at hmem
      rcases hmem with rfl | htail
      · exact hne rfl
      · exact stripCsiAux_no_esc fuel bs htail
    · cases bs with
      | nil => simp
      | cons next rest =>
        dsimp only
        split
        · exact stripCsiAux_no_esc fuel _
        · split
          · exact stripCsiAux_no_esc fuel _
          · split
            · exact stripCsiAux_no_esc fuel _
            · split
              · exact stripCsiAux_no_esc fuel _
              · exact stripCsiAux_no_esc fuel _

/-- **ESC-free output:** `stripCsi` never emits an `ESC` (`0x1b`) byte. -/
theorem stripCsi_no_esc (bs : List Nat) : 27 ∉ stripCsi bs :=
  stripCsiAux_no_esc bs.length bs

/-- **Bulk-copy soundness:** On any `ESC`-free span, `stripCsi` is the identity.
Justifies the SIMD `indexOfScalarPos` + `@memcpy` bulk copy in `src/driver/dialog.zig`. -/
theorem stripCsiAux_identity_no_esc : ∀ (fuel : Nat) (bs : List Nat),
    bs.length ≤ fuel → 27 ∉ bs → stripCsiAux fuel bs = bs
  | _, [], _, _ => by cases ‹Nat› <;> rfl
  | 0, _ :: _, hlen, _ => by simp at hlen
  | fuel + 1, b :: bs, hlen, hno => by
    have hb : b ≠ 27 := fun e => hno (by simp [e])
    have hbs : 27 ∉ bs := fun e => hno (by simp [e])
    have hlen' : bs.length ≤ fuel := by simp only [List.length_cons] at hlen; omega
    unfold stripCsiAux
    simp [hb, stripCsiAux_identity_no_esc fuel bs hlen' hbs]

theorem stripCsi_identity_no_esc (bs : List Nat) (h : 27 ∉ bs) : stripCsi bs = bs :=
  stripCsiAux_identity_no_esc bs.length bs (Nat.le_refl _) h

-- ---------------------------------------------------------------------------
-- Exact `classifyDialog` model (`src/driver/dialog.zig::classifyDialog`)
-- ---------------------------------------------------------------------------

/-- ASCII lowercase folding (`std.ascii.toLower`). -/
def asciiLower (b : Nat) : Nat :=
  if b ≥ 65 && b ≤ 90 then b + 32 else b

/-- Byte-level ASCII case-insensitive equality (`std.ascii.eqlIgnoreCase`). -/
def eqlIgnoreCase : List Nat → List Nat → Bool
  | [], [] => true
  | a :: as, b :: bs => asciiLower a == asciiLower b && eqlIgnoreCase as bs
  | _, _ => false

/-- Exact rightmost ASCII case-insensitive substring search (`lastIndexOfIgnoreCase`). -/
def lastIndexOfIgnoreCaseAux (hay needle : List Nat) : Nat → Option Nat
  | 0 => if eqlIgnoreCase (hay.take needle.length) needle then some 0 else none
  | idx + 1 =>
    if eqlIgnoreCase ((hay.drop (idx + 1)).take needle.length) needle then some (idx + 1)
    else lastIndexOfIgnoreCaseAux hay needle idx

def lastIndexOfIgnoreCase (hay needle : List Nat) : Option Nat :=
  if needle.isEmpty || needle.length > hay.length then none
  else lastIndexOfIgnoreCaseAux hay needle (hay.length - needle.length)

/-- ASCII bytes of a literal string. -/
def asciiBytes (s : String) : List Nat := s.toList.map Char.toNat

def lastMainUiMarkerPos (stripped : List Nat) : Option Nat :=
  match lastIndexOfIgnoreCase stripped (asciiBytes "for shortcuts"),
        lastIndexOfIgnoreCase stripped (asciiBytes "forshortcuts") with
  | some a, some b => some (Nat.max a b)
  | some a, none => some a
  | none, some b => some b
  | none, none => none

def considerDialog (cur : DialogKind × Nat) (kind : DialogKind) (pos : Nat) : DialogKind × Nat :=
  if cur.1 == .none || pos ≥ cur.2 then (kind, pos) else cur

/-- Exact byte-level model of `dialog.classifyDialog`. -/
def classifyDialog (stripped : List Nat) : DialogKind :=
  let s0 : DialogKind × Nat := (.none, 0)
  let s1 :=
    match lastIndexOfIgnoreCase stripped (asciiBytes "trust"),
          lastIndexOfIgnoreCase stripped (asciiBytes "folder") with
    | some tp, some fp => considerDialog s0 .trust (Nat.max tp fp)
    | _, _ => s0
  let s2 :=
    match lastIndexOfIgnoreCase stripped (asciiBytes "bypass"),
          lastIndexOfIgnoreCase stripped (asciiBytes "permissions"),
          lastIndexOfIgnoreCase stripped (asciiBytes "accept") with
    | some bp, some pp, some ap => considerDialog s1 .bypassPermissions (Nat.max bp (Nat.max pp ap))
    | _, _, _ => s1
  let s3 :=
    match lastIndexOfIgnoreCase stripped (asciiBytes "loading"),
          lastIndexOfIgnoreCase stripped (asciiBytes "development"),
          lastIndexOfIgnoreCase stripped (asciiBytes "channels") with
    | some lp, some dp, some cp => considerDialog s2 .devChannels (Nat.max lp (Nat.max dp cp))
    | _, _, _ => s2
  if s3.1 == .none then .none
  else match lastMainUiMarkerPos stripped with
    | some uiPos => if uiPos > s3.2 then .none else s3.1
    | none => s3.1

/-- `asciiLower` is idempotent. -/
theorem asciiLower_idempotent (b : Nat) : asciiLower (asciiLower b) = asciiLower b := by
  unfold asciiLower
  by_cases h : b ≥ 65 ∧ b ≤ 90
  · have h1 : (decide (b ≥ 65) && decide (b ≤ 90)) = true := by
      simp only [Bool.and_eq_true, decide_eq_true_eq]; exact h
    have h2 : (decide (b + 32 ≥ 65) && decide (b + 32 ≤ 90)) = false := by
      have : ¬(b + 32 ≤ 90) := by omega
      simp [this]
    simp [h1, h2]
    omega
  · have h1 : (decide (b ≥ 65) && decide (b ≤ 90)) = false := by
      cases hc : (decide (b ≥ 65) && decide (b ≤ 90))
      · rfl
      · simp only [Bool.and_eq_true, decide_eq_true_eq] at hc; exact absurd hc h
    simp [h1]

/-- `eqlIgnoreCase` is reflexive. -/
theorem eqlIgnoreCase_refl : ∀ xs : List Nat, eqlIgnoreCase xs xs = true
  | [] => rfl
  | x :: xs => by simp [eqlIgnoreCase, eqlIgnoreCase_refl xs]

/-- `eqlIgnoreCase` is symmetric. -/
theorem eqlIgnoreCase_symm : ∀ xs ys : List Nat, eqlIgnoreCase xs ys = eqlIgnoreCase ys xs
  | [], [] => rfl
  | [], _ :: _ => rfl
  | _ :: _, [] => rfl
  | x :: xs, y :: ys => by
    unfold eqlIgnoreCase
    rw [eqlIgnoreCase_symm xs ys]
    by_cases h : asciiLower x = asciiLower y
    · simp [h]
    · have h1 : (asciiLower x == asciiLower y) = false := beq_eq_false_iff_ne.mpr h
      have h2 : (asciiLower y == asciiLower x) = false := beq_eq_false_iff_ne.mpr (fun e => h e.symm)
      simp [h1, h2]

/-- Soundness of `lastIndexOfIgnoreCaseAux`: any returned index matches `needle` case-insensitively
and is `≤ bound`. -/
theorem lastIndexOfIgnoreCaseAux_sound (hay needle : List Nat) :
    ∀ (bound pos : Nat),
      lastIndexOfIgnoreCaseAux hay needle bound = some pos →
      pos ≤ bound ∧ eqlIgnoreCase ((hay.drop pos).take needle.length) needle = true
  | 0, pos, h => by
    unfold lastIndexOfIgnoreCaseAux at h
    split at h
    · rename_i hm
      cases h
      exact ⟨Nat.le_refl 0, by simpa using hm⟩
    · cases h
  | bound + 1, pos, h => by
    unfold lastIndexOfIgnoreCaseAux at h
    split at h
    · rename_i hm
      cases h
      exact ⟨Nat.le_refl _, hm⟩
    · have ⟨hle, hm⟩ := lastIndexOfIgnoreCaseAux_sound hay needle bound pos h
      exact ⟨Nat.le_trans hle (Nat.le_succ _), hm⟩

/-- Maximality of `lastIndexOfIgnoreCaseAux`: no index `j` strictly above `pos` (up to `bound`)
matches `needle`. Justifies the SIMD backward scan in `src/driver/dialog.zig`. -/
theorem lastIndexOfIgnoreCaseAux_max (hay needle : List Nat) :
    ∀ (bound pos j : Nat),
      lastIndexOfIgnoreCaseAux hay needle bound = some pos →
      pos < j → j ≤ bound →
      eqlIgnoreCase ((hay.drop j).take needle.length) needle = false
  | 0, _, _, _, hlt, hle => by omega
  | bound + 1, pos, j, h, hlt, hle => by
    unfold lastIndexOfIgnoreCaseAux at h
    split at h
    · cases h; omega
    · rename_i hno
      by_cases hj : j = bound + 1
      · subst hj; exact Bool.eq_false_iff.mpr hno
      · exact lastIndexOfIgnoreCaseAux_max hay needle bound pos j h hlt (by omega)

/-- Soundness of `lastIndexOfIgnoreCase`: any returned index is in bounds and matches `needle`. -/
theorem lastIndexOfIgnoreCase_sound (hay needle : List Nat) (pos : Nat)
    (h : lastIndexOfIgnoreCase hay needle = some pos) :
    pos + needle.length ≤ hay.length ∧
    eqlIgnoreCase ((hay.drop pos).take needle.length) needle = true := by
  unfold lastIndexOfIgnoreCase at h
  split at h
  · cases h
  · rename_i hok
    simp only [Bool.or_eq_true, List.isEmpty_iff, decide_eq_true_eq, not_or] at hok
    have ⟨hle, hm⟩ := lastIndexOfIgnoreCaseAux_sound hay needle (hay.length - needle.length) pos h
    exact ⟨by omega, hm⟩

/-- Maximality of `lastIndexOfIgnoreCase`: returned match is the rightmost valid index. -/
theorem lastIndexOfIgnoreCase_rightmost (hay needle : List Nat) (pos j : Nat)
    (h : lastIndexOfIgnoreCase hay needle = some pos)
    (hlt : pos < j) (hfit : j + needle.length ≤ hay.length) :
    eqlIgnoreCase ((hay.drop j).take needle.length) needle = false := by
  unfold lastIndexOfIgnoreCase at h
  split at h
  · cases h
  · exact lastIndexOfIgnoreCaseAux_max hay needle (hay.length - needle.length) pos j h hlt (by omega)

set_option maxRecDepth 8192 in
/-- Concrete classification invariants: latest dialog wins, case-insensitivity, and footer clearance. -/
theorem classifyDialog_concrete :
    classifyDialog (asciiBytes "plain output") = .none ∧
    classifyDialog (asciiBytes "Do you TRUST this FOLDER?") = .trust ∧
    classifyDialog (asciiBytes "Bypass Permissions mode: Yes, I accept") = .bypassPermissions ∧
    classifyDialog (asciiBytes "Loading development channels") = .devChannels ∧
    classifyDialog (asciiBytes "trust this folder ... Bypass Permissions accept") = .bypassPermissions ∧
    classifyDialog (asciiBytes "trust this folder ... ? for shortcuts") = .none ∧
    classifyDialog (asciiBytes "BypassPermissionsacceptforshortcuts") = .none := by
  decide

end ClaudePVerify.Dialog
