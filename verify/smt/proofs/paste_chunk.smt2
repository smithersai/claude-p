; One iteration of the copy loop in PasteChunker.next (src/driver/paste.zig).
; n = bytes already in the 512-byte chunk, m = end_match, b = next prompt byte.
(set-logic QF_BV)
(declare-const n (_ BitVec 64))
(declare-const m (_ BitVec 64))
(declare-const b (_ BitVec 8))
(define-fun cap () (_ BitVec 64) (_ bv512 64))
; std.unicode.utf8ByteSequenceLength(b) catch 1, for b >= 0xC0.
(define-fun seq_len () (_ BitVec 64)
  (ite (bvule b #xdf) (_ bv2 64) (ite (bvule b #xef) (_ bv3 64) (ite (bvule b #xf7) (_ bv4 64) (_ bv1 64)))))
; paste_end[m] for m < 6.
(define-fun marker ((i (_ BitVec 64))) (_ BitVec 8)
  (ite (= i (_ bv0 64)) #x1b (ite (= i (_ bv1 64)) #x5b (ite (= i (_ bv2 64)) #x32
  (ite (= i (_ bv3 64)) #x30 (ite (= i (_ bv4 64)) #x31 #x7e))))))
(define-fun lead () Bool (bvuge b #xc0))
; Loop invariant asserted on entry.
(assert (bvule n cap))
(assert (bvult m (_ bv6 64)))
; The iteration does not break out of the loop.
(assert (distinct n cap))
(assert (not (and lead (bvugt n (_ bv0 64)) (bvugt (bvadd n seq_len) cap))))
(define-fun dropped () Bool (and (= m (_ bv5 64)) (= b #x7e)))
(define-fun m_next () (_ BitVec 64)
  (ite (= b (marker m)) (bvadd m (_ bv1 64)) (ite (= b #x1b) (_ bv1 64) (_ bv0 64))))
; Witness: a four-byte lead is copied at the last offset that fits it.
(push)
(assert (= b #xf0))
(assert (= n (_ bv508 64)))
(assert (not dropped))
(check-sat)
(pop)
; Claim 1: the store buf[n] is in bounds and the count stays within the chunk.
(push)
(assert (not dropped))
(assert (or (bvuge n cap) (bvugt (bvadd n (_ bv1 64)) cap)))
(check-sat)
(pop)
; Claim 2: a copied byte never completes the end-of-paste marker.
(push)
(assert (not dropped))
(assert (bvuge m_next (_ bv6 64)))
(check-sat)
(pop)
; Claim 3: a copied UTF-8 lead byte leaves room for its whole sequence.
(push)
(assert (not dropped))
(assert lead)
(assert (bvugt (bvadd n seq_len) cap))
(check-sat)
(pop)
; Claim 4: SIMD fast-skip soundness — when end_match = 0, b != 0x1b, and b < 0xC0,
; the byte is never dropped, never triggers a UTF-8 split, keeps end_match = 0,
; and keeps n + 1 <= cap (justifying bulk @memcpy in PasteChunker.next).
(push)
(assert (= m (_ bv0 64)))
(assert (distinct b #x1b))
(assert (not lead))
(assert (or dropped (distinct m_next (_ bv0 64)) (bvugt (bvadd n (_ bv1 64)) cap)))
(check-sat)
(pop)
