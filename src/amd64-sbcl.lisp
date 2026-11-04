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
;;;   bits 4-5    number of register arguments (0-3)
;;;   bit 7       the caller's new frame pointer rides in +lisp-newfp-reg+
;;;   bit 12      RAX carries the function object (env)
(defconstant +lisp-call-bit+ 13)
(defconstant +lisp-newfp-reg+ +r11+
  "Register that carries the callee's frame pointer into the call instruction,
which moves it to rbp only then: setting rbp any earlier would break the
caller's rbp-relative spill reloads that the allocator places before the call.")
(defparameter *lisp-arg-regs* (vector +rdi+ +rsi+ +rdx+))
(defconstant +lisp-nregargs+ 3)

(defun lisp-mask-p (mask) (logbitp +lisp-call-bit+ mask))

(defun lisp-mask (&key (nreg 0) env newfp)
  (logior (ash 1 +lisp-call-bit+) (ash nreg 4)
          (if newfp (ash 1 7) 0) (if env (ash 1 12) 0)))

(defun sbcl-retregs (mask)
  "amd64_sbcl retregs: a Lisp return clobbers RDI (the value) and RCX (count)."
  (if (lisp-mask-p mask)
      (values (list +rdi+ +rcx+) 2 0)
      (amd64-retregs mask)))

(defun sbcl-argregs (mask)
  (if (lisp-mask-p mask)
      (let ((regs (list +rcx+)))
        (dotimes (j (logand (ash mask -4) 3)) (push (aref *lisp-arg-regs* j) regs))
        (when (logbitp 7 mask) (push +lisp-newfp-reg+ regs))
        (when (logbitp 12 mask) (push +rax+ regs))
        (values regs (length regs) 0))
      (amd64-argregs mask)))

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

(defun lisp-target-p ()
  (and (boundp '*target*) (string= (target-name *target*) "amd64_sbcl")))

(defun lisp-fn-p (fn) (eq (fn-conv fn) :lisp))

(defun lisp-argarea (fn)
  "Bytes between a Lisp function's rbp and its locals: slot 2 ([rbp-8], kept
free as in SBCL) plus the incoming stack arguments."
  (* 8 (+ 1 (fn-lispstk fn))))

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

(defun sel-par-lisp (fn pars)
  "Lower a Lisp function's parameters: RDI/RSI/RDX, then stack slots; env = RAX."
  (let ((nreg 0) (nstk 0) (env nil))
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
    (setf (fn-lispstk fn) nstk)
    ;; fn-reg = the registers live on entry, i.e. the ones read above.  RCX
    ;; (the argument count) is passed but nothing reads it yet: the IL has no
    ;; way to name it until the count is exposed for &optional / verify-arg-count.
    (setf (fn-reg fn)
          (let ((m (if env (ash 1 +rax+) 0)))
            (dotimes (j nreg m) (setf m (logior m (ash 1 (aref *lisp-arg-regs* j)))))))
    0))

(defun sel-ret-lisp (b fn)
  "Lower a Lisp function's return: RDI = value, RCX = fixnum 1 (one value)."
  (let ((j (blk-jmp-type b)))
    (when (isret-jmp j)
      (unless (eq j :retl) (lisp-unsupported (format nil "Lisp return ~a" j)))
      (let ((r0 (blk-jmp-arg b)))
        (setf (blk-jmp-type b) :ret0)
        (emit :copy :l (rg +rcx+) (getcon 2 fn) nil)
        (emit :copy :l (rg +rdi+) r0 nil)
        (setf (blk-jmp-arg b) (make-call-ref (lisp-mask)))))))

(defun sel-call-lisp (fn args call)
  "Lower a Lisp call.  Program order of what is emitted:
     %r  = salloc 8*(3+nstk)        ; room for RA, old fp, slot 2, stack args
     %nf = add %r, 8*(3+nstk)-16    ; newFP = RSP-before-the-call - 16
     storel rbp, %nf                ; [newFP] = our frame pointer
     storel argJ, %nf-16-8j         ; stack arguments, in the callee's frame
     r11 = %nf ; rdi/rsi/rdx = args ; rcx = 2n ; rax = env
     call                           ; emit: movq %r11, %rbp before callq
     %to = copy rdi"
  (let ((vals '()) (env nil))
    (dolist (i args)
      (case (ins-op i)
        (:arg (unless (eq (ins-cls i) :l) (lisp-unsupported "non-l Lisp argument"))
              (push (ins-arg0 i) vals))
        (:arge (setf env (ins-arg0 i)))
        (t (lisp-unsupported (format nil "argument op ~a" (ins-op i))))))
    (setf vals (coerce (nreverse vals) 'vector))
    (when (and (ins-to call) (not (eq (ins-cls call) :l)))
      (lisp-unsupported "non-l Lisp call result"))
    (let* ((n (length vals)) (nreg (min n +lisp-nregargs+))
           (nstk (- n nreg)) (x (* 8 (+ 3 nstk)))
           (r (newtmp "abi" :l fn)) (nf (newtmp "abi" :l fn)))
      ;; like sysv.c, always emit the copy out of the return register (to R if
      ;; the result is unused): rega's dopm keys off the copy after a call
      (emit :copy :l (ins-to call) (rg +rdi+) nil)
      (emit :call :l nil (ins-arg0 call)
            (make-call-ref (lisp-mask :nreg nreg :env env :newfp t)))
      (when env (emit :copy :l (rg +rax+) env nil))
      (emit :copy :l (rg +rcx+) (getcon (* 2 n) fn) nil)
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
      (emit :add :l nf r (getcon (- x 16) fn))
      (emit :salloc :l r (getcon x fn) nil))))

;;; `%t =l thread` / `%n =l nil` (ops :rthread / :rnil) stay ordinary pure ops
;;; all the way: the mid-end shares and moves them, isel passes them through,
;;; and only the emitter writes `movq %r13, dst` (be-emitins).  Lowering them to
;;; a copy out of R13 instead would put an rglob register into rega's register
;;; map, which it never holds.
