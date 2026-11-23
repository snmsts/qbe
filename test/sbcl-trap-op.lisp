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

;;; qbcl #11 (argcheck, SBCL-EXTENSIONS.md A11): a test-only op standing in for
;;; qbcl's argument-count trap, declared from outside qbe-cl the same way.
;;; `testargtrap` takes nothing: CC, then the host SBCL's invalid-arg-count
;;; trap kind (macros.lisp emit-error-break: that kind has no payload).
(defun test-argtrap-code () sb-vm:invalid-arg-count-trap)
(register-target-op :test-argtrap
  :il-name "testargtrap" :targets '("amd64_sbcl") :result nil :args '()
  :effect :writes-state
  :emit (lambda (i e) (be-emitf (format nil "int3~%~C.byte ~d" #\Tab (test-argtrap-code)) i e))
  :encode (lambda (e i) (declare (ignore i)) (e8 e #xcc) (e8 e (test-argtrap-code))))

;;; qbcl #37 D1: a test-only op standing in for qbcl's two-result routine ops
;;; (sbcl-ops: %DATA-VECTOR-AND-INDEX and friends), declared from outside
;;; qbe-cl the same way.  `%v =l tasm2 %a, %i` calls the routine whose
;;; NIL-relative cell is at -1472 (the e2e driver's dv2_routine) with RDI = a,
;;; RSI = i; RDI comes back as %v, and RSI as `%w =l asmval %v, 1`.
;;; `tasm2bad` makes the same call without the second-result bit, which isel
;;; must refuse when an asmval follows.
(dolist (row '((:test-asm2 "tasm2" t) (:test-asm2-bad "tasm2bad" nil)))
  (destructuring-bind (op name rsi) row
    (register-target-op op
      :il-name name :targets '("amd64_sbcl") :result :l :args '(:l :l)
      :effect :barrier
      :isel (lambda (i fn)
              (emit :copy :l (ins-to i) (rg +rdi+) nil)
              (emit :call :l nil (getcon -1472 fn) (make-call-ref (asmcall-mask 2 nil rsi)))
              (emit :copy :l (rg +rsi+) (ins-arg1 i) nil)
              (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))
              (emit :copy :l (rg +rdi+) (ins-arg0 i) nil)
              (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))
      :emit (lambda (i e) (declare (ignore e)) (error "~a reached emit: ~s" name i))
      :encode (lambda (e i) (declare (ignore e)) (error "~a reached the encoder: ~s" name i)))))

;;; qbcl #37 D4/D10/D18: test-only ops standing in for qbcl's routine calls
;;; with named registers (sbcl-ops *register-routines*: THROW, VECTOR-FILL/T,
;;; ALLOC-TLS-INDEX), declared from outside qbe-cl the same way.
;;; `%v =l tasmr (%a, %b, %c, %d)` calls the routine at NIL-relative -1464
;;; (the e2e driver's regs_routine) with RAX RBX RCX RSI = a b c d, the result
;;; back in RAX; `%v =l tasmr1 %a` calls the one at -1456 (regs1_routine) with
;;; RAX = a, the result in RAX.
(dolist (row '((:test-asmr "tasmr" -1464 4) (:test-asmr1 "tasmr1" -1456 1)))
  (destructuring-bind (op name cell n) row
    (let ((regs (subseq (list +rax+ +rbx+ +rcx+ +rsi+) 0 n)) (cell cell))
      (register-target-op op
        :il-name name :targets '("amd64_sbcl") :result :l
        :args (make-list n :initial-element :l) :list-args (> n 2)
        :effect :barrier
        :isel (lambda (i fn)
                (let ((vals (append (list (ins-arg0 i) (ins-arg1 i)) (ins-xargs i))))
                  (emit :copy :l (ins-to i) (rg +rax+) nil)
                  (emit :call :l nil (getcon cell fn) (make-call-ref (asmcall-regs-mask regs +rax+)))
                  (loop for j from (1- n) downto 0 do
                    (emit :copy :l (rg (nth j regs)) (nth j vals) nil)
                    (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))))
        :emit (lambda (i e) (declare (ignore e)) (error "~a reached emit: ~s" name i))
        :encode (lambda (e i) (declare (ignore e)) (error "~a reached the encoder: ~s" name i))))))

;;; qbcl #11 (holdargs, SBCL-EXTENSIONS.md A12): test-only layout-segment
;;; boundaries (E6) standing in for qbcl's `lamstart.K`, which ends an entry's
;;; range (:range-end), and `elsstart.K`, which does not (the entry's own
;;; elsewhere code is in its range).  Both emit nothing.
(register-target-op :test-lamstart
  :il-name "testlamstart" :targets '("amd64_sbcl") :result nil :args '()
  :effect :writes-state :boundary t :range-end t
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))
(register-target-op :test-elsstart
  :il-name "testelsstart" :targets '("amd64_sbcl") :result nil :args '()
  :effect :writes-state :boundary t
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))
