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

;;; `%t =l thread` / `%n =l nil` read R13 (the thread base) / R12 (NIL), the
;;; global registers of the Lisp convention.  Pinned, not pure: setthread /
;;; setnil can change the registers within a function, so two reads are not
;;; interchangeable and must keep their place (amd64-sbcl.lisp).
(define-target-op :rthread
  :il-name "thread" :targets ("amd64_sbcl") :result :l :args () :effect :reads-state
  :emit "movq %%r13, %="
  :encode (lambda (e i) (enc-from-glob e (ins-to i) +r13+)))

(define-target-op :rnil
  :il-name "nil" :targets ("amd64_sbcl") :result (:l :o) :args () :effect :reads-state
  :emit "movq %%r12, %="
  :encode (lambda (e i) (enc-from-glob e (ins-to i) +r12+)))

;;; `setthread %t` / `setnil %n` write R13 / R12.  For entering Lisp from C
;;; (call_into_lisp): a SysV function reads the caller's values with
;;; thread/nil, sets Lisp's, and puts the caller's back before it returns.
;;; A constant is encoded the way `as` encodes it (enc-to-glob).
(define-target-op :rsetthread
  :il-name "setthread" :targets ("amd64_sbcl") :result nil :args (:l) :effect :writes-state
  :emit "movq %L0, %%r13"
  :encode (lambda (e i) (enc-to-glob e (ins-arg0 i) +r13+)))

(define-target-op :rsetnil
  :il-name "setnil" :targets ("amd64_sbcl") :result nil :args (:l) :effect :writes-state
  :emit "movq %L0, %%r12"
  :encode (lambda (e i) (enc-to-glob e (ins-arg0 i) +r12+)))

;;; `%sp =l getsp` / `setsp %sp` read and write RSP (stack switching, stack
;;; scrubbing, non-local exit entries -- qbcl #18, #25).  A function that
;;; writes RSP keeps an rbp frame, like one that salloc's.
(define-target-op :rgetsp
  :il-name "getsp" :targets ("amd64_sbcl") :result :l :args () :effect :reads-state
  :emit "movq %%rsp, %="
  :encode (lambda (e i) (enc-from-glob e (ins-to i) +rsp+)))

(define-target-op :rsetsp
  :il-name "setsp" :targets ("amd64_sbcl") :result nil :args (:l) :effect :writes-state
  :needs-frame t
  :emit "movq %L0, %%rsp"
  :encode (lambda (e i) (enc-to-glob e (ins-arg0 i) +rsp+)))

;;; `nlxreturn` (qbcl #18) ends cleanup code that an unwinder `call`ed into: a
;;; bare `ret` with no epilogue, back into the unwinder.  rsp must be where it
;;; was on entry (amd64-sbcl.lisp, the jump-in entries).  A cleanup entry is a
;;; blkaddr target, and blkaddr exists only in `lisp` functions, so the
;;; terminator is amd64_sbcl's alone.
(define-target-jump :nlxret
  :il-name "nlxreturn" :targets ("amd64_sbcl")
  :emit "ret"
  :bytes #(#xc3))
