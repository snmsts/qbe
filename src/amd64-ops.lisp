;;;; amd64-ops.lisp --- target ops for every amd64 target (target-ops.lisp)
;;;;
;;;; Not upstream QBE.  Loaded with the amd64 backend, before amd64-sbcl-ops.

(in-package #:qbe)

;;; `%h =l umulh %a, %b` / `smulh`: the high half of the unsigned / signed full
;;; product (qbcl #20).  Pure.  The one-operand mul/imul (isel-internal :xumul /
;;; :xsmul) takes RAX and leaves the product in RDX:RAX, so isel pins the first
;;; argument to RAX and takes the result from RDX; RAX is overwritten.
(define-target-op :umulh
  :il-name "umulh" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result (:w :l) :args (:same :same) :effect :pure :commutes t
  :fixed-regs ((:arg0 . +rax+) (:result . +rdx+)) :clobbers (+rax+)
  :lower :xumul)

(define-target-op :smulh
  :il-name "smulh" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result (:w :l) :args (:same :same) :effect :pure :commutes t
  :fixed-regs ((:arg0 . +rax+) (:result . +rdx+)) :clobbers (+rax+)
  :lower :xsmul)

;;; `%i =l msb %x`: the index of the highest set bit of %x (BSR), for qbcl #37's
;;; integer-length (SBCL's FIXNUM-LEN and POSITIVE-FIXNUM-LEN are a BSR).  %x
;;; must not be 0: BSR then leaves its destination as it was, an undefined
;;; value here, so the IL tests for 0 first.  Pure: moving it past that test
;;; computes a value no path uses.  The argument is a register or memory (a
;;; constant is copied to a temp first).
(define-target-op :msb
  :il-name "msb" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l) :effect :pure
  :isel (lambda (i fn)
          (let ((a (ins-arg0 i)))
            (if (and (tmp-p a) (not (rslot a)))
                (sel-emit i fn)
                (let ((tm (newtmp "isel" :l fn)))
                  (emit :msb :l (ins-to i) tm nil)
                  (emit :copy :l tm a nil)
                  (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))))))
  :emit "bsrq %L0, %="
  :encode (lambda (e i) (sse-op e nil #xbd (ins-to i) (ins-arg0 i) 1)))

;;; `%n =l ctz %x`: the number of trailing zero bits of %x, 64 when %x is 0
;;; (qbcl #41: SBCL's COUNT-TRAILING-ZEROS, x86-64/arith.lisp: mov res, 64;
;;; tzcnt res, arg).  TZCNT gives 64 for 0; on a CPU without BMI1 the same
;;; bytes are BSF, which leaves its destination alone for 0, so the 64
;;; stays: right on both, as stock's, and only if the destination is not
;;; %x's register.  isel pins the destination to RDX, loaded with 64 first
;;; (RDX live from there to the copy out, so %x is never in it), then the
;;; isel-internal xtzcnt (tzcnt %x into RDX), then the copy out of RDX
;;; (which rega usually coalesces).  Pure.
(define-target-op :xtzcnt
  :il-name "xtzcnt" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result nil :args (:l) :effect :writes-state
  :emit (lambda (i e)
          (es-out e "~Ctzcntq %~a, %rdx~%" #\Tab (regtoa (reg-id (ins-arg0 i)) +slong+)))
  :encode (lambda (e i) (sse-op e #xf3 #xbc (rg +rdx+) (ins-arg0 i) 1)))

(define-target-op :ctz
  :il-name "ctz" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l) :effect :pure
  :isel (lambda (i fn)
          (let ((a (ins-arg0 i)) (rdx (rg +rdx+)))
            ;; isel emits backwards: the copy out, the tzcnt, the 64, then
            ;; (a constant or a fast local's address) %x's temp
            (emit :copy :l (ins-to i) rdx nil)
            (if (and (tmp-p a) (not (rslot a)))
                (progn (emit :xtzcnt :l nil a nil)
                       (emit :copy :l rdx (getcon 64 fn) nil))
                (let ((tm (newtmp "isel" :l fn)))
                  (emit :xtzcnt :l nil tm nil)
                  (emit :copy :l rdx (getcon 64 fn) nil)
                  (emit :copy :l tm a nil)
                  (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))))))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: ctz reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: ctz reached the encoder (isel lowers it)")))

;;; `%q =l udiv2 (%hi, %lo, %d)`, `%r =l asmval %q, 1`: the unsigned 128-bit
;;; %hi:%lo divided by %d, the quotient and (the second result, RDX) the
;;; remainder -- one `div` (qbcl #41: SBCL's BIGNUM-FLOOR, mov rdx, hi; mov
;;; rax, lo; div divisor).  The quotient must fit a word (%hi < %d), as the
;;; instruction needs (else #DE), and as SBCL's callers guarantee.  isel puts
;;; %hi in RDX and %lo in RAX, divides with the isel-internal xdiv and copies
;;; the quotient out of RAX.  RDX is used after the div: by asmval's copy of
;;; the remainder, or, without one, by a use this isel marks (sel-divrem's
;;; way of keeping RDX's load before the div).  asmval is an amd64_sbcl op, so
;;; the remainder is there only.
(define-target-op :udiv2
  :il-name "udiv2" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l :l :l) :list-args t :effect :writes-state :second-result 3
  :isel (lambda (i fn)
          (let* ((hi (ins-arg0 i)) (lo (ins-arg1 i)) (d (first (ins-xargs i)))
                 (dt (if (and (tmp-p d) (not (rslot d))) d (newtmp "isel" :l fn))))
            ;; backwards: the quotient out of RAX, RDX's use, the div, RAX and
            ;; RDX loaded, the divisor's temp
            (emit :copy :l (ins-to i) (rg +rax+) nil)
            (unless *second-result-copied* (emit :copy :l nil (rg +rdx+) nil))
            (emit :xdiv :l nil dt nil)
            (emit :copy :l (rg +rax+) lo nil)
            (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))
            (emit :copy :l (rg +rdx+) hi nil)
            (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))
            (unless (eq dt d)
              (emit :copy :l dt d nil)
              (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: udiv2 reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: udiv2 reached the encoder (isel lowers it)")))
