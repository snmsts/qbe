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
