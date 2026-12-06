; readFileRange (src/daemon/turn.zig) sizes its buffer with end -| start and
; accepts a short pread of `done` bytes.
(set-logic QF_BV)
(declare-const start (_ BitVec 64))
(declare-const end (_ BitVec 64))
(declare-const done (_ BitVec 64))
(define-fun len () (_ BitVec 64) (ite (bvult end start) (_ bv0 64) (bvsub end start)))
(assert (bvule done len))
; Witness: a short read is reachable.
(push)
(assert (bvugt done (_ bv0 64)))
(assert (bvult done len))
(check-sat)
(pop)
; Claim 1: a positive read ends inside the requested range without wrapping.
(push)
(assert (bvugt done (_ bv0 64)))
(assert (or (bvult (bvadd start done) start) (bvugt (bvadd start done) end)))
(check-sat)
(pop)
; Claim 2: an inverted range allocates nothing and reads nothing.
(push)
(assert (bvult end start))
(assert (or (distinct len (_ bv0 64)) (distinct done (_ bv0 64))))
(check-sat)
(pop)
