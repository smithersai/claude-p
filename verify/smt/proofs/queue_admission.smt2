; PromptQueue.push (src/daemon/queue.zig) admits a prompt only when
;   !(len >= max_queued_prompts or content.len > max_queued_bytes - bytes).
; Under the queue invariant the subtraction cannot underflow, and an admitted
; prompt keeps both caps without wrapping the usize byte counter.
(set-logic QF_BV)
(declare-const count (_ BitVec 64))
(declare-const bytes (_ BitVec 64))
(declare-const size (_ BitVec 64))
(define-fun max_prompts () (_ BitVec 64) (_ bv64 64))
(define-fun max_bytes () (_ BitVec 64) (_ bv67108864 64))
(assert (bvule count max_prompts))
(assert (bvule bytes max_bytes))
(assert (bvugt size (_ bv0 64)))
(define-fun full () Bool
  (or (bvuge count max_prompts) (bvugt size (bvsub max_bytes bytes))))
; Witness: a prompt can be admitted.
(push)
(assert (not full))
(check-sat)
(pop)
; Claim 1: an admitted prompt keeps the byte cap and does not wrap.
(push)
(assert (not full))
(assert (or (bvult (bvadd bytes size) bytes) (bvugt (bvadd bytes size) max_bytes)))
(check-sat)
(pop)
; Claim 2: an admitted prompt keeps the count cap.
(push)
(assert (not full))
(assert (bvugt (bvadd count (_ bv1 64)) max_prompts))
(check-sat)
(pop)
; Claim 3: a prompt that would exceed either cap is always rejected.
(push)
(assert (not full))
(assert (or (= count max_prompts)
            (bvugt (bvadd ((_ zero_extend 1) bytes) ((_ zero_extend 1) size))
                   ((_ zero_extend 1) max_bytes))))
(check-sat)
(pop)
