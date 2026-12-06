; Timeout arithmetic in src/stdin.zig (timeoutMs, remainingTimeoutMs, msUntil)
; and the stdin deadline in src/main.zig:
;   run_timeout_ms = timeoutMs(seconds)
;   stdin_deadline_ns = start_ns + run_timeout_ms * ns_per_ms
; The monotonic clock is below 2^63 ns (292 years of uptime).
(set-logic QF_BV)
(declare-const seconds (_ BitVec 32))
(declare-const start (_ BitVec 64))
(declare-const now (_ BitVec 64))
(define-fun u64max () (_ BitVec 64) #xffffffffffffffff)
(define-fun ns_per_ms () (_ BitVec 64) (_ bv1000000 64))
(define-fun ms () (_ BitVec 64) (bvmul ((_ zero_extend 32) seconds) (_ bv1000 64)))
(define-fun deadline () (_ BitVec 64) (bvadd start (bvmul ms ns_per_ms)))
(define-fun wide ((x (_ BitVec 64))) (_ BitVec 128) ((_ zero_extend 64) x))
(assert (distinct seconds (_ bv0 32)))
(assert (bvult start #x8000000000000000))
; Witness: the largest timeout is representable.
(push)
(assert (= seconds #xffffffff))
(check-sat)
(pop)
; Claim 1: timeoutMs is at least 1000 and never equals the disabled sentinel.
(push)
(assert (or (bvult ms (_ bv1000 64)) (= ms u64max)))
(check-sat)
(pop)
; Claim 2: the timeout in nanoseconds, run_timeout_ms * ns_per_ms, does not
; wrap u64 and is at most 4294967295 s. Adding it to start_ns does not wrap.
(push)
(assert (or (bvugt ms (_ bv4294967295000 64))
            (bvugt (bvmul ms ns_per_ms) (_ bv4294967295000000000 64))
            (bvult deadline start)))
(check-sat)
(pop)
; Claim 3: msUntil(now, target) for any target up to the latest deadline that
; claim 2 allows. The rounding addition does not wrap, and the dividend is at
; least ns_per_ms, so the quotient is at least 1.
(push)
(declare-const budget (_ BitVec 64))
(assert (bvule budget (_ bv4294967295000000000 64)))
(define-fun target () (_ BitVec 64) (bvadd start budget))
(assert (bvult now target))
(define-fun span () (_ BitVec 64) (bvsub target now))
(define-fun rounded () (_ BitVec 64) (bvadd span (_ bv999999 64)))
(assert (or (bvult rounded span) (bvult rounded ns_per_ms)))
(check-sat)
(pop)
; Claim 4: remainingTimeoutMs stays in [1, total] for an enabled timeout and
; any elapsed millisecond count.
(push)
(declare-const spent (_ BitVec 64))
(define-fun left () (_ BitVec 64) (ite (bvult ms spent) (_ bv0 64) (bvsub ms spent)))
(define-fun rem () (_ BitVec 64) (ite (bvugt left (_ bv1 64)) left (_ bv1 64)))
(assert (or (bvult rem (_ bv1 64)) (bvugt rem ms)))
(check-sat)
(pop)
