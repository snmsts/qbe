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
;;;   :opaque        a value the optimizer must not see through (qbcl #11:
;;;                  amd64_sbcl's dbgkeep): as :reads-state for every pass
;;;   :writes-state  writes machine state outside memory: pinned, never dropped
;;;   :mem-write     writes memory: as :writes-state, and a store for loadopt
;;;   :barrier       as :writes-state, and a call for loadopt (memory is
;;;                  unknown afterwards)
(defparameter *target-op-effects*
  '(:pure :reads-state :opaque :writes-state :mem-write :barrier))

(defstruct target-op
  op            ; internal keyword or uninterned symbol (the optab key)
  il-name       ; the mnemonic parse accepts and print writes
  targets       ; target names (target-name) that accept the op
  result        ; nil, a result class (:l), or a list of classes ((:w :l))
  args          ; list of argument classes, at most two: :w :l, or :same
                ; (the instruction's own class).  A :list-args op may give
                ; more (:w or :l): the values past two (see list-args).
  list-args     ; t if the IL writes the arguments as a list, `name (a, b)`.
                ; For ops whose argument count is open-ended (qbcl #27's error
                ; traps).  Up to two values are the op's own operands (any
                ; count up to two, as before).  An op declared with more than
                ; two :args takes exactly that many (qbcl #27 option (c)):
                ; the first two are its operands and the rest ride in `xarg`
                ; pseudo instructions before it until isel puts them in
                ; ins-xargs (ir.lisp), where liveness, spill and rega see
                ; them as uses at the op, each in a register there.
  effect        ; one of *target-op-effects*
  commutes      ; t if the two arguments may be swapped (gvn)
  needs-frame   ; t if the function must keep an rbp frame (fn-dynalloc)
  fixed-regs    ; alist ((:arg0 . reg) (:arg1 . reg) (:result . reg)), the
                ; registers isel pins operands to (amd64 register numbers)
  clobbers      ; registers the machine instruction overwrites, besides the result
  lower         ; the isel-internal op that replaces this one when operands
                ; are pinned; it takes the arguments that are not pinned
  isel          ; (lambda (ins fn)) selecting the op itself, for shapes the
                ; generic paths do not cover (a scratch register that must not
                ; share a register with the operands, ...).  It calls emiti /
                ; emit like the hand-written sel-* functions do.
  emit          ; format string for be-emitf, or (lambda (ins emitter))
  encode        ; (lambda (enc ins)) writing the bytes
  ;; not upstream (qbcl #11 S3): may the IL mark the op `ctx N`, and where its
  ;; debug point is (dbglive.lisp): :before -- the state as the op starts (a
  ;; trap); :after -- right after the call its isel lowers it to (an
  ;; assembly-routine call: the isel function moves the mark onto that
  ;; `call`).  :start -- the function's start point (a debug fun's start in
  ;; qbcl): an op in the start block, before which the temps qbe-cl reports
  ;; there have been stored to the one slot each keeps for the rest of the
  ;; function (dbglive.lisp, "start points").  NIL: no mark.
  ctx
  ;; not upstream (qbcl #11 S5): t if the op marks the start of a layout
  ;; segment (a client's region of code, such as one source function's part
  ;; of the IL function).  The IL puts it first in a block; that block is
  ;; never joined to its predecessor (simplcfg), and rega's edge-move blocks
  ;; go at the end of their predecessor's segment instead of the function's
  ;; end (BLK-BOUNDARY-P).  A function without such an op is laid out as
  ;; upstream does.
  boundary
  ;; not upstream (qbcl #11, backend.lisp argholds-plan): t if a block holding
  ;; the op ends a `holdargs` function's entry range (qbcl's `lamstart.K`: the
  ;; next lambda starts there).  Other blocks, :boundary ones included (the
  ;; entry's own elsewhere code), are in the range when the range reaches them.
  range-end
  ;; not upstream (qbcl #11 S5): NIL, or a function of the instruction giving
  ;; a number of bytes N >= 0.  On a :boundary op only.  The encoder leaves N
  ;; bytes free right before the segment the op starts, at the address the
  ;; segment would otherwise have: the segment's code is encoded N bytes
  ;; further on, jumps into and out of it span the gap, and the code before
  ;; it never falls through into it (a jump is written instead).  What fills
  ;; the gap is the client's business (another function's code, placed there
  ;; when the client lays out its own object); the encoder writes one-byte
  ;; NOPs and reports the gap as a (:offset n :symbol nil :kind :segment-gap
  ;; :addend N) pseudo-fixup.  N = 0 encodes exactly as an op without the
  ;; property.  BLK-SEGMENT-GAP reads it; a target without segment-gaps
  ;; refuses the op (target-op-check).
  gap
  saves-live    ; not upstream (qbcl #41, decision 280): rega records in
                ; (ins-saves i) the registers live across the op; its emitter
                ; and encoder save and restore them (emit-saves / enc-saves)
  second-result ; not upstream (qbcl #37): a register the machine instruction
                ; leaves a second result in (cmpxchg16b: RDX), read with
                ; `%w =l asmval %v, 1` right after the op (sel-asmval)
  impls         ; not upstream (qbcl #41, P7): alist (family . target-impl),
                ; the op's machine code on further machines (define-target-impl).
                ; The slots above from FIXED-REGS to ENCODE are amd64's.
  )

;;; Not upstream (qbcl #41, P7): what an op is (names, classes, effect, debug
;;; marks) holds on every machine; how it is selected and written does not.
;;; `define-target-op` gives both for amd64, `define-target-impl` the second
;;; for another machine family, and the targets of that family that take it.
(defstruct target-impl
  targets       ; target names that accept the op, besides the declaration's
  isel          ; NIL (operands in registers, as any instruction), or
                ; (lambda (ins fn)), as the declaration's
  emit          ; format string for the family's emitf, or (lambda (ins emitter))
  encode        ; (lambda (enc ins))
  second-result) ; the declaration's, on this machine

(defun target-op (op)
  "The declaration of OP if it is a declared target op, else NIL.  It is on the
symbol's property list: every pass asks for every instruction.  OP is a keyword,
or an uninterned symbol when the client declares ops as it compiles (qbcl: an op
per error trap, ...), so that no package grows with them."
  (and (symbolp op) (get op 'target-op)))

(defun target-op-impl (op family)
  "The TARGET-IMPL of the declared op OP on the machine FAMILY (:arm64), or NIL."
  (let ((d (target-op op)))
    (and d (cdr (assoc family (target-op-impls d))))))

(defun target-op-all-targets (d)
  "Every target name that accepts the declared op D."
  (append (target-op-targets d)
          (loop for (nil . impl) in (target-op-impls d) append (target-impl-targets impl))))

(defun blk-boundary-p (b)
  "Not upstream (qbcl #11 S5): does block B hold a :boundary target op, the
start of a layout segment?  simplcfg does not join such a block to its
predecessor, and rega puts each edge-move block at the end of its
predecessor's segment (ra-edge-blocks).  A segment runs from one boundary
block (or the function's first block) up to the next."
  (some (lambda (i) (let ((d (target-op (ins-op i)))) (and d (target-op-boundary d))))
        (blk-ins b)))

(defun blk-range-end-p (b)
  "Not upstream (qbcl #11): does block B hold a :range-end target op, the end
of a `holdargs` function's entry range (backend.lisp argholds-range)?"
  (some (lambda (i) (let ((d (target-op (ins-op i)))) (and d (target-op-range-end d))))
        (blk-ins b)))

(defun ins-gap-op (i)
  "The declaration of I's op if it asks for a gap before its segment."
  (let ((d (target-op (ins-op i)))) (and d (target-op-gap d) d)))

(defun blk-segment-gap (b)
  "Not upstream (qbcl #11 S5): the bytes to leave free before block B, the
start of a layout segment whose :boundary op has a :gap (0 for any other
block).  See the target-op struct's GAP slot."
  (let ((i (find-if #'ins-gap-op (blk-ins b))))
    (if i
        (let ((n (funcall (target-op-gap (ins-gap-op i)) i)))
          (unless (typep n '(integer 0))
            (error "qbe: `~a` asks for a gap of ~s bytes" (target-op-il-name (ins-gap-op i)) n))
          n)
        0)))

(defun blk-fallthrough (b)
  "The block B's code may fall through into: the next one in layout order,
unless a gap comes before it (not upstream, qbcl #11 S5: blk-segment-gap),
when B's emitter writes a jump instead.  NIL: no such block."
  (let ((n (blk-link b)))
    (and n (zerop (blk-segment-gap n)) n)))

(defun target-op-argcls (result args)
  "optab argcls0/argcls1 vectors (indexed :w :l :s :d, and :v: qbcl #41) for a declaration.
The instruction classes allowed are RESULT's (a class or a list of them); an
op without a result is parsed with class w.  For an allowed class an argument
of class :same takes that class, a fixed class stays fixed, and a missing
argument is :x; every other class is :e.  This reproduces the hand-written
rows, e.g. umulh (:w :l :e :e) (:w :l :e :e), thread (:e :x :e :e) (:e :x :e :e),
setthread (:l :e :e :e) (:x :e :e :e)."
  (when (> (length args) 2)
    (error "qbe: target op with ~d arguments (at most 2)" (length args)))
  (let ((allowed (cond ((null result) '(:w)) ((listp result) result) (t (list result)))))
    ;; not upstream (class o, gcroots.lisp): a result class :o (a Lisp object, gcroots.lisp)
    ;; reads l's row, as every :o instruction does (cls-idx)
    (when (or (member :o allowed) (member :i allowed)) (setf allowed (adjoin :l allowed)))
    ;; not upstream (qbcl #41): the float classes and class v too, for the
    ;; class-v ops (amd64-vec.lisp): `%re =d unpcklpd %c, %z` takes v operands
    (dolist (a args)
      (unless (member a '(:w :l :s :d :v :same))
        (error "qbe: target op argument class ~s not supported yet" a)))
    (flet ((row (a)
             (coerce (loop for k in '(:w :l :s :d :v)   ; :v: cls-idx 4 (qbcl #41)
                           collect (cond ((not (member k allowed)) :e)
                                         ((null a) :x)
                                         ((eq a :same) k)
                                         (t a)))
                     'vector)))
      (values (row (first args)) (row (second args))))))

(defun register-target-op (op &key il-name targets result args list-args
                                   (effect :writes-state)
                                   commutes needs-frame fixed-regs clobbers lower
                                   isel emit encode ctx boundary gap range-end second-result saves-live)
  "Declare the target op OP (a keyword or an uninterned symbol).  See define-target-op."
  (unless (member effect *target-op-effects*)
    (error "qbe: target op ~s: unknown effect ~s" op effect))
  (unless (member ctx '(nil :before :after :start))
    (error "qbe: target op ~s: :ctx ~s is not :before, :after or :start" op ctx))
  (when (and gap (not (and boundary (functionp gap))))
    (error "qbe: target op ~s: :gap needs :boundary t and a function" op))
  (when (and (eq ctx :start) (or result args))
    (error "qbe: target op ~s: a :ctx :start op takes no arguments and has no result" op))
  ;; an op amd64 does not have names no target here (define-target-impl does)
  (unless (and (stringp il-name) (or lower (and emit encode) (not (or targets emit encode))))
    (error "qbe: target op ~s needs :il-name, and with :targets :emit and :encode (or :lower)" op))
  (flet ((regnum (r) (if (symbolp r) (symbol-value r) r)))
    (setf fixed-regs (mapcar (lambda (p) (cons (car p) (regnum (cdr p)))) fixed-regs)
          clobbers (mapcar #'regnum clobbers)))
  (dolist (p fixed-regs)
    (unless (member (car p) '(:arg0 :arg1 :result))
      (error "qbe: target op ~s: unknown fixed-regs key ~s" op (car p))))
  (when (and fixed-regs (not lower))
    (error "qbe: target op ~s: :fixed-regs needs :lower (the op isel emits)" op))
  (let ((old (gethash il-name *writable-op*)))
    (when (and old (not (eq old op)))
      (error "qbe: target op ~s: ~s already names ~s" op il-name old)))
  (when (> (length args) 2)
    ;; qbcl #27 option (c): the values past two are xargs (see the struct)
    (unless list-args
      (error "qbe: target op ~s with ~d arguments: more than 2 needs :list-args" op (length args)))
    (dolist (a (nthcdr 2 args))
      (unless (member a '(:w :l))
        (error "qbe: target op ~s: a value past the second must be of class :w or :l, not ~s" op a)))
    (when fixed-regs
      (error "qbe: target op ~s: :fixed-regs with more than 2 arguments" op)))
  (multiple-value-bind (a0 a1) (target-op-argcls result (subseq args 0 (min 2 (length args))))
    (setf (gethash op *optab*)
          (%make-opdesc :argcls0 a0 :argcls1 a1
                        :canfold nil :hasid nil :idval 0 :commutes (and commutes t) :assoc nil
                        :idemp nil :cmpeqwl nil :cmplgtewl nil :eqval 0
                        :pinned (not (eq effect :pure)))))
  (setf (gethash il-name *writable-op*) op
        (get op 'target-op)
        (make-target-op :op op :il-name il-name :targets targets :result result
                        :args args :list-args (and list-args t)
                        :effect effect :commutes (and commutes t)
                        :needs-frame needs-frame :fixed-regs fixed-regs
                        :clobbers clobbers :lower lower :isel isel
                        :emit emit :encode encode :ctx ctx
                        :boundary (and boundary t) :gap gap
                        :range-end (and range-end t)
                        :second-result second-result
                        :saves-live (and saves-live t)
                        ;; a declaration read again keeps the other machines' code
                        :impls (let ((old (target-op op))) (and old (target-op-impls old)))))
  op)

(defun register-target-impl (op family &key targets isel emit encode second-result)
  "Give the declared op OP its machine code on FAMILY.  See define-target-impl."
  (let ((d (or (target-op op) (error "qbe: target impl of ~s, which is not declared" op))))
    (unless (and targets emit encode)
      (error "qbe: target impl of ~s on ~s needs :targets, :emit and :encode" op family))
    (setf (target-op-impls d)
          (acons family (make-target-impl :targets targets :isel isel :emit emit :encode encode
                                             :second-result second-result)
                 (remove family (target-op-impls d) :key #'car))))
  op)

(defmacro define-target-impl (op family &body options)
  "The machine code of the declared target op OP on the machine FAMILY
(:arm64).  OPTIONS: :targets (\"arm64\" ...), data; :isel, :emit and :encode,
code, as define-target-op's."
  `(register-target-impl ,op ,family
                         ,@(loop for (k v) on options by #'cddr
                                 collect k
                                 collect (if (eq k :targets) `',v v))))

(defmacro define-target-op (op &body options)
  "Declare a target op.  OPTIONS: :il-name \"getfp\", :targets (\"amd64_sbcl\"),
:result :l, (:w :l) or nil, :args () (:l) or (:same :same), :list-args t (the IL
writes `name (a, b)`), :effect (see
*target-op-effects*), :commutes, :needs-frame, :emit (format string or
function), :encode (function).  An op whose operands live in fixed registers
gives :fixed-regs ((:arg0 . +rax+) (:result . +rdx+)), :clobbers (+rax+) and
:lower, the isel-internal op isel puts in its place (then no :emit/:encode).
An op whose selection needs more than that gives :isel, a function of the
instruction and the function that emits what isel should produce.
:ctx :before, :after or :start lets the IL mark the op `ctx N` (a debug
point, dbglive.lisp).  :boundary t makes the op a layout segment's start
(BLK-BOUNDARY-P); :gap, a function of the instruction, the bytes to leave
free before that segment (BLK-SEGMENT-GAP).  :range-end t: a block holding the
op ends a `holdargs` function's entry range (BLK-RANGE-END-P).
Every option is data (unevaluated) except :emit, :encode, :isel and :gap, which are code;
register names in :fixed-regs and :clobbers are constants, read at
registration."
  `(register-target-op ,op
                       ,@(loop for (k v) on options by #'cddr
                               collect k
                               collect (if (member k '(:emit :encode :isel :gap)) v `',v))))

(defun target-op-list-args-p (op)
  "True if OP is a declared target op whose IL writes its arguments as a list."
  (let ((d (target-op op)))
    (and d (target-op-list-args d))))

(defun target-op-nxargs (op)
  "How many values past the first two the declared list op OP takes (its
xargs, ir.lisp), 0 for any other op."
  (let ((d (target-op op)))
    (if (and d (target-op-list-args d))
        (max 0 (- (length (target-op-args d)) 2))
        0)))

(defun ins-list-values (i)
  "Every value of the list op I, in IL order: its operands, then its xargs
(after isel; before isel they are the `xarg` instructions before it)."
  (append (remove nil (list (ins-arg0 i) (ins-arg1 i))) (ins-xargs i)))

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
    (or (null d) (and (member (target-op-effect d) '(:pure :reads-state :opaque)) t))))

;;; ---- terminators -----------------------------------------------------------
;;;
;;; `define-target-jump` declares a target terminator with no successor (a
;;; block ending in it goes nowhere in the CFG), fixed machine code, and no
;;; argument.  parse, print, the text emitter and the encoder look it up here.
;;; nlxreturn is one (amd64-sbcl-ops.lisp).

(defstruct target-jump
  jt            ; the blk-jmp-type keyword
  il-name       ; the mnemonic parse accepts and print writes
  targets       ; target names that accept it
  emit          ; the text line(s) after the tab, e.g. "ret"
  bytes)        ; the machine code, a vector of octets

(defvar *target-jumps* (make-hash-table :test 'eq)
  "jmp-type keyword -> target-jump.")
(defvar *target-jump-names* (make-hash-table :test 'equal)
  "il-name -> target-jump.")

(defun target-jump (jt)
  "The declaration of the terminator JT if it is a declared target jump."
  (and (keywordp jt) (values (gethash jt *target-jumps*))))

(defun target-jump-named (name)
  "The declared target jump whose mnemonic is NAME, or NIL."
  (values (gethash name *target-jump-names*)))

(defun register-target-jump (jt &key il-name targets emit bytes)
  "Declare the successor-less target terminator JT (a keyword)."
  (unless (and (stringp il-name) targets (stringp emit) (vectorp bytes))
    (error "qbe: target jump ~s needs :il-name, :targets, :emit and :bytes" jt))
  (when (member il-name '("ret" "jmp" "jnz" "hlt") :test #'string=)
    (error "qbe: target jump ~s: ~s is a core terminator" jt il-name))
  (let ((old (gethash il-name *target-jump-names*)))
    (when (and old (not (eq (target-jump-jt old) jt)))
      (error "qbe: target jump ~s: ~s already names ~s" jt il-name (target-jump-jt old))))
  (let ((d (make-target-jump :jt jt :il-name il-name :targets targets :emit emit
                             :bytes (coerce bytes '(simple-array (unsigned-byte 8) (*))))))
    (setf (gethash jt *target-jumps*) d
          (gethash il-name *target-jump-names*) d))
  jt)

(defmacro define-target-jump (jt &body options)
  "Declare a successor-less target terminator.  OPTIONS (all data): :il-name
\"nlxreturn\", :targets (\"amd64_sbcl\"), :emit \"ret\" (the text after the tab),
:bytes #(#xc3) (the machine code)."
  `(register-target-jump ,jt ,@(loop for (k v) on options by #'cddr collect k collect `',v)))

(defun target-jump-allowed-p (jt)
  "True unless JT is a declared target jump the current target does not accept."
  (let ((d (target-jump jt)))
    (or (null d)
        (and (boundp '*target*)
             (member (target-name *target*) (target-jump-targets d) :test #'string=)))))

(defun target-op-allowed-p (op)
  "True unless OP is a declared target op the current target does not accept."
  (let ((d (target-op op)))
    (or (null d)
        (and (boundp '*target*)
             (member (target-name *target*) (target-op-all-targets d) :test #'string=)))))

;;; ------------------------------------------------------------- refusals
;;; The abi1 of every register target calls lisp-conv-check first (amd64-abi,
;;; amd64-winabi, arm64-abi, rv64-abi), so a function that uses what the
;;; target cannot lower is refused with an error naming it, never lowered as
;;; something else.  wasm.lisp has no abi1: wa-emit-module calls it on every
;;; function first, under its name-only *wasm-target* (qbcl #38 P4).

(defparameter *lisp-only-ops*
  '(:lispval :lispcount :lispargc :lispsetval :lispsetcount
    :lispmvstart :lispsetreg :lispretasm
    :blkaddr :nlxstart :nlxcount :moreargs :asmval)
  "Ops that only amd64_sbcl's abi1 understands (amd64-sbcl.lisp).")

(defun target-op-check (fn)
  "Refuse a declared target op or terminator (target-ops.lisp) on a target
that does not accept it, naming it; an op with a :gap on a target whose
emitter and encoder do not implement gaps (target-segment-gaps); an
`argcheck` on a target that does not implement it (target-arg-check); and
`holdargs` likewise (target-arg-holds)."
  (flet ((refuse (name targets)
           (error "qbe: `~a` is not available on target ~a (only ~{~a~^, ~}) (~a)"
                  name (target-name *target*) targets (fn-name fn))))
    (dolist (b (fn-blocks fn))
      ;; not upstream (qbcl #41, decision 243): class v only where the target
      ;; has whole 128-bit vector registers; elsewhere it is the client's
      ;; mistake, refused rather than split into scalars
      (unless (target-vec128 *target*)
        (when (or (some (lambda (i) (eq (ins-cls i) :v)) (blk-ins b))
                  (some (lambda (p) (eq (phi-cls p) :v)) (blk-phis b))
                  (some (lambda (i) (eq (ins-op i) :storev)) (blk-ins b)))
          (error "qbe: class v (a 128-bit vector register) is not available on target ~a (~a)"
                 (target-name *target*) (fn-name fn))))
      (dolist (i (blk-ins b))
        (unless (target-op-allowed-p (ins-op i))
          (let ((d (target-op (ins-op i))))
            (refuse (target-op-il-name d) (target-op-all-targets d))))
        ;; not upstream (qbcl #11 S5): a gap before a layout segment is
        ;; implemented by the amd64 and arm64 emitters and encoders only
        (when (and (ins-gap-op i) (not (target-segment-gaps *target*)))
          (error "qbe: `~a` leaves a gap before its layout segment, which target ~a does not implement (~a)"
                 (target-op-il-name (ins-gap-op i)) (target-name *target*) (fn-name fn))))
      (unless (target-jump-allowed-p (blk-jmp-type b))
        (let ((d (target-jump (blk-jmp-type b))))
          (refuse (target-jump-il-name d) (target-jump-targets d))))
      ;; not upstream (qbcl #11, debug-info-study 17.6 option 1): the
      ;; argument-count check on entry is implemented by the SBCL targets only
      (when (and (eq (blk-jmp-type b) :argcheck) (not (target-arg-check *target*)))
        (error "qbe: `argcheck` checks the argument count before the frame is set up, which target ~a does not implement (~a)"
               (target-name *target*) (fn-name fn))))
    ;; not upstream (qbcl #11, debug-info-study 20.5 option 3): the held
    ;; argument homes are implemented by the SBCL targets only (backend.lisp)
    (when (and (fn-argholds fn) (not (target-arg-holds *target*)))
      (error "qbe: `holdargs` keeps each argument in one home through the entry's range, which target ~a does not implement (~a)"
             (target-name *target*) (fn-name fn)))))

(defparameter *lisp-call-marks* '(:lisp :lisp-tail :lisp-mv :lisp-push :lisp-push-mv :lisp-counted :lisp-unboxed
                             :lisp-fixed :lisp-fixed-mv :lisp-fixed-tail :lisp-fixed-unboxed)
  "The arg1 marks of an unlowered `call lisp` (parse.lisp; lowered in amd64-sbcl.lisp).")

(defun lisp-conv-check (fn)
  "A `lisp` function or call is only meaningful on amd64_sbcl (amd64-sbcl.lisp);
refuse it elsewhere instead of lowering it as SysV.  Declared target ops are
checked first, against their own targets (target-op-check)."
  (target-op-check fn)
  (unless (lisp-target-p)
    (when (or (lisp-fn-p fn)
              (some (lambda (b) (some (lambda (i) (or (and (eq (ins-op i) :call)
                                                           (member (ins-arg1 i) *lisp-call-marks*))
                                                      (member (ins-op i) *lisp-only-ops*)))
                                      (blk-ins b)))
                    (fn-blocks fn)))
      (error "qbe: `lisp` calling convention needs the amd64_sbcl target (~a)"
             (fn-name fn)))))
