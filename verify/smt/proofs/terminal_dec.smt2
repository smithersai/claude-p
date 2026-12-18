; DecDecoder.feed and DecDecoder.reply (src/terminal.zig):
;   1. carry_len stays in [0, 32] across every state transition in feed.
;   2. reply is called only with 2 <= carry_len <= 32, so carry[2..carry_len]
;      never underflows or overruns the 32-byte carry buffer.
;   3. The window-size reply "\x1b[8;{rows};{cols}t" fits in buf: [24]u8 for
;      every u16 pair (rows, cols).
(set-logic QF_BV)
(declare-const carry_len (_ BitVec 64))
(declare-const b (_ BitVec 8))
(declare-const in_intermediates Bool)
(declare-const rows (_ BitVec 16))
(declare-const cols (_ BitVec 16))
(define-fun cap () (_ BitVec 64) (_ bv32 64))
(define-fun is_esc () Bool (= b #x1b))
(define-fun is_param () Bool (and (bvuge b #x30) (bvule b #x3f) (not in_intermediates)))
(define-fun is_inter () Bool (and (bvuge b #x20) (bvule b #x2f)))
(define-fun next_carry_len () (_ BitVec 64)
  (ite (= carry_len (_ bv0 64))
    (ite is_esc (_ bv1 64) (_ bv0 64))
    (ite (= carry_len (_ bv1 64))
      (ite (= b #x5b) (_ bv2 64) (ite is_esc (_ bv1 64) (_ bv0 64)))
      (ite (or is_param is_inter)
        (ite (= carry_len cap) (_ bv0 64) (bvadd carry_len (_ bv1 64)))
        (ite is_esc (_ bv1 64) (_ bv0 64))))))
(define-fun calls_reply () Bool
  (and (bvuge carry_len (_ bv2 64)) (not (or is_param is_inter))))
; Decimal digit count of a u16 value (1..5).
(define-fun dec_digits ((x (_ BitVec 16))) (_ BitVec 64)
  (ite (bvult x (_ bv10 16)) (_ bv1 64)
    (ite (bvult x (_ bv100 16)) (_ bv2 64)
      (ite (bvult x (_ bv1000 16)) (_ bv3 64)
        (ite (bvult x (_ bv10000 16)) (_ bv4 64) (_ bv5 64))))))
; "\x1b[8;" (4) + digits(rows) + ";" (1) + digits(cols) + "t" (1)
(define-fun win_reply_len () (_ BitVec 64)
  (bvadd (_ bv6 64) (bvadd (dec_digits rows) (dec_digits cols))))
(assert (bvule carry_len cap))
; Witness: overlong CSI resets carry_len from 32 to 0 on another parameter byte.
(push)
(assert (= carry_len cap))
(assert is_param)
(assert (= next_carry_len (_ bv0 64)))
(check-sat)
(pop)
; Claim 1: carry_len never exceeds 32 after any input byte.
(push)
(assert (bvugt next_carry_len cap))
(check-sat)
(pop)
; Claim 2: whenever reply() runs, carry[2..carry_len] is valid and bounded.
(push)
(assert calls_reply)
(assert (or (bvult carry_len (_ bv2 64))
            (bvugt carry_len cap)
            (bvugt (bvsub carry_len (_ bv2 64)) (_ bv30 64))))
(check-sat)
(pop)
; Claim 3: the 18t window-size reply is always in [8, 16] bytes (<= 24-byte stack buf).
(push)
(assert (or (bvult win_reply_len (_ bv8 64)) (bvugt win_reply_len (_ bv24 64))))
(check-sat)
(pop)
