;;;; arm64-sbcl.lisp --- SBCL's Lisp calling convention on arm64 (not upstream QBE)
;;;;
;;;; The arm64_sbcl target compiles code for SBCL on arm64 (qbcl #41, P7).  As
;;;; amd64_sbcl (amd64-sbcl.lisp) it takes the convention SBCL has, unchanged:
;;;; src/compiler/arm64/{vm,call,macros}.lisp.
;;;;
;;;;   x10-x13 (r0-r3)  arguments 0-3, and return values 0-3
;;;;   x23 (nargs)      argument count / value count, as a fixnum (n << 1)
;;;;   x22 (lexenv)     the function object, or the fdefn a named call goes
;;;;                    through (the IL `env` argument)
;;;;   x30 (lr)         return address; also the register a call jumps through
;;;;   x26 x21 x28      NIL / thread base / card table: global
;;;;   x27 (csp)        control stack pointer; that stack grows up
;;;;   x29 (cfp)        control frame pointer
;;;;   sp  (nsp)        the number stack, growing down
;;;;   no callee-saved registers
;;;;
;;;; Two stacks.  SBCL's collector on arm64 is precise: it reads every word of
;;;; the control stack, and the boxed registers of an interrupted context, as
;;;; Lisp objects, and nothing else.  So class `o` has registers and slots of
;;;; its own (target-banks, gcroots.lisp): the object slots are in the control
;;;; frame, every other slot on the number stack.
;;;;
;;;;   control frame, words from cfp up:  0 caller's cfp   1 return address
;;;;   2 kept for SBCL's nfp   3 free   4.. stack arguments 4..   object slots
;;;;
;;;; A call: the caller stores its cfp at csp, sets cfp to csp (stack arguments
;;;; go above it first), loads lr through x22 and `blr`s.  The callee's first
;;;; instruction stores lr in word 1; a tail call enters after it.  Return: csp
;;;; is cfp, cfp and lr come from words 0 and 1.  Z clear: one value.  Z set:
;;;; x23 values, x25 (ocfp) the start of the values, value i at word i, csp
;;;; above them; unsupplied value registers are NIL.
;;;;
;;;; The caller's lr must be loaded right at the call: the collector pins the
;;;; code lr points to, and no other register.  So a call names its callee as a
;;;; symbol, or by an op whose load is part of the call instruction (sa-callee):
;;;; `lispentry %env, DISP`, a word of the env object; `lispentry %env, $cell`,
;;;; a function's entry, or the routine in $cell when %env is no function;
;;;; `lispstatic DISP`, a word at NIL + DISP.
;;;;
;;;; A symbol is near: everything a component names is in its code object, so an
;;;; address is one `adr` and a load from one an `ldr` literal.
;;;;
;;;; This slice: fixed arguments, up to 4 return values, tail calls, receiving
;;;; an unknown number of values and passing them on (`call lisp pushed`),
;;;; the argument-count check, `&more`, non-local exits, and fixed-args / unboxed
;;;; calls, functions and returns, `lispretasm`, C calls.  The rest is refused.  Values on the control
;;;; stack go up, value i at start + 8i (amd64_sbcl's go down), and `getsp` /
;;;; `setsp` are csp.

(in-package #:qbe)

;;; ------------------------------------------------------------- registers
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun sx (n) "The register id of xN." (1+ n)))
(defconstant +sa-tmp+ (sx 9)) (defconstant +sa-r7+ (sx 17))
(defconstant +sa-thread+ (sx 21)) (defconstant +sa-lexenv+ (sx 22))
(defconstant +sa-nargs+ (sx 23)) (defconstant +sa-nfp+ (sx 24))
(defconstant +sa-ocfp+ (sx 25)) (defconstant +sa-null+ (sx 26))
(defconstant +sa-csp+ (sx 27)) (defconstant +sa-cardtable+ (sx 28))
(defconstant +sa-cfp+ (sx 29)) (defconstant +sa-lr+ (sx 30))
(defparameter *sa-arg-regs* (vector (sx 10) (sx 11) (sx 12) (sx 13)))
(defconstant +sa-nregargs+ 4)
(defconstant +sa-fun-lowtag+ 11) (defconstant +sa-fun-entry+ -3 "closure-fun-slot, from the tagged pointer.")
(defconstant +sa-frame-words+ 4 "Words of a control frame before stack argument 4.")

;;; What an unwinder passes to a jump-in entry, in the order of the readers
;;; `nlxstart`, `nlxcount`.  SBCL's unwind and throw (assem-rtns.lisp) leave
;;; the values' start in x19 (r9), a boxed register, and the count in x23; the
;;; pseudo-call's one instruction moves the start to x25, a raw one.
(defparameter *sa-nlx-entry-regs* (list +sa-ocfp+ +sa-nargs+))

(defparameter *sa-rglob*
  (reduce (lambda (m r) (logior m (ash 1 r)))
          (list +sa-tmp+ +sa-r7+ +sa-thread+ +sa-nfp+ +sa-null+ +sa-csp+ +sa-cardtable+ +sa-cfp+ +a64-sp+)
          :initial-value 0))
(defparameter *sa-boxed*                ; vm.lisp boxed-regs, and NIL
  (reduce (lambda (m n) (logior m (ash 1 (sx n)))) '(10 11 12 13 14 15 16 17 18 19 20 22 26)
          :initial-value 0))
(defparameter *sa-rsave*                ; everything allocatable is caller-save
  (coerce (append (loop for r from +a64-r0+ below (+ +a64-r0+ +a64-ngpr+)
                        unless (logbitp r *sa-rglob*) collect r)
                  (loop for i below +a64-nfpr+ collect (+ +a64-v0+ i)))
          'vector))

;;; ------------------------------------------------------------ RCall masks
;;; Bit 13 as on amd64_sbcl: the Lisp convention.
;;;   bits 0-2   (call) how many value registers are read after it, 1-4;
;;;              (return) how many values are returned, 0-4
;;;   bit 3      (call) the value count (x23) is read after it
;;;   bits 4-6   (call, tail) number of register arguments (0-4)
;;;   bit 7      (call) stack arguments: x25 is the callee's frame
;;;   bit 8      (return) a tail call
;;;   bit 9      (call, tail) the callee is loaded: ARG0 is a number, the word at
;;;              x22 + ARG0 (at NIL + ARG0 without bit 12), or a cell's symbol
;;;   bit 10     (call) receive unknown values: x25 = start, x23 = count after it
;;;   bit 11     (call) the arguments are the words from x25 up to csp
;;;   bit 14     (call) the pseudo-call that opens a jump-in entry (as amd64_sbcl)
;;;   bit 12     (call, tail) x22 is an argument (env)
;;;   bits 4-6 = 7  (fixed-args call, tail; unboxed return) no count; the
;;;              registers are named: x0-x22 in bits 16-38, v0-v15 in 40-55
;;;   bits 4-6 = 6  (return) `lispretasm`: a jump to the routine in the cell of the
;;;              call-ref's con, or its inline code; registers named, x23 is bit 39
;;;   bits 4-6 = 5  (call) a C call: registers named, results as bits 56-61
;;;   bit 15     (call, return) unboxed: SBCL's KNOWN-RETURN.  A call reads bits
;;;              0-2 object, 56-58 raw and 59-61 float result registers after it
(defun sa-mask (&key (nvals 1) count (nreg 0) frame tail via-env mv pushed env)
  (logior (ash 1 +lisp-call-bit+) nvals (if count 8 0) (ash nreg 4) (if frame (ash 1 7) 0)
          (if tail (ash 1 8) 0) (if via-env (ash 1 9) 0) (if mv (ash 1 10) 0) (if pushed (ash 1 11) 0)
          (if env (ash 1 12) 0)))
(defun sa-nvals (mask) (logand mask 7))
(defun sa-count-p (mask) (logbitp 3 mask))
(defun sa-nreg (mask) (ldb (byte 3 4) mask))
(defun sa-frame-p (mask) (logbitp 7 mask))
(defun sa-tail-p (mask) (logbitp 8 mask))
(defun sa-via-env-p (mask) (logbitp 9 mask))
(defun sa-mv-p (mask) (logbitp 10 mask))
(defun sa-pushed-p (mask) (logbitp 11 mask))
(defun sa-env-p (mask) (logbitp 12 mask))
(defun sa-named-p (mask) (member (sa-nreg mask) '(5 6 7)))
(defun sa-c-call-p (mask) (= 5 (sa-nreg mask)))
(defun sa-retasm-p (mask) (= 6 (sa-nreg mask)))
(defun sa-unboxed-p (mask) (logbitp 15 mask))
(defconstant +sa-unboxed+ (ash 1 15))
(defun sa-name-regs (regs)
  "The mask bits that name REGS (bits 4-6 too)."
  (reduce (lambda (m r) (logior m (ash 1 (if (>= r +a64-v0+) (+ 40 (- r +a64-v0+)) (+ 15 r)))))
          regs :initial-value (ash 7 4)))
(defun sa-named-regs (mask)
  "(values REGS how-many-general how-many-float), the registers MASK names."
  (let ((g (loop for r from (sx 0) to (sx 23) when (logbitp (+ 15 r) mask) collect r))
        (f (loop for k below 16 when (logbitp (+ 40 k) mask) collect (+ +a64-v0+ k))))
    (values (append g f) (length g) (length f))))

;;; Where a fixed-args call's arguments and an unboxed call's results are:
;;; FIXED-CALL-ARG-LOCATION (generic/utils.lisp), counted by kind: objects in
;;; r0..r6, r8..r10 (*descriptor-args*, but for r7, this back end's scratch), raw
;;; words in nl0..nl8, floats in v0...  Objects past the registers are on the
;;; control stack, from a standard call's argument 4 on: the J-th's place is
;;; -1 - J (sa-fixed-places).  Words and floats past theirs, which SBCL passes as
;;; objects, are refused.
(defun sa-fixed-reg (cls n)
  (flet ((need (max what) (unless (< -1 n max) (sa-unsupported (format nil "fixed-call ~a ~d" what n)))))
    (ecase cls
      (:o (need 10 "object") (sx (+ (if (< n 7) 10 11) n)))
      (:l (need 9 "word") (sx n))
      ((:s :d) (need 16 "float") (+ +a64-v0+ n)))))
(defun sa-fixed-places (classes)
  "(values PLACES how-many-on-the-stack): each argument's register, or -1 - J."
  (let ((ng 0) (nl 0) (nf 0))
    (values (loop for c in classes
                  for n = (case c (:o (1- (incf ng))) (:l (1- (incf nl))) (t (1- (incf nf))))
                  collect (if (and (eq c :o) (>= n 10)) (- 9 n) (sa-fixed-reg c n)))
            (max 0 (- ng 10)))))

(defun sa-need-lisp (mask)
  (unless (lisp-mask-p mask) (sa-unsupported "a call or return of the C convention")))

(defun sa-unboxed-results (mask)
  "(values objects words floats): how many result registers of each kind an
unboxed call's MASK reads.  At least one; an unboxed return's mask has none."
  (values (sa-nvals mask) (ldb (byte 3 56) mask) (ldb (byte 3 59) mask)))
(defun sa-unboxed-return-p (mask)
  (and (sa-unboxed-p mask) (equal '(0 0 0) (multiple-value-list (sa-unboxed-results mask)))))

(defun sa-retregs (mask)
  (sa-need-lisp mask)
  (cond
    ((sa-tail-p mask) (sa-argregs mask))
    ((or (sa-retasm-p mask) (sa-unboxed-return-p mask)) (sa-named-regs mask))
    ((or (sa-unboxed-p mask) (sa-c-call-p mask))
     (multiple-value-bind (no nl nf) (sa-unboxed-results mask)
       (values (append (loop for k below no collect (sa-fixed-reg :o k)) (loop for k below nl collect (sa-fixed-reg :l k))
                       (loop for k below nf collect (sa-fixed-reg :d k)))
               (+ no nl) nf)))
    ((lisp-mask-nlx-p mask) (values (copy-list *sa-nlx-entry-regs*) (length *sa-nlx-entry-regs*) 0))
    (t (let ((regs (loop for j below (sa-nvals mask) collect (aref *sa-arg-regs* j))))
        (when (or (sa-count-p mask) (sa-mv-p mask)) (push +sa-nargs+ regs))
        (when (sa-mv-p mask) (push +sa-ocfp+ regs))
        (values regs (length regs) 0)))))

(defconstant +sa-nlx-start+ (sx 19))

(defun sa-argregs (mask)
  (sa-need-lisp mask)
  (when (lisp-mask-nlx-p mask) (return-from sa-argregs (values nil 0 0)))
  (multiple-value-bind (regs nf)
      (if (sa-named-p mask)
          (multiple-value-bind (regs ng nf) (sa-named-regs mask) (declare (ignore ng)) (values regs nf))
          (values (append (unless (or (sa-pushed-p mask) (sa-unboxed-p mask)) (list +sa-nargs+))
                          (loop for j below (sa-nreg mask) collect (aref *sa-arg-regs* j)))
                  0))
    (when (sa-env-p mask) (push +sa-lexenv+ regs))
    (when (or (sa-frame-p mask) (sa-pushed-p mask)) (push +sa-ocfp+ regs))
    (values regs (- (length regs) nf) nf)))

(defun sa-unsupported (what) (error "qbe arm64_sbcl: unsupported ~a" what))

;;; --------------------------------------------------------- abi lowering
(defvar *sa-fn*)                        ; the function being lowered
;;; Emission is backward, as in arm64-abi.lisp.
(defun sa-check-object (v what)
  "V goes to a place the collector reads as an object (an argument, a returned
value): a temp of class `o`, or a constant that is a tagged immediate."
  (cond ((tmp-p v) (unless (cls-boxed-p (tmp-cls v)) (sa-unsupported (format nil "~a of class ~(~a~): it must be an object" what (tmp-cls v)))))
        ((and (con-p v) (eq (con-kind v) :bits) (/= 3 (logand (con-value v) 3))))
        (t (sa-unsupported (format nil "~a ~a" what v)))))

(defun sa-stack-arg-slot (j)
  "Incoming stack argument 4+J: word 4+J of the control frame."
  (make-slot-ref (- (+ 4 (* 2 j)))))

(defun sa-check-argholds (fn n)
  (when (and (fn-argholds fn) (> (car (fn-argholds fn)) n))
    (sa-unsupported (format nil "holdargs ~d of a function with ~d parameters" (car (fn-argholds fn)) n))))
(defun sa-arg-passing-location (fn key)
  "Where parameter KEY, or the :count, arrives (target.lisp arg-holds)."
  (cond ((vectorp (fn-lispfixed fn))
         (let ((p (aref (fn-lispfixed fn) key))) (if (minusp p) (sa-stack-arg-slot (- -1 p)) (a64rg p))))
        ((eq key :count) (a64rg +sa-nargs+))
        ((< key +sa-nregargs+) (a64rg (aref *sa-arg-regs* key)))
        (t (sa-stack-arg-slot (- key +sa-nregargs+)))))

(defun sa-sel-par-fixed (fn pars argcs mores)
  "The parameters of a `lisp fixed function`: by kind (sa-fixed-reg), no count."
  (when (or argcs mores) (sa-unsupported "lispargc / moreargs in a lisp fixed function"))
  (dolist (i pars)
    (unless (and (eq (ins-op i) :par) (member (ins-cls i) '(:o :l :d :s)))
      (sa-unsupported (format nil "lisp fixed function parameter ~a ~a" (ins-op i) (ins-cls i)))))
  (multiple-value-bind (regs nstk) (sa-fixed-places (mapcar #'ins-cls pars))
    (loop for i in pars for r in regs
          do (if (minusp r)
                 (emit :load :o (ins-to i) (sa-stack-arg-slot (- -1 r)) nil)
                 (emit :copy (ins-cls i) (ins-to i) (a64rg r) nil)))
    (sa-check-argholds fn (length regs))
    (when (cdr (fn-argholds fn)) (sa-unsupported "holdargs count in a lisp fixed function"))
    (setf (fn-lispstk fn) nstk (fn-lispmore fn) nil (fn-lispfixed fn) (coerce regs 'vector)
          (fn-reg fn) (reduce (lambda (m r) (logior m (ash 1 r))) (remove-if #'minusp regs) :initial-value 0))))

(defun sa-sel-par (fn pars argcs mores)
  (when (fn-lispfixed fn) (return-from sa-sel-par (sa-sel-par-fixed fn pars argcs mores)))
  (let ((nreg 0) (nstk 0) (env nil) (nmore nil))
    ;; `moreargs N`: where the prologue (sa-more-prologue) puts the arguments
    ;; past the N fixed ones, going up: the end of the fixed control frame
    (dolist (i mores)
      (let ((k (ins-arg0 i)))
        (unless (and (con-p k) (eq (con-kind k) :bits) (<= 0 (con-value k) 4000)
                     (or (null nmore) (= nmore (con-value k))))
          (sa-unsupported "moreargs without one constant count"))
        (setf nmore (con-value k))
        (emit :samorectx :l (ins-to i) nil nil)))
    (dolist (i pars)
      (case (ins-op i)
        (:par (unless (eq (ins-cls i) :o) (sa-unsupported "a Lisp parameter that is not class o"))
         (if (< nreg +sa-nregargs+)
             (progn (emit :copy :o (ins-to i) (a64rg (aref *sa-arg-regs* nreg)) nil) (incf nreg))
             (progn (emit :load :o (ins-to i) (sa-stack-arg-slot nstk) nil) (incf nstk))))
        (:pare (setf env (ins-to i)))
        (t (sa-unsupported (format nil "parameter op ~a" (ins-op i))))))
    (when env (emit :copy :o env (a64rg +sa-lexenv+) nil))
    (dolist (i argcs) (emit :copy :l (ins-to i) (a64rg +sa-nargs+) nil))
    (sa-check-argholds fn (+ nreg nstk))
    (setf (fn-lispstk fn) (if nmore (max nstk (- nmore +sa-nregargs+)) nstk)
          (fn-lispmore fn) nmore
          (fn-reg fn) (let ((m (logior (if env (ash 1 +sa-lexenv+) 0)
                                       (if (or argcs (cdr (fn-argholds fn))) (ash 1 +sa-nargs+) 0))))
                        (dotimes (j nreg m) (setf m (logior m (ash 1 (aref *sa-arg-regs* j)))))))))

(defun sa-value-class (v &optional (word :l))
  "The class of an unboxed value V: a temp's, WORD for a constant."
  (cond ((not (tmp-p v)) word) ((cls-boxed-p (tmp-cls v)) :o) (t (tmp-cls v))))
(defun sa-emit-kind (cls r v what)
  "R = V, an argument or result of class CLS."
  (when (eq cls :o) (sa-check-object v what))
  (when (and (eq cls :l) (tmp-p v) (not (member (tmp-cls v) '(:l :i))))
    (sa-unsupported (format nil "~a of class ~(~a~): it must be a word" what (tmp-cls v))))
  (emit :copy cls (a64rg r) v nil))

(defun sa-sel-ret-unboxed (b fn setvals setcount)
  "The return of a `lisp unboxed function`, SBCL's KNOWN-RETURN: the `ret`
value in the first register of its class, `lispsetval N, %v` in the N-th."
  (when setcount (sa-unsupported "lispsetcount in a lisp unboxed function"))
  (let* ((j (blk-jmp-type b)) (v (blk-jmp-arg b))
         (moves (append (case j
                          (:ret0 '())
                          (:retl (let ((c (sa-value-class v (if (cls-boxed-p (fn-retclass fn)) :o :l)))) (list (list c 0 v))))
                          (:retd (list (list :d 0 v))) (:rets (list (list :s 0 v)))
                          (t (sa-unsupported (format nil "Lisp unboxed return ~a" j))))
                        (loop for (n . v) in setvals collect (list (sa-value-class v) n v))))
         (regs (loop for (c n) in moves collect (sa-fixed-reg c n))))
    (unless (= (length regs) (length (remove-duplicates regs))) (sa-unsupported "two unboxed return values in one register"))
    (loop for (c nil v) in moves for r in regs do (sa-emit-kind c r v "a returned value"))
    (setf (blk-jmp-type b) :ret0
          (blk-jmp-arg b) (make-call-ref (logior (sa-mask :nvals 0) +sa-unboxed+ (sa-name-regs regs))))))

(defparameter *sa-single-return*
  `((:mov ,+sa-csp+ ,+sa-cfp+) (:cmpi0 ,+sa-null+) (:ldp ,+sa-cfp+ ,+sa-lr+ ,+sa-cfp+) (:ret)))
(defparameter *sa-inline-terminators*
  (destructuring-bind (r0 r1 r2 r3) (coerce *sa-arg-regs* 'list)
    (let ((null +sa-null+) (cfp +sa-cfp+) (csp +sa-csp+) (nargs +sa-nargs+) (xzr +a64-sp+)
          (temp +sa-r7+) (vals (sx 1)) (args (sx 2)) (src (sx 3)) (dst (sx 4)))
      (list
       ;; SBCL's RETURN-MULTIPLE (call.lisp, assem-rtns.lisp): x1 the values'
       ;; start, x23 their count
       (list "__qbe_retmv" (list vals nargs)
             `((:subsi ,xzr ,nargs 2) (:bcc "ne" multiple)
               (:ldr ,r0 ,vals 0) ,@*sa-single-return*
               (:label multiple)
               (:bcc "cc" default0) (:ldp ,r0 ,r1 ,vals)
               (:subsi ,xzr ,nargs 4) (:bcc "ls" default2) (:ldr ,r2 ,vals 16)
               (:subsi ,xzr ,nargs 6) (:bcc "ls" default3) (:ldr ,r3 ,vals 24)
               (:subsi ,src ,nargs 8) (:bcc "ls" done)
               (:addi ,vals ,vals 32) (:addi ,dst ,cfp 32)
               (:label loop) (:ldr-post ,temp ,vals 8) (:str-post ,temp ,dst 8)
               (:subsi ,src ,src 2) (:bcc "hi" loop) (:skip done)
               (:label default0) (:mov ,r0 ,null) (:mov ,r1 ,null)
               (:label default2) (:mov ,r2 ,null)
               (:label default3) (:mov ,r3 ,null)
               (:label done)
               (:mov ,+sa-ocfp+ ,cfp) (:add-lsl2 ,csp ,cfp ,nargs) (:cmp ,xzr ,xzr)
               (:ldp ,cfp ,+sa-lr+ ,cfp) (:ret)))
       ;; SBCL's TAIL-CALL-VARIABLE: x2 the arguments' start (they end at csp),
       ;; x22 the function
       (list "__qbe_tcv" (list args +sa-lexenv+)
             `((:sub ,nargs ,csp ,args) (:ldp ,r0 ,r1 ,args) (:ldr ,r2 ,args 16) (:ldr ,r3 ,args 24)
               (:addi ,src ,args 32) (:addi ,dst ,cfp 32)
               (:label loop) (:cmp ,src ,csp) (:bcc "cs" done)
               (:ldr-post ,temp ,src 8) (:str-post ,temp ,dst 8) (:skip loop)
               (:label done) (:lsri ,nargs ,nargs 2)
               (:ldr ,+sa-lr+ ,+sa-lexenv+ ,+sa-fun-entry+) (:addi ,+sa-lr+ ,+sa-lr+ 4) (:br ,+sa-lr+))))))
  "What `lispretasm $NAME` does in place, no routine: (NAME registers insns).")
(defun sa-inline-terminator (con) (find (con-symname con) *sa-inline-terminators* :key #'first :test #'equal))

(defun sa-sel-ret-asm (b setregs con)
  "`lispretasm $cell`: load the registers `lispsetreg` names and jump to the
routine whose address is in $cell, or run the inline code CON names; the control
frame is left to it, the number stack is dropped first (SBCL's VOPs too)."
  (unless (eq (blk-jmp-type b) :ret0) (sa-unsupported "lispretasm with a returned value"))
  (let ((it (sa-inline-terminator con)) (regs (mapcar #'car setregs)))
    (when (and it (set-exclusive-or regs (second it)))
      (sa-unsupported (format nil "lispretasm $~a needs lispsetreg of ~s only" (first it) (second it))))
    (loop for (r . v) in setregs do (sa-emit-kind (if (logbitp r *sa-boxed*) :o :l) r v "a routine's register"))
    (setf (blk-jmp-arg b)
          (make-call-ref (logior (logxor (ash 1 4) (sa-name-regs regs)) (sa-mask :nvals 0)) con))))
(defun sa-setreg-p (r) (or (<= (sx 0) r (sx 8)) (<= (sx 10) r (sx 16)) (<= (sx 18) r (sx 20)) (<= (sx 22) r (sx 23))))
(defun sa-retasm-arg (c)
  (if (and (con-p c) (eq (con-kind c) :addr) (zerop (con-off c))) c (sa-unsupported "lispretasm of anything but a symbol")))

(defun sa-sel-ret (b fn setvals setcount)
  (when (and (isret-jmp (blk-jmp-type b)) (fn-lispunboxed fn))
    (return-from sa-sel-ret (sa-sel-ret-unboxed b fn setvals setcount)))
  (let ((j (blk-jmp-type b)))
    (when (isret-jmp j)
      (unless (or (eq j :retl) (and (eq j :ret0) setcount)) (sa-unsupported (format nil "Lisp return ~a" j)))
      (when (and setvals (null setcount)) (sa-unsupported "lispsetval without lispsetcount"))
      (let ((n (cond ((null setcount) 1)
                     ((and (con-p setcount) (eq (con-kind setcount) :bits)
                           (member (con-value setcount) '(0 2 4 6 8)))
                      (ash (con-value setcount) -1))
                     (t (sa-unsupported "lispsetcount other than a constant for 0..4 values")))))
        ;; every value the count names, and no other: the epilogue makes the
        ;; other value registers NIL
        (unless (equal (sort (append (when (eq j :retl) (list 0)) (mapcar #'car setvals)) #'<)
                       (loop for k below n collect k))
          (sa-unsupported (format nil "a return of ~d values that sets ~a" n
                                  (append (when (eq j :retl) (list 0)) (mapcar #'car setvals)))))
        (loop for (k . v) in setvals
              do (sa-check-object v "a returned value")
                 (emit :copy :o (a64rg (aref *sa-arg-regs* k)) v nil))
        (when (eq j :retl)
          (sa-check-object (blk-jmp-arg b) "a returned value")
          (emit :copy :o (a64rg (aref *sa-arg-regs* 0)) (blk-jmp-arg b) nil))
        (setf (blk-jmp-type b) :ret0
              (blk-jmp-arg b) (make-call-ref (sa-mask :nvals n)))))))

(defun sa-args (args)
  "The values of a call's `arg` ops (a vector) and its env."
  (let ((vals '()) (env nil))
    (dolist (i args)
      (case (ins-op i)
        (:arg (sa-check-object (ins-arg0 i) "a Lisp argument") (push (ins-arg0 i) vals))
        (:arge (sa-check-object (ins-arg0 i) "a call's env") (setf env (ins-arg0 i)))
        (t (sa-unsupported (format nil "argument op ~a" (ins-op i))))))
    (values (coerce (nreverse vals) 'vector) env)))

(defun sa-callee (callee env vec)
  "How the call's instruction reaches CALLEE: a symbol as it is; one loaded by
the call as the constant that says from where (second value true): `lispentry`
or a plain load of ENV's word, `lispstatic`.  The op in VEC goes away."
  (flet ((def (r) (and (tmp-p r) (find r vec :key #'ins-to)))
         (use-gone (i)                  ; one use of I's result less: with none, I goes
           (when (<= (decf (tmp-nuse (ins-to i))) 0)
             (setf (ins-op i) :nop (ins-cls i) :w (ins-to i) nil (ins-arg0 i) nil (ins-arg1 i) nil)
             t)))
    (if (and (con-p callee) (eq (con-kind callee) :addr) (zerop (con-off callee)))
        (values callee nil)
        (let* ((ld (def callee)) (op (and ld (ins-op ld))) (ad (and ld (eq (ins-op ld) :load) (def (ins-arg0 ld)))))
          (when (member op '(:lispentry :lispstatic))
            (let ((c (if (eq op :lispentry) (ins-arg1 ld) (ins-arg0 ld))))
              (unless (and (con-p c) (or (eq op :lispstatic) (eq (ins-arg0 ld) env))
                           (or (eq (con-kind c) :bits) (eq op :lispentry)))
                (sa-unsupported "lispentry of another object than the call's env, or without a constant"))
              (use-gone ld)
              (return-from sa-callee (values c t))))
          (unless (and ad (eq (ins-op ad) :add) env (eq (ins-arg0 ad) env)
                       (con-p (ins-arg1 ad)) (eq (con-kind (ins-arg1 ad)) :bits))
            (sa-unsupported "a callee that is neither a symbol nor a word loaded, in the call's block, from its env object"))
          (let ((disp (ins-arg1 ad)))
            (when (use-gone ld) (use-gone ad))
            (values disp t))))))

(defun sa-emit-args (vals env nreg &optional (count t))
  (when env (emit :copy :o (a64rg +sa-lexenv+) env nil))
  (when count (emit :copy :l (a64rg +sa-nargs+) (getcon (* 2 (length vals)) *sa-fn*) nil))
  (loop for j from (1- nreg) downto 0
        do (emit :copy :o (a64rg (aref *sa-arg-regs* j)) (aref vals j) nil)))

(defun sa-emit-stack-arg (v j base)
  (let ((a (newtmp "abi" :l *sa-fn*)))
    (emit :storel :w nil v a)
    (emit :add :l a base (getcon (* 8 j) *sa-fn*))))
(defun sa-emit-stack-args (vals base)
  "Store arguments 4.. at their words of the control frame BASE."
  (loop for j from (1- (length vals)) downto +sa-nregargs+
        do (sa-emit-stack-arg (aref vals j) j base)))

(defun sa-fixed-args (args)
  "A fixed-args call's `arg` ops as ((class . value) ...), and its env."
  (let ((vals '()) (env nil))
    (dolist (i args)
      (cond ((eq (ins-op i) :arge) (sa-check-object (ins-arg0 i) "a call's env") (setf env (ins-arg0 i)))
            ((and (eq (ins-op i) :arg) (member (ins-cls i) '(:o :l :d :s))) (push (cons (ins-cls i) (ins-arg0 i)) vals))
            (t (sa-unsupported (format nil "fixed-args call argument ~a ~a" (ins-op i) (ins-cls i))))))
    (values (nreverse vals) env)))
(defun sa-emit-fixed-args (vals places env)
  (when env (emit :copy :o (a64rg +sa-lexenv+) env nil))
  (loop for (c . v) in (reverse vals) for r in (reverse places)
        unless (minusp r) do (sa-emit-kind c r v "a fixed-args call's argument")))
(defun sa-emit-fixed-stack-args (vals places base)
  "Store the arguments whose place is on the stack in the control frame BASE."
  (loop for (nil . v) in vals for r in places
        when (minusp r)
          do (sa-check-object v "a fixed-args call's argument")
             (sa-emit-stack-arg v (- (1- +sa-nregargs+) r) base)))

(defun sa-result-counts (call reads)
  "The mask bits for the results an unboxed CALL's own result and READS name."
  (let ((no 0) (nl 0) (nf 0))
    (flet ((see (cls n) (ecase cls (:o (setf no (max no (1+ n)))) (:l (setf nl (max nl (1+ n))))
                          ((:s :d) (setf nf (max nf (1+ n)))))))
      (see (if (ins-to call) (ins-cls call) :l) 0)
      (dolist (i reads) (see (ins-cls i) (con-value (ins-arg1 i)))))
    (when (or (> no 7) (> nl 7) (> nf 7)) (sa-unsupported "an unboxed call with more than 7 results of a kind"))
    (logior no (ash nl 56) (ash nf 59))))

(defun sa-sel-call-fixed (args call vec reads)
  "`call lisp fixed [unboxed]`: the arguments by kind, no count."
  (multiple-value-bind (vals env) (sa-fixed-args args)
    (multiple-value-bind (callee via-env) (sa-callee (ins-arg0 call) env vec)
      (multiple-value-bind (places nstk) (sa-fixed-places (mapcar #'car vals))
        (let ((nf (and (plusp nstk) (newtmp "abi" :l *sa-fn*))))
          (sa-emit-call call callee reads (sa-mask :nvals 0 :via-env via-env :env (and env t) :frame (and nf t)
                                                   :mv (eq (ins-arg1 call) :lisp-fixed-mv))
                        (sa-name-regs (remove-if #'minusp places)) (eq (ins-arg1 call) :lisp-fixed-unboxed))
          (sa-emit-fixed-args vals places env)
          (when nf                      ; as sa-sel-call
            (emit :copy :l (a64rg +sa-ocfp+) nf nil)
            (sa-emit-fixed-stack-args vals places nf)
            (emit :sacsp :l nf (getcon (* 8 (+ +sa-nregargs+ nstk)) *sa-fn*) nil)))))))

(defun sa-emit-call (call callee reads mask more unboxed)
  "The call instruction and the copy out of its first result; MASK without the
results' part, MORE the bits it lacks."
  (let ((cls (if (ins-to call) (ins-cls call) (if unboxed :l :o))))
    (unless (or unboxed (eq cls :o)) (sa-unsupported "a Lisp call result that is not class o"))
    (when (and (sa-mv-p mask) (find :lispval reads :key #'ins-op))
      (sa-unsupported "lispval of a call that receives unknown values"))
    ;; always a copy out of the value register: rega keys off it
    (emit :copy cls (ins-to call) (a64rg (sa-fixed-reg cls 0)) nil)
    (emit :call :l nil callee
          (make-call-ref
           (logior mask more
                   (if unboxed
                       (logior +sa-unboxed+ (sa-result-counts call reads))
                       (logior (if (find :lispcount reads :key #'ins-op) 8 0)
                               (1+ (reduce #'max (remove :lispval reads :key #'ins-op :test-not #'eq)
                                           :key (lambda (i) (con-value (ins-arg1 i))) :initial-value 0)))))))
    (setf (ins-ctx (first *emitted*)) (ins-ctx call))))

(defun sa-sel-call (args call vec reads)
  "Lower a Lisp call.  READS: the `lispval` / `lispcount` right after it.
With stack arguments, in program order: %nf = csp, `sacsp` takes the callee's
frame (csp goes up past it and our cfp is stored at %nf), the arguments are
stored, x25 = %nf; without, the call instruction does it all at csp."
  (when (member (ins-arg1 call) '(:lisp-fixed :lisp-fixed-mv :lisp-fixed-unboxed))
    (return-from sa-sel-call (sa-sel-call-fixed args call vec reads)))
  (unless (member (ins-arg1 call) '(:lisp :lisp-mv :lisp-push :lisp-push-mv :lisp-unboxed))
    (sa-unsupported (format nil "~(~a~) call" (ins-arg1 call))))
  (let* ((mv (and (member (ins-arg1 call) '(:lisp-mv :lisp-push-mv)) t))
         (pushed (and (member (ins-arg1 call) '(:lisp-push :lisp-push-mv))
                      ;; the one argument is the address of the first word
                      (let ((a (remove :arg args :key #'ins-op :test-not #'eq)))
                        (unless (and (= (length a) 1) (eq (ins-cls (first a)) :l))
                          (sa-unsupported "call lisp pushed takes one word, the start of the values"))
                        (setf args (remove (first a) args))
                        (ins-arg0 (first a))))))
   (multiple-value-bind (vals env) (sa-args args)
    (multiple-value-bind (callee via-env) (sa-callee (ins-arg0 call) env vec)
      (let* ((n (length vals)) (nreg (min n +sa-nregargs+))
             (unboxed (eq (ins-arg1 call) :lisp-unboxed))
             (nf (and (> n nreg) (newtmp "abi" :l *sa-fn*))))
        (sa-emit-call call callee reads
                      (sa-mask :nvals 0 :nreg nreg :frame (and nf t) :via-env via-env
                               :mv mv :pushed (and pushed t) :env (and env t))
                      0 unboxed)
        (cond (pushed (when env (emit :copy :o (a64rg +sa-lexenv+) env nil))
                      (emit :copy :l (a64rg +sa-ocfp+) pushed nil))
              (t (sa-emit-args vals env nreg (not unboxed))))
        (when nf
          (emit :copy :l (a64rg +sa-ocfp+) nf nil)
          (sa-emit-stack-args vals nf)
          (emit :sacsp :l nf (getcon (* 8 n) *sa-fn*) nil)))))))

(defun sa-sel-c-call (fn args call il)
  "A call of the C convention: AAPCS64 as arm64-abi lowers it, then its mask
turned into this file's.  Its stack arguments go to the bottom of the frame
(fn-outarea), so sp stays; those written after `...` all go there, a word each
(on Linux a variadic argument is any other: the marker is free for that, and the
caller knows where AAPCS64 puts a structure's words).  `env`: x8, where the
callee writes a large structure.  The callee: `$cell`, whose word is the function's
address (SBCL's linkage entry), or a word."
  (dolist (i args)
    (when (and (tmp-p (ins-arg0 i)) (eq (tmp-cls (ins-arg0 i)) :o)) (sa-unsupported "an object as a C call's argument")))
  (when (and (ins-to call) (eq (ins-cls call) :o)) (sa-unsupported "a C call that returns an object"))
  (let ((before *emitted*) (callee (ins-arg0 call)))
    (when (and (con-p callee) (not (and (eq (con-kind callee) :addr) (zerop (con-off callee)))))
      (sa-unsupported "a C call of a constant address"))
    (a64-selcall fn args call il)
    (let* ((i (loop for (i . more) on *emitted* until (eq more before) when (eq (ins-op i) :call) return i))
           (cty (call-ref-val (ins-arg1 i))))
      (multiple-value-bind (rr ng nf) (arm64-retregs cty)
        (declare (ignore rr))
        (setf (ins-cls i) :l (ins-ctx i) (ins-ctx call)
              (ins-arg1 i) (make-call-ref (logior (sa-mask :nvals 0) (ash ng 56) (ash nf 59)
                                                  (logxor (ash 2 4) (sa-name-regs (arm64-argregs cty))))))))))

(defun sa-sel-tail (b args call vec)
  "Lower `call lisp tail` + ret: stack arguments go to this function's own
incoming words, which grow to hold them; the epilogue jumps (sa-epilogue)."
  (when (eq (ins-arg1 call) :lisp-fixed-tail)
    (multiple-value-bind (vals env) (sa-fixed-args args)
      (multiple-value-bind (callee via-env) (sa-callee (ins-arg0 call) env vec)
        (multiple-value-bind (places nstk) (sa-fixed-places (mapcar #'car vals))
          (setf (fn-lispstk *sa-fn*) (max (fn-lispstk *sa-fn*) nstk))
          (sa-emit-fixed-args vals places env)
          (sa-emit-fixed-stack-args vals places (a64rg +sa-cfp+))
          (setf (blk-jmp-type b) :ret0
                (blk-jmp-arg b) (make-call-ref (logior (sa-mask :nvals 0 :tail t :via-env via-env :env (and env t))
                                                       (sa-name-regs (remove-if #'minusp places)))
                                               callee (ins-ctx call))))))
    (return-from sa-sel-tail))
  (multiple-value-bind (vals env) (sa-args args)
    (multiple-value-bind (callee via-env) (sa-callee (ins-arg0 call) env vec)
      (let* ((n (length vals)) (nreg (min n +sa-nregargs+)))
        (setf (fn-lispstk *sa-fn*) (max (fn-lispstk *sa-fn*) (- n nreg)))
        (sa-emit-args vals env nreg)
        (sa-emit-stack-args vals (a64rg +sa-cfp+))
        (setf (blk-jmp-type b) :ret0
              (blk-jmp-arg b) (make-call-ref (sa-mask :nvals 0 :nreg nreg :tail t :via-env via-env :env (and env t))
                                             callee (ins-ctx call)))))))

(defun sa-sel-read (i)
  "`lispval %call, N` / `lispcount %call`, next to their call (lisp-prepare-block)."
  (ecase (ins-op i)
    (:lispcount (emit :copy :l (ins-to i) (a64rg +sa-nargs+) nil))
    (:lispmvstart (emit :copy :l (ins-to i) (a64rg +sa-ocfp+) nil))
    (:lispfixval                        ; of an unboxed call
     (let ((n (and (con-p (ins-arg1 i)) (con-value (ins-arg1 i)))))
       (unless (integerp n) (sa-unsupported "lispval without a constant index"))
       (emit :copy (ins-cls i) (ins-to i) (a64rg (sa-fixed-reg (ins-cls i) n)) nil)))
    (:lispval
     (let ((n (and (con-p (ins-arg1 i)) (con-value (ins-arg1 i)))))
       (unless (member n '(1 2 3)) (sa-unsupported "lispval index other than 1, 2 or 3"))
       (unless (eq (ins-cls i) :o) (sa-unsupported "lispval that is not class o"))
       (emit :copy :o (ins-to i) (a64rg (aref *sa-arg-regs* n)) nil)))))

(defun arm64-sbcl-abi (fn)
  "abi1 of arm64_sbcl: SBCL's convention, for `lisp` functions only."
  (lisp-conv-check fn)
  (unless (lisp-fn-p fn) (sa-unsupported (format nil "function of the C convention: ~a" (fn-name fn))))
  ;; the convention passes a tagged immediate as any object
  (dolist (b (fn-blocks fn))
    (dolist (i (blk-ins b))
      (when (and (eq (ins-cls i) :i) (member (ins-op i) '(:par :arg :call :lispval :lispfixval)))
        (setf (ins-cls i) :o))))
  (let* ((*sa-fn* fn) (il (make-array 1 :initial-element '())) (start (fn-start fn)) (pars '()) (rest '()) (argcs '()) (mores '()))
    (lisp-argcheck-entry fn)
    (dolist (i (blk-ins start))
      (cond ((eq (ins-op i) :lispargc) (push i argcs))
            ((eq (ins-op i) :moreargs) (push i mores))
            ((and (null rest) (ispar-a64 (ins-op i))) (push i pars))
            (t (push i rest))))
    (let ((*emitted* nil))
      (sa-sel-par fn (nreverse pars) argcs mores)
      (setf (blk-ins start) (append *emitted* (nreverse rest))))
    (dolist (b (fn-blocks fn))
      (let ((*emitted* nil))
        (multiple-value-bind (vec setvals setcount setregs retasm)
            (lisp-prepare-block (coerce (blk-ins b) 'vector) t #'sa-setreg-p #'sa-retasm-arg)
          (when (and setregs (not retasm)) (sa-unsupported "lispsetreg without lispretasm"))
          (when (and retasm (or setvals setcount)) (sa-unsupported "lispretasm with lispsetval / lispsetcount"))
          (let ((k (length vec)))
            (flet ((args-before ()      ; the args of the call at K; K moves to them
                     (let ((i0 k))
                       (loop while (and (> i0 0) (arg-op-p (ins-op (aref vec (1- i0))))) do (decf i0))
                       (prog1 (coerce (subseq vec i0 k) 'list) (setf k i0)))))
              (cond ((lisp-tail-call-p vec b)
                     (when (or setvals setcount) (sa-unsupported "lispsetval/count before a tail call"))
                     (decf k)
                     (let ((call (aref vec k))) (sa-sel-tail b (args-before) call vec)))
                    (retasm (sa-sel-ret-asm b setregs retasm))
                    (t (sa-sel-ret b fn setvals setcount)))
              (loop with reads = '() while (> k 0)
                    do (decf k)
                       (let ((i (aref vec k)))
                         (case (ins-op i)
                           (:call (if (member (ins-arg1 i) *lisp-call-marks*)
                                      (sa-sel-call (args-before) i vec reads)
                                      (sa-sel-c-call fn (args-before) i il))
                            (setf reads '()))
                           ((:lispval :lispfixval :lispcount :lispmvstart) (sa-sel-read i) (push i reads))
                           ((:alloc4 :alloc8 :alloc16 :salloc :vastart :vaarg :lispargc :moreargs)
                            (if (and (eq b start) (member (ins-op i) '(:alloc4 :alloc8 :alloc16)) (con-p (ins-arg0 i)))
                                (push i *emitted*)
                                (sa-unsupported (format nil "~(~a~) here" (ins-op i)))))
                           (t (push i *emitted*)))))))
          (setf (blk-ins b) *emitted*))))
    (setf (blk-ins start) (append (reverse (aref il 0)) (blk-ins start))) ; C calls' structs
    (lisp-nlx-entries fn (sa-mask :nvals 0) *sa-nlx-entry-regs* #'a64rg)))

;;; ------------------------------------------------------------- a small assembler
;;; What frames, calls and returns need, written once as a list of
;;; instructions and rendered as text (sa-text) or words (sa-encode).
;;; Registers are ids; +a64-sp+ is sp in :addi / :subi and xzr elsewhere.
;;;   (:ldr t n off), any OFF up to 65535 (sa-far-loads)  (:ldr-reg t n m)
;;;   (:str t n off)  (:str-post t n imm)  (:ldp t t2 n)
;;;   (:mov d m) (:movi d imm)  (:addi d n imm) (:subi d n imm)
;;;   (:cmpi0 n)  (:cmp n m)  (:csel d n m cc)  (:blr n) (:br n) (:ret)
;;;   (:bl con) (:b con off)  (:stp t t2 n off)  (:sub d n m) (:lsri d n sh)
;;;   (:subsi d n imm) (:add-lsl2 d n m)  (:ldr-pre t n off) (:str-pre t n off)
;;;   (:ldr-post t n imm)  (:and15 d n)  (:lit t con), the word at a symbol
;;;   (:bcc cc l) (:cbz n l) (:skip l) (:label l)   jumps within the list
;;;   (:adr-label d l)
;;;   (:bcc-blk cc blk)  (:adr-blk d blk)           ... to a block of the function
;;;   (:note f)   no code: the encoder calls F with itself, to report the place
(defun sa-size (insn)
  (case (first insn)
    ((:label :note) 0)
    ((:addi :subi) (* 4 (length (sa-imm-parts (fourth insn)))))
    (t 4)))
(defun sa-far-loads (insns)
  "INSNS with a load whose offset no `ldr` or `ldur` holds as SBCL has it: the
offset in x9, then a load at base + x9."
  (loop for i in insns
        for off = (and (eq (first i) :ldr) (fourth i))
        if (and off (sa-unscaled-p off) (not (<= -256 off 255)))
          do (unless (<= 0 off #xffff) (sa-unsupported (format nil "a load at offset ~d" off)))
          and collect `(:movi ,+sa-tmp+ ,off)
          and collect `(:ldr-reg ,(second i) ,(third i) ,+sa-tmp+)
        else collect i))
(defun sa-resolve (insns)
  "INSNS with each label in a jump replaced by its distance from the jump."
  (let ((labels '()) (pos 0) (insns (sa-far-loads insns)))
    (dolist (i insns) (when (eq (first i) :label) (push (cons (second i) pos) labels)) (incf pos (sa-size i)))
    (setf pos 0)
    (loop for i in insns
          for off = (lambda (l) (- (cdr (assoc l labels)) pos))
          unless (eq (first i) :label)
            collect (case (first i)
                      ((:bcc :cbz :adr-label) (list (first i) (second i) (funcall off (third i))))
                      (:skip (list :skip (funcall off (second i))))
                      (t i))
          do (incf pos (sa-size i)))))

(defun sa-imm-parts (imm)
  "IMM as `add` / `sub` immediates: (value shifted-p) ..."
  (unless (<= 0 imm #xffffff) (sa-unsupported (format nil "a frame of ~d bytes" imm)))
  (let ((hi (ash imm -12)) (lo (logand imm #xfff)))
    (append (when (plusp hi) (list (list hi t))) (when (or (plusp lo) (zerop hi)) (list (list lo nil))))))

(defun sa-symbol (c)
  "The symbol + offset of the address constant C, for the assembler."
  (format nil "~a~[~:;~:*~@d~]" (a64-symname c) (con-off c)))
(defun sa-text (insns e)
  (labels ((r (id) (if (= id +a64-sp+) "xzr" (a64-rname id :l)))
           (rs (id) (if (= id +a64-sp+) "sp" (a64-rname id :l)))
           (out (op fmt &rest args) (ae-out e "~C~a~C~?~%" (tab-char) op (tab-char) fmt args)))
    (loop for (op a b c d) in (sa-resolve insns)
          do (ecase op
               ((:ldr :str)
                (out (if (sa-unscaled-p c) (if (eq op :ldr) "ldur" "stur") (if (eq op :ldr) "ldr" "str"))
                     "~a, [~a, #~d]" (r a) (rs b) c))
               ((:ldr-post :str-post) (out (if (eq op :ldr-post) "ldr" "str") "~a, [~a], #~d" (r a) (rs b) c))
               (:ldr-reg (out "ldr" "~a, [~a, ~a]" (r a) (rs b) (r c)))
               (:and15 (out "and" "~a, ~a, #15" (r a) (r b)))
               (:note)
               (:lit (out "ldr" "~a, ~a" (r a) (sa-symbol b)))
               (:ldp (out "ldp" "~a, ~a, [~a]" (r a) (r b) (rs c)))
               (:stp (out "stp" "~a, ~a, [~a, #~d]" (r a) (r b) (rs c) d))
               (:sub (out "sub" "~a, ~a, ~a" (r a) (r b) (r c)))
               (:lsri (out "lsr" "~a, ~a, #~d" (r a) (r b) c))
               (:bcc (ae-out e "~Cb.~a~C.~@d~%" (tab-char) a (tab-char) b))
               (:skip (out "b" ".~@d" a))
               (:adr-label (out "adr" "~a, .~@d" (r a) b))
               (:cbz (out "cbz" "~a, .~@d" (r a) b))
               (:subsi (out "subs" "~a, ~a, #~d" (r a) (rs b) c))
               (:add-lsl2 (out "add" "~a, ~a, ~a, lsl #2" (r a) (r b) (r c)))
               ((:ldr-pre :str-pre) (out (if (eq op :ldr-pre) "ldr" "str") "~a, [~a, #~d]!" (r a) (rs b) c))
               (:bcc-blk (ae-out e "~Cb.~a~C~a~%" (tab-char) a (tab-char) (a64-block-label e (+ *a64-id0* (blk-id b)))))
               (:adr-blk (out "adr" "~a, ~a" (r a) (a64-block-label e (+ *a64-id0* (blk-id b)))))
               (:mov (out "mov" "~a, ~a" (r a) (r b)))
               (:movi (out "mov" "~a, #~d" (r a) b))
               ((:addi :subi)
                (loop for (v sh) in (sa-imm-parts c) for n = b then a
                      do (out (if (eq op :addi) "add" "sub") "~a, ~a, #~d~:[~;, lsl #12~]" (rs a) (rs n) v sh)))
               (:cmpi0 (out "cmp" "~a, #0" (rs a)))
               (:cmp (out "cmp" "~a, ~a" (r a) (r b)))
               (:csel (out "csel" "~a, ~a, ~a, ~a" (r a) (r b) (r c) d))
               (:blr (out "blr" "~a" (r a))) (:br (out "br" "~a" (r a)))
               (:ret (ae-out e "~Cret~%" (tab-char)))
               (:bl (out "bl" "~a" (a64-symname a)))
               (:b (out "b" "~a+~d" (a64-symname a) b))))))

(defun sa-unscaled-p (off) (or (minusp off) (/= 0 (logand off 7))))

(defun sa-encode (insns e)
  (labels ((hw (id) (a64-hw (a64rg id)))
           (mem (load rt rn off)
             (cond ((sa-unscaled-p off)
                    (unless (<= -256 off 255) (sa-unsupported (format nil "a load at offset ~d" off)))
                    (aw e (logior (if load #xf8400000 #xf8000000) (ash (logand off #x1ff) 12) (ash (hw rn) 5) (hw rt))))
                   (t (a64-ldst-uimm e 3 (if load 1 0) (a64rg rt) (a64rg rn) off)))))
    (loop for (op a b c d) in (sa-resolve insns)
          do (ecase op
               (:ldr (mem t a b c)) (:str (mem nil a b c))
               (:ldr-reg (aw e (logior #xf8606800 (ash (hw c) 16) (ash (hw b) 5) (hw a))))
               (:note (funcall a e))
               (:and15 (aw e (logior #x92400c00 (ash (hw b) 5) (hw a))))
               (:lit (a64-reloc e (a64-symname b) :lit19 (con-off b)) (aw e (logior #x58000000 (hw a))))
               (:ldr-post (aw e (logior #xf8400400 (ash (logand c #x1ff) 12) (ash (hw b) 5) (hw a))))
               (:str-post (aw e (logior #xf8000400 (ash (logand c #x1ff) 12) (ash (hw b) 5) (hw a))))
               (:ldp (aw e (logior #xa9400000 (ash (hw b) 10) (ash (hw c) 5) (hw a))))
               (:stp (aw e (logior #xa9000000 (ash (logand (ash d -3) #x7f) 15) (ash (hw b) 10) (ash (hw c) 5) (hw a))))
               (:sub (aw e (logior #xcb000000 (ash (hw c) 16) (ash (hw b) 5) (hw a))))
               (:lsri (aw e (logior #xd340fc00 (ash c 16) (ash (hw b) 5) (hw a))))
               (:bcc (aw e (aenc-bcond-imm19 (logior #x54000000 (a64-cc-code a)) b)))
               (:adr-label (aw e (logior #x10000000 (ash (ldb (byte 19 0) (ash b -2)) 5) (hw a))))
               (:cbz (aw e (aenc-bcond-imm19 (logior #xb4000000 (hw a)) b)))
               (:subsi (unless (<= 0 c 4095) (sa-unsupported (format nil "a compare with ~d" c)))
                (aw e (logior #xf1000000 (ash c 10) (ash (hw b) 5) (hw a))))
               (:add-lsl2 (aw e (logior #x8b000800 (ash (hw c) 16) (ash (hw b) 5) (hw a))))
               ((:ldr-pre :str-pre)
                (aw e (logior (if (eq op :ldr-pre) #xf8400c00 #xf8000c00) (ash (logand c #x1ff) 12) (ash (hw b) 5) (hw a))))
               (:bcc-blk (push (make-abr :pos (ahere e) :kind :bcond :target (blk-id b)) *abrs*)
                (a64-bcond e (a64-cc-code a)))
               (:adr-blk (push (make-abr :pos (ahere e) :kind :adr :target (blk-id b)) *abrs*)
                (aw e (logior #x10000000 (hw a))))
               (:skip (aw e (aenc-b-imm26 #x14000000 a)))
               (:mov (aw e (logior #xaa0003e0 (ash (hw b) 16) (hw a))))
               (:movi (aw e (logior #xd2800000 (ash b 5) (hw a))))
               ((:addi :subi)
                (loop for (v sh) in (sa-imm-parts c) for n = b then a
                      do (aw e (logior (if (eq op :addi) #x91000000 #xd1000000) (if sh #x400000 0)
                                       (ash v 10) (ash (hw n) 5) (hw a)))))
               (:cmpi0 (aw e (logior #xf100001f (ash (hw a) 5))))
               (:cmp (aw e (logior #xeb00001f (ash (hw b) 16) (ash (hw a) 5))))
               (:csel (aw e (logior #x9a800000 (ash (hw c) 16) (ash (a64-cc-code d) 12) (ash (hw b) 5) (hw a))))
               (:blr (a64-blr e (a64rg a)))
               (:br (aw e (logior #xd61f0000 (ash (hw a) 5))))
               (:ret (a64-ret e))
               (:bl (a64-reloc e (a64-symname a) :branch26) (a64-bl e))
               (:b (a64-reloc e (a64-symname a) :branch26 b) (a64-b e))))))

;;; ------------------------------------------- what a debugger is told
;;; The reports of amd64-encode.lisp (enc-note-dbg, enc-note-arg-homes,
;;; enc-note-dbg-slot): the same kinds and addends.  A location here is
;;;   (:gpr cls n)  xN     (:fpr cls n)  vN
;;;   (:frame cls disp n)  the word at xN + DISP: x29, the control frame, or
;;;                        31, the number stack pointer
(defun sa-note (e kind addend)
  (push (list :offset (ahere e) :symbol nil :kind kind :addend addend) (aenc-fixups e)))
(defun sa-location (e ref cls)
  (if (slot-ref-p ref)
      (multiple-value-bind (base off) (sa-slot ref (ae-fn (aenc-es e)))
        (list :frame cls off (a64-hw (a64rg base))))
      (list (if (>= (reg-id ref) +a64-v0+) :fpr :gpr) cls (a64-hw ref))))
(defun sa-note-dbg (e i kind)
  (when (and (eq kind :before) (let ((d (target-op (ins-op i)))) (and d (eq (target-op-ctx d) :after))))
    ;; SBCL's arm64 notes no location at these calls, and their registers stay
    (sa-unsupported (format nil "ctx on ~(~a~)" (ins-op i))))
  (multiple-value-bind (what addend)
      (dbg-report (ae-fn (aenc-es e)) i kind (lambda (loc cls) (sa-location e loc cls)))
    (when what (sa-note e what addend))))
(defun sa-note-return (e i)
  "The place the marked call I returns to."
  (when (ins-ctx i)
    (sa-note e :call-return (ins-ctx i))
    (sa-note-dbg e i :after)))
(defun sa-call-site-note (ctx)
  "The pseudo-instruction that reports the next one as the call of mark CTX."
  `(:note ,(lambda (e) (when ctx (sa-note e :call-site ctx)))))
(defun sa-note-arg-homes (e)
  (sa-note e :arg-homes (loop for (k home moved) in (getf (fn-argholds-plan (ae-fn (aenc-es e))) :homes)
                              collect (list k (sa-location e home :l) moved))))

;;; ----------------------------------------------------------- frames
(defun sa-raw-bytes (fn) (+ (fn-outarea fn) (logandc2 (+ (* 4 (fn-slot fn)) 15) 15)))
(defun sa-oslot-start (fn)
  "The offset from x29 of FN's first object slot: past the stack arguments.
With `framearea K N` (amd64-sbcl.lisp, lisp-argarea): past K words for them and
the N words of the area, at 8(4+K) from x29 whatever the function's own slots.
The collector sees the area: objects only."
  (let ((k (fn-lispframek fn)) (n (fn-lispstk fn)))
    (when (and k (> n k))
      (sa-unsupported (format nil "~d stack arguments, more than framearea's ~d" n k)))
    (* 8 (+ +sa-frame-words+ (if k (+ k (fn-lispframen fn)) n)))))
(defun sa-control-bytes (fn)
  (+ (sa-oslot-start fn) (* 4 (fn-oslot fn))))

(defun sa-slot (r fn)
  "The base register and byte offset of slot R."
  (let ((s (slot-ref-n r)))
    (cond ((>= s +oslot0+) (values +sa-cfp+ (+ (sa-oslot-start fn) (* 4 (- s +oslot0+)))))
          ((< s 0) (values +sa-cfp+ (* 8 (+ +sa-frame-words+ (floor (- (- s) 4) 2)))))
          (t (values +a64-sp+ (+ (fn-outarea fn) (* 4 s)))))))

(defun sa-argcheck (ck bad)
  "SBCL's VERIFY-ARG-COUNT for CK = (MIN . MAX), before csp moves: jump to BAD
with the frame as the caller left it (amd64-sbcl.lisp, lisp-argcheck-plan)."
  (destructuring-bind (lo . hi) ck
    (flet ((cmp (r n) `(:subsi ,+a64-sp+ ,r ,(* 2 n))) (jmp (cc) `(:bcc-blk ,cc ,bad)))
      (cond ((eql lo hi) (list (cmp +sa-nargs+ lo) (jmp "ne")))
            ((and hi (zerop lo)) (list (cmp +sa-nargs+ hi) (jmp "hi")))
            (hi (list `(:subi ,+sa-tmp+ ,+sa-nargs+ ,(* 2 lo)) (cmp +sa-tmp+ (- hi lo)) (jmp "hi")))
            ((zerop lo) '())
            (t (list (cmp +sa-nargs+ lo) (jmp "cc")))))))

(defun sa-more-prologue (fn)
  "SBCL's COPY-MORE-ARG: the arguments past the N fixed ones move up to the end
of the fixed control frame, last one first, and csp goes above them.  csp is
never below an argument not moved yet.  x23, x22 and x10-x13 stay."
  (let* ((n (fn-lispmore fn)) (bytes (sa-control-bytes fn)) (delta (- (ash bytes -3) n))
         (end (sx 1)) (src (sx 2)) (dst +sa-ocfp+) (temp +sa-r7+)) ; END: the fixed frame's
    `((:addi ,end ,+sa-cfp+ ,bytes)
      ,@(if (zerop n)
            `((:add-lsl2 ,dst ,end ,+sa-nargs+) (:mov ,+sa-csp+ ,dst) (:cbz ,+sa-nargs+ done))
            `((:subsi ,dst ,+sa-nargs+ ,(* 2 n))
              (:csel ,+sa-csp+ ,end ,+sa-csp+ "le") (:bcc "le" done)
              (:add-lsl2 ,dst ,end ,dst) (:mov ,+sa-csp+ ,dst)))
      ;; stop at the arguments that came in registers
      ,@(when (< n +sa-nregargs+) `((:addi ,end ,end ,(* 8 (- +sa-nregargs+ n)))))
      ,@(when (plusp delta)
          `((:subi ,src ,dst ,(* 8 delta))
            (:label loop)
            (:cmp ,dst ,end) (:bcc "ls" regs)
            (:ldr-pre ,temp ,src -8) (:str-pre ,temp ,dst -8) (:skip loop)
            (:label regs)))
      ,@(loop for i from n below +sa-nregargs+
              collect `(:str ,(aref *sa-arg-regs* i) ,+sa-cfp+ ,(* 8 (+ delta i))))
      (:label done))))

(defun sa-prologue (fn)
  (let ((raw (sa-raw-bytes fn)))
    `((:str ,+sa-lr+ ,+sa-cfp+ 8)       ; a tail call enters after this one
      (:note ,(lambda (e) (sa-note e :frame-ready nil)))
      ,@(when (fn-argcheck fn) `((:note ,(lambda (e) (sa-note e :arg-check (fn-argcheck fn))))))
      ,@(when (fn-argcheck fn) (sa-argcheck (fn-argcheck fn) (lisp-argcheck-target fn)))
      ,@(if (fn-lispmore fn)
            (sa-more-prologue fn)
            `((:addi ,+sa-csp+ ,+sa-cfp+ ,(sa-control-bytes fn))))
      ;; frame word 2, nfp-save: where a debugger reads the raw slots from (stock
      ;; stores it before each call)
      ,@(when (plusp raw) `((:subi ,+a64-sp+ ,+a64-sp+ ,raw)
                            (:addi ,+sa-tmp+ ,+a64-sp+ 0) (:str ,+sa-tmp+ ,+sa-cfp+ 16))))))

(defun sa-load-callee (con mask)
  "lr = the callee (mask bit 9)."
  (cond ((eq (con-kind con) :addr)      ; SBCL's call-unnamed, of a :designator
         `((:lit ,+sa-lr+ ,con) (:and15 ,+sa-tmp+ ,+sa-lexenv+) (:subsi ,+a64-sp+ ,+sa-tmp+ ,+sa-fun-lowtag+) (:bcc "ne" call)
           (:ldr ,+sa-lr+ ,+sa-lexenv+ ,+sa-fun-entry+)
           (:label call)))
        (t `((:ldr ,+sa-lr+ ,(if (sa-env-p mask) +sa-lexenv+ +sa-null+) ,(con-value con))))))

(defun sa-epilogue (b fn)
  (let* ((ref (blk-jmp-arg b)) (mask (call-ref-val ref)) (raw (sa-raw-bytes fn)) (n (sa-nvals mask)))
    (append
     (when (plusp raw) `((:addi ,+a64-sp+ ,+a64-sp+ ,raw)))
     (cond ((and (sa-tail-p mask) (sa-via-env-p mask))
            `(,@(sa-load-callee (call-ref-con ref) mask)
              (:addi ,+sa-lr+ ,+sa-lr+ 4)
              ,(sa-call-site-note (call-ref-ctx ref))
              (:br ,+sa-lr+)))
           ((sa-tail-p mask) `(,(sa-call-site-note (call-ref-ctx ref)) (:b ,(call-ref-con ref) 4)))
           ((sa-retasm-p mask)
            (let* ((con (call-ref-con ref)) (it (sa-inline-terminator con)))
              (if it (copy-list (third it)) `((:lit ,+sa-tmp+ ,con) (:br ,+sa-tmp+)))))
           ((sa-unboxed-p mask) `((:mov ,+sa-csp+ ,+sa-cfp+) (:ldp ,+sa-cfp+ ,+sa-lr+ ,+sa-cfp+) (:ret)))
           ((= n 1)
            (copy-list *sa-single-return*))
           (t
            `((:mov ,+sa-ocfp+ ,+sa-cfp+)
              (:addi ,+sa-csp+ ,+sa-ocfp+ ,(* 8 n))
              (:movi ,+sa-nargs+ ,(* 2 n))
              ,@(loop for k from n below +sa-nregargs+ collect `(:mov ,(aref *sa-arg-regs* k) ,+sa-null+))
              (:cmp ,+a64-sp+ ,+a64-sp+)
              (:ldp ,+sa-cfp+ ,+sa-lr+ ,+sa-cfp+) (:ret)))))))

(defun sa-call-p (i)
  (and (eq (ins-op i) :call) (call-ref-p (ins-arg1 i)) (lisp-target-p)
       (lisp-mask-p (call-ref-val (ins-arg1 i)))))

(defparameter *sa-thread-cfp* 264
  "Byte offset in the thread of control-frame-pointer; control-stack-pointer is
the next word.  A target description item (SBCL's thread slots).")
(defun sa-c-call (i)
  "SBCL's EMIT-C-CALL (arm64/c-call.lisp): a frame with cfp and an address in
this code object at csp, its extent in the thread for the collector, then the
function through x19 (undefined-alien-tramp reads it).  After it no boxed
register may hold what the collector has not seen: all zeroed (stock leaves
r9, r10 and lexenv, its temporaries here), then the thread's word."
  (let ((callee (ins-arg0 i)) (fun (sx 19)) (ret +sa-r7+))
    `((:addi ,+sa-tmp+ ,+sa-csp+ 16) (:adr-label ,ret return)
      (:stp ,+sa-cfp+ ,ret ,+sa-csp+ 0)
      (:stp ,+sa-csp+ ,+sa-tmp+ ,+sa-thread+ ,*sa-thread-cfp*)
      ,(if (con-p callee) `(:lit ,fun ,callee) `(:mov ,fun ,(reg-id callee)))
      (:blr ,fun)
      ,@(loop for r from (sx 0) to (sx 30)
              when (and (logbitp r *sa-boxed*) (/= r +sa-null+)) collect `(:movi ,r 0))
      (:str ,+a64-sp+ ,+sa-thread+ ,(+ 8 *sa-thread-cfp*))
      ;; the frame names this place as where the function returns to
      (:label return) (:note ,(lambda (e) (sa-note-return e i))))))

(defun sa-call (i)
  "The instructions of the lowered Lisp call I, up to and with the defaults of
the values it reads (SBCL's default-unknown-values)."
  (let* ((mask (call-ref-val (ins-arg1 i))) (at-ocfp (or (sa-frame-p mask) (sa-pushed-p mask))))
    (when (lisp-mask-nlx-p mask)
      (return-from sa-call `((:mov ,+sa-ocfp+ ,+sa-nlx-start+))))
    (when (sa-c-call-p mask) (return-from sa-call (sa-c-call i)))
    `(,@(cond ((sa-pushed-p mask)       ; SBCL's variable calls (define-full-call)
               (destructuring-bind (r0 r1 r2 r3) (coerce *sa-arg-regs* 'list)
                 `((:sub ,+sa-nargs+ ,+sa-csp+ ,+sa-ocfp+) (:lsri ,+sa-nargs+ ,+sa-nargs+ 2)
                   (:ldr ,r0 ,+sa-ocfp+ 0) (:ldr ,r1 ,+sa-ocfp+ 8)
                   (:ldr ,r2 ,+sa-ocfp+ 16) (:ldr ,r3 ,+sa-ocfp+ 24)
                   (:str ,+sa-cfp+ ,+sa-ocfp+ 0))))
              ((not (sa-frame-p mask)) `((:str ,+sa-cfp+ ,+sa-csp+ 0))))
      ,@(when (sa-via-env-p mask) (sa-load-callee (ins-arg0 i) mask))
      (:mov ,+sa-cfp+ ,(if at-ocfp +sa-ocfp+ +sa-csp+))
      ,(sa-call-site-note (ins-ctx i))
      ,(if (sa-via-env-p mask) `(:blr ,+sa-lr+) `(:bl ,(ins-arg0 i)))
      (:note ,(lambda (e) (sa-note-return e i)))
      ,@(when (sa-mv-p mask)            ; receive-unknown-values
          (destructuring-bind (r0 r1 r2 r3) (coerce *sa-arg-regs* 'list)
            `((:bcc "eq" multiple)
              (:mov ,+sa-ocfp+ ,+sa-csp+) (:str-post ,r0 ,+sa-csp+ 8) (:movi ,+sa-nargs+ 2)
              (:skip done)
              (:label multiple)
              (:stp ,r0 ,r1 ,+sa-ocfp+ 0) (:stp ,r2 ,r3 ,+sa-ocfp+ 16)
              (:label done))))
      ;; one value came back (ne): the registers past it are NIL, the count 1
      ,@(loop for k from 1 below (if (sa-unboxed-p mask) 0 (sa-nvals mask))
              for r = (aref *sa-arg-regs* k) collect `(:csel ,r ,+sa-null+ ,r "ne"))
      ,@(when (and (sa-count-p mask) (not (sa-mv-p mask)))
          `((:movi ,+sa-tmp+ 2) (:csel ,+sa-nargs+ ,+sa-tmp+ ,+sa-nargs+ "ne")))
      ;; any other number (eq): csp back below the values
      ,@(unless (or (sa-mv-p mask) (sa-unboxed-p mask)) `((:csel ,+sa-csp+ ,+sa-ocfp+ ,+sa-csp+ "eq"))))))

;;; ------------------------------------------------------------------ ops
(defmacro define-sa-op (op insns)
  "INSNS, a form giving a list for the small assembler from TO and ARG, the
result and first operand of the instruction."
  `(define-target-impl ,op :arm64
     :targets ("arm64_sbcl")
     :isel (lambda (i fn) (declare (ignore fn)) (emiti i))
     :emit (lambda (i e) (let ((to (ins-to i)) (arg (ins-arg0 i))) (declare (ignorable to arg)) (sa-text ,insns e)))
     :encode (lambda (e i) (let ((to (ins-to i)) (arg (ins-arg0 i))) (declare (ignorable to arg)) (sa-encode ,insns e)))))

(define-sa-op :rnil `((:mov ,(reg-id to) ,+sa-null+)))
(define-sa-op :rthread `((:mov ,(reg-id to) ,+sa-thread+)))
(define-sa-op :rgetfp `((:mov ,(reg-id to) ,+sa-cfp+)))
(define-sa-op :rgetsp `((:mov ,(reg-id to) ,+sa-csp+)))
;;; `%c =l lispentry %f, DISP-or-$cell`, `%c =l lispstatic DISP`: a call's
;;; callee, taken into the call by the abi (sa-callee).
(define-target-op :lispentry
  :il-name "lispentry" :targets () :result :l :args (:l :l) :effect :reads-state)
(define-target-op :lispstatic
  :il-name "lispstatic" :targets () :result :l :args (:l) :effect :reads-state)
(define-sa-op :lispentry (sa-unsupported "lispentry that is not the callee of a call in its block"))
(define-sa-op :lispstatic (sa-unsupported "lispstatic that is not the callee of a call in its block"))

;;; near symbols: `adr`, and a load from one as an `ldr` literal
(defun sa-literal-load-p (i)
  (let ((c (ins-arg0 i)))
    (and (lisp-target-p) (con-p c) (eq (con-kind c) :addr) (null (con-symtype c)) (zerop (logand (con-off c) 3))
         (member (ins-op i) '(:load :loadsw :loaduw)) t)))
(defun sa-literal-load (i)
  "(values opcode-word mnemonic register-class) of the literal load I."
  (let ((k (ins-cls i)))
    (cond ((and (eq (ins-op i) :loadsw) (kwide k)) (values #x98000000 "ldrsw" :l))
          ((or (eq k :w) (not (eq (ins-op i) :load))) (values #x18000000 "ldr" :w))
          ((eq k :s) (values #x1c000000 "ldr" :s)) ((eq k :d) (values #x5c000000 "ldr" :d))
          (t (values #x58000000 "ldr" :l)))))

;;; `%x =l getnsp`: the number stack pointer, which an unwind block records too
;;; (unwind sets it before it jumps in).  It does not move within a function.
(define-target-op :rgetnsp
  :il-name "getnsp" :targets () :result :l :args () :effect :reads-state)
(define-sa-op :rgetnsp `((:addi ,(reg-id to) ,+a64-sp+ 0)))
;;; the end of the fixed control frame, for `moreargs`; the abi's only
(define-target-op :samorectx
  :il-name "samorectx" :targets () :result :l :args () :effect :reads-state)
(define-target-impl :samorectx :arm64
  :targets ("arm64_sbcl")
  :isel (lambda (i fn) (declare (ignore fn)) (emiti i))
  :emit (lambda (i e) (sa-text (sa-morectx i (ae-fn e)) e))
  :encode (lambda (e i) (sa-encode (sa-morectx i (ae-fn (aenc-es e))) e)))
(defun sa-morectx (i fn) `((:addi ,(reg-id (ins-to i)) ,+sa-cfp+ ,(sa-control-bytes fn))))

;;; `%p =l oalloc N`, in the start block, N a constant: N bytes of the control
;;; frame, word-aligned, for what the collector must see: a catch block (its
;;; tag), an object of dynamic extent.  Every word there must be an object or
;;; look like a fixnum; before the first store a word is what an earlier frame
;;; left, which the collector accepts, as in SBCL's own frames.  Becomes object
;;; slots in isel (sa-assign-oallocs), as `alloc` does raw ones.
(define-target-op :oalloc
  :il-name "oalloc" :targets () :result :l :args (:l) :effect :reads-state)
(define-sa-op :oalloc (sa-unsupported "oalloc outside the start block, or without a constant size"))
(defun sa-assign-oallocs (fn)
  (dolist (i (blk-ins (fn-start fn)))
    (when (and (eq (ins-op i) :oalloc) (con-p (ins-arg0 i)) (eq (con-kind (ins-arg0 i)) :bits))
      (setf (tmp-slot (ins-to i)) (+ +oslot0+ (fn-oslot fn)))
      (incf (fn-oslot fn) (* 2 (ceiling (con-value (ins-arg0 i)) 8)))
      (setf (ins-op i) :nop (ins-to i) nil (ins-arg0 i) nil (ins-arg1 i) nil (ins-cls i) :w))))

(defun sa-blkaddr (i fn)
  "`%pc =l blkaddr @L`, the instruction I of FN: the address of the jump-in entry L."
  (let ((b (find-if (lambda (b) (and (eq (blk-jmp-type b) :nlx) (member i (blk-ins b)))) (fn-blocks fn))))
    `((:adr-blk ,(reg-id (ins-to i)) ,(blk-s2 b)))))

(defun sa-nlxret ()
  "`nlxreturn`: back into unwind, which left its return address below csp
(SBCL's %CONTINUE-UNWIND)."
  `((:ldr ,+sa-lr+ ,+sa-csp+ -8) (:ret)))

(define-target-impl :rsetsp :arm64
  :targets ("arm64_sbcl")
  :isel #'a64-sel-in-regs
  :emit (lambda (i e) (sa-text `((:mov ,+sa-csp+ ,(reg-id (ins-arg0 i)))) e))
  :encode (lambda (e i) (sa-encode `((:mov ,+sa-csp+ ,(reg-id (ins-arg0 i)))) e)))

;;; dbgkeep, dbgslot: amd64-sbcl-ops.lisp
(define-target-impl :dbgkeep :arm64
  :targets ("arm64_sbcl")
  :isel (lambda (i fn)
          (let ((ic (copy-ins i)))
            (setf (ins-op ic) :copy)
            (emiti ic)                  ; first: what loads a constant goes before it
            (setf (ins-arg0 ic) (a64-fixarg (ins-arg0 i) (ins-cls i) nil fn))))
  :emit (lambda (i e) (declare (ignore e)) (error "qbe: ~a past isel" i))
  :encode (lambda (e i) (declare (ignore e)) (error "qbe: ~a past isel" i)))
(define-target-impl :dbgslot :arm64
  :targets ("arm64_sbcl")
  :isel (lambda (i fn)
          (declare (ignore fn))
          (emiti (make-ins :op :dbgslot :cls :w :to nil :arg0 (make-slot-ref (dbg-slot-of (ins-arg0 i)))
                           :arg1 (progn (dbg-slot-key (ins-arg1 i)) (ins-arg1 i)))))
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i)
            (sa-note e :debug-slot (list (dbg-slot-key (ins-arg1 i)) (sa-location e (ins-arg0 i) :l)))))

;;; `%nf =l sacsp N`: take N bytes of control stack as a callee's frame: %nf is
;;; its address, our cfp in its word 0.  Made by the abi only.
(define-target-op :sacsp
  :il-name "sacsp" :targets () :result :l :args (:l) :effect :writes-state)
(define-sa-op :sacsp
    (let ((n (con-value arg)) (to (reg-id to)))
      (cons `(:mov ,to ,+sa-csp+)
            (if (<= n 255)
                `((:str-post ,+sa-cfp+ ,+sa-csp+ ,n))
                `((:addi ,+sa-csp+ ,+sa-csp+ ,n) (:str ,+sa-cfp+ ,to 0))))))

;;; --------------------------------------------------------------- the target
(defparameter *arm64-sbcl-target*
  (let ((tg (copy-target *arm64-elf-target*))
        (gp (loop for r from +a64-r0+ below (+ +a64-r0+ +a64-ngpr+) sum (ash 1 r)))
        (fp (loop for r from +a64-v0+ below (+ +a64-v0+ +a64-nfpr+) sum (ash 1 r))))
    (setf (target-name tg) "arm64_sbcl"
          (target-rglob tg) *sa-rglob* (target-nrglob tg) (logcount *sa-rglob*)
          (target-rsave tg) *sa-rsave*
          (target-nrsave tg) (vector (- +a64-ngpr+ (logcount *sa-rglob*)) +a64-nfpr+)
          (target-rsave-mask tg) (reduce (lambda (m r) (logior m (ash 1 r))) *sa-rsave* :initial-value 0)
          (target-rclob tg) #()
          (target-abi1 tg) #'arm64-sbcl-abi
          (target-arg-holds tg) #'sa-arg-passing-location
          (target-retregs tg) #'sa-retregs (target-argregs tg) #'sa-argregs
          (target-vararg-abi tg) :stack ; a C call's arguments after `...` (sa-sel-c-call)
          (target-lisp-conv tg) t (target-arg-check tg) t (target-segment-gaps tg) t
          (target-banks tg) (vector (logandc2 gp *sa-boxed*) fp *sa-boxed*)
          (target-raw-scratch tg) +sa-tmp+ (target-boxed-scratch tg) +sa-r7+
          (target-store-tmp tg) -1
          (target-vec128 tg) t)         ; every fp register is the caller's: whole
    tg)
  "SBCL on arm64 Linux.")

;;; ------------------------------------------------- immediates and addresses
;;; Not upstream QBE, which puts every constant but a compare's in a register
;;; and has no address forms on arm64.  SBCL's own VOPs use both, and an
;;; address into an object then need not be computed at all: `ldr x, [obj, #-7]`.

(defun sa-sel-imm (i fn)
  "Emit I with its constant second operand in the instruction, if it fits:
add/sub (12 bits, or 12 bits shifted), and/or/xor (a logical immediate), the
shifts.  NIL: not such an instruction."
  (let ((op (ins-op i)) (c (ins-arg1 i)) (k (ins-cls i)))
    (when (and (= (cls-base k) 0) (con-p c) (eq (con-kind c) :bits)
               (member op '(:add :sub :and :or :xor :shl :shr :sar)))
      (let* ((bits (if (kwide k) 64 32)) (v (con-value c)))
        (flet ((sel (op n)
                 (let ((ic (copy-ins i)))
                   (setf (ins-op ic) op (ins-arg1 ic) (getcon n fn))
                   (emiti ic)
                   (setf (ins-arg0 ic) (a64-fixarg (ins-arg0 ic) :l nil fn))
                   t)))
          (case op
            ((:add :sub)
             (multiple-value-bind (enum n) (a64-imm c (if (= bits 64) :l :w))
               (cond ((or (= enum +a64-iplo12+) (= enum +a64-iphi12+)) (sel op n))
                     ((or (= enum +a64-inlo12+) (= enum +a64-inhi12+)) (sel (if (eq op :add) :sub :add) n)))))
            ((:and :or :xor)
             (when (sa-logimm-p v bits) (sel op v)))
            (t (when (<= 0 v (1- bits)) (sel op v)))))))))

(defun sa-logimm-p (v bits)
  (let ((v (ldb (byte bits 0) v)))
    (and (/= v 0) (/= v (1- (ash 1 bits)))
         (arm64-logimm (if (= bits 32) (logior v (ash v 32)) v) :l))))

(defun sa-fold-addresses (fn)
  "The address of a load or store computed in its block by an add of a constant
or of two registers goes into the instruction; an add no one needs then goes."
  (let ((uses (make-hash-table :test 'eq)))
    (labels ((use (r d) (cond ((tmp-p r) (incf (gethash r uses 0) d))
                              ((mem-p r) (use (mem-base r) d) (use (mem-index r) d))))
             (plain (r) (and (tmp-p r) (= (tmp-slot r) -1)))
             (address (d bytes)
               (let ((x (ins-arg0 d)) (y (ins-arg1 d)))
                 (when (and (eq (ins-op d) :add) (con-p x)) (rotatef x y))
                 (cond ((not (plain x)) nil)
                       ((and (con-p y) (eq (con-kind y) :bits))
                        (let ((off (if (eq (ins-op d) :sub) (- (con-value y)) (con-value y))))
                          (when (a64-disp-p off bytes) (make-mem :base x :offset (getcon off fn)))))
                       ((and (eq (ins-op d) :add) (plain y)) (make-mem :base x :index y))))))
      (dolist (b (fn-blocks fn))
        (dolist (p (blk-phis b)) (dolist (a (phi-args p)) (use (cdr a) 1)))
        (dolist (i (blk-ins b))
          (use (ins-arg0 i) 1) (use (ins-arg1 i) 1) (dolist (x (ins-xargs i)) (use x 1)))
        (use (blk-jmp-arg b) 1))
      (dolist (b (fn-blocks fn))
        (let ((defs (make-hash-table :test 'eq)))
          (dolist (i (blk-ins b))
            (let* ((load (isload-op (ins-op i))) (store (isstore-op (ins-op i)))
                   (r (cond (load (ins-arg0 i)) (store (ins-arg1 i))))
                   (d (and (tmp-p r) (gethash r defs)))
                   (m (and d (address d (if load (loadsz i) (storesz i))))))
              (when m
                (if load (setf (ins-arg0 i) m) (setf (ins-arg1 i) m))
                (use m 1) (use r -1)
                (when (zerop (gethash r uses))
                  (use (ins-arg0 d) -1) (use (ins-arg1 d) -1)
                  (setf (ins-op d) :nop (ins-cls d) :w (ins-to d) nil (ins-arg0 d) nil (ins-arg1 d) nil))))
            (when (and (tmp-p (ins-to i)) (eq (ins-cls i) :l) (member (ins-op i) '(:add :sub)))
              (setf (gethash (ins-to i) defs) i))))))))
