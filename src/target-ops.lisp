;;;; target-ops.lisp --- target ops declared in one place (not upstream QBE)
;;;;
;;;; Ops that exist for one target only (amd64_sbcl's register reads and
;;;; writes, ...) used to be added by hand in about eight places: the alias
;;;; table, optab, the abi1 target check, isel, the text emitter and the
;;;; encoder.  `define-target-op` declares such an op once; each of those
;;;; stages looks it up here.  Design: qbcl docs/qbe-op-extension.md.
;;;;
;;;; What a declaration covers today: an op with at most one argument and at
;;;; most one result, any register as operand, fixed machine code, and the
;;;; properties the passes read (pinned, removable when unused, needs an rbp
;;;; frame).  Ops that change the CFG or register allocation (blkaddr, Lisp
;;;; calls) are not declared here.
;;;;
;;;; The declarations themselves live next to their target (amd64-sbcl-ops.lisp
;;;; for amd64_sbcl), loaded after the emitter and the encoder whose helpers
;;;; they call.  `register-target-op` is an ordinary function, so code outside
;;;; qbe-cl can declare ops too.

(in-package #:qbe)

;;; :effect -- what the optimizer may do with the op.  Each level says what
;;; the passes read (docs/qbe-op-extension.md, the :effect table):
;;;   :pure          an ordinary computation: CSE'd, moved, dropped if unused
;;;   :reads-state   reads machine state (a register): pinned so it keeps its
;;;                  place against writes of that state, dropped if unused
;;;   :writes-state  writes machine state outside memory: pinned, never dropped
;;;   :mem-write     writes memory: as :writes-state, and a store for loadopt
;;;   :barrier       as :writes-state, and a call for loadopt (memory is
;;;                  unknown afterwards)
(defparameter *target-op-effects*
  '(:pure :reads-state :writes-state :mem-write :barrier))

(defstruct target-op
  op            ; internal keyword (the optab key)
  il-name       ; the mnemonic parse accepts and print writes
  targets       ; target names (target-name) that accept the op
  result        ; nil, or the result class (:l)
  args          ; list of argument classes, at most one (:l)
  effect        ; one of *target-op-effects*
  needs-frame   ; t if the function must keep an rbp frame (fn-dynalloc)
  emit          ; format string for be-emitf, or (lambda (ins emitter))
  encode)       ; (lambda (enc ins)) writing the bytes

(defvar *target-ops* (make-hash-table :test 'eq)
  "op keyword -> target-op, for every declared target op.")

(defun target-op (op)
  "The declaration of OP if it is a declared target op, else NIL."
  (and (keywordp op) (values (gethash op *target-ops*))))

(defun target-op-argcls (result args)
  "optab argcls0/argcls1 vectors (indexed :w :l :s :d) for a declaration.
Only the shapes declared so far are derived.  The first two reproduce the rows
that were written by hand before (a result of class l with no argument, or one
argument of class l with no result); the third is neither (no result, no
argument)."
  (cond
    ((and (eq result :l) (null args))
     (values (vector :e :x :e :e) (vector :e :x :e :e)))
    ((and (null result) (equal args '(:l)))
     (values (vector :l :e :e :e) (vector :x :e :e :e)))
    ;; no result, no argument (qbcl's pa_begin/pa_end): a result-less ins is
    ;; parsed with class w, which takes no argument
    ((and (null result) (null args))
     (values (vector :x :e :e :e) (vector :x :e :e :e)))
    (t (error "qbe: target op shape not supported yet (result ~s, args ~s)" result args))))

(defun register-target-op (op &key il-name targets result args (effect :writes-state)
                                   needs-frame emit encode)
  "Declare the target op OP (a keyword).  See define-target-op."
  (unless (member effect *target-op-effects*)
    (error "qbe: target op ~s: unknown effect ~s" op effect))
  (unless (and (stringp il-name) targets emit encode)
    (error "qbe: target op ~s needs :il-name, :targets, :emit and :encode" op))
  (let ((old (gethash il-name *writable-op*)))
    (when (and old (not (eq old op)))
      (error "qbe: target op ~s: ~s already names ~s" op il-name old)))
  (multiple-value-bind (a0 a1) (target-op-argcls result args)
    (setf (gethash op *optab*)
          (%make-opdesc :argcls0 a0 :argcls1 a1
                        :canfold nil :hasid nil :idval 0 :commutes nil :assoc nil
                        :idemp nil :cmpeqwl nil :cmplgtewl nil :eqval 0
                        :pinned (not (eq effect :pure)))))
  (setf (gethash il-name *writable-op*) op
        (gethash op *target-ops*)
        (make-target-op :op op :il-name il-name :targets targets :result result
                        :args args :effect effect :needs-frame needs-frame
                        :emit emit :encode encode))
  op)

(defmacro define-target-op (op &body options)
  "Declare a target op.  OPTIONS: :il-name \"getfp\", :targets (\"amd64_sbcl\"),
:result :l or nil, :args () or (:l), :effect (see *target-op-effects*),
:needs-frame, :emit (format string or function), :encode (function).
Every option is data (unevaluated) except :emit and :encode, which are code."
  `(register-target-op ,op
                       ,@(loop for (k v) on options by #'cddr
                               collect k
                               collect (if (member k '(:emit :encode)) v `',v))))

(defun target-op-writes-memory-p (op)
  "True if OP is a declared target op that writes memory (:mem-write or
:barrier).  loadopt treats it as a call."
  (let ((d (target-op op)))
    (and d (member (target-op-effect d) '(:mem-write :barrier)) t)))

(defun target-op-removable-p (op)
  "True if an unused result of OP may be dropped.  Ops that are not declared
keep the old rule (isel drops any unused result: upstream has no op with both
a result and a side effect except call, whose result abi1 turns into a
register)."
  (let ((d (target-op op)))
    (or (null d) (and (member (target-op-effect d) '(:pure :reads-state)) t))))

(defun target-op-allowed-p (op)
  "True unless OP is a declared target op the current target does not accept."
  (let ((d (target-op op)))
    (or (null d)
        (and (boundp '*target*)
             (member (target-name *target*) (target-op-targets d) :test #'string=)))))
