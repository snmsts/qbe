;;;; amd64-sbcl-ops.lisp --- amd64_sbcl's target ops, declared (target-ops.lisp)
;;;;
;;;; Loaded after amd64-emit and amd64-encode, whose helpers the declarations
;;;; call.  The Lisp calling convention itself (amd64-sbcl.lisp) and blkaddr
;;;; are not ops of this kind.

(in-package #:qbe)

;;; `%fp =l getfp` reads RBP, the frame an unwind block records (qbcl #18).
;;; It needs this function to have an rbp frame (a Lisp frame always has).
(define-target-op :rgetfp
  :il-name "getfp"
  :targets ("amd64_sbcl")
  :result :l
  :args ()
  :effect :reads-state
  :needs-frame t
  :emit "movq %%rbp, %="
  :encode (lambda (e i) (enc-from-glob e (ins-to i) +rbp+)))
