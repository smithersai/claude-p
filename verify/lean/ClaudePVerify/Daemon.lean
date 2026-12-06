/-!
# Daemon turn state machine (`src/daemon/runtime.zig`)

`DaemonLoop` moves between `waiting_for_ready`, `idle` and `busy`. The model
keeps the fields that gate transitions (`injections`, `prompt_acked`,
`pending_stop`, the queue length, the `PermissionRequest` extra hook) and
counts the protocol frames each transition writes: `system/init` frames,
dispatched turns and turn-ending `result` frames.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Daemon

/-- `protocol.State`. -/
inductive Phase where
  | waiting
  | idle
  | busy
  deriving DecidableEq, Repr

/-- Inputs that drive `DaemonLoop`: hook events, loop ticks and stdin frames. -/
inductive Event where
  | sessionStart
  | userPromptSubmit
  | permissionRequest
  | stop
  | stopConfirmed
  | stopFailure
  | enqueue
  | dispatch
  | pasted
  | interrupted
  deriving DecidableEq, Repr

structure State where
  phase : Phase
  injections : Nat
  acked : Bool
  pendingStop : Bool
  queued : Nat
  permHook : Bool
  inits : Nat
  turns : Nat
  results : Nat

/-- A fresh daemon before `SessionStart`. -/
def State.init (permHook : Bool) : State :=
  { phase := .waiting, injections := 0, acked := false, pendingStop := false, queued := 0,
    permHook := permHook, inits := 0, turns := 0, results := 0 }

/-- Write one `result` frame, clear the pending Stop and return to `idle`. -/
def endTurn (s : State) : State :=
  { s with phase := .idle, pendingStop := false, results := s.results + 1 }

/-- One `DaemonLoop` transition. -/
def step (s : State) : Event → State
  | .sessionStart =>
    if s.phase = .waiting then { s with phase := .idle, inits := s.inits + 1 } else s
  | .userPromptSubmit =>
    if s.phase = .busy ∧ 0 < s.injections then { s with acked := true } else s
  | .permissionRequest =>
    if s.phase = .busy ∧ 0 < s.injections ∧ s.permHook = false then endTurn s else s
  | .stop =>
    if s.phase = .busy ∧ s.acked = true then { s with pendingStop := true } else s
  | .stopConfirmed =>
    if s.phase = .busy ∧ s.pendingStop = true then endTurn s else s
  | .stopFailure =>
    if s.phase = .busy ∧ s.acked = true then endTurn s else s
  | .enqueue => { s with queued := s.queued + 1 }
  | .dispatch =>
    if s.phase = .idle ∧ 0 < s.queued then
      { s with phase := .busy, injections := 0, acked := false, pendingStop := false,
               queued := s.queued - 1, turns := s.turns + 1 }
    else s
  | .pasted =>
    if s.phase = .busy then { s with injections := s.injections + 1 } else s
  | .interrupted =>
    if s.phase = .busy then endTurn s else s

/-- Apply a trace of events. -/
def run (s : State) (evs : List Event) : State := evs.foldl step s

/-- Turns still waiting for their `result` frame. -/
def openTurns : Phase → Nat
  | .busy => 1
  | _ => 0

/-- `system/init` frames a daemon in this phase has written. -/
def initFrames : Phase → Nat
  | .waiting => 0
  | _ => 1

/-- Every dispatched turn has exactly one `result` frame or is still open. -/
def Balanced (s : State) : Prop := s.turns = s.results + openTurns s.phase

/-- `system/init` is written exactly when the daemon leaves `waiting_for_ready`. -/
def InitOnce (s : State) : Prop := s.inits = initFrames s.phase

/-- A provisional Stop only exists for a busy turn whose prompt was acknowledged. -/
def PendingSound (s : State) : Prop := s.pendingStop = true → s.phase = .busy ∧ s.acked = true

/-- An acknowledged prompt was typed into the PTY at least once. -/
def AckSound (s : State) : Prop := s.phase = .busy → s.acked = true → 0 < s.injections

theorem step_balanced (s : State) (ev : Event) (h : Balanced s) : Balanced (step s ev) := by
  obtain ⟨phase, injections, acked, pendingStop, queued, permHook, inits, turns, results⟩ := s
  cases phase <;> cases ev <;>
    simp_all [Balanced, step, endTurn, openTurns] <;>
    (try split) <;> (try simp_all [Balanced, step, endTurn, openTurns]) <;> (try omega)

theorem step_init_once (s : State) (ev : Event) (h : InitOnce s) : InitOnce (step s ev) := by
  obtain ⟨phase, injections, acked, pendingStop, queued, permHook, inits, turns, results⟩ := s
  cases phase <;> cases ev <;>
    simp_all [InitOnce, step, endTurn, initFrames] <;>
    (try split) <;> (try simp_all [InitOnce, step, endTurn, initFrames]) <;> (try omega)

theorem step_pending_sound (s : State) (ev : Event) (h : PendingSound s) :
    PendingSound (step s ev) := by
  obtain ⟨phase, injections, acked, pendingStop, queued, permHook, inits, turns, results⟩ := s
  cases phase <;> cases ev <;> cases acked <;> cases pendingStop <;>
    simp_all [PendingSound, step, endTurn] <;>
    (try split) <;> (try simp_all [PendingSound, step, endTurn])

theorem step_ack_sound (s : State) (ev : Event) (h : AckSound s) : AckSound (step s ev) := by
  obtain ⟨phase, injections, acked, pendingStop, queued, permHook, inits, turns, results⟩ := s
  cases phase <;> cases ev <;> cases acked <;>
    simp_all [AckSound, step, endTurn] <;>
    (try split) <;> (try simp_all [AckSound, step, endTurn]) <;> (try omega)

/-- The four invariants hold together along every trace. -/
structure Inv (s : State) : Prop where
  balanced : Balanced s
  initOnce : InitOnce s
  pendingSound : PendingSound s
  ackSound : AckSound s

theorem init_inv (permHook : Bool) : Inv (State.init permHook) :=
  { balanced := rfl
    initOnce := rfl
    pendingSound := by intro h; cases h
    ackSound := by intro h; cases h }

theorem step_inv (s : State) (ev : Event) (h : Inv s) : Inv (step s ev) :=
  { balanced := step_balanced s ev h.balanced
    initOnce := step_init_once s ev h.initOnce
    pendingSound := step_pending_sound s ev h.pendingSound
    ackSound := step_ack_sound s ev h.ackSound }

theorem run_inv (evs : List Event) : ∀ s : State, Inv s → Inv (run s evs) := by
  induction evs with
  | nil =>
    intro s h
    exact h
  | cons e es ih =>
    intro s h
    exact ih (step s e) (step_inv s e h)

/-- **One result per turn.** No trace writes more `result` frames than turns
it dispatched, and an idle daemon has answered every turn. -/
theorem results_never_exceed_turns (permHook : Bool) (evs : List Event) :
    (run (State.init permHook) evs).results ≤ (run (State.init permHook) evs).turns := by
  have h : Balanced (run (State.init permHook) evs) := (run_inv evs _ (init_inv permHook)).balanced
  unfold Balanced at h
  omega

theorem idle_daemon_answered_every_turn (permHook : Bool) (evs : List Event)
    (hidle : (run (State.init permHook) evs).phase = .idle) :
    (run (State.init permHook) evs).results = (run (State.init permHook) evs).turns := by
  have h : Balanced (run (State.init permHook) evs) := (run_inv evs _ (init_inv permHook)).balanced
  unfold Balanced at h
  rw [hidle] at h
  exact h.symm

/-- **One `system/init`.** No trace writes the frame twice. -/
theorem system_init_at_most_once (permHook : Bool) (evs : List Event) :
    (run (State.init permHook) evs).inits ≤ 1 := by
  have h : InitOnce (run (State.init permHook) evs) := (run_inv evs _ (init_inv permHook)).initOnce
  unfold InitOnce at h
  rw [h]
  cases (run (State.init permHook) evs).phase <;> decide

/-- A Stop or StopFailure outside an acknowledged busy turn changes nothing. -/
theorem stale_stop_ignored (s : State) (h : s.phase ≠ .busy ∨ s.acked = false) :
    step s .stop = s ∧ step s .stopFailure = s := by
  obtain ⟨phase, injections, acked, pendingStop, queued, permHook, inits, turns, results⟩ := s
  cases phase <;> cases acked <;> simp_all [step]

/-- Before `SessionStart`, only `SessionStart` and stdin frames change state. -/
theorem hooks_before_ready_ignored (s : State) (ev : Event) (hw : s.phase = .waiting)
    (h1 : ev ≠ .sessionStart) (h2 : ev ≠ .enqueue) : step s ev = s := by
  obtain ⟨phase, injections, acked, pendingStop, queued, permHook, inits, turns, results⟩ := s
  cases ev <;> simp_all [step]

/-- `PermissionRequest` fails fast: the turn ends with one `result` frame. -/
theorem permission_request_fails_fast (s : State) (hb : s.phase = .busy) (hi : 0 < s.injections)
    (hp : s.permHook = false) :
    (step s .permissionRequest).phase = .idle ∧
    (step s .permissionRequest).results = s.results + 1 := by
  simp [step, endTurn, hb, hi, hp]

/-- An explicit `PermissionRequest` extra hook keeps the turn running. -/
theorem permission_request_deferred_to_hook (s : State) (hp : s.permHook = true) :
    step s .permissionRequest = s := by
  simp [step, hp]

/-- A busy daemon never dispatches a second prompt. -/
theorem one_active_prompt (s : State) (hb : s.phase = .busy) : step s .dispatch = s := by
  simp [step, hb]

/-- Dispatch starts each turn unacknowledged with no provisional Stop. -/
theorem dispatch_resets_turn (s : State) (hi : s.phase = .idle) (hq : 0 < s.queued) :
    (step s .dispatch).phase = .busy ∧ (step s .dispatch).acked = false ∧
    (step s .dispatch).pendingStop = false ∧ (step s .dispatch).injections = 0 := by
  simp [step, hi, hq]

end ClaudePVerify.Daemon
