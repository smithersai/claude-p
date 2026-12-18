; laterSignalAction and exitIfSignaled (src/main.zig):
; 2-second saturating signal-escalation window and 128 + sig u8 exit-code range.
(set-logic QF_BV)
(declare-const first_ns (_ BitVec 64))
(declare-const now_ns (_ BitVec 64))
(declare-const sig (_ BitVec 32))
(define-fun window_ns () (_ BitVec 64) (_ bv2000000000 64))
(define-fun sat_sub ((a (_ BitVec 64)) (b (_ BitVec 64))) (_ BitVec 64)
  (ite (bvult a b) (_ bv0 64) (bvsub a b)))
(define-fun escalate () Bool
  (and (distinct first_ns (_ bv0 64))
       (bvuge (sat_sub now_ns first_ns) window_ns)))
; Witness: escalation after 2 seconds is reachable.
(push)
(assert escalate)
(check-sat)
(pop)
; Claim 1: if first_ns == 0, never escalate.
(push)
(assert (= first_ns (_ bv0 64)))
(assert escalate)
(check-sat)
(pop)
; Claim 2: if now_ns < first_ns, saturating subtraction yields 0 so we never escalate.
(push)
(assert (bvult now_ns first_ns))
(assert escalate)
(check-sat)
(pop)
; Claim 3: for first_ns > 0 and now_ns >= first_ns, escalate iff now_ns - first_ns >= 2s.
(push)
(assert (distinct first_ns (_ bv0 64)))
(assert (bvuge now_ns first_ns))
(assert (distinct escalate (bvuge (bvsub now_ns first_ns) window_ns)))
(check-sat)
(pop)
; Claim 4: for any POSIX signal in [1, 127] (including HUP=1, INT=2, TERM=15),
; 128 + sig is in [129, 255] and fits u8 without overflow.
(push)
(assert (bvuge sig (_ bv1 32)))
(assert (bvule sig (_ bv127 32)))
(define-fun code () (_ BitVec 32) (bvadd (_ bv128 32) sig))
(assert (or (bvult code (_ bv129 32)) (bvugt code (_ bv255 32))))
(check-sat)
(pop)
