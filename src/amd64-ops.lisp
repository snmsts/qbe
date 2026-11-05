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
