; Provisional Stop grace clamping and bounded summary retry in src/driver/finalizer.zig
; (recordStop and acceptParsedSummary).
(set-logic QF_BV)
(declare-const now_ns (_ BitVec 128))
(declare-const grace_ns (_ BitVec 128))
(declare-const deadline_ns (_ BitVec 128))
(declare-const attempt (_ BitVec 64))
(declare-const stop_failed Bool)
(declare-const matches Bool)
(declare-const has_text_or_err Bool)
(define-fun max_clock () (_ BitVec 128) (bvshl (_ bv1 128) (_ bv120 128)))
(define-fun max_grace () (_ BitVec 128) (_ bv60000000000 128)) ; 60s upper bound
; Preconditions on monotonic clock, grace window, deadline, and attempt index.
(assert (bvsge now_ns (_ bv0 128)))
(assert (bvsle now_ns max_clock))
(assert (bvsge grace_ns (_ bv0 128)))
(assert (bvsle grace_ns max_grace))
(assert (bvsge deadline_ns (_ bv0 128)))
(assert (bvsle deadline_ns max_clock))
(assert (bvult attempt (_ bv20 64)))
(define-fun target_ns () (_ BitVec 128) (bvadd now_ns grace_ns))
(define-fun confirm_until () (_ BitVec 128)
  (ite (bvsle deadline_ns target_ns) deadline_ns target_ns))
(define-fun deadline_reached () Bool (bvsge now_ns deadline_ns))
(define-fun accepted () Bool
  (ite stop_failed
    true
    (ite (and has_text_or_err matches)
      true
      (and (or (= attempt (_ bv19 64)) deadline_reached) (not matches)))))
(define-fun is_error_out () Bool (ite stop_failed true false))
; Witness: non-failing Stop accepted on final attempt (19) after stale mismatch.
(push)
(assert (not stop_failed))
(assert (not matches))
(assert (= attempt (_ bv19 64)))
(assert (bvsle now_ns deadline_ns))
(assert accepted)
(check-sat)
(pop)
; Claim 1: now_ns + grace_ns never overflows signed i128 and is >= now_ns.
(push)
(assert (bvslt target_ns now_ns))
(check-sat)
(pop)
; Claim 2: confirm_until never extends past deadline_ns.
(push)
(assert (bvsgt confirm_until deadline_ns))
(check-sat)
(pop)
; Claim 3: while now_ns <= deadline_ns, confirm_until is never in the past (< now_ns).
(push)
(assert (bvsle now_ns deadline_ns))
(assert (bvslt confirm_until now_ns))
(check-sat)
(pop)
; Claim 4: StopFailure is always accepted immediately with is_error = true, and
; a non-matching non-failing summary is never accepted before attempt 19 or deadline.
(push)
(assert (or (and stop_failed (or (not accepted) (not is_error_out)))
            (and (not stop_failed) (not matches) (bvult attempt (_ bv19 64))
                 (not deadline_reached) accepted)))
(check-sat)
(pop)
