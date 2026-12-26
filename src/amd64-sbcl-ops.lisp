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

;;; isel reads the registers themselves where it can (amd64-isel.lisp)
(setf *global-reg-ops* (list* (cons :rthread +r13+) (cons :rnil +r12+)
                              (remove-if (lambda (e) (member (car e) '(:rthread :rnil))) *global-reg-ops*)))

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
  :il-name "nlxreturn" :targets ("amd64_sbcl" "arm64_sbcl") ; (:emit, :bytes: amd64's; arm64's is sa-nlxret)
  :emit "ret"
  :bytes #(#xc3))

;;; `%x =l dbgkeep 10` (qbcl #11, the constants of debug variables) is `copy`
;;; whose result the optimizer must not see through: gvn does not replace %x
;;; by its operand, gcm does not move it out of its block, and an if-convert
;;; leaves its branch alone (pinned, effect :opaque).  So %x stays a temp
;;; with a location, which a debug point (dbglive.lisp) can report, as SBCL
;;; keeps a variable's value in its TN.  Dropped when unused, as a state read
;;; (a temp with no use is live at no debug point).  isel selects it as a
;;; plain copy, so nothing past isel sees it.  Any class (a variable may be a
;;; word, an object, or a float).  Its meaning is target-agnostic; it is
;;; declared here, for amd64_sbcl alone, because only this target reports
;;; debug points to a client today.
(define-target-op :dbgkeep
  :il-name "dbgkeep" :targets ("amd64_sbcl") :result (:w :l :s :d :o) :args (:same)
  :effect :opaque
  :isel (lambda (i fn)
          (let ((ic (copy-ins i)))
            (setf (ins-op ic) :copy)
            (emit-fix ic fn)))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: dbgkeep reached the emitter (isel selects it as copy)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: dbgkeep reached the encoder (isel selects it as copy)")))

;;; `dbgslot %s, N` (qbcl #11, SBCL's closure-save; dbglive.lisp "Slot
;;; reports"): the frame location of %s, a fixed-size alloc of the start
;;; block, reported under the key N (an integer constant) as a :debug-slot
;;; pseudo-fixup (amd64-encode.lisp enc-note-dbg-slot).  No code.  The op
;;; reads %s's address, so the slot escapes (promote and coalesce leave it and
;;; its stores alone); writes state, so it is never dropped.  isel replaces
;;; the operand by the slot itself (no `lea`).  Its meaning is
;;; target-agnostic; declared for amd64_sbcl alone, which alone reports debug
;;; information to a client today (as dbgkeep).
(define-target-op :dbgslot
  :il-name "dbgslot" :targets ("amd64_sbcl") :result nil :args (:l :l)
  :effect :writes-state
  :isel (lambda (i fn)
          (declare (ignore fn))
          (emiti (make-ins :op :dbgslot :cls :w :to nil
                           :arg0 (make-slot-ref (dbg-slot-of (ins-arg0 i)))
                           :arg1 (progn (dbg-slot-key (ins-arg1 i)) (ins-arg1 i)))))
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (enc-note-dbg-slot e i)))
