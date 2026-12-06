; pauseUntil (src/driver/paste.zig) sleeps
;   @intCast(@min(remaining, 8 * ns_per_ms))
; where remaining = min(deadline, start + duration) - now, all i128.
; The monotonic clock is non-negative and below 2^64 ns.
(set-logic QF_BV)
(declare-const start (_ BitVec 128))
(declare-const now (_ BitVec 128))
(declare-const deadline (_ BitVec 128))
(declare-const duration (_ BitVec 64))
(define-fun clock_max () (_ BitVec 128) (_ bv18446744073709551616 128))
(define-fun slice () (_ BitVec 128) (_ bv8000000 128))
(assert (bvsge start (_ bv0 128)))
(assert (bvslt start clock_max))
(assert (bvsge now start))
(assert (bvslt now clock_max))
(define-fun target () (_ BitVec 128) (bvadd start ((_ zero_extend 64) duration)))
(define-fun end () (_ BitVec 128) (ite (bvslt deadline target) deadline target))
(define-fun remaining () (_ BitVec 128) (bvsub end now))
(define-fun nap () (_ BitVec 128) (ite (bvslt remaining slice) remaining slice))
; Witness: the unbounded deadline maxInt(i128) used by typePromptTo.
(push)
(assert (= deadline #x7fffffffffffffffffffffffffffffff))
(assert (bvsgt remaining (_ bv0 128)))
(check-sat)
(pop)
; Claim 1: start + duration does not overflow i128.
(push)
(assert (bvslt target start))
(check-sat)
(pop)
; Claim 2: end - now does not overflow i128 for any deadline at or after the
; lowest clock value, so the sign test on `remaining` is exact.
(push)
(assert (bvsge deadline (_ bv0 128)))
(assert (distinct ((_ sign_extend 1) remaining)
                  (bvsub ((_ sign_extend 1) end) ((_ sign_extend 1) now))))
(check-sat)
(pop)
; Claim 3: the value cast to u64 for Thread.sleep is in (0, 8 ms].
(push)
(assert (bvsgt remaining (_ bv0 128)))
(assert (or (bvsle nap (_ bv0 128)) (bvsgt nap slice)))
(check-sat)
(pop)
