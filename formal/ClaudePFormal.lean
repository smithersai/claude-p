/-!
# Formal Specification & Proofs for `smithersai/claude-p`

Machine-checked Lean 4 proofs (zero axioms, zero unproven obligations) covering
three safety-critical invariants of `claude-p`:

1. **Rejected CLI flag completeness & soundness** (`src/args/flags.zig`):
   Every print-mode-only or hook-breaking flag is rejected in bare form,
   `<flag>=<value>` form, and bundled short `-p` form (`-pc`, `-cp`, etc.),
   while non-matching lookalike flags are preserved.
2. **Child environment sanitization** (`src/driver/spawn.zig`):
   `buildChildEnv` strips all nested-session exact markers, stripped prefixes,
   and `CLAUDE_P_FIFO`, pins `TERM=xterm-256color`, guarantees
   `CLAUDE_CODE_FORCE_SESSION_PERSISTENCE`, and preserves all safe variables.
3. **Transcript & session state-machine invariants** (`src/driver/session.zig`):
   Premature `Stop` / `StopFailure` hooks before `SessionStart` are ignored,
   `SessionStart` injects the prompt exactly once, `PermissionRequest` fails
   closed unless an explicit extra hook handles it, prompt acceptance and
   injection counts are monotonic across arbitrary hook traces, and transcript
   path identity preserves the pre-prompt byte offset.
-/

namespace ClaudePFormal

/-- Decidable character-list prefix check. -/
def charsStartsWith : List Char → List Char → Bool
  | _, [] => true
  | [], _ :: _ => false
  | x :: xs, p :: ps => x == p && charsStartsWith xs ps

/-- String prefix check backed by `charsStartsWith` (kernel-reducible). -/
def strStartsWith (s pre : String) : Bool :=
  charsStartsWith s.toList pre.toList

theorem charsStartsWith_append (pre suffix : List Char) :
    charsStartsWith (pre ++ suffix) pre = true := by
  induction pre with
  | nil => simp [charsStartsWith]
  | cons p ps ih => simp [charsStartsWith, ih]

theorem strStartsWith_append (pre suffix : String) :
    strStartsWith (pre ++ suffix) pre = true := by
  unfold strStartsWith
  rw [String.toList_append]
  exact charsStartsWith_append pre.toList suffix.toList

-- ============================================================================
-- 1. Rejected CLI Flag Detection (`src/args/flags.zig`)
-- ============================================================================

/-- Exact table of rejected flags from `src/args/flags.zig:rejected_flags`. -/
def rejectedFlags : List String :=
  [ "-p"
  , "--print"
  , "--settings"
  , "--bare"
  , "--safe-mode"
  , "--no-session-persistence"
  , "--input-format"
  , "--json-schema"
  , "--max-budget-usd"
  , "--max-turns"
  , "--fallback-model"
  , "--include-partial-messages"
  , "--forward-subagent-text"
  , "--replay-user-messages"
  , "--verbose-thinking"
  ]

/-- Take prefix before the first `'='` character (models `std.mem.sliceTo(flag, '=')`). -/
def takeBeforeEq : List Char → List Char
  | [] => []
  | c :: cs => if c == '=' then [] else c :: takeBeforeEq cs

/-- Bundled short `-p` check on character lists: `name.len > 2`, starts with `'-'`,
    second char is not `'-'`, and `'p'` occurs in the short flag bundle. -/
def isBundledShortPChars (cs : List Char) : Bool :=
  match takeBeforeEq cs with
  | c0 :: c1 :: c2 :: rest =>
      c0 == '-' && c1 != '-' && (c1 :: c2 :: rest).contains 'p'
  | _ => false

/-- Bundled short `-p` check on a flag token. -/
def isBundledShortP (flag : String) : Bool :=
  isBundledShortPChars flag.toList

/-- Models `matchFlag(flag, rejected_flags) != null`: matches exact `<name>` or `<name>=<value>`. -/
def matchesSingleFlag (flag name : String) : Bool :=
  flag == name || strStartsWith flag (name ++ "=")

/-- Match `flag` against a list of flag names. -/
def matchFlagTable (flag : String) (names : List String) : Bool :=
  names.any (fun name => matchesSingleFlag flag name)

/-- Complete model of `src/args/flags.zig:isRejectedFlag`. -/
def isRejectedFlag (flag : String) : Bool :=
  isBundledShortP flag || matchFlagTable flag rejectedFlags

theorem takeBeforeEq_no_eq : ∀ cs : List Char, '=' ∉ cs → takeBeforeEq cs = cs
  | [], _ => rfl
  | c :: cs, h => by
      have hne : c ≠ '=' := fun hEq => h (hEq ▸ List.mem_cons_self)
      have htail : '=' ∉ cs := fun hMem => h (List.mem_cons_of_mem c hMem)
      have hbeq : (c == '=') = false := beq_false_of_ne hne
      simp [takeBeforeEq, hbeq, takeBeforeEq_no_eq cs htail]

theorem takeBeforeEq_append_eq (prefixChars suffixChars : List Char)
    (hNoEq : '=' ∉ prefixChars) :
    takeBeforeEq (prefixChars ++ '=' :: suffixChars) = prefixChars := by
  induction prefixChars with
  | nil => simp [takeBeforeEq]
  | cons c cs ih =>
      have hne : c ≠ '=' := fun hEq => hNoEq (hEq ▸ List.mem_cons_self)
      have htail : '=' ∉ cs := fun hMem => hNoEq (List.mem_cons_of_mem c hMem)
      have hbeq : (c == '=') = false := beq_false_of_ne hne
      simp [takeBeforeEq, hbeq, ih htail]

theorem matchesSingleFlag_self (name : String) :
    matchesSingleFlag name name = true := by
  simp [matchesSingleFlag]

theorem matchesSingleFlag_inline (name val : String) :
    matchesSingleFlag (name ++ "=" ++ val) name = true := by
  unfold matchesSingleFlag
  have hprefix : strStartsWith ((name ++ "=") ++ val) (name ++ "=") = true :=
    strStartsWith_append (name ++ "=") val
  simp [hprefix]

/-- Every bare flag in `rejectedFlags` is rejected. -/
theorem rejected_exact_complete (f : String) (hf : f ∈ rejectedFlags) :
    isRejectedFlag f = true := by
  unfold isRejectedFlag matchFlagTable
  have hAny : rejectedFlags.any (fun name => matchesSingleFlag f name) = true :=
    List.any_eq_true.mpr ⟨f, hf, matchesSingleFlag_self f⟩
  simp [hAny]

/-- Every `<flag>=<value>` spelling of a flag in `rejectedFlags` is rejected. -/
theorem rejected_inline_value_complete (f : String) (hf : f ∈ rejectedFlags) (val : String) :
    isRejectedFlag (f ++ "=" ++ val) = true := by
  unfold isRejectedFlag matchFlagTable
  have hAny : rejectedFlags.any (fun name => matchesSingleFlag (f ++ "=" ++ val) name) = true :=
    List.any_eq_true.mpr ⟨f, hf, matchesSingleFlag_inline f val⟩
  simp [hAny]

/-- General completeness for bundled short `-p` flags: any short bundle `-<c1><c2><rest>`
    (with `c1 ≠ '-'`, no `'='` in the bundle, and `'p'` anywhere in the bundle) is rejected. -/
theorem bundled_short_p_complete (c1 c2 : Char) (rest : List Char)
    (hNotDash : c1 ≠ '-')
    (hNoEq : '=' ∉ (c1 :: c2 :: rest))
    (hHasP : 'p' ∈ (c1 :: c2 :: rest)) :
    isRejectedFlag (String.ofList ('-' :: c1 :: c2 :: rest)) = true := by
  unfold isRejectedFlag isBundledShortP isBundledShortPChars
  have hNoEqFull : '=' ∉ ('-' :: c1 :: c2 :: rest) := by
    intro hMem
    cases hMem with
    | tail _ h => exact hNoEq h
  have hTake : takeBeforeEq ('-' :: c1 :: c2 :: rest) = '-' :: c1 :: c2 :: rest :=
    takeBeforeEq_no_eq _ hNoEqFull
  have hNeDash : (c1 != '-') = true := by
    simp [bne_iff_ne, hNotDash]
  have hContains : (c1 :: c2 :: rest).contains 'p' = true :=
    List.contains_iff_mem.mpr hHasP
  rw [String.toList_ofList, hTake]
  simp only [beq_self_eq_true, hNeDash, hContains, Bool.and_true, Bool.true_or]

/-- Bundled short `-p` flags with inline `=<value>` suffixes are also rejected. -/
theorem bundled_short_p_inline_complete (c1 c2 : Char) (rest val : List Char)
    (hNotDash : c1 ≠ '-')
    (hNoEq : '=' ∉ (c1 :: c2 :: rest))
    (hHasP : 'p' ∈ (c1 :: c2 :: rest)) :
    isRejectedFlag (String.ofList (('-' :: c1 :: c2 :: rest) ++ '=' :: val)) = true := by
  unfold isRejectedFlag isBundledShortP isBundledShortPChars
  have hNoEqFull : '=' ∉ ('-' :: c1 :: c2 :: rest) := by
    intro hMem
    cases hMem with
    | tail _ h => exact hNoEq h
  have hTake : takeBeforeEq (('-' :: c1 :: c2 :: rest) ++ '=' :: val) = '-' :: c1 :: c2 :: rest :=
    takeBeforeEq_append_eq _ val hNoEqFull
  have hNeDash : (c1 != '-') = true := by
    simp [bne_iff_ne, hNotDash]
  have hContains : (c1 :: c2 :: rest).contains 'p' = true :=
    List.contains_iff_mem.mpr hHasP
  rw [String.toList_ofList, hTake]
  simp only [beq_self_eq_true, hNeDash, hContains, Bool.and_true, Bool.true_or]

/-- Soundness: if `isRejectedFlag` returns true, the flag is either a bundled short `-p`
    or matches a canonical entry in `rejectedFlags` (bare or `=<value>`). -/
theorem rejected_flag_soundness (flag : String) (h : isRejectedFlag flag = true) :
    isBundledShortP flag = true ∨
      ∃ r ∈ rejectedFlags, flag = r ∨ strStartsWith flag (r ++ "=") = true := by
  unfold isRejectedFlag matchFlagTable at h
  cases hBundle : isBundledShortP flag with
  | true => exact Or.inl rfl
  | false =>
      simp [hBundle] at h
      obtain ⟨r, hrMem, hrMatch⟩ := h
      unfold matchesSingleFlag at hrMatch
      cases hEq : (flag == r) with
      | true => exact Or.inr ⟨r, hrMem, Or.inl (eq_of_beq hEq)⟩
      | false =>
          simp [hEq] at hrMatch
          exact Or.inr ⟨r, hrMem, Or.inr hrMatch⟩

/-- Concrete regression proofs for key bundled flags (`-pc`, `-cp`) and safe lookalikes. -/
theorem concrete_bundled_and_lookalikes :
    isRejectedFlag "-p" = true ∧
    isRejectedFlag "-pc" = true ∧
    isRejectedFlag "-cp" = true ∧
    isRejectedFlag "-pc=1" = true ∧
    isRejectedFlag "--settings={}" = true ∧
    isRejectedFlag "--printer" = false ∧
    isRejectedFlag "--settingsx=1" = false ∧
    isRejectedFlag "--bareword" = false ∧
    isRejectedFlag "--model=opus" = false := by
  decide

-- ============================================================================
-- 2. Child Environment Sanitization (`src/driver/spawn.zig`)
-- ============================================================================

/-- Exact nested-session env markers stripped in `src/driver/spawn.zig`. -/
def exactStripMarkers : List String :=
  [ "CLAUDECODE"
  , "AI_AGENT"
  , "CLAUDE_CODE_ENTRYPOINT"
  , "CLAUDE_CODE_SSE_PORT"
  , "CLAUDE_CODE_CHILD_SESSION"
  , "CLAUDE_CODE_SESSION_ID"
  ]

/-- Nested-session env prefixes stripped in `src/driver/spawn.zig`. -/
def stripPrefixes : List String :=
  [ "CLAUDE_CODE_SESSION_"
  , "CLAUDE_CODE_PARENT_"
  , "CLAUDE_CODE_SUBAGENT_"
  ]

def persistenceEnv : String := "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE"

/-- Exact model of `src/driver/spawn.zig:shouldStripChildEnv`. -/
def shouldStripChildEnv (name : String) : Bool :=
  exactStripMarkers.contains name || stripPrefixes.any (fun p => strStartsWith name p)

/-- Env entry drop predicate in `buildChildEnvFromMap`. -/
def isDroppedEnvKey (name : String) : Bool :=
  shouldStripChildEnv name || name == "CLAUDE_P_FIFO" || name == "TERM"

/-- Exact model of `src/driver/spawn.zig:buildChildEnvFromMap`. -/
def buildChildEnv (env : List (String × String)) : List (String × String) :=
  let kept := env.filter (fun kv => !isDroppedEnvKey kv.1)
  let sawPersistence := kept.any (fun kv => kv.1 == persistenceEnv)
  let withTerm := kept ++ [("TERM", "xterm-256color")]
  if sawPersistence then withTerm else withTerm ++ [(persistenceEnv, "1")]

/-- Every exact nested-session marker is stripped. -/
theorem strip_exact_markers_complete (m : String) (hm : m ∈ exactStripMarkers) :
    shouldStripChildEnv m = true := by
  unfold shouldStripChildEnv
  rw [List.contains_iff_mem.mpr hm]
  rfl

/-- Every variable beginning with a stripped prefix is stripped. -/
theorem strip_prefix_markers_complete (p : String) (hp : p ∈ stripPrefixes) (suffix : String) :
    shouldStripChildEnv (p ++ suffix) = true := by
  unfold shouldStripChildEnv
  have hStart : strStartsWith (p ++ suffix) p = true := strStartsWith_append p suffix
  have hAny : stripPrefixes.any (fun pre => strStartsWith (p ++ suffix) pre) = true :=
    List.any_eq_true.mpr ⟨p, hp, hStart⟩
  rw [hAny]
  simp

private theorem term_not_stripped : shouldStripChildEnv "TERM" = false := by decide
private theorem persistence_not_stripped : shouldStripChildEnv persistenceEnv = false := by decide
private theorem term_ne_fifo : ("TERM" : String) ≠ "CLAUDE_P_FIFO" := by decide
private theorem persistence_ne_fifo : persistenceEnv ≠ "CLAUDE_P_FIFO" := by decide
private theorem persistence_ne_term : persistenceEnv ≠ "TERM" := by decide

/-- No stripped nested-session env marker can ever leak into `buildChildEnv`. -/
theorem buildChildEnv_no_stripped_leaks (env : List (String × String)) (k v : String)
    (hMem : (k, v) ∈ buildChildEnv env) :
    shouldStripChildEnv k = false := by
  unfold buildChildEnv at hMem
  dsimp only at hMem
  split at hMem
  · rw [List.mem_append] at hMem
    rcases hMem with hKept | hTerm
    · have hFilter := (List.mem_filter.mp hKept).2
      simp only [Bool.not_eq_true', isDroppedEnvKey, Bool.or_eq_false_iff] at hFilter
      exact hFilter.1.1
    · simp only [List.mem_singleton, Prod.mk.injEq] at hTerm
      rw [hTerm.1]
      exact term_not_stripped
  · rw [List.mem_append, List.mem_append] at hMem
    rcases hMem with (hKept | hTerm) | hPers
    · have hFilter := (List.mem_filter.mp hKept).2
      simp only [Bool.not_eq_true', isDroppedEnvKey, Bool.or_eq_false_iff] at hFilter
      exact hFilter.1.1
    · simp only [List.mem_singleton, Prod.mk.injEq] at hTerm
      rw [hTerm.1]
      exact term_not_stripped
    · simp only [List.mem_singleton, Prod.mk.injEq] at hPers
      rw [hPers.1]
      exact persistence_not_stripped

/-- `CLAUDE_P_FIFO` is never exported into the child environment. -/
theorem buildChildEnv_no_fifo_leak (env : List (String × String)) (v : String) :
    ("CLAUDE_P_FIFO", v) ∉ buildChildEnv env := by
  intro hMem
  unfold buildChildEnv at hMem
  dsimp only at hMem
  split at hMem
  · rw [List.mem_append] at hMem
    rcases hMem with hKept | hTerm
    · have hFilter := (List.mem_filter.mp hKept).2
      simp [isDroppedEnvKey] at hFilter
    · simp only [List.mem_singleton, Prod.mk.injEq] at hTerm
      exact term_ne_fifo hTerm.1.symm
  · rw [List.mem_append, List.mem_append] at hMem
    rcases hMem with (hKept | hTerm) | hPers
    · have hFilter := (List.mem_filter.mp hKept).2
      simp [isDroppedEnvKey] at hFilter
    · simp only [List.mem_singleton, Prod.mk.injEq] at hTerm
      exact term_ne_fifo hTerm.1.symm
    · simp only [List.mem_singleton, Prod.mk.injEq] at hPers
      exact persistence_ne_fifo hPers.1.symm

/-- `TERM=xterm-256color` is always present in the child environment. -/
theorem buildChildEnv_sets_term (env : List (String × String)) :
    ("TERM", "xterm-256color") ∈ buildChildEnv env := by
  unfold buildChildEnv
  dsimp only
  split <;> simp

/-- Every `TERM` entry in `buildChildEnv` is guaranteed to equal `"xterm-256color"`. -/
theorem buildChildEnv_term_unique_value (env : List (String × String)) (v : String)
    (hMem : ("TERM", v) ∈ buildChildEnv env) :
    v = "xterm-256color" := by
  unfold buildChildEnv at hMem
  dsimp only at hMem
  split at hMem
  · rw [List.mem_append] at hMem
    rcases hMem with hKept | hTerm
    · have hFilter := (List.mem_filter.mp hKept).2
      simp [isDroppedEnvKey] at hFilter
    · simp only [List.mem_singleton, Prod.mk.injEq] at hTerm
      exact hTerm.2
  · rw [List.mem_append, List.mem_append] at hMem
    rcases hMem with (hKept | hTerm) | hPers
    · have hFilter := (List.mem_filter.mp hKept).2
      simp [isDroppedEnvKey] at hFilter
    · simp only [List.mem_singleton, Prod.mk.injEq] at hTerm
      exact hTerm.2
    · simp only [List.mem_singleton, Prod.mk.injEq] at hPers
      exact absurd hPers.1.symm persistence_ne_term

/-- `CLAUDE_CODE_FORCE_SESSION_PERSISTENCE` is always present in `buildChildEnv`. -/
theorem buildChildEnv_ensures_persistence (env : List (String × String)) :
    ∃ v : String, (persistenceEnv, v) ∈ buildChildEnv env := by
  unfold buildChildEnv
  dsimp only
  split
  · rename_i hSaw
    obtain ⟨⟨k, val⟩, hMem, hKey⟩ := List.any_eq_true.mp hSaw
    have hk : k = persistenceEnv := eq_of_beq hKey
    subst hk
    exact ⟨val, List.mem_append_left _ hMem⟩
  · exact ⟨"1", by simp⟩

/-- Safe environment variables (neither stripped, nor `CLAUDE_P_FIFO`, nor `TERM`)
    are preserved verbatim in `buildChildEnv`. -/
theorem buildChildEnv_preserves_safe (env : List (String × String)) (k v : String)
    (hIn : (k, v) ∈ env)
    (hNotStripped : shouldStripChildEnv k = false)
    (hNotFifo : k ≠ "CLAUDE_P_FIFO")
    (hNotTerm : k ≠ "TERM") :
    (k, v) ∈ buildChildEnv env := by
  have hNotDrop : isDroppedEnvKey k = false := by
    simp [isDroppedEnvKey, hNotStripped, beq_false_of_ne hNotFifo, beq_false_of_ne hNotTerm]
  have hInKept : (k, v) ∈ env.filter (fun kv => !isDroppedEnvKey kv.1) :=
    List.mem_filter.mpr ⟨hIn, by simp [hNotDrop]⟩
  unfold buildChildEnv
  dsimp only
  split
  · exact List.mem_append_left _ hInKept
  · exact List.mem_append_left _ (List.mem_append_left _ hInKept)

-- ============================================================================
-- 3. Transcript & Session State-Machine Transitions (`src/driver/session.zig`)
-- ============================================================================

/-- Lifecycle phase of a single-shot PTY session (`RunnerState` + terminal states). -/
inductive SessionPhase where
  | waitingForReady
  | awaitingStop
  | stopped
  | failed
  deriving DecidableEq, Repr

/-- Nonce-verified hook events from the relay FIFO. -/
inductive HookEvent where
  | sessionStart (transcriptPath : Option String)
  | userPromptSubmit (truncated : Bool) (transcriptPath : Option String)
  | permissionRequest
  | stop (transcriptPath : Option String)
  | stopFailure (transcriptPath : Option String)
  | unknown
  deriving DecidableEq, Repr

/-- Abstract state of `SessionRunner` + `FinalizerState`. -/
structure SessionState where
  phase : SessionPhase
  promptAccepted : Bool
  promptInjections : Nat
  stopFailed : Bool
  hasPermissionHook : Bool
  transcriptPath : Option String
  prePromptOffset : Option Nat
  deriving DecidableEq, Repr

/-- Initial state created by `SessionRunner.init`. -/
def SessionState.init (hasPermissionHook : Bool) : SessionState :=
  { phase := .waitingForReady
  , promptAccepted := false
  , promptInjections := 0
  , stopFailed := false
  , hasPermissionHook := hasPermissionHook
  , transcriptPath := none
  , prePromptOffset := none
  }

/-- Update transcript path and offset: keeping the exact same path preserves `prePromptOffset`;
    switching to a new path resets `prePromptOffset` to `none` for recomputation. -/
def updateTranscriptPath (s : SessionState) (nextPath : Option String) : SessionState :=
  match nextPath with
  | none => s
  | some p =>
      if s.transcriptPath == some p then s
      else { s with transcriptPath := some p, prePromptOffset := none }

theorem updateTranscriptPath_fields (s : SessionState) (p : Option String) :
    (updateTranscriptPath s p).phase = s.phase ∧
    (updateTranscriptPath s p).promptAccepted = s.promptAccepted ∧
    (updateTranscriptPath s p).promptInjections = s.promptInjections := by
  cases p with
  | none => simp [updateTranscriptPath]
  | some q =>
      dsimp [updateTranscriptPath]
      split <;> simp

/-- Single-step transition function modeling `SessionRunner.handleHookEvent`. -/
def stepSession (s : SessionState) (ev : HookEvent) : SessionState :=
  match s.phase with
  | .stopped | .failed => s
  | .waitingForReady =>
      match ev with
      | .sessionStart p =>
          let path' := match s.transcriptPath with
            | some existing => some existing
            | none => p
          { s with
            phase := .awaitingStop
          , promptInjections := 1
          , transcriptPath := path'
          }
      | _ => s
  | .awaitingStop =>
      match ev with
      | .sessionStart _ => s
      | .userPromptSubmit truncated p =>
          let s' := updateTranscriptPath s p
          if truncated then
            { s' with phase := .failed }
          else
            { s' with promptAccepted := true }
      | .permissionRequest =>
          if s.hasPermissionHook then s
          else { s with phase := .failed }
      | .stop p =>
          let s' := updateTranscriptPath s p
          { s' with phase := .stopped, promptAccepted := true }
      | .stopFailure p =>
          let s' := updateTranscriptPath s p
          { s' with phase := .failed, promptAccepted := true, stopFailed := true }
      | .unknown => s

/-- Fold `stepSession` across an arbitrary sequence of hook events. -/
def stepSessionMany (s : SessionState) (evs : List HookEvent) : SessionState :=
  evs.foldl stepSession s

/-- Before `SessionStart`, premature `Stop` and `StopFailure` events are ignored. -/
theorem stop_ignored_before_ready (s : SessionState) (hWait : s.phase = .waitingForReady)
    (p : Option String) :
    stepSession s (.stop p) = s ∧ stepSession s (.stopFailure p) = s := by
  simp [stepSession, hWait]

/-- `SessionStart` transitions `waitingForReady` -> `awaitingStop` with 1 prompt injection,
    and a second `SessionStart` is a no-op (never double-injects). -/
theorem session_start_transitions_once (hasHook : Bool) (p1 p2 : Option String) :
    let s1 := stepSession (SessionState.init hasHook) (.sessionStart p1)
    let s2 := stepSession s1 (.sessionStart p2)
    s1.phase = .awaitingStop ∧ s1.promptInjections = 1 ∧ s2 = s1 := by
  simp [SessionState.init, stepSession]

/-- Without a custom `PermissionRequest` extra hook, `PermissionRequest` fails closed. -/
theorem permission_request_fails_closed (s : SessionState)
    (hAwait : s.phase = .awaitingStop) (hNoHook : s.hasPermissionHook = false) :
    (stepSession s .permissionRequest).phase = .failed := by
  simp [stepSession, hAwait, hNoHook]

/-- With an explicit `PermissionRequest` extra hook, `PermissionRequest` does not abort. -/
theorem permission_request_preserved_with_hook (s : SessionState)
    (hAwait : s.phase = .awaitingStop) (hHook : s.hasPermissionHook = true) :
    stepSession s .permissionRequest = s := by
  simp [stepSession, hAwait, hHook]

/-- `StopFailure` while awaiting stop marks `stopFailed = true`, `promptAccepted = true`,
    and enters terminal `failed` phase. -/
theorem stop_failure_marks_failed (s : SessionState) (hAwait : s.phase = .awaitingStop)
    (p : Option String) :
    let s' := stepSession s (.stopFailure p)
    s'.phase = .failed ∧ s'.stopFailed = true ∧ s'.promptAccepted = true := by
  simp [stepSession, hAwait]

/-- Receiving the same transcript path never clobbers `prePromptOffset`. -/
theorem updateTranscriptPath_same_preserves_offset (s : SessionState) (p : String)
    (hSame : s.transcriptPath = some p) :
    updateTranscriptPath s (some p) = s := by
  simp [updateTranscriptPath, hSame]

/-- `promptAccepted = true` is monotone (irreversible) across every single hook step. -/
theorem stepSession_promptAccepted_mono (s : SessionState) (ev : HookEvent)
    (hAcc : s.promptAccepted = true) :
    (stepSession s ev).promptAccepted = true := by
  cases hPhase : s.phase <;> cases ev <;> simp [stepSession, hPhase, hAcc]
  · rename_i truncated p
    have hUp := (updateTranscriptPath_fields s p).2.1
    cases truncated <;> simp [hUp, hAcc]
  · split <;> simp [hAcc]

/-- `promptInjections` never decreases on any transition from a valid state (`= 0` before start). -/
theorem stepSession_injections_mono (s : SessionState) (ev : HookEvent)
    (hInv : s.phase = .waitingForReady → s.promptInjections = 0) :
    s.promptInjections ≤ (stepSession s ev).promptInjections := by
  cases hPhase : s.phase <;> cases ev <;> simp [stepSession, hPhase]
  · rw [hInv hPhase]; omega
  · rename_i truncated p
    have hUp := (updateTranscriptPath_fields s p).2.2
    cases truncated <;> simp [hUp]
  · split <;> simp
  · rename_i p
    have hUp := (updateTranscriptPath_fields s p).2.2
    simp [hUp]
  · rename_i p
    have hUp := (updateTranscriptPath_fields s p).2.2
    simp [hUp]

/-- Terminal states (`stopped` or `failed`) are absorbing across any future hook sequence. -/
theorem terminal_absorbing (s : SessionState) (evs : List HookEvent)
    (hTerm : s.phase = .stopped ∨ s.phase = .failed) :
    stepSessionMany s evs = s := by
  induction evs with
  | nil => rfl
  | cons ev rest ih =>
      simp only [stepSessionMany, List.foldl_cons]
      have hStep : stepSession s ev = s := by
        rcases hTerm with h | h <;> simp [stepSession, h]
      rw [hStep]
      exact ih

/-- `promptAccepted = true` is preserved across arbitrary hook event sequences. -/
theorem stepSessionMany_promptAccepted_mono (s : SessionState) (evs : List HookEvent)
    (hAcc : s.promptAccepted = true) :
    (stepSessionMany s evs).promptAccepted = true := by
  induction evs generalizing s with
  | nil => exact hAcc
  | cons ev rest ih =>
      simp only [stepSessionMany, List.foldl_cons]
      exact ih (stepSession s ev) (stepSession_promptAccepted_mono s ev hAcc)

/-- Any session that reaches `.stopped` from `SessionState.init` MUST have accepted its prompt. -/
theorem stopped_implies_prompt_accepted (s : SessionState) (evs : List HookEvent)
    (hInit : s.phase ≠ .stopped ∨ s.promptAccepted = true)
    (hStopped : (stepSessionMany s evs).phase = .stopped) :
    (stepSessionMany s evs).promptAccepted = true := by
  induction evs generalizing s with
  | nil =>
      simp only [stepSessionMany, List.foldl_nil] at hStopped ⊢
      rcases hInit with hNe | hAcc
      · exact absurd hStopped hNe
      · exact hAcc
  | cons ev rest ih =>
      simp only [stepSessionMany, List.foldl_cons] at hStopped ⊢
      apply ih (stepSession s ev) _ hStopped
      cases hPhase : s.phase
      · cases ev <;> simp [stepSession, hPhase]
      · cases ev with
        | sessionStart _ => simp [stepSession, hPhase]
        | userPromptSubmit truncated p =>
            have hUpPhase := (updateTranscriptPath_fields s p).1
            cases truncated <;> simp [stepSession, hPhase, hUpPhase]
        | permissionRequest =>
            cases hHook : s.hasPermissionHook <;> simp [stepSession, hPhase, hHook]
        | stop _ => simp [stepSession, hPhase]
        | stopFailure _ => simp [stepSession, hPhase]
        | unknown => simp [stepSession, hPhase]
      · right
        have hAcc : s.promptAccepted = true := by
          rcases hInit with hNe | hAcc
          · exact absurd hPhase hNe
          · exact hAcc
        exact stepSession_promptAccepted_mono s ev hAcc
      · simp [stepSession, hPhase]

end ClaudePFormal
