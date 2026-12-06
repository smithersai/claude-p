/-!
# Daemon prompt queue (`src/daemon/queue.zig`)

`PromptQueue` holds at most `max_queued_prompts` prompts and
`max_queued_bytes` bytes. `push` checks both caps before it takes the buffer,
and `pop` hands buffers back in arrival order. The model tracks prompt sizes.
-/
set_option linter.unusedSimpArgs false

namespace ClaudePVerify.Queue

/-- `protocol.max_queued_prompts`. -/
def maxPrompts : Nat := 64

/-- `protocol.max_queued_bytes`. -/
def maxBytes : Nat := 64 * 1024 * 1024

/-- Sum of the queued prompt sizes. -/
def total : List Nat → Nat
  | [] => 0
  | x :: xs => x + total xs

/-- Queued prompt sizes, oldest first, and the running `bytes` counter. -/
structure Queue where
  items : List Nat
  bytes : Nat

/-- The empty queue `PromptQueue{}`. -/
def empty : Queue := { items := [], bytes := 0 }

/-- The representation invariant `push` asserts after every admission. -/
structure WF (q : Queue) : Prop where
  sum : q.bytes = total q.items
  count : q.items.length ≤ maxPrompts
  cap : q.bytes ≤ maxBytes

/-- The `full` test in `PromptQueue.push`. -/
def Full (q : Queue) (size : Nat) : Prop :=
  maxPrompts ≤ q.items.length ∨ maxBytes - q.bytes < size

instance (q : Queue) (size : Nat) : Decidable (Full q size) :=
  inferInstanceAs (Decidable (_ ∨ _))

/-- `PromptQueue.push`: the new queue and whether the prompt was admitted. -/
def push (q : Queue) (size : Nat) : Queue × Bool :=
  if Full q size then (q, false)
  else ({ items := q.items ++ [size], bytes := q.bytes + size }, true)

/-- `PromptQueue.pop`: the new queue and the oldest prompt, if any. -/
def pop (q : Queue) : Queue × Option Nat :=
  match q.items with
  | [] => (q, none)
  | x :: xs => ({ items := xs, bytes := q.bytes - x }, some x)

theorem total_append : ∀ xs ys : List Nat, total (xs ++ ys) = total xs + total ys
  | [], ys => by simp [total]
  | x :: xs, ys => by
    have ih := total_append xs ys
    simp [total, ih] <;> omega

theorem empty_wf : WF empty :=
  { sum := rfl, count := by decide, cap := by decide }

/-- `push` keeps both caps and the byte counter exact, admitted or not. -/
theorem push_preserves_wf (q : Queue) (size : Nat) (h : WF q) : WF (push q size).1 := by
  have hp : maxPrompts = 64 := rfl
  have hs := h.sum
  have hc := h.count
  have hb := h.cap
  unfold push
  by_cases hf : Full q size
  · rw [ite_eq_left hf]
    exact h
  · rw [ite_eq_right hf]
    unfold Full at hf
    exact {
      sum := by
        show q.bytes + size = total (q.items ++ [size])
        rw [total_append]
        simp only [total]
        omega
      count := by
        show (q.items ++ [size]).length ≤ maxPrompts
        simp only [List.length_append, List.length_cons, List.length_nil]
        omega
      cap := by
        show q.bytes + size ≤ maxBytes
        omega }

/-- A rejected prompt leaves the queue untouched. -/
theorem push_full_unchanged (q : Queue) (size : Nat) (h : Full q size) :
    push q size = (q, false) := by
  unfold push
  rw [ite_eq_left h]

/-- An admitted prompt is appended behind every older prompt. -/
theorem push_admitted_appends (q : Queue) (size : Nat) (h : ¬Full q size) :
    push q size = ({ items := q.items ++ [size], bytes := q.bytes + size }, true) := by
  unfold push
  rw [ite_eq_right h]

/-- An admitted prompt never overflows the `usize` byte counter. -/
theorem admitted_fits_usize (q : Queue) (size : Nat) (h : WF q) (hf : ¬Full q size) :
    q.bytes + size < 2 ^ 64 := by
  have hm : maxBytes = 67108864 := rfl
  have hb := h.cap
  unfold Full at hf
  omega

/-- `pop` keeps the invariant. -/
theorem pop_preserves_wf (q : Queue) (h : WF q) : WF (pop q).1 := by
  obtain ⟨items, bytes⟩ := q
  cases items with
  | nil => exact h
  | cons x xs =>
    have hs : bytes = x + total xs := h.sum
    have hc : xs.length + 1 ≤ maxPrompts := h.count
    have hb : bytes ≤ maxBytes := h.cap
    exact {
      sum := by
        show bytes - x = total xs
        omega
      count := by
        show xs.length ≤ maxPrompts
        omega
      cap := by
        show bytes - x ≤ maxBytes
        omega }

/-- `pop` on an empty queue returns nothing. -/
theorem pop_empty (q : Queue) (h : q.items = []) : (pop q).2 = none := by
  simp [pop, h]

/-- FIFO: `pop` returns the oldest prompt. -/
theorem pop_returns_oldest (q : Queue) (x : Nat) (xs : List Nat) (h : q.items = x :: xs) :
    (pop q).2 = some x := by
  simp [pop, h]

/-- FIFO: admitting a newer prompt does not change which prompt runs next. -/
theorem push_keeps_head (q : Queue) (x size : Nat) (xs : List Nat) (h : q.items = x :: xs)
    (hf : ¬Full q size) : (pop (push q size).1).2 = some x := by
  rw [push_admitted_appends q size hf]
  simp [pop, h]

/-- Any interleaving of pushes and pops from the empty queue keeps the caps. -/
theorem run_wf (ops : List (Option Nat)) : ∀ q : Queue, WF q →
    WF (ops.foldl (fun acc op => match op with
      | some size => (push acc size).1
      | none => (pop acc).1) q) := by
  induction ops with
  | nil =>
    intro q h
    exact h
  | cons op rest ih =>
    intro q h
    cases op with
    | some size => exact ih (push q size).1 (push_preserves_wf q size h)
    | none => exact ih (pop q).1 (pop_preserves_wf q h)

end ClaudePVerify.Queue
