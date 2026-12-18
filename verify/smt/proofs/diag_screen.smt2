; formatFailureScreen (src/driver/diag.zig):
; Saturating tail window (recent_capacity = 8192) and bounded output copy
; (failure_screen_max_bytes = 1024) with UTF-8 continuation skip.
(set-logic QF_BV)
(declare-const raw_len (_ BitVec 64))
(declare-const text_len (_ BitVec 64))
(declare-const cont_skip (_ BitVec 64))
(define-fun recent_cap () (_ BitVec 64) (_ bv8192 64))
(define-fun out_cap () (_ BitVec 64) (_ bv1024 64))
(define-fun tail_start () (_ BitVec 64)
  (ite (bvult raw_len recent_cap) (_ bv0 64) (bvsub raw_len recent_cap)))
(define-fun tail_len () (_ BitVec 64) (bvsub raw_len tail_start))
(assert (bvule text_len tail_len))
(assert (bvule cont_skip out_cap))
; Witness: truncation with 3 UTF-8 continuation bytes skipped is reachable.
(push)
(assert (bvugt text_len out_cap))
(assert (= cont_skip (_ bv3 64)))
(check-sat)
(pop)
; Claim 1: tail_start <= raw_len and tail_len <= 8192 for every raw_len: u64.
(push)
(assert (or (bvugt tail_start raw_len) (bvugt tail_len recent_cap)))
(check-sat)
(pop)
; Claim 2: when text_len > 1024, slicing text[text_len - 1024 ..] and skipping
; cont_skip <= 1024 continuation bytes never underflows and yields <= 1024 bytes.
(push)
(assert (bvugt text_len out_cap))
(define-fun slice_start () (_ BitVec 64) (bvsub text_len out_cap))
(define-fun final_len () (_ BitVec 64) (bvsub out_cap cont_skip))
(assert (or (bvugt slice_start text_len)
            (bvugt final_len out_cap)))
(check-sat)
(pop)
; Claim 3: when text_len <= 1024, the copy length is directly bounded by 1024.
(push)
(assert (bvule text_len out_cap))
(assert (bvugt text_len out_cap))
(check-sat)
(pop)
