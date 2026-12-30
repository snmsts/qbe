;;;; amd64-sbcl.lisp --- SBCL's Lisp calling convention on amd64 (not upstream QBE)
;;;;
;;;; The amd64_sbcl target (amd64-targ.lisp) compiles code for SBCL.  Functions
;;;; and calls marked `lisp` use SBCL's x86-64 Lisp-to-Lisp convention; unmarked
;;;; ones stay SysV, so Lisp code can still call C.  The convention is SBCL's,
;;;; unchanged, so that SBCL's C runtime (call_into_lisp, alien callbacks,
;;;; signal-injected calls), its debugger and its conservative GC keep working.
;;;; Design: qbcl docs/lispcall-abi.md.
;;;;
;;;;   RDI RSI RDX   arguments 0-2, and return values 0-2
;;;;   RCX           argument count / value count, as a fixnum (n << 1)
;;;;   RAX           the function object (the IL `env` argument)
;;;;   R12 R13       NIL / thread base: global, never allocated (rglob)
;;;;   RBP           frame pointer, always; [rbp] = caller's rbp, [rbp+8] = RA
;;;;   no callee-saved registers: every call clobbers every allocatable register
;;;;
;;;; Frames.  The CALLER builds the callee's frame: newFP = RSP-16, [newFP] =
;;;; caller's rbp, stack arguments 3.. at [newFP-16-8j], rbp = newFP, call.  The
;;;; callee's first instruction moves the return address that `call` pushed into
;;;; [rbp+8] (`popq 8(%rbp)`), then sets rsp below its frame.  `leave; ret`
;;;; returns and leaves the caller's rsp exactly where it was before the call.
;;;; Stack arguments therefore live in the callee's frame, below rbp, which is
;;;; what lets a tail call reuse the frame whatever the argument count.
;;;;
;;;; This slice (qbcl #13) covers fixed arguments and a single return value:
;;;; RDI = value, RCX = fixnum 1, CF = 0.  Multiple values are qbcl #14.

(in-package #:qbe)

;;; RCall mask for a Lisp call or return.  Bit 13 tells the target's
;;; retregs/argregs decoders which layout to read; SysV masks use bits 0-12.
;;;   bit 13      Lisp convention
;;;   bits 0-1    (return) number of value registers set: 1-3 (RDI, RSI, RDX)
;;;   bits 4-5    (call, tail) number of register arguments (0-3)
;;;   bit 6       (return) a tail call: the block jumps to the callee in R11
;;;   bit 7       (call) the new frame pointer rides in +lisp-newfp-reg+
;;;   bits 8-9    (return) how CF is set: 0 clc, 1 stc, 2 from RCX at run time
;;;   bit 12      (call) RAX carries the function object (env)
;;;   bit 14      (call) the clobber at a jump-in entry: emits nothing (qbcl #18)
;;;   bit 11      (call) receive unknown values (qbcl #14): SBCL's
;;;               receive-unknown-values sequence follows the call; RBX = start,
;;;               RCX = count (fixnum), the values at [RBX-8], [RBX-16], ...
;;;   bit 10      (return) leave by jumping to an SBCL assembly routine
;;;               (`lispretasm`): bits 16-31 the GPRs it reads (`lispsetreg`),
;;;               bits 32-63 its NIL-relative displacement; no `leave`.  An
;;;               `abs $name` displacement (fixed at load time) is the
;;;               call-ref's con instead, and bits 32-63 are 0
(defconstant +lisp-call-bit+ 13)
(defconstant +lisp-mvrecv-bit+ 11)
(defconstant +lisp-asmjmp-bit+ 10)
(defconstant +lisp-nlx-bit+ 14)
(defconstant +lisp-newfp-reg+ +r11+
  "Register that carries the callee's frame pointer into the call instruction,
which moves it to rbp only then: setting rbp any earlier would break the
caller's rbp-relative spill reloads that the allocator places before the call.")
(defparameter *lisp-arg-regs* (vector +rdi+ +rsi+ +rdx+))
;;; Where an unknown-values call leaves (start count) once the receive
;;; sequence has run: SBCL x86-64's RBX/RCX (call.lisp receive-unknown-values,
;;; the not-tls-based-mv-return way).  A target description item, as
;;; *lisp-nlx-entry-regs* (qbcl docs/portability-audit.md, pattern 1).
(defparameter *lisp-mv-regs* (list +rbx+ +rcx+)
  "Registers holding (start count) after an unknown-values Lisp call.")
(defvar *inline-terminators*)            ; below, by the code it lists
;;; What an unwinder passes to a jump-in entry, in the order of the IL's
;;; readers: SBCL x86-64's unwind and throw jump in with the start of the
;;; values in RBX and their count in RCX ("nlx-entry expects start in RBX and
;;; count in RCX", assem-rtns.lisp:358; the entry VOPs, nlx.lisp:109-231).
;;; A target description item, not a literal in the code below: another
;;; target names its own registers here (qbcl docs/portability-audit.md,
;;; pattern 1; nlx-design.md decision 4).
(defparameter *lisp-nlx-entry-regs* (list +rbx+ +rcx+)
  "Registers holding (start count) when an unwinder enters a jump-in entry.")
(defparameter *lisp-nlx-entry-ops* '(:nlxstart :nlxcount)
  "The IL ops reading *lisp-nlx-entry-regs*, position for position.")
;;; Where the prologue of a `&more` function (`moreargs`, qbcl #17) leaves the
;;; context: the address of the first argument past the fixed ones; the i-th
;;; is at [ctx - 8i].  RBX, as SBCL's own COPY-MORE-ARG uses it as a scratch;
;;; a target description item (docs/portability-audit.md, pattern 1).
(defparameter *lisp-more-ctx-reg* +rbx+
  "Register holding a `&more` function's context after its prologue.")
(defconstant +lisp-nregargs+ 3)
;;; Where a fixed-call (SBCL's FIXED-CALL-ARG-LOCATION, generic/utils.lisp)
;;; puts its values: words and descriptors in these, in order (SBCL x86-64's
;;; *descriptor-args*; one count for both, as c-stack-is-control-stack has),
;;; floats in XMM0.. (qbcl #41).  A target description item.
(defparameter *lisp-fixed-gprs* (vector +rdx+ +rdi+ +rsi+ +rbx+ +rcx+ +r8+ +r9+ +r10+ +r14+)
  "Registers of the fixed-call convention's word / descriptor values, in order.")
(defconstant +lisp-fixed-nfprs+ 4
  "How many XMM registers an unboxed call is taken to define (its float results).")
;;; bit 2 of a Lisp call's mask: an unboxed call (`call lisp unboxed`): no
;;; argument count, the results in the fixed-call registers
(defconstant +lisp-unboxed-bit+ 2)
(defun lisp-fixed-reg (cls n)
  "The N-th fixed-call register of class CLS (:l a word / descriptor, :d / :s a float)."
  (if (member cls '(:d :s))
      (if (< n 16) (+ +xmm0+ n) (lisp-unsupported "a fixed-call float value past XMM15"))
      (if (< n (length *lisp-fixed-gprs*)) (aref *lisp-fixed-gprs* n)
          (lisp-unsupported "a fixed-call word value on the stack"))))

(defun lisp-mask-p (mask) (logbitp +lisp-call-bit+ mask))

;;; bit 3 of a Lisp call's mask (qbcl #41): a fixed-args call (`call lisp
;;; fixed`): no argument count, the arguments in the registers bits 16-47 name
;;; (bit 15+r for register number r, 1..32: the GPRs and XMM0-15)
(defconstant +lisp-fixed-bit+ 3)
(defun lisp-fixed-args-mask (regs)
  (logior (ash 1 +lisp-fixed-bit+)
          (reduce (lambda (m r) (logior m (ash 1 (+ 15 r)))) regs :initial-value 0)))
(defun lisp-mask-fixed-regs (mask)
  (loop for r from 1 to 32 when (logbitp (+ 15 r) mask) collect r))
(defun lisp-fixed-arg-regs (fn vals)
  "Place the fixed-call arguments VALS ((cls . value) ...): their registers, in
order (FIXED-CALL-ARG-LOCATION: words and descriptors in *lisp-fixed-gprs*,
floats in XMM0..), or (:stack j) for the J-th word past the registers, which
goes where stack argument J of a standard call does ([rbp-16-8j])."
  (declare (ignore fn))
  (let ((ng 0) (nf 0) (max (length *lisp-fixed-gprs*)))
    (mapcar (lambda (cv)
              (cond ((member (car cv) '(:d :s))
                     (prog1 (lisp-fixed-reg (car cv) nf) (incf nf)))
                    ((< ng max) (prog1 (lisp-fixed-reg :l ng) (incf ng)))
                    (t (prog1 (list :stack (- ng max)) (incf ng)))))
            vals)))

(defun lisp-fixed-nstk (places)
  "How many of PLACES (lisp-fixed-arg-regs) are on the stack."
  (count-if #'consp places))

(defun emit-lisp-fixed-args (vals places frame)
  "Emit (backwards) the moves of VALS into PLACES; the stack ones, stored
first, relative to FRAME, the callee's frame pointer."
  (loop for (cls . v) in (reverse vals) for p in (reverse places)
        unless (consp p) do (emit :copy cls (rg p) v nil))
  (lambda (fn)
    (loop for (nil . v) in (reverse vals) for p in (reverse places)
          when (consp p)
            do (let ((a (newtmp "abi" :l fn)))
                 (emit :storel :w nil v a)
                 (emit :add :l a frame (getcon (- (+ 16 (* 8 (second p)))) fn))))))

(defun lisp-mask (&key (nreg 0) env newfp (nvals 1) (cf 0) tail)
  (logior (ash 1 +lisp-call-bit+) (ash nreg 4) nvals (ash cf 8)
          (if tail (ash 1 6) 0) (if newfp (ash 1 7) 0) (if env (ash 1 12) 0)))

(defun lisp-mask-tail-p (mask) (and (lisp-mask-p mask) (logbitp 6 mask)))

(defun lisp-mask-unboxed-p (mask)
  "An unboxed call (`call lisp unboxed`, qbcl #41): its callee returns by SBCL's
KNOWN-RETURN (leave; ret), CF and RCX left as they were, so nothing after the
call reads them -- no `cmovc %rbx, %rsp` (run190: a set CF moved RSP to RBX)."
  (and (lisp-mask-p mask) (not (logbitp 6 mask)) (logbitp 2 mask)))

(defun lisp-mask-nlx-p (mask) (and (lisp-mask-p mask) (logbitp +lisp-nlx-bit+ mask)))

(defun lisp-mask-mvrecv-p (mask) (and (lisp-mask-p mask) (logbitp +lisp-mvrecv-bit+ mask)))

(defun lisp-mask-asmjmp-p (mask) (and (lisp-mask-p mask) (logbitp +lisp-asmjmp-bit+ mask)))

(defun asmjmp-mask (regs disp)
  "Return mask for a `lispretasm DISP` block reading the GPRs REGS."
  (logior (ash 1 +lisp-call-bit+) (ash 1 +lisp-asmjmp-bit+)
          (ash (reduce (lambda (m r) (logior m (ash 1 r))) regs :initial-value 0) 16)
          (ash (ldb (byte 32 0) disp) 32)))

(defun asmjmp-regs (mask)
  (loop for r from 1 to 16 when (logbitp (+ 16 r) mask) collect r))

(defun asmjmp-disp (mask)
  (let ((d (ldb (byte 32 32) mask))) (if (logbitp 31 d) (- d (ash 1 32)) d)))

(defun nlx-entry-call-p (i)
  "Is I the pseudo-call that opens a jump-in entry (it emits no code)?"
  (and (eq (ins-op i) :call) (call-ref-p (ins-arg1 i))
       (lisp-mask-nlx-p (call-ref-val (ins-arg1 i)))))

(defun lisp-mask-cf (mask) (logand (ash mask -8) 3))

(defun lisp-call-ins-p (i)
  "Is I a lowered Lisp call: a `call` whose RCall mask has the Lisp bit?  (A
jump-in entry's pseudo-call has it too; the emitters return early for that one,
nlx-entry-call-p.)"
  (and (eq (ins-op i) :call) (call-ref-p (ins-arg1 i))
       (lisp-mask-p (call-ref-val (ins-arg1 i)))))

;;; An SBCL assembly-routine call (qbcl #23, generic arithmetic): a plain
;;; `call *DISP(%r12)` through the routine's NIL-relative indirection cell, as
;;; SBCL's VOPs do (assembly/x86-64/support.lisp invoke-asm-routine).  Unlike a
;;; Lisp call it leaves rbp alone and sets no RCX: the routine runs on the
;;; caller's frame and builds its own if it calls Lisp.  The arguments are in
;;; the Lisp argument registers (:lisp-reg 0/1 = RDI/RSI); the result comes
;;; back in RDI, or, for a routine that answers in the flags (:conditional),
;;; is turned into 0/1 in RAX by a setcc right after the call.  The routine may
;;; call Lisp, so the call clobbers every register, like any call here.
;;;   bit 15      (call) assembly-routine call; bit 13 stays clear
;;;   bits 4-5    number of register arguments (RDI, RSI)
;;;   bits 16-20  0: result in RDI; else the x86 condition code + 1 for setcc
;;;   bit 21      (qbcl #37 D1) RSI is a second result: the routine returns
;;;               two values, RDI and RSI (SBCL's %DATA-VECTOR-AND-INDEX and
;;;               friends, assembly/x86-64/array.lisp).  The op that makes the
;;;               call is followed by `%w =l asmval %v, 1` (%v its first
;;;               result), which reads RSI right after the call (amd64-isel).
;;;   bit 22      (qbcl #37 D4/D10/D18) the registers are named: bits 24-40
;;;               the argument registers (bit 24+r for register number r, as
;;;               asmjmp-mask's set), bits 44-48 the result register (0: no
;;;               result).  Bits 4-5 and 16-21 are 0.  For SBCL's routines that
;;;               take their arguments in registers other than RDI/RSI (THROW:
;;;               RDI RBX RCX; VECTOR-FILL/T: RDI RAX RSI RCX; ALLOC-TLS-INDEX:
;;;               RAX, the index back in RAX).
;;;   arg0        the NIL-relative displacement, a constant: an integer, or
;;;               `abs $name` when it is fixed at load time (qbcl fasl step 3)
(defconstant +lisp-asmcall-bit+ 15)
(defconstant +asmcall-rsi-bit+ 21)
(defconstant +asmcall-regs-bit+ 22)

(defun asmcall-mask (nargs &optional cc rsi)
  (when (and cc rsi) (error "qbe amd64_sbcl: an assembly-routine call answering in the flags has no second result"))
  (logior (ash 1 +lisp-asmcall-bit+) (ash nargs 4)
          (if cc (ash (1+ cc) 16) 0)
          (if rsi (ash 1 +asmcall-rsi-bit+) 0)))

(defun asmcall-regs-mask (argregs result)
  "Mask for an assembly-routine call with its arguments in the registers
ARGREGS (amd64_sbcl register numbers) and its result in RESULT (or NIL)."
  (dolist (r (if result (cons result argregs) argregs))
    (unless (<= 1 r 16) (error "qbe amd64_sbcl: assembly-routine register ~s is not a GPR" r)))
  (logior (ash 1 +lisp-asmcall-bit+) (ash 1 +asmcall-regs-bit+)
          (ash (reduce (lambda (m r) (logior m (ash 1 r))) argregs :initial-value 0) 24)
          (ash (or result 0) 44)))

(defun asmcall-mask-p (mask) (logbitp +lisp-asmcall-bit+ mask))

(defun asmcall-regs-p (mask)
  "Does the assembly-routine call with MASK name its registers (bit 22)?"
  (and (asmcall-mask-p mask) (logbitp +asmcall-regs-bit+ mask)))

(defun asmcall-arg-regs (mask)
  (loop for r from 1 to 16 when (logbitp (+ 24 r) mask) collect r))

(defun asmcall-result-reg (mask)
  (let ((r (ldb (byte 5 44) mask))) (if (zerop r) nil r)))

(defun asmcall-rsi-p (mask)
  "Does the assembly-routine call with MASK return a second result in RSI?"
  (and (asmcall-mask-p mask) (logbitp +asmcall-rsi-bit+ mask)))

(defun asmcall-cc (mask)
  "The x86 condition code (0-15) the call's setcc reads, or NIL for a value in RDI."
  (let ((c (ldb (byte 5 16) mask))) (if (zerop c) nil (1- c))))

(defun asmcall-p (i)
  (and (eq (ins-op i) :call) (call-ref-p (ins-arg1 i))
       (asmcall-mask-p (call-ref-val (ins-arg1 i)))))

(defun sbcl-retregs (mask)
  "amd64_sbcl retregs.  A Lisp call may set all of RDI/RSI/RDX (values) and RCX
(count); a Lisp return sets RCX and the value registers its mask names."
  (cond
    ((asmcall-regs-p mask)
     (let ((r (asmcall-result-reg mask))) (if r (values (list r) 1 0) (values nil 0 0))))
    ((asmcall-mask-p mask)
     (cond ((asmcall-cc mask) (values (list +rax+) 1 0))
           ((asmcall-rsi-p mask) (values (list +rdi+ +rsi+) 2 0))
           (t (values (list +rdi+) 1 0))))
    ;; a return through an assembly routine: what `lispsetreg` loaded
    ((lisp-mask-asmjmp-p mask) (let ((r (asmjmp-regs mask))) (values r (length r) 0)))
    ;; a jump-in entry's pseudo-call defines what the unwinder passes
    ;; (*lisp-nlx-entry-regs*); the copies after it read them (`nlxstart`,
    ;; `nlxcount`), or a dummy copy does -- spill and rega key a call's
    ;; clobbers off the copy after it
    ((lisp-mask-nlx-p mask) (values (copy-list *lisp-nlx-entry-regs*)
                                    (length *lisp-nlx-entry-regs*) 0))
    ;; a tail call's "return": what is live at the jump is the callee's
    ;; arguments -- liveness, spill and rega read a ret's live-out from here
    ((lisp-mask-tail-p mask) (sbcl-argregs mask))
    ;; a `lisp unboxed function`'s return (cf 3): the registers it names
    ((and (lisp-mask-p mask) (= (lisp-mask-cf mask) 3))
     (let* ((regs (lisp-mask-fixed-regs mask)) (nf (count-if (lambda (r) (>= r +xmm0+)) regs)))
       (values regs (- (length regs) nf) nf)))
    ;; an unboxed call defines the fixed-call registers its values come in
    ((and (lisp-mask-p mask) (logbitp +lisp-unboxed-bit+ mask) (not (lisp-mask-tail-p mask)))
     (let ((g (coerce *lisp-fixed-gprs* 'list))
           (f (loop for i below +lisp-fixed-nfprs+ collect (+ +xmm0+ i))))
       (values (append g f) (length g) (length f))))
    ((lisp-mask-p mask)
     (let ((regs (list +rcx+))
           (n (if (logbitp 7 mask) 3 (logand mask 3))))
       (dotimes (j n) (push (aref *lisp-arg-regs* j) regs))
       ;; an unknown-values call also hands back the start of the values
       (when (logbitp +lisp-mvrecv-bit+ mask) (push (first *lisp-mv-regs*) regs))
       (values regs (length regs) 0)))
    (t (amd64-retregs mask))))

(defun sbcl-argregs (mask)
  (cond
    ((asmcall-regs-p mask)
     (let ((regs (asmcall-arg-regs mask))) (values regs (length regs) 0)))
    ((asmcall-mask-p mask)
     (let ((regs (subseq (list +rdi+ +rsi+) 0 (logand (ash mask -4) 3))))
       (values regs (length regs) 0)))
    ((lisp-mask-nlx-p mask) (values nil 0 0))   ; reads no register at all
    ((lisp-mask-p mask)
      (let ((regs (cond ((logbitp +lisp-fixed-bit+ mask) (lisp-mask-fixed-regs mask))
                        ((logbitp +lisp-unboxed-bit+ mask) '())
                        (t (list +rcx+)))))
        (dotimes (j (logand (ash mask -4) 3)) (push (aref *lisp-arg-regs* j) regs))
        (when (or (logbitp 7 mask) (logbitp 6 mask))   ; newFP, or the tail target
          (push +lisp-newfp-reg+ regs))
        (when (logbitp 12 mask) (push +rax+ regs))
        ;; (a fixed-args call's float arguments: XMM registers, counted apart)
        (let ((nf (count-if (lambda (r) (>= r +xmm0+)) regs)))
          (values regs (- (length regs) nf) nf))))
    (t (amd64-argregs mask))))

;;; Registers.  Every allocatable register is caller-save, for C calls too:
;;; then the values live across ANY call sit in the frame, where SBCL's
;;; conservative stack scan sees them even if the C callee triggers a GC.
;;; SysV order first so amd64-argregs (which indexes *sysv-rsave*) still holds.
(defparameter *sbcl-rsave*
  (coerce (append (list +rdi+ +rsi+ +rdx+ +rcx+ +r8+ +r9+ +r10+ +r11+ +rax+
                        +rbx+ +r14+ +r15+)
                  (loop for i below +amd64-nfpr+ collect (+ +xmm0+ i)))
          'vector))
(defparameter *sbcl-nrsave* (vector 12 +amd64-nfpr+))
(defparameter *sbcl-rsave-mask*
  (reduce (lambda (m id) (logior m (ash 1 id))) *sbcl-rsave* :initial-value 0))
;;; A SysV-convention function compiled for amd64_sbcl (e.g. a C callback) must
;;; still preserve these for its C caller; R12/R13 are never touched at all.
(defparameter *sbcl-rclob* (vector +rbx+ +r14+ +r15+))
(defparameter *sbcl-rglob*
  (logior *amd64-rglob* (ash 1 +r12+) (ash 1 +r13+)))

;;; lisp-target-p (target.lisp) and lisp-fn-p (ir.lisp) are defined with the
;;; target and the function: target-independent passes read them too.

(defun lisp-argarea (fn)
  "Bytes between a Lisp function's rbp and its locals: slot 2 ([rbp-8], kept
free as in SBCL) plus the incoming stack arguments.  With `framearea K N`
(qbcl #33): slot 2, K words of stack arguments, then the N words of the frame
area, at rbp-8(1+K+N) up to rbp-8(2+K) whatever the function's own locals.
Functions that tail-call each other with the same K and N (a tail call keeps
rbp) see the same area; K must cover every stack argument coming in or sent
out by a tail call (they are stored at [rbp-16-8j]), or they would land in it."
  (let ((k (fn-lispframek fn)))
    (cond ((null k) (* 8 (+ 1 (fn-lispstk fn))))
          ((> (fn-lispstk fn) k)
           (error "qbe amd64_sbcl: ~a: ~d stack arguments, more than framearea's ~d"
                  (fn-name fn) (fn-lispstk fn) k))
          (t (* 8 (+ 1 k (fn-lispframen fn)))))))

(defun lisp-unsupported (what)
  (error "qbe amd64_sbcl: unsupported ~a (see qbcl #14/#16/#17)" what))

;;; ----------------------------------------------------------- abi lowering
;;; Same backward-emission discipline as amd64-abi.lisp: `emit` pushes, so
;;; each function below emits in REVERSE program order.

(defun lisp-stack-arg-slot (j)
  "Slot ref of incoming stack argument J (argument 3+J): [rbp-16-8j].
Negative slot numbers are the incoming-argument slots; be-slot maps them
below rbp for a Lisp function instead of above it."
  (make-slot-ref (- (+ 4 (* 2 j)))))

(defun sel-par-lisp-fixed (fn pars argcs mores)
  "A `lisp fixed function`'s parameters (qbcl #41, SBCL's FIXED-ARGS entry):
by class in the fixed-call registers (words and descriptors *lisp-fixed-gprs*,
floats XMM0..), the words past them on the stack, no count, no env, no &more."
  (when (or argcs mores) (lisp-unsupported "lispargc / moreargs in a lisp fixed function"))
  (let ((vals (mapcar (lambda (i)
                        (unless (and (eq (ins-op i) :par) (member (ins-cls i) '(:l :d :s)))
                          (lisp-unsupported (format nil "lisp fixed function parameter ~a ~a" (ins-op i) (ins-cls i))))
                        (cons (ins-cls i) (ins-to i)))
                      pars)))
    (let ((regs (lisp-fixed-arg-regs fn vals)))
      (loop for (cls . to) in vals for r in regs
            do (if (consp r)
                   (emit :load :l to (lisp-stack-arg-slot (second r)) nil)
                   (emit :copy cls to (rg r) nil)))
      (setf (fn-lispstk fn) (lisp-fixed-nstk regs) (fn-lispmore fn) nil
            (fn-lispfixed fn) (coerce regs 'vector))
      (let ((h (fn-argholds fn)))
        (when (and h (> (car h) (length regs)))
          (error "qbe amd64_sbcl: holdargs ~d, but ~a has ~d parameters" (car h) (fn-name fn) (length regs)))
        (when (and h (cdr h)) (lisp-unsupported "holdargs count in a lisp fixed function")))
      (setf (fn-reg fn) (reduce (lambda (m r) (logior m (ash 1 r))) (remove-if #'consp regs) :initial-value 0))
      0)))

(defun sel-par-lisp (fn pars argcs &optional mores)
  "Lower a Lisp function's parameters: RDI/RSI/RDX, then stack slots; env = RAX.
ARGCS are the function's `lispargc` instructions: copies out of RCX.  MORES are
its `moreargs N` instructions (qbcl #17): copies out of *lisp-more-ctx-reg*,
which the prologue sets (be-lisp-more-prologue); the incoming argument area
then covers all N fixed arguments, so the prologue only ever moves arguments
down."
  (when (fn-lispfixed fn)
    (return-from sel-par-lisp (sel-par-lisp-fixed fn pars argcs mores)))
  (let ((nreg 0) (nstk 0) (env nil) (nmore nil))
    (dolist (i mores)
      (let ((k (ins-arg0 i)))
        (unless (and (con-p k) (eq (con-kind k) :bits) (<= 0 (con-value k) 1000000))
          (lisp-unsupported "moreargs without a constant count"))
        (when (and nmore (/= nmore (con-value k)))
          (lisp-unsupported "two moreargs with different counts"))
        (setf nmore (con-value k))))
    (dolist (i pars)
      (case (ins-op i)
        (:par
         (unless (eq (ins-cls i) :l) (lisp-unsupported "non-l Lisp parameter"))
         (if (< nreg +lisp-nregargs+)
             (progn (emit :copy :l (ins-to i) (rg (aref *lisp-arg-regs* nreg)) nil)
                    (incf nreg))
             (progn (emit :load :l (ins-to i) (lisp-stack-arg-slot nstk) nil)
                    (incf nstk))))
        (:pare (setf env (ins-to i)))
        (t (lisp-unsupported (format nil "parameter op ~a" (ins-op i))))))
    (when env (emit :copy :l env (rg +rax+) nil))
    (dolist (i argcs) (emit :copy :l (ins-to i) (rg +rcx+) nil))
    (dolist (i mores) (emit :copy :l (ins-to i) (rg *lisp-more-ctx-reg*) nil))
    (setf (fn-lispstk fn) (if nmore (max nstk (- nmore +lisp-nregargs+)) nstk)
          (fn-lispmore fn) nmore)
    ;; not upstream (qbcl #11, backend.lisp argholds-plan): `holdargs N`
    ;; names parameters the function has
    (let ((h (fn-argholds fn)))
      (when (and h (> (car h) (+ nreg nstk)))
        (error "qbe amd64_sbcl: holdargs ~d, but ~a has ~d parameters" (car h) (fn-name fn) (+ nreg nstk))))
    ;; fn-reg = the registers live on entry, i.e. the ones read above (and
    ;; the count's, which `holdargs N count` reads: backend.lisp)
    (setf (fn-reg fn)
          (let ((m (logior (if env (ash 1 +rax+) 0)
                           (if (or argcs (cdr (fn-argholds fn))) (ash 1 +rcx+) 0)
                           (if mores (ash 1 *lisp-more-ctx-reg*) 0))))
            (dotimes (j nreg m) (setf m (logior m (ash 1 (aref *lisp-arg-regs* j)))))))
    0))

(defun lisp-arg-passing-location (fn key)
  "Not upstream (qbcl #11; target.lisp arg-holds, backend.lisp argholds-plan):
where a `lisp` function's value KEY arrives -- parameter KEY's register
(RDI/RSI/RDX) or incoming stack slot ([rbp-16-8j] for parameter 3+j), or for
:count the argument count's register (RCX)."
  (cond ((and (vectorp (fn-lispfixed fn)) (integerp key))   ; qbcl #41: a fixed-args entry
         (let ((p (aref (fn-lispfixed fn) key)))
           (if (consp p) (lisp-stack-arg-slot (second p)) (rg p))))
        ((eq key :count) (rg +rcx+))
        ((< key +lisp-nregargs+) (rg (aref *lisp-arg-regs* key)))
        (t (lisp-stack-arg-slot (- key +lisp-nregargs+)))))

(defun sel-ret-lisp-unboxed (b fn setvals setcount setregs retasm)
  "The return of a `lisp unboxed function` (qbcl #41, SBCL's KNOWN-RETURN of
an UNBOXED-RETURN function): the `ret` value in the first fixed-call register
of its class, `lispsetval N, %v` in the N-th of %v's class; no count, CF
untouched (the mask's cf 3: the epilogue is leave; ret)."
  (declare (ignore fn))
  (when (or setcount setregs retasm)
    (lisp-unsupported "lispsetcount / lispsetreg / lispretasm in a lisp unboxed function"))
  (let* ((j (blk-jmp-type b))
         (cls (case j (:retl :l) (:retd :d) (:rets :s) (:ret0 nil)
                (t (lisp-unsupported (format nil "Lisp unboxed return ~a" j)))))
         (moves (append (when cls (list (cons (lisp-fixed-reg cls 0) (blk-jmp-arg b))))
                        (loop for (n . v) in setvals
                              collect (cons (lisp-fixed-reg (if (tmp-p v) (tmp-cls v) :l) n) v))))
         (regs (mapcar #'car moves)))
    (unless (= (length regs) (length (remove-duplicates regs)))
      (lisp-unsupported "two unboxed return values in one register"))
    (setf (blk-jmp-type b) :ret0)
    (loop for (r . v) in moves
          do (emit :copy (if (>= r +xmm0+) (if (and (tmp-p v) (eq (tmp-cls v) :s)) :s :d) :l) (rg r) v nil))
    (setf (blk-jmp-arg b)
          (make-call-ref (logior (lisp-mask :nvals 0 :cf 3)
                                 (reduce (lambda (m r) (logior m (ash 1 (+ 15 r)))) regs :initial-value 0))))))

(defun sel-ret-lisp (b fn setvals setcount &optional setregs retasm)
  "Lower a Lisp function's return.  RDI = the `ret` value, RSI/RDX = values 1/2
from `lispsetval`, RCX = the `lispsetcount` value (a fixnum), or fixnum 1 when
there is none.  CF is set statically from the count, which must be a constant
for 0..3 values (the epilogue's CF-from-RCX form is no longer produced).  Values 3 and up go through SBCL's
return-multiple routine: the IL ends the block with `lispretasm DISP` and loads
the routine's registers with `lispsetreg` (qbcl #14); the epilogue is then a
jump to the routine, which takes the frame down itself."
  (let ((j (blk-jmp-type b)))
    (when (and (isret-jmp j) (fn-lispunboxed fn))
      (return-from sel-ret-lisp (sel-ret-lisp-unboxed b fn setvals setcount setregs retasm)))
    (when (and (isret-jmp j) (some (lambda (sv) (not (member (car sv) '(1 2)))) setvals))
      (lisp-unsupported "lispsetval index other than 1 or 2"))
    (when (isret-jmp j)
      (when retasm
        (unless (eq j :ret0) (lisp-unsupported "lispretasm with a returned value"))
        (when (or setvals setcount) (lisp-unsupported "lispretasm with lispsetval/lispsetcount"))
        (dolist (sr setregs)
          (emit :copy :l (rg (car sr)) (cdr sr) nil))
        ;; an `abs` displacement rides beside the mask, whose field is 0
        (setf (blk-jmp-arg b)
              (cond ((keywordp retasm)
                     (let ((it (find retasm *inline-terminators* :key #'second)))
                       (unless (equal (sort (mapcar #'car setregs) #'<) (sort (copy-list (third it)) #'<))
                         (lisp-unsupported (format nil "lispretasm $~a needs lispsetreg of ~s only" (first it) (third it))))
                       (make-call-ref (asmjmp-mask (mapcar #'car setregs) 0) retasm)))
                    ((abscon-p retasm)
                     (make-call-ref (asmjmp-mask (mapcar #'car setregs) 0) retasm))
                    (t (make-call-ref (asmjmp-mask (mapcar #'car setregs) retasm)))))
        (return-from sel-ret-lisp))
      (when setregs (lisp-unsupported "lispsetreg without lispretasm"))
      (unless (or (eq j :retl) (and (eq j :ret0) setcount))
        (lisp-unsupported (format nil "Lisp return ~a" j)))
      (when (and setvals (null setcount))
        (lisp-unsupported "lispsetval without lispsetcount"))
      ;; The count must be a constant fixnum for 0..3 values.  This return
      ;; leaves rsp at the frame's top (RBX), so values 4 and up would be
      ;; below rsp, where a signal frame or the GC's scan (it starts at rsp)
      ;; does not keep them: those go through `lispretasm` (return-multiple),
      ;; which reads them before it moves rsp.  A run-time count could be
      ;; any size, so it is refused (qbcl #17, the rsp audit).
      (when (and setcount
                 (not (and (con-p setcount) (eq (con-kind setcount) :bits)
                           (member (con-value setcount) '(0 2 4 6)))))
        (lisp-unsupported "lispsetcount other than a constant for 0..3 values (more go through lispretasm)"))
      (let* ((r0 (blk-jmp-arg b))
             (nvals (1+ (reduce #'max setvals :key #'car :initial-value 0)))
             (cf (cond ((null setcount) 0)
                       ((= (con-value setcount) 2) 0)
                       (t 1))))
        (setf (blk-jmp-type b) :ret0)
        (emit :copy :l (rg +rcx+) (or setcount (getcon 2 fn)) nil)
        (dolist (sv setvals)
          (emit :copy :l (rg (aref *lisp-arg-regs* (car sv))) (cdr sv) nil))
        (when (eq j :retl) (emit :copy :l (rg +rdi+) r0 nil))
        (setf (blk-jmp-arg b) (make-call-ref (lisp-mask :nvals nvals :cf cf)))))))

(defun sel-lispres (i)
  "`%v =l lispval %call, N` / `%n =l lispcount %call` / `%s =l lispmvstart
%call`, already moved next to their call by lisp-prepare-block: copies out of
RSI/RDX / RCX / RBX (*lisp-mv-regs*).  A lispval of an unboxed call (made
:lispfixval there): the N-th fixed-call register of its class."
  (when (eq (ins-op i) :lispfixval)
    (let ((n (and (con-p (ins-arg1 i)) (con-value (ins-arg1 i)))))
      (unless (integerp n) (lisp-unsupported "lispval without a constant index"))
      (return-from sel-lispres
        (emit :copy (ins-cls i) (ins-to i) (rg (lisp-fixed-reg (ins-cls i) n)) nil))))
  (emit :copy :l (ins-to i)
        (rg (case (ins-op i)
              (:lispcount +rcx+)
              (:lispmvstart (first *lisp-mv-regs*))
              (t (let ((n (and (con-p (ins-arg1 i)) (con-value (ins-arg1 i)))))
                   (unless (member n '(1 2))
                     (lisp-unsupported "lispval index other than 1 or 2"))
                   (aref *lisp-arg-regs* n)))))
        nil))

(defun lisp-setreg-p (r) (and (<= 1 r 16) (/= r +rsp+) (/= r +rbp+) (not (logbitp r *sbcl-rglob*))))
(defun lisp-retasm-arg (c)
  "What `lispretasm C` jumps to: an integer, or `abs $name` (the routine's cell
is known only at load time, qbcl fasl step 3), a displacement from NIL.  Not
upstream (qbcl #41, decision 295): `lispretasm $__qbe_retmv` is SBCL's
return-multiple done here, inline (*retmv-bytes*), no routine."
  (cond ((and (con-p c) (eq (con-kind c) :addr) (inline-terminator (con-symname c)))
         (first (inline-terminator (con-symname c))))
        ((abscon-p c) c)
        ((and (con-p c) (eq (con-kind c) :bits)) (con-value c))
        (t (lisp-unsupported "lispretasm without a constant displacement"))))

(defun lisp-prepare-block (vec lispfn &optional (setreg-p #'lisp-setreg-p) (retasm-arg #'lisp-retasm-arg))
  "Before abi1 walks a block: move each `lispval`/`lispcount`/`lispmvstart` to
just after the call whose result it names (it depends only on that call, so
moving it earlier is safe, and its registers are only valid right there), and
pull out the `lispsetval`/`lispsetcount`/`lispsetreg`/`lispretasm` that feed
the block's return.  A call named by a `lispmvstart` receives unknown values:
its mark becomes :lisp-mv (qbcl #14).
Returns (values vec setvals setcount setregs retasm); setvals is
((index . value) ...), setregs ((register . value) ...)."
  (let ((out '()) (pending '()) (setvals '()) (setcount nil) (setregs '()) (retasm nil))
    (loop for i across vec do
      (case (ins-op i)
        ((:lispval :lispcount :lispmvstart) (push i pending))
        (:lispsetval
         (let ((n (and (con-p (ins-arg0 i)) (con-value (ins-arg0 i)))))
           ;; 1 or 2 (RSI / RDX) for a standard return; a `lisp unboxed`
           ;; function's index within its class (sel-ret-lisp checks)
           (unless (and (integerp n) (<= 0 n 15)) (lisp-unsupported "lispsetval index out of range"))
           (push (cons n (ins-arg1 i)) setvals)))
        (:lispsetcount (setf setcount (ins-arg0 i)))
        (:lispsetreg
         (let ((r (and (con-p (ins-arg0 i)) (con-value (ins-arg0 i)))))
           (unless (and (integerp r) (funcall setreg-p r))
             (lisp-unsupported (format nil "lispsetreg register ~s" r)))
           (push (cons r (ins-arg1 i)) setregs)))
        (:lispretasm (setf retasm (funcall retasm-arg (ins-arg0 i))))
        (t (push i out))))
    (when (and (not lispfn) (or setvals setcount setregs retasm))
      (lisp-unsupported "lispsetval/lispsetcount/lispsetreg/lispretasm outside a lisp function"))
    (setf out (nreverse out))
    (dolist (p pending)                 ; insert right after the defining call
      (let ((pos (position-if (lambda (c) (and (eq (ins-op c) :call)
                                               (member (ins-arg1 c) '(:lisp :lisp-mv :lisp-push :lisp-push-mv :lisp-unboxed
                                                                      :lisp-fixed :lisp-fixed-mv :lisp-fixed-unboxed))
                                               (ins-to c) (eq (ins-to c) (ins-arg0 p))))
                              out)))
        (unless pos (lisp-unsupported "lispval/lispcount/lispmvstart not naming a Lisp call in its block"))
        (when (member (ins-arg1 (nth pos out)) '(:lisp-unboxed :lisp-fixed-unboxed))
          (unless (eq (ins-op p) :lispval)
            (lisp-unsupported "lispcount/lispmvstart of an unboxed call"))
          (setf (ins-op p) :lispfixval))
        (when (eq (ins-op p) :lispmvstart)
          (let ((c (nth pos out)))
            ;; qbcl #41: a fixed-args call receives unknown values the same
            ;; way (its arguments differ, not its return): :lisp-fixed-mv
            (setf (ins-arg1 c) (case (ins-arg1 c)
                                 ((:lisp-push :lisp-push-mv) :lisp-push-mv)
                                 ((:lisp-fixed :lisp-fixed-mv) :lisp-fixed-mv)
                                 (t :lisp-mv)))))
        (setf out (append (subseq out 0 (1+ pos)) (list p) (subseq out (1+ pos))))))
    (values (coerce out 'vector) setvals setcount (nreverse setregs) retasm)))

(defun lisp-fixed-args (args)
  "The (cls . value) of a fixed-args call's `arg` ops; no env, no other op."
  (mapcar (lambda (i)
            (unless (and (eq (ins-op i) :arg) (member (ins-cls i) '(:l :d :s)))
              (lisp-unsupported (format nil "fixed-args call argument ~a ~a" (ins-op i) (ins-cls i))))
            (cons (ins-cls i) (ins-arg0 i)))
          args))

(defun sel-call-lisp-fixed (fn args call)
  "A fixed-args Lisp call (`call lisp fixed [unboxed]`, qbcl #41): as
sel-call-lisp, with the arguments by class in the fixed-call registers, the
words past them on the stack, and no count.  Its results: the standard ones (cmovc after it),
or, unboxed, the fixed-call registers (lispval :lispfixval)."
  (let* ((vals (lisp-fixed-args args))
         (regs (lisp-fixed-arg-regs fn vals))
         (unboxed (eq (ins-arg1 call) :lisp-fixed-unboxed))
         (x (* 8 (+ 3 (lisp-fixed-nstk regs)))) (nf (newtmp "abi" :l fn)))
    (when (and (ins-to call) (not unboxed) (not (eq (ins-cls call) :l)))
      (lisp-unsupported "non-l Lisp call result"))
    (if unboxed
        (emit :copy (if (ins-to call) (ins-cls call) :l) (ins-to call)
              (rg (lisp-fixed-reg (if (ins-to call) (ins-cls call) :l) 0)) nil)
        (emit :copy :l (ins-to call) (rg +rdi+) nil))
    (emit :call :l nil (ins-arg0 call)
          (make-call-ref (logior (lisp-mask :nreg 0 :newfp t)
                                 (lisp-fixed-args-mask (remove-if #'consp regs))
                                 (if (eq (ins-arg1 call) :lisp-fixed-mv) (ash 1 +lisp-mvrecv-bit+) 0)
                                 (if unboxed (ash 1 +lisp-unboxed-bit+) 0))))
    (setf (ins-ctx (first *emitted*)) (ins-ctx call))
    (let ((stores (emit-lisp-fixed-args vals regs nf)))
      (emit :copy :l (rg +lisp-newfp-reg+) nf nil)
      (funcall stores fn))
    (emit :storel :w nil (rg +rbp+) nf)
    ;; newFP straight from rsp, as sel-call-lisp (qbcl #41, worklog 284)
    (emit :add :l nf (rg +rsp+) (getcon (- x 16) fn))
    (emit :salloc :l nil (getcon x fn) nil)))

(defun sel-call-lisp (fn args call)
  "Lower a Lisp call.  Program order of what is emitted:
     %r  = salloc 8*(3+nstk)        ; room for RA, old fp, slot 2, stack args
     %nf = add %r, 8*(3+nstk)-16    ; newFP = RSP-before-the-call - 16
     storel rbp, %nf                ; [newFP] = our frame pointer
     storel argJ, %nf-16-8j         ; stack arguments, in the callee's frame
     r11 = %nf ; rdi/rsi/rdx = args ; rcx = 2n ; rax = env
     call                           ; emit: movq %r11, %rbp before callq
     %to = copy rdi"
  (when (member (ins-arg1 call) '(:lisp-fixed :lisp-fixed-mv :lisp-fixed-unboxed))
    (return-from sel-call-lisp (sel-call-lisp-fixed fn args call)))
  (let ((vals '()) (env nil) (count nil))
    (dolist (i args)
      (case (ins-op i)
        (:arg (unless (eq (ins-cls i) :l) (lisp-unsupported "non-l Lisp argument"))
              (push (ins-arg0 i) vals))
        (:arge (setf env (ins-arg0 i)))
        (t (lisp-unsupported (format nil "argument op ~a" (ins-op i))))))
    ;; `counted` (qbcl #25, C's call_into_lisp): RCX gets the last value; the
    ;; registers of arguments the callee is not told of hold what the IL says
    (when (eq (ins-arg1 call) :lisp-counted)
      (setf count (pop vals))
      (unless (and count (<= (length vals) +lisp-nregargs+))
        (lisp-unsupported "call lisp counted takes register arguments and the count")))
    (setf vals (coerce (nreverse vals) 'vector))
    (let ((unboxed (eq (ins-arg1 call) :lisp-unboxed)))
    (when (and (ins-to call) (not (eq (ins-cls call) :l)) (not unboxed))
      (lisp-unsupported "non-l Lisp call result"))
    (let* ((n (length vals)) (nreg (min n +lisp-nregargs+))
           (nstk (- n nreg)) (x (* 8 (+ 3 nstk)))
           (nf (newtmp "abi" :l fn)))
      ;; like sysv.c, always emit the copy out of the return register (to R if
      ;; the result is unused): rega's dopm keys off the copy after a call.
      ;; An unboxed call's value: the first fixed-call register of its class
      (if unboxed
          (emit :copy (if (ins-to call) (ins-cls call) :l) (ins-to call)
                (rg (lisp-fixed-reg (if (ins-to call) (ins-cls call) :l) 0)) nil)
          (emit :copy :l (ins-to call) (rg +rdi+) nil))
      (emit :call :l nil (ins-arg0 call)
            (make-call-ref (logior (lisp-mask :nreg nreg :env env :newfp t)
                                   (if (eq (ins-arg1 call) :lisp-mv)
                                       (ash 1 +lisp-mvrecv-bit+) 0)
                                   (if unboxed (ash 1 +lisp-unboxed-bit+) 0))))
      ;; the call's context mark (qbcl #11 S2) goes on the machine call
      (setf (ins-ctx (first *emitted*)) (ins-ctx call))
      (when env (emit :copy :l (rg +rax+) env nil))
      ;; no argument count for an unboxed call (SBCL's NO-VERIFY-ARG-COUNT,
      ;; which UNBOXED-RETURN implies: the callee does not read RCX)
      (unless unboxed (emit :copy :l (rg +rcx+) (or count (getcon (* 2 n) fn)) nil))
      (loop for j from (1- nreg) downto 0
            do (emit :copy :l (rg (aref *lisp-arg-regs* j)) (aref vals j) nil))
      (emit :copy :l (rg +lisp-newfp-reg+) nf nil)
      (loop for j from (1- nstk) downto 0
            do (let ((a (newtmp "abi" :l fn)))
                 (emit :storel :w nil (aref vals (+ nreg j)) a)
                 (emit :add :l a nf (getcon (- (+ 16 (* 8 j))) fn))))
      ;; store rbp itself: a `copy` FROM a register would be taken by rega for
      ;; part of a parallel move, which rbp (rglob) must never join
      (emit :storel :w nil (rg +rbp+) nf)
      ;; not upstream (qbcl #41, worklog 284): newFP straight from rsp
      ;; (`lea x-16(%rsp)`) after a result-less salloc, in place of a copy of
      ;; rsp out of the salloc and an add: 4 instructions for the frame, not 6
      (emit :add :l nf (rg +rsp+) (getcon (- x 16) fn))
      (emit :salloc :l nil (getcon x fn) nil)))))

;;; `%r =l call lisp pushed F(env E, l START)` (qbcl #31, SBCL's CALL-VARIABLE,
;;; x86-64/call.lisp define-full-call with VARIABLE): the arguments are the
;;; values the caller already pushed below START, value i at [START-8(i+1)],
;;; and rsp sits right below the last one (PUSH-VALUES' layout, as for
;;; `lispmvstart`).  Their count is known only at run time, (START - rsp) / 8.
;;; As stock does, they become the callee's frame where they are: newFP =
;;; START-16, so values 3.. are already the stack arguments at [newFP-16-8j],
;;; and the slots of values 0-2 become the return address, the saved rbp and
;;; slot 2 once those three are loaded into RDI/RSI/RDX.  The callee's `leave;
;;; ret` leaves rsp at START: the call pops the values.
;;;
;;; GC (every live Lisp value at or above rsp, SBCL's conservative stack
;;; scan): rsp only moves down here, by 24, below the values, which therefore
;;; stay above it until the call; values 0-2 are read before the store of rbp
;;; overwrites value 1's slot, and live on in registers.  When fewer than 3
;;; values were pushed, the loads read below rsp; those registers are then
;;; not arguments (RCX says so) and hold no live value.
(defun sel-call-lisp-pushed (fn args call)
  "Lower `call lisp pushed`.  Program order of what is emitted (stock's order):
     %sp = getsp ; %d = sub START, %sp ; %n = shr %d, 2   ; RCX: fixnum count
     %aJ = load START-8(J+1), J = 0..2                    ; RDI/RSI/RDX
     %nf = add START, -16                                 ; newFP
     salloc 24                                            ; at least 3 slots
     storel rbp, %nf
     r11 = %nf ; rdi/rsi/rdx = %a0-2 ; rcx = %n ; rax = env
     call ; %to = copy rdi"
  (let ((vals '()) (env nil))
    (dolist (i args)
      (case (ins-op i)
        (:arg (unless (eq (ins-cls i) :l) (lisp-unsupported "non-l Lisp argument"))
              (push (ins-arg0 i) vals))
        (:arge (setf env (ins-arg0 i)))
        (t (lisp-unsupported (format nil "argument op ~a" (ins-op i))))))
    (unless (= (length vals) 1)
      (lisp-unsupported "call lisp pushed takes one argument, the start of the pushed values"))
    (when (and (ins-to call) (not (eq (ins-cls call) :l)))
      (lisp-unsupported "non-l Lisp call result"))
    (let* ((start (first vals))
           (sp (newtmp "abi" :l fn)) (d (newtmp "abi" :l fn)) (n (newtmp "abi" :l fn))
           (nf (newtmp "abi" :l fn))
           (as (loop repeat +lisp-nregargs+ collect (newtmp "abi" :l fn)))
           (ps (loop repeat +lisp-nregargs+ collect (newtmp "abi" :l fn))))
      ;; backward emission: the last instruction first
      (emit :copy :l (ins-to call) (rg +rdi+) nil)
      (emit :call :l nil (ins-arg0 call)
            (make-call-ref (logior (lisp-mask :nreg +lisp-nregargs+ :env env :newfp t)
                                   (if (eq (ins-arg1 call) :lisp-push-mv)
                                       (ash 1 +lisp-mvrecv-bit+) 0))))
      (setf (ins-ctx (first *emitted*)) (ins-ctx call))
      (when env (emit :copy :l (rg +rax+) env nil))
      (emit :copy :l (rg +rcx+) n nil)
      (loop for j from (1- +lisp-nregargs+) downto 0
            do (emit :copy :l (rg (aref *lisp-arg-regs* j)) (nth j as) nil))
      (emit :copy :l (rg +lisp-newfp-reg+) nf nil)
      (emit :storel :w nil (rg +rbp+) nf)
      (emit :salloc :l nil (getcon (* 8 +lisp-nregargs+) fn) nil)
      (emit :add :l nf start (getcon -16 fn))
      (loop for j from (1- +lisp-nregargs+) downto 0
            do (emit :load :l (nth j as) (nth j ps) nil)
               (emit :add :l (nth j ps) start (getcon (- (* 8 (1+ j))) fn)))
      (emit :shr :l n d (getcon (- 3 1) fn))
      (emit :sub :l d start sp)
      (emit :rgetsp :l sp nil nil))))

;;; `%t =l thread` / `%n =l nil` (ops :rthread / :rnil) stay ordinary ops all
;;; the way: isel passes them through and only the emitter writes `movq %r13,
;;; dst` (be-emitins).  They are pinned rather than pure, because `setthread` /
;;; `setnil` (:rsetthread / :rsetnil, emitted as `movq src, %r13`) can change
;;; the registers inside a function -- the C-to-Lisp entry does exactly that.  Lowering them to
;;; a copy out of R13 instead would put an rglob register into rega's register
;;; map, which it never holds.

;;; ------------------------------------------------------------- tail calls
;;; `%r =l call lisp tail F(args)` followed by `ret %r` (qbcl #16).  SBCL's frame
;;; makes this simple: stack arguments live in the callee's frame below rbp, so
;;; a tail call writes them into its OWN argument area, loads the register
;;; arguments, and jumps with the return address re-pushed: `pushq 8(%rbp);
;;; jmp *%r11`.  The callee's `popq 8(%rbp)` puts it back, and it returns
;;; straight to our caller.  The argument area is sized for the larger of what
;;; comes in and what goes out, so the outgoing stores never touch a spill slot;
;;; incoming stack arguments were all loaded into temps on entry.
;;; The block keeps a :ret0 terminator whose mask has the tail bit: liveness,
;;; spill and rega read its live-out from retregs, which for that bit are the
;;; argument registers; only the epilogue differs.

(defun lisp-tail-call-p (vec b)
  "Does block B end in `call lisp tail` whose result its ret returns?"
  (let ((n (length vec)))
    (and (> n 0)
         (let ((c (aref vec (1- n))))
           (and (eq (ins-op c) :call) (member (ins-arg1 c) '(:lisp-tail :lisp-fixed-tail))
                ;; a `lisp unboxed function` of class d / s tail-calls another
                ;; (qbcl #41: %DOUBLE-FLOAT -> BIGNUM-TO-DOUBLE-FLOAT); its ret
                ;; is :retd / :rets, the callee returns for it
                (member (blk-jmp-type b) '(:retl :retd :rets)) (ins-to c)
                (eq (blk-jmp-arg b) (ins-to c)))))))

(defun sel-tail-lisp (b fn args call)
  (when (eq (ins-arg1 call) :lisp-fixed-tail)
    ;; a fixed-args tail call (qbcl #41, FIXED-TAIL-CALL-NAMED): the
    ;; arguments by class in the fixed-call registers, no count
    (let* ((vals (lisp-fixed-args args)) (regs (lisp-fixed-arg-regs fn vals)))
      (emit :copy :l (rg +lisp-newfp-reg+) (ins-arg0 call) nil)
      (setf (fn-lispstk fn) (max (fn-lispstk fn) (lisp-fixed-nstk regs)))
      (funcall (emit-lisp-fixed-args vals regs (rg +rbp+)) fn)
      (setf (blk-jmp-type b) :ret0
            (blk-jmp-arg b) (make-call-ref (logior (lisp-mask :nreg 0 :tail t)
                                                   (lisp-fixed-args-mask (remove-if #'consp regs)))
                                           nil (ins-ctx call)))
      (return-from sel-tail-lisp)))
  (let ((vals '()) (env nil))
    (dolist (i args)
      (case (ins-op i)
        (:arg (unless (eq (ins-cls i) :l) (lisp-unsupported "non-l Lisp argument"))
              (push (ins-arg0 i) vals))
        (:arge (setf env (ins-arg0 i)))
        (t (lisp-unsupported (format nil "argument op ~a" (ins-op i))))))
    (setf vals (coerce (nreverse vals) 'vector))
    (let* ((n (length vals)) (nreg (min n +lisp-nregargs+)) (nstk (- n nreg)))
      (setf (fn-lispstk fn) (max (fn-lispstk fn) nstk))
      ;; reverse program order (backward emission): stores, then registers
      (emit :copy :l (rg +lisp-newfp-reg+) (ins-arg0 call) nil)   ; target in R11
      (when env (emit :copy :l (rg +rax+) env nil))
      (emit :copy :l (rg +rcx+) (getcon (* 2 n) fn) nil)
      (loop for j from (1- nreg) downto 0
            do (emit :copy :l (rg (aref *lisp-arg-regs* j)) (aref vals j) nil))
      (loop for j from (1- nstk) downto 0
            do (let ((a (newtmp "abi" :l fn)))
                 (emit :storel :w nil (aref vals (+ nreg j)) a)
                 (emit :add :l a (rg +rbp+) (getcon (- (+ 16 (* 8 j))) fn))))
      (setf (blk-jmp-type b) :ret0
            (blk-jmp-arg b) (make-call-ref (lisp-mask :nreg nreg :env env :tail t) nil (ins-ctx call))))))

;;; ------------------------------------------------------- non-local exits
;;; qbcl #18, scheme A (qbcl docs/nlx-design.md).  `%pc =l blkaddr @L` gives
;;; the address of L, a jump-in entry: an unwinder sets rbp to this function's
;;; frame and jumps (or calls) there, with every register holding garbage and
;;; rsp somewhere below the frame.
;;;
;;;  - The parser closes the block at blkaddr with a terminator :nlx whose s1
;;;    is the code that follows and whose s2 is L.  Control never takes the s2
;;;    edge, but liveness, SSA and dominance all see it, so the values L uses
;;;    are exactly those live at the blkaddr -- C's setjmp semantics.
;;;  - abi1 opens L with a pseudo-call that clobbers every register and emits
;;;    nothing.  Spill then gives every value live into L a slot (a temp's slot
;;;    is its own, and it is stored right after the definition), and L reloads
;;;    them from there; no register is live into L.
;;;  - L must be reached only through that edge: a normal predecessor would
;;;    need moves on the edge, which the jump does not run.  The IL producer
;;;    makes a dedicated entry block that then jumps wherever it likes.
;;;  - Only `lisp` functions: their epilogue is `leave`, which does not trust
;;;    rsp.  A SysV one pops its callee-saves relative to rsp.
;;;
;;; A cleanup entry (unwind-protect) is called rather than jumped to, and ends
;;; in `nlxreturn`, a bare `ret` back into the unwinder.  rsp must then be
;;; where it was on entry, which it is unless L itself moved it (salloc).

(defun lisp-nlx-entries (fn &optional (mask (lisp-mask :nvals 1)) (entry-regs *lisp-nlx-entry-regs*) (reg #'rg))
  "abi1 for amd64_sbcl (and, with a MASK, registers and their table of its
own, arm64_sbcl): check every jump-in entry and open it with the clobber.
`nlxstart`/`nlxcount` at the head of the entry become copies out of the
registers the pseudo-call defines (*lisp-nlx-entry-regs*)."
  (dolist (b (fn-blocks fn))
    (when (eq (blk-jmp-type b) :nlx)
      (let ((l (blk-s2 b)))
        (unless (lisp-fn-p fn)
          (error "qbe amd64_sbcl: blkaddr outside a `lisp` function (~a)" (fn-name fn)))
        (unless (equal (blk-preds l) (list b))
          (error "qbe amd64_sbcl: @~a is a blkaddr target, but is also reached ~
                  another way (~a); give the entry a block of its own"
                 (blk-name l) (fn-name fn)))
        (unless (null (blk-phis l))
          (error "qbe amd64_sbcl: blkaddr target @~a has phis" (blk-name l)))
        (let* ((ins (blk-ins l))
               (readers (loop while (and ins (member (ins-op (first ins)) *lisp-nlx-entry-ops*))
                              collect (pop ins))))
          (dolist (i ins)
            (when (member (ins-op i) *lisp-nlx-entry-ops*)
              (error "qbe amd64_sbcl: `~(~a~)` must open its jump-in entry @~a (~a)"
                     (ins-op i) (blk-name l) (fn-name fn))))
          (setf (blk-ins l)
                (list* (make-ins :op :call :cls :l :to nil :arg0 nil
                                          :arg1 (make-call-ref
                                                 (logior mask (ash 1 +lisp-nlx-bit+))))
                       (append
                        (or (loop for r in readers
                                  collect (make-ins :op :copy :cls :l :to (ins-to r)
                                           :arg0 (funcall reg (nth (position (ins-op r) *lisp-nlx-entry-ops*)
                                                                   entry-regs))))
                            (list (make-ins :op :copy :cls :l :to nil
                                                      :arg0 (funcall reg (first entry-regs)))))
                        ins))))))))

;;; ------------------------------------- the entry's argument-count check (qbcl #11)
;;; Not upstream (qbcl docs/debug-info-study.md 17.6).  The
;;; start block of a `lisp` function may end in `argcheck MIN, MAX, @bad,
;;; @ok` (parse.lisp; fn-argcheck = (MIN . MAX), MAX NIL for no upper bound).
;;; The prologue checks the incoming argument count right after `popq
;;; 8(%rbp)`, before rsp moves (and before the `&more` copy) and before any
;;; register is written, as SBCL's init-xep-environment orders XEP-ALLOCATE-
;;; FRAME, VERIFY-ARG-COUNT and XEP-SETUP-SP / COPY-MORE-ARG (ir2tran.lisp
;;; :1604-1633: "Arg verification needs to be done before the stack pointer
;;; is adjusted so that the extra arguments are still present when the error
;;; is signalled").  A wrong count jumps to @bad with RCX, the argument
;;; registers, RAX, the stack arguments and rsp as the caller left them: SBCL's
;;; debugger shows that frame's arguments from them (sb-debug early-frame-args)
;;; and the invalid-arg-count restarts call another function with them
;;; (context-call-function).
;;;
;;; The CFG keeps an ordinary edge from the start block to @bad (s2), so every
;;; pass sees it; control takes it from the prologue, not from the block's end.
;;; That is sound because nothing flows along it: @bad has no other
;;; predecessor, no phi, and holds only target ops without operands or result
;;; (a trap and its markers), then `hlt` -- so no pass can give it a value,
;;; a move or a reload, and the state the caller left stays there until the
;;; trap.  The start block may hold anything else; on the @bad path none of it
;;; has run.  The same edge idea as a jump-in entry (:nlx above), but the
;;; entry here needs no clobber: nothing is live into it.
;;;
;;; The compare is stock's VERIFY-ARG-COUNT (x86-64/call.lisp:1747-1780), on
;;; the fixnum count in RCX, with RBX as its scratch as stock's (its TEMP).
(defparameter *lisp-argcheck-scratch-reg* +rbx+
  "Register the prologue's argument-count check may use as a scratch (SBCL's
VERIFY-ARG-COUNT temporary); a target description item.")

(defun lisp-argcheck-plan (ck)
  "For fn-argcheck CK = (MIN . MAX): (values STEPS CC), the compare steps of
the check and the condition suffix of the jump to @bad; STEPS NIL and CC NIL
when every count passes (MIN 0, no MAX).  Steps: :test (testl %ecx, %ecx),
(:cmp-count V) (cmpl $V, %ecx), (:lea D) (leal D(%rcx), scratch), (:cmp-scratch
V) (cmpl $V, scratch), on fixnums (2n)."
  (destructuring-bind (lo . hi) ck
    (cond ((eql lo hi) (values (if (zerop lo) (list :test) (list (list :cmp-count (* 2 lo)))) "ne"))
          (hi (values (if (zerop lo)
                          (list (list :cmp-count (* 2 hi)))
                          (list (list :lea (* -2 lo)) (list :cmp-scratch (* 2 (- hi lo)))))
                      "a"))
          ((zerop lo) (values nil nil))
          ((= lo 1) (values (list :test) "e"))
          (t (values (list (list :cmp-count (* 2 lo))) "b")))))

(defun lisp-argcheck-text (ck label)
  "The check as assembler text, jumping to LABEL."
  (unless (= *lisp-argcheck-scratch-reg* +rbx+)
    (error "qbe amd64_sbcl: the argument-count check is written for RBX"))
  (multiple-value-bind (steps cc) (lisp-argcheck-plan ck)
    (with-output-to-string (s)
      (dolist (st steps)
        (if (eq st :test)
            (format s "~Ctestl %ecx, %ecx~%" (tab-char))
            (ecase (first st)
              (:cmp-count (format s "~Ccmpl $~d, %ecx~%" (tab-char) (second st)))
              (:lea (format s "~Cleal ~d(%rcx), %ebx~%" (tab-char) (second st)))
              (:cmp-scratch (format s "~Ccmpl $~d, %ebx~%" (tab-char) (second st))))))
      (when cc (format s "~Cj~a ~a~%" (tab-char) cc label)))))

(defun lisp-argcheck-bytes (ck)
  "The check's compare steps as the bytes `as` makes of them (the jump is the
encoder's, relaxed with the others)."
  (let ((out '()))
    (labels ((b (&rest bytes) (dolist (x bytes) (push (logand x #xff) out)))
             (d32 (v) (dotimes (k 4) (b (ldb (byte 8 (* 8 k)) v))))
             (s8p (v) (<= -128 v 127))
             (imm (modrm v) (if (s8p v) (b #x83 modrm v) (progn (b #x81 modrm) (d32 v)))))
      (dolist (st (lisp-argcheck-plan ck))
        (if (eq st :test)
            (b #x85 #xc9)                                   ; testl %ecx, %ecx
            (let ((v (second st)))
              (ecase (first st)
                (:cmp-count (imm #xf9 v))                   ; cmpl $v, %ecx
                (:lea (if (s8p v) (b #x8d #x59 v)           ; leal v(%rcx), %ebx
                          (progn (b #x8d #x99) (d32 v))))
                (:cmp-scratch (imm #xfb v))))))             ; cmpl $v, %ebx
      (coerce (nreverse out) 'vector))))

(defun lisp-argcheck-target (fn)
  "The @bad block of FN's `argcheck`, or NIL; checks that the start block still
ends in it and that @bad still holds only what lisp-argcheck-entry allowed
(no later pass may have put a move or a reload there)."
  (when (fn-argcheck fn)
    (let ((start (fn-start fn)))
      (unless (eq (blk-jmp-type start) :argcheck)
        (error "qbe amd64_sbcl: argcheck no longer ends the start block (~a)" (fn-name fn)))
      (let ((bad (blk-s2 start)))
        (lisp-argcheck-bad-check fn bad)
        bad))))

(defun lisp-argcheck-bad-check (fn bad)
  (flet ((no (what) (error "qbe amd64_sbcl: argcheck's @~a ~a (~a)" (blk-name bad) what (fn-name fn))))
    (when (blk-phis bad) (no "has phis"))
    (unless (eq (blk-jmp-type bad) :hlt) (no "must end in hlt"))
    (dolist (i (blk-ins bad))
      (unless (or (eq (ins-op i) :nop)
                  (and (target-op (ins-op i)) (null (ins-to i)) (null (ins-arg0 i)) (null (ins-arg1 i))
                   (null (ins-xargs i))))
        (no (format nil "holds `~(~a~)`: only target ops without operands or result may run there, ~
                         where the state is the caller's" (op-name (ins-op i))))))))

(defun lisp-argcheck-entry (fn)
  "abi1 for amd64_sbcl: check the shape `argcheck` needs (see above)."
  (when (fn-argcheck fn)
    (let ((start (fn-start fn)))
      (unless (lisp-fn-p fn)
        (error "qbe amd64_sbcl: argcheck outside a `lisp` function (~a)" (fn-name fn)))
      (dolist (b (fn-blocks fn))
        (when (and (eq (blk-jmp-type b) :argcheck) (not (eq b start)))
          (error "qbe amd64_sbcl: argcheck must end the start block, not @~a (~a)" (blk-name b) (fn-name fn))))
      (unless (eq (blk-jmp-type start) :argcheck)
        (error "qbe amd64_sbcl: argcheck must end the start block (~a)" (fn-name fn)))
      (let ((bad (blk-s2 start)))
        (when (eq bad (blk-s1 start))
          (error "qbe amd64_sbcl: argcheck goes to @~a both ways (~a)" (blk-name bad) (fn-name fn)))
        (unless (equal (blk-preds bad) (list start))
          (error "qbe amd64_sbcl: argcheck's @~a is also reached another way; give it a block of its own (~a)"
                 (blk-name bad) (fn-name fn)))
        (lisp-argcheck-bad-check fn bad)))))

;;; ------------------------------------------------- `&more` prologue (qbcl #17)
;;; A `lisp` function with `moreargs N` takes any number of arguments past its
;;; N fixed ones.  The caller put arguments 3.. in our frame below rbp
;;; ([rbp-16-8j], see the frame comment at the top), where they may overlap
;;; the slots of our own frame.  Right after the frame is set up, and before
;;; any slot is touched, the prologue does what SBCL's COPY-MORE-ARG
;;; (compiler/x86-64/call.lisp) does: it moves the arguments past the N-th
;;; to a region just below the fixed frame, argument N+i at [ctx-8i] with
;;; ctx = rbp-fsz-8, and lowers rsp below them (16-aligned) for good.  The
;;; region lives until the frame is left; rsp is lowered BEFORE anything is
;;; written below it (a signal may use the stack below rsp).
;;;
;;; rsp is set ONCE, straight to its final value, computed in R11: this
;;; prologue replaces the usual `leaq -fsz(%rbp), %rsp`.  On entry rsp is
;;; below every stack argument (the caller lowered it past them).  Setting it
;;; to rbp-fsz first would leave the arguments past the fixed frame below rsp
;;; for a few instructions, and SBCL's conservative stack scan starts at the
;;; interrupted rsp (gencgc.c conservative_stack_scan): a GC stopping the
;;; thread there would not see them, the objects would move, and the copy
;;; would then store stale pointers (qbcl #17: q_rest_gc gave a wrong result
;;; about once in 20,000 calls).  The final rsp is at or below the last
;;; argument's source, since every argument moves down.  Without extra
;;; arguments, rsp = rbp-fsz as usual.
;;;
;;; The incoming argument area covers all N fixed arguments (sel-par-lisp),
;;; so fsz >= 8(N-2) and every argument moves down or stays: the copy runs
;;; from the last argument to the first, so no source is overwritten before
;;; it is read.  Stack arguments go first, register ones (when N < 3) last.
;;;
;;; In: RCX = argument count (fixnum), RDI/RSI/RDX, the stack arguments.
;;; Out: *lisp-more-ctx-reg* (RBX) = ctx; RCX, RAX and the argument registers
;;; unchanged.  Scratch: R8-R11 (no Lisp argument lives there on entry).
;;; The count of extra arguments is the IL's business: max(argc - N, 0).

(defun lisp-more-istart (n) (max 0 (- +lisp-nregargs+ n)))

(defun lisp-more-prologue-text (fsz n)
  "The `&more` prologue as assembler text (see above)."
  (unless (= *lisp-more-ctx-reg* +rbx+)
    (error "qbe amd64_sbcl: the &more prologue is written for RBX"))
  (with-output-to-string (s)
    (flet ((i (fmt &rest args) (format s "~C~?~%" (tab-char) fmt args)))
      (i "leaq ~d(%rbp), %rbx" (- (+ fsz 8)))
      (i "movq %rcx, %r8")
      (i "subq $~d, %r8" (* 2 n))
      (i "jle 4f")
      (i "leaq 8(%rbx), %r11")
      (i "movq %r8, %r9")
      (i "shlq $2, %r9")
      (i "subq %r9, %r11")
      (i "andq $-16, %r11")
      (i "movq %r11, %rsp")
      (i "movq %r8, %r10")
      (i "shrq $1, %r10")
      (format s "1:~%")
      (i "decq %r10")
      (i "cmpq $~d, %r10" (lisp-more-istart n))
      (i "jl 2f")
      (i "movq %r10, %r11")
      (i "negq %r11")
      (i "movq ~d(%rbp,%r11,8), %r9" (- 8 (* 8 n)))
      (i "movq %r9, (%rbx,%r11,8)")
      (i "jmp 1b")
      (format s "2:~%")
      (loop for a from n below +lisp-nregargs+
            for k = (- a n)
            do (i "cmpq $~d, %rcx" (* 2 (1+ a)))
               (i "jl 3f")
               (if (zerop k)
                   (i "movq %~a, (%rbx)" (regtoa (aref *lisp-arg-regs* a) +slong+))
                   (i "movq %~a, ~d(%rbx)" (regtoa (aref *lisp-arg-regs* a) +slong+) (* -8 k))))
      (i "jmp 3f")
      (format s "4:~%")
      (i "leaq -~d(%rbp), %rsp" fsz)
      (format s "3:~%"))))

(defun lisp-more-prologue-bytes (fsz n)
  "The same as LISP-MORE-PROLOGUE-TEXT, as the bytes `as` makes of it."
  (let ((out '()) (fix '()) (labels '()))
    (labels ((b (&rest bytes) (dolist (x bytes) (push (logand x #xff) out)))
             (here () (length out))
             (d32 (v) (dotimes (k 4) (b (ldb (byte 8 (* 8 k)) v))))
             (s8p (v) (<= -128 v 127))
             (jcc (op lbl) (push (cons (here) lbl) fix) (b op 0))
             (lab (lbl) (push (cons lbl (here)) labels)))
      (let ((disp (- (+ fsz 8))))                       ; leaq disp(%rbp), %rbx
        (if (s8p disp) (b #x48 #x8d #x5d disp) (progn (b #x48 #x8d #x9d) (d32 disp))))
      (b #x49 #x89 #xc8)                                ; movq %rcx, %r8
      (if (s8p (* 2 n))                                 ; subq $2n, %r8
          (b #x49 #x83 #xe8 (* 2 n))
          (progn (b #x49 #x81 #xe8) (d32 (* 2 n))))
      (jcc #x7e 4)                                      ; jle 4f
      (b #x4c #x8d #x5b #x08)                           ; leaq 8(%rbx), %r11
      (b #x4d #x89 #xc1)                                ; movq %r8, %r9
      (b #x49 #xc1 #xe1 #x02)                           ; shlq $2, %r9
      (b #x4d #x29 #xcb)                                ; subq %r9, %r11
      (b #x49 #x83 #xe3 #xf0)                           ; andq $-16, %r11
      (b #x4c #x89 #xdc)                                ; movq %r11, %rsp
      (b #x4d #x89 #xc2)                                ; movq %r8, %r10
      (b #x49 #xd1 #xea)                                ; shrq $1, %r10
      (lab 1)
      (b #x49 #xff #xca)                                ; decq %r10
      (b #x49 #x83 #xfa (lisp-more-istart n))           ; cmpq $istart, %r10
      (jcc #x7c 2)                                      ; jl 2f
      (b #x4d #x89 #xd3)                                ; movq %r10, %r11
      (b #x49 #xf7 #xdb)                                ; negq %r11
      (let ((disp (- 8 (* 8 n))))                       ; movq disp(%rbp,%r11,8), %r9
        (if (s8p disp) (b #x4e #x8b #x4c #xdd disp) (progn (b #x4e #x8b #x8c #xdd) (d32 disp))))
      (b #x4e #x89 #x0c #xdb)                           ; movq %r9, (%rbx,%r11,8)
      (b #xeb (- (cdr (assoc 1 labels)) (+ (here) 2)))  ; jmp 1b
      (lab 2)
      (loop for a from n below +lisp-nregargs+
            for k = (- a n)
            for hw = (hwid (aref *lisp-arg-regs* a))
            do (b #x48 #x83 #xf9 (* 2 (1+ a)))          ; cmpq $2(a+1), %rcx
               (jcc #x7c 3)                             ; jl 3f
               (if (zerop k)                            ; movq %reg, -8k(%rbx)
                   (b #x48 #x89 (logior (ash hw 3) 3))
                   (b #x48 #x89 (logior #x40 (ash hw 3) 3) (* -8 k))))
      (jcc #xeb 3)                                      ; jmp 3f
      (lab 4)
      (if (s8p (- fsz))                                 ; leaq -fsz(%rbp), %rsp
          (b #x48 #x8d #x65 (- fsz))
          (progn (b #x48 #x8d #xa5) (d32 (- fsz))))
      (lab 3)
      (let ((v (coerce (nreverse out) 'vector)))
        (loop for (pos . lbl) in fix
              for rel = (- (cdr (assoc lbl labels)) (+ pos 2))
              do (unless (s8p rel) (error "qbe amd64_sbcl: &more prologue branch too far"))
                 (setf (aref v (1+ pos)) (logand rel #xff)))
        v))))

;;; ------------------------------------------------- inline return-multiple
;;; Not upstream (qbcl #41, decision 295): SBCL x86-64's RETURN-MULTIPLE
;;; assembly routine (assem-rtns.lisp), done at the return itself: RCX the
;;; count (a fixnum), RSI the values' start (value i at [RSI-8(i+1)]).  0..3
;;; values: the registers, CF, leave; ret.  More: the values blitted down to
;;; the caller's frame top, RSP below them, the first three in RDI / RSI /
;;; RDX, stc, jmp to the return address.  The bytes were assembled with `as`
;;; from *retmv-asm* and match the routine instruction for instruction.
(defparameter *retmv-asm*
  '("cmpl $2, %ecx" "je 1f" "jb 0f" "cmpl $6, %ecx" "jb 2f" "je 3f"
    "leaq 16(%rbp), %rbx" "movq %rcx, %rdx" "movq 8(%rbp), %rax" "movq 0(%rbp), %rbp"
    "xorl %r9d, %r9d"
    "4: subq $8, %r9" "movq (%rsi,%r9), %r8" "movq %r8, (%rbx,%r9)" "subq $2, %rdx" "jnz 4b"
    "leaq (%rbx,%r9), %rsp" "movq -8(%rbx), %rdi" "movq -16(%rbx), %rsi" "movq -24(%rbx), %rdx"
    "stc" "jmp *%rax"
    "0: leaq 16(%rbp), %rbx" "movq %r12, %rdi" "movq %r12, %rsi" "movq %r12, %rdx" "stc" "leave" "ret"
    "1: movq -8(%rsi), %rdi" "clc" "leave" "ret"
    "2: leaq 16(%rbp), %rbx" "movq -8(%rsi), %rdi" "movq %r12, %rdx" "movq -16(%rsi), %rsi" "stc" "leave" "ret"
    "3: leaq 16(%rbp), %rbx" "movq -8(%rsi), %rdi" "movq -24(%rsi), %rdx" "movq -16(%rsi), %rsi" "stc" "leave" "ret"))

(defparameter *retmv-bytes*
  (coerce '(#x83 #xf9 #x02 #x74 #x50 #x72 #x3e #x83 #xf9 #x06 #x72 #x50 #x74 #x60 #x48 #x8d #x5d #x10
            #x48 #x89 #xca #x48 #x8b #x45 #x08 #x48 #x8b #x6d #x00 #x45 #x31 #xc9 #x49 #x83 #xe9 #x08
            #x4e #x8b #x04 #x0e #x4e #x89 #x04 #x0b #x48 #x83 #xea #x02 #x75 #xee #x4a #x8d #x24 #x0b
            #x48 #x8b #x7b #xf8 #x48 #x8b #x73 #xf0 #x48 #x8b #x53 #xe8 #xf9 #xff #xe0 #x48 #x8d #x5d
            #x10 #x4c #x89 #xe7 #x4c #x89 #xe6 #x4c #x89 #xe2 #xf9 #xc9 #xc3 #x48 #x8b #x7e #xf8 #xf8
            #xc9 #xc3 #x48 #x8d #x5d #x10 #x48 #x8b #x7e #xf8 #x4c #x89 #xe2 #x48 #x8b #x76 #xf0 #xf9
            #xc9 #xc3 #x48 #x8d #x5d #x10 #x48 #x8b #x7e #xf8 #x48 #x8b #x56 #xe8 #x48 #x8b #x76 #xf0
            #xf9 #xc9 #xc3)
          '(vector (unsigned-byte 8))))

;;; ------------------------------------------------- inline tail-call-variable
;;; Not upstream (qbcl #41, decision 295): SBCL x86-64's TAIL-CALL-VARIABLE
;;; routine (assem-rtns.lisp prepare-for-tail-call-variable) at the call
;;; itself: RSI the arguments' start (argument i at [RSI-8(i+1)], down to
;;; RSP), RAX the function.  RCX the count from RSI - RSP; up to three in RDI /
;;; RSI / RDX, more blitted to the frame's start; RSP set, the return address
;;; pushed, jmp through the function's closure-fun slot.  Assembled with `as`;
;;; the routine's instructions one for one.
(defparameter *tcv-asm*
  '("movq %rsi, %rcx" "subq %rsp, %rcx" "shrq $2, %rcx" "cmpq $6, %rcx" "jle 1f"
    "movq %rsi, %r8" "movq -8(%r8), %rdi" "movq -16(%r8), %rsi" "movq -24(%r8), %rdx"
    "xorl %ebx, %ebx" "leaq -6(%rcx), %r9"
    "0: subq $8, %rbx" "movq -24(%r8,%rbx), %r10" "movq %r10, -8(%rbp,%rbx)" "subq $2, %r9" "jnz 0b"
    "leaq -8(%rbp,%rbx), %rsp" "pushq 8(%rbp)" "jmp *-3(%rax)"
    "1: movq -8(%rsi), %rdi" "movq -24(%rsi), %rdx" "movq -16(%rsi), %rsi"
    "leaq -8(%rbp), %rsp" "pushq 8(%rbp)" "jmp *-3(%rax)"))

(defparameter *tcv-bytes*
  (coerce '(#x48 #x89 #xf1 #x48 #x29 #xe1 #x48 #xc1 #xe9 #x02 #x48 #x83 #xf9 #x06 #x7e #x34 #x49 #x89
            #xf0 #x49 #x8b #x78 #xf8 #x49 #x8b #x70 #xf0 #x49 #x8b #x50 #xe8 #x31 #xdb #x4c #x8d #x49
            #xfa #x48 #x83 #xeb #x08 #x4d #x8b #x54 #x18 #xe8 #x4c #x89 #x54 #x1d #xf8 #x49 #x83 #xe9
            #x02 #x75 #xec #x48 #x8d #x64 #x1d #xf8 #xff #x75 #x08 #xff #x60 #xfd #x48 #x8b #x7e #xf8
            #x48 #x8b #x56 #xe8 #x48 #x8b #x76 #xf0 #x48 #x8d #x65 #xf8 #xff #x75 #x08 #xff #x60 #xfd)
          '(vector (unsigned-byte 8))))

;;; The inline terminators `lispretasm $NAME` asks for (decision 295):
;;; (name key registers-set asm bytes)
(defparameter *inline-terminators*
  (list (list "__qbe_retmv" :retmv (list +rcx+ +rsi+) *retmv-asm* *retmv-bytes*)
        (list "__qbe_tcv" :tcv (list +rax+ +rsi+) *tcv-asm* *tcv-bytes*)))

(defun inline-terminator (name) (rest (find name *inline-terminators* :key #'first :test #'equal)))
(defun inline-terminator-of (key) (find key *inline-terminators* :key #'second))
