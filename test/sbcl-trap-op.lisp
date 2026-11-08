;;;; sbcl-trap-op.lisp --- test-only error-trap ops with more than two values
;;;;
;;;; Loaded by test/target-ops.lisp, test/amd64-sbcl-e2e.lisp and
;;;; test/amd64-sbcl-encode.lisp (qbcl #27 option (c)).  qbe-cl declares no
;;;; error trap itself (qbcl's sbcl-ops/error-trap.lisp does, with the
;;;; target SBCL's error numbers); these stand in for one, declared from
;;;; outside qbe-cl the same way:
;;;;     testtrapN (%v1, ..., %vN)   N = 4, 8
;;;; encodes SBCL's internal-error trap shape (generic/type-error.lisp:172,
;;;; :212 encode-internal-error-args):
;;;;     CC   code byte   one var-integer sc+offset per value
;;;; where each value is named as a descriptor-reg at the hardware number of
;;;; the register it is in at the trap.  The sc+offsets are made with the host
;;;; SBCL's own MAKE-SC+OFFSET and WRITE-VAR-INTEGER, so the bytes are what
;;;; SBCL writes for a TN in that register.  The code byte is the host's
;;;; error-trap + INVALID-ARRAY-INDEX-ERROR (only its position matters here).
(in-package #:qbe)

(defun test-trap-sc+offset-bytes (reg)
  "The var-integer bytes SBCL writes for a descriptor-reg TN in hardware register REG."
  (let ((v (make-array 4 :element-type '(unsigned-byte 8) :fill-pointer 0 :adjustable t)))
    (sb-c:write-var-integer
     (sb-c:make-sc+offset (sb-c:sc-number (sb-c:sc-or-lose 'sb-vm::descriptor-reg)) reg)
     v)
    (coerce v 'list)))

(defun test-trap-code ()
  (+ sb-vm:error-trap (sb-c::error-number-or-lose 'sb-kernel::invalid-array-index-error)))

(defun test-trap-bytes (i)
  "CC, the code byte, then each value's sc+offset; every value must be in a register."
  (list* #xcc (test-trap-code)
         (loop for a in (ins-list-values i)
               append (progn (unless (reg-p a)
                               (error "testtrap: a value not in a register: ~s" a))
                             (test-trap-sc+offset-bytes (rhw a))))))

(dolist (n '(4 8))
  (register-target-op (intern (format nil "TEST-TRAP~d" n) :keyword)
    :il-name (format nil "testtrap~d" n) :targets '("amd64_sbcl") :result nil
    :args (make-list n :initial-element :l)
    :list-args t
    :effect :writes-state
    :emit (lambda (i e)
            (be-emitf (format nil "int3~%~C.byte ~{~d~^, ~}" #\Tab (cdr (test-trap-bytes i))) i e))
    :encode (lambda (e i) (dolist (b (test-trap-bytes i)) (e8 e b)))))
