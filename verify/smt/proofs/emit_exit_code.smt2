; Exit-code partitioning and error-envelope semantics in src/emit.zig
; (exitCodeForRunError and emitErrorResultDetail).
(set-logic QF_BV)
; Error code tag: 0=SessionStartTimeout, 1=StopTimeout, 2=IdleTimeout, 3=TranscriptStalled,
; 4..255 = all non-timeout RunErrors.
(declare-const err_tag (_ BitVec 8))
; Subtype tag: 0="interrupted", 1..255 = all other error subtypes.
(declare-const subtype_tag (_ BitVec 8))
(define-fun is_timeout () Bool (bvule err_tag (_ bv3 8)))
(define-fun exit_code () (_ BitVec 8) (ite is_timeout (_ bv124 8) (_ bv2 8)))
(define-fun is_error () Bool (distinct subtype_tag (_ bv0 8)))
; Witness: timeout yields 124 and interrupted subtype yields is_error = false.
(push)
(assert is_timeout)
(assert (= subtype_tag (_ bv0 8)))
(assert (= exit_code (_ bv124 8)))
(assert (not is_error))
(check-sat)
(pop)
; Claim 1: every timeout RunError maps strictly to exit code 124.
(push)
(assert is_timeout)
(assert (distinct exit_code (_ bv124 8)))
(check-sat)
(pop)
; Claim 2: every non-timeout RunError maps strictly to exit code 2 (never 0 or 124).
(push)
(assert (not is_timeout))
(assert (or (distinct exit_code (_ bv2 8)) (= exit_code (_ bv0 8)) (= exit_code (_ bv124 8))))
(check-sat)
(pop)
; Claim 3: emitErrorResultDetail sets is_error = false iff subtype == "interrupted".
(push)
(assert (distinct is_error (distinct subtype_tag (_ bv0 8))))
(check-sat)
(pop)
