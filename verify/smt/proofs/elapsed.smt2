; Clock arithmetic in src/daemon/protocol.zig.
; elapsedMs: for now > start (i128) the wrapping u128 subtraction equals the
; true difference, so the reported duration is never a wrapped value.
; progressTimedOut: last_ns (i64) + (timeout_ms (u64) + 1) * ns_per_ms cannot
; overflow i128.
(set-logic QF_BV)
(declare-const start (_ BitVec 128))
(declare-const now (_ BitVec 128))
(declare-const last (_ BitVec 64))
(declare-const timeout (_ BitVec 64))
(define-fun diff () (_ BitVec 128) (bvsub now start))
; Witness: start negative and now positive, the case a signed subtraction overflows.
(push)
(assert (bvslt start (_ bv0 128)))
(assert (bvsgt now (_ bv0 128)))
(assert (bvslt (bvsub now start) (_ bv0 128)))
(check-sat)
(pop)
; Claim 1: the unsigned difference is positive and exact.
(push)
(assert (bvsgt now start))
(assert (or (= diff (_ bv0 128))
            (distinct ((_ zero_extend 2) diff)
                      (bvsub ((_ sign_extend 2) now) ((_ sign_extend 2) start)))))
(check-sat)
(pop)
; Claim 2: the watchdog deadline does not overflow i128.
(push)
(define-fun deadline128 () (_ BitVec 128)
  (bvadd ((_ sign_extend 64) last)
         (bvmul (bvadd ((_ zero_extend 64) timeout) (_ bv1 128)) (_ bv1000000 128))))
(define-fun deadline256 () (_ BitVec 256)
  (bvadd ((_ sign_extend 192) last)
         (bvmul (bvadd ((_ zero_extend 192) timeout) (_ bv1 256)) (_ bv1000000 256))))
(assert (distinct ((_ sign_extend 128) deadline128) deadline256))
(check-sat)
(pop)
