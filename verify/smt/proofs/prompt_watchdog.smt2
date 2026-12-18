; promptWatchdogAction (src/driver/watchdog.zig):
; Completeness, boundary safety, and monotonicity across all u32/i64 inputs.
; Action encoding: 0 = wait, 1 = reinject, 2 = give_up.
(set-logic QF_BV)
(declare-const accepted Bool)
(declare-const inj1 (_ BitVec 32))
(declare-const inj2 (_ BitVec 32))
(declare-const t1 (_ BitVec 64))
(declare-const t2 (_ BitVec 64))
(define-fun timeout () (_ BitVec 64) (_ bv4000 64))
(define-fun max_inj () (_ BitVec 32) (_ bv4 32))
(define-fun action ((acc Bool) (inj (_ BitVec 32)) (t (_ BitVec 64))) (_ BitVec 2)
  (ite acc (_ bv0 2)
    (ite (bvsle t timeout) (_ bv0 2)
      (ite (bvuge inj max_inj) (_ bv2 2) (_ bv1 2)))))
; Witness: reinject is reachable.
(push)
(assert (= (action accepted inj1 t1) (_ bv1 2)))
(check-sat)
(pop)
; Claim 1: accepted prompts always wait, regardless of injections or elapsed time.
(push)
(assert accepted)
(assert (distinct (action accepted inj1 t1) (_ bv0 2)))
(check-sat)
(pop)
; Claim 2: elapsed time <= 4000 ms (including negative / i64::min) always waits.
(push)
(assert (bvsle t1 timeout))
(assert (distinct (action accepted inj1 t1) (_ bv0 2)))
(check-sat)
(pop)
; Claim 3: urgency is monotonically non-decreasing in elapsed time t.
(push)
(assert (bvsle t1 t2))
(assert (bvugt (action accepted inj1 t1) (action accepted inj1 t2)))
(check-sat)
(pop)
; Claim 4: urgency is monotonically non-decreasing in injection count, and
; unaccepted prompts past timeout with >= 4 injections always give_up.
(push)
(assert (or (and (bvule inj1 inj2)
                 (bvugt (action accepted inj1 t1) (action accepted inj2 t1)))
            (and (not accepted) (bvsgt t1 timeout) (bvuge inj1 max_inj)
                 (distinct (action accepted inj1 t1) (_ bv2 2)))))
(check-sat)
(pop)
