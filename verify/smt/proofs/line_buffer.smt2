; LineBuffer.next (src/daemon/protocol.zig) frames NDJSON with a 16 MiB cap.
; len = bytes.items.len, cap = bytes.capacity, part = the next fragment.
(set-logic QF_BV)
(declare-const len (_ BitVec 64))
(declare-const cap (_ BitVec 64))
(declare-const part (_ BitVec 64))
(define-fun limit () (_ BitVec 64) (_ bv16777216 64))
(define-fun umin ((a (_ BitVec 64)) (b (_ BitVec 64))) (_ BitVec 64) (ite (bvult a b) a b))
(define-fun umax ((a (_ BitVec 64)) (b (_ BitVec 64))) (_ BitVec 64) (ite (bvugt a b) a b))
; Loop invariant asserted on entry, plus capacity only ever grown by this code.
(assert (bvule len limit))
(assert (bvule len cap))
(assert (bvule cap limit))
(define-fun oversized () Bool (bvugt part (bvsub limit len)))
(define-fun needed () (_ BitVec 64) (bvadd len part))
(define-fun grown () (_ BitVec 64) (umin limit (umax needed (bvmul cap (_ bv2 64)))))
; Witness: a fragment that needs growth is accepted.
(push)
(assert (not oversized))
(assert (bvugt needed cap))
(check-sat)
(pop)
; Claim 1: an accepted fragment keeps the line within the cap without wrapping.
(push)
(assert (not oversized))
(assert (or (bvult needed len) (bvugt needed limit)))
(check-sat)
(pop)
; Claim 2: the grown capacity holds the line and never exceeds the cap,
; so appendSliceAssumeCapacity stays in bounds.
(push)
(assert (not oversized))
(assert (bvugt needed cap))
(assert (or (bvult grown needed) (bvugt grown limit)
            (bvult (bvmul cap (_ bv2 64)) cap)))
(check-sat)
(pop)
; Claim 3: a line longer than the cap is always reported oversized.
(push)
(assert (not oversized))
(assert (bvugt (bvadd ((_ zero_extend 1) len) ((_ zero_extend 1) part))
               ((_ zero_extend 1) limit)))
(check-sat)
(pop)
