;;;; target.lisp --- per-target model (QBE's `Target` struct), CL edition.
;;;;
;;;; QBE keeps everything a target-specific about the machine in a single
;;;; `Target` struct (all.h): register counts and ids, the reserved-register
;;;; mask, the caller/callee-save sets, and function pointers for the per-target
;;;; passes (abi0/abi1/isel/emitfn/emitfin) and RCall-mask decoders
;;;; (retregs/argregs/memargs).  `func()` in main.c dispatches through it.
;;;;
;;;; We mirror that 1:1: a `defstruct target` with data slots + function-valued
;;;; slots (NOT a CLOS class hierarchy -- QBE's design is a struct of function
;;;; pointers, and a struct with funcallable slots is the lighter idiomatic
;;;; match while keeping source-correspondence with targ.c).  The generic
;;;; backend passes (spill / rega / be-fill-live / fill-cost) read the register
;;;; model through the thin `tg-*` accessors below instead of amd64 globals, so
;;;; the same passes serve every target once *target* is bound.
;;;;
;;;; What stays SHARED (not per-target): +tmp0+ (=NBit=64, the reg/temp id
;;;; boundary, identical on every target), kwide, materialize-regs, ref<->id.
;;;;
;;;; The concrete instances (*amd64-target* etc.) are built in each target's
;;;; targ file, after its register spec / rsave / passes exist -- exactly as
;;;; QBE builds T_amd64 in amd64/targ.c after the rest of the backend.

(in-package #:qbe)

;;; ------------------------------------------------------------------ boundary
;;; NBit / Tmp0: register ids occupy [0,+tmp0+); user temps start at +tmp0+.
;;; Shared by every target (QBE: MAKESURE(reg < Tmp0) on each arch).
(defconstant +tmp0+ 64 "NBit: first user-temp id; regs occupy [0,+tmp0+).")

;;; ------------------------------------------------------------------- struct
(defstruct target
  ;; --- identity / asm dialect ---
  name                 ; "amd64_sysv" | "arm64_apple" | ...
  apple                ; boolean: Apple (mach-o) conventions in abi0/emit
  windows              ; boolean: QBE Target.windows -- the flag amd64/emit.c
                       ; keys the Win64 frame/vararg/extern rules off
  asloc                ; local-label prefix (".L" elf / "L" apple)
  assym                ; symbol prefix ("" elf / "_" apple)
  ;; --- register model (data; QBE Target.{gpr0,ngpr,fpr0,nfpr,rglob,...}) ---
  gpr0 ngpr            ; first GP register id, count
  fpr0 nfpr            ; first FP register id, count
  rglob nrglob         ; reserved-register bitmask (never spilled), count
  rsave nrsave         ; caller-save order (vector) / #(ngps nfps)
  rclob                ; callee-save registers (vector)
  rsave-mask           ; derived: bitmask of all rsave registers
  regs                 ; vector: register id -> reg struct
  ;; --- per-target passes (QBE Target function pointers) ---
  abi0 abi1 isel emitfn emitfin
  ;; --- RCall-mask decoders + misc (QBE Target.{retregs,argregs,memargs}) ---
  retregs argregs      ; (mask) -> (values reg-id-list ngp nfp)
  memargs              ; (op)   -> how many operands may stay memory (0..2)
  cansel               ; if-conversion enabled for this target?
  ;; --- platform variance the `apple` boolean cannot express ---------------
  ;; QBE has exactly two arm64 targets, so arm64/emit.c keys these off T.apple.
  ;; Windows is a third combination: x18 is platform-reserved (like Apple), but
  ;; varargs use a 64-byte GPR-only save area (unlike either).  Keep them as
  ;; data slots so a new target is a `make-target` call, not new `if` branches.
  (vararg-abi :stack)  ; where variadic args live: :stack (apple) | :gpr (windows)
                       ; | :regsave (AAPCS64: 192-byte GPR+FPR save area)
                       ; | NIL = this target's vararg lowering is not written yet
  (store-tmp -1)       ; scratch reg id for the far-store address fixup; -1 = none free
  (stack-probe nil)    ; frame size at/above which the platform demands a stack
                       ; probe before moving sp; NIL = the platform has none
  (objfmt :elf)        ; object format: :macho | :coff | :elf -- decides how an
                       ; extern symbol's address is reached (GOT / .refptr / ...)
  ;; not upstream (qbcl #31, target2-study decision 7): a target that emits a
  ;; prologue for the Lisp convention (fn-conv :lisp) reports, per Lisp
  ;; function, where that prologue has saved the return address, as a
  ;; (:offset n :symbol nil :kind :frame-ready :addend nil) pseudo-fixup of
  ;; its encoder.  amd64_sbcl: after `popq 8(%rbp)` (amd64-encode.lisp,
  ;; enc-prologue).  No other target has the Lisp convention, so none reports
  ;; it; a consumer must treat a missing report as "not known", never guess.
  ;; Likewise (qbcl #11 S2) a Lisp call marked `ctx N` (parse.lisp call-ctx)
  ;; reports the start of its call instruction (a tail call: of its jump) as
  ;; (:offset n :symbol nil :kind :call-site :addend N) and, but for a tail
  ;; call, its return address as :call-return (enc-call, sa-call).
  (lisp-conv nil)      ; not upstream: does this target implement SBCL's Lisp
                       ; calling convention (`lisp function`, `call lisp`, the
                       ; lisp* ops; amd64-sbcl.lisp)?  Read through
                       ; lisp-target-p; the other targets refuse them
                       ; (lisp-conv-check).  amd64_sbcl, arm64_sbcl.
  (abs-cons nil)       ; not upstream (qbcl fasl step 3): does this target take
                       ; `abs $name` constants (ir.lisp con)?  Its isel keeps
                       ; them as 4-byte immediate/displacement fields and its
                       ; encoder records an :abs32 fixup for each; a target
                       ; without it refuses them in isel (check-abs-cons)
  (segment-gaps nil)   ; not upstream (qbcl #11 S5): do this target's emitter
                       ; and encoder leave the gap a :gap target op asks for
                       ; before its layout segment (target-ops.lisp,
                       ; blk-segment-gap)?  amd64 and arm64_sbcl; the others refuse such
                       ; an op (target-op-check)
  (arg-check nil)      ; not upstream (qbcl #11, debug-info-study 17.6 option
                       ; 1): does this target check a `lisp` function's
                       ; argument count on entry, before its frame is set up,
                       ; for `argcheck` (parse.lisp; SBCL-EXTENSIONS.md A11)?
                       ; amd64_sbcl only; the others refuse it
                       ; (target-op-check)
  (arg-holds nil)      ; not upstream (qbcl #11, debug-info-study 20.5 option
                       ; 3): for `holdargs` (backend.lisp argholds-plan;
                       ; SBCL-EXTENSIONS.md A12), a function of (FN KEY)
                       ; giving where a `lisp` function's value KEY arrives
                       ; (a parameter index: its register or incoming stack
                       ; slot; :count, the argument count's register), or
                       ; NIL: the target does not implement it, and refuses it
                       ; (target-op-check).  amd64_sbcl only
  (vec128 nil)         ; not upstream (qbcl #41, decisions 241-243): does this
                       ; target take class `v` (a whole 128-bit vector
                       ; register: XMM)?  amd64 only.  Elsewhere a `v` in the
                       ; IL is refused (target-op-check), never split into
                       ; scalars: IL with `v` for a target without such
                       ; registers is a client's mistake
  (banks nil)          ; not upstream (qbcl #41, P7): NIL, or how this target
                       ; divides its registers by what they may hold, for a GC
                       ; that knows a value's kind by its place (SBCL's precise
                       ; collectors): the vector #(RAW FP BOXED) of register
                       ; masks, disjoint, every register in one.  Class `o`
                       ; then lasts through register allocation: an object is
                       ; only ever in a BOXED register or an object slot
                       ; (+oslot0+), any other word only in a RAW register or
                       ; an ordinary slot.  NIL (amd64: the GC scans registers
                       ; and stack conservatively): gcroots lowers `o` to `l`.
  (raw-scratch nil)    ; not upstream: the emitters' integer scratch register on
                       ; arm64, when it is not IP1 (arm64_sbcl: x9, SBCL's tmp)
  (boxed-scratch -1)   ; not upstream: with BANKS, the reserved BOXED register
                       ; that swaps two objects; -1 without
  litsec)              ; arm64 emitfin: read-only literal sections by log2 size-4

;;; The active target.  Bound (usually let-bound per compile) by the driver.
(defvar *target*)

;;; ---------------------------------------------------------- thin accessors
;;; The backend passes read the register model through these instead of amd64
;;; globals.  Kept as trivial inline readers so the spill/rega diff is minimal
;;; and every reference obviously routes through *target*.
(declaim (inline tg-gpr0 tg-ngpr tg-fpr0 tg-nfpr tg-rglob tg-nrglob
                 tg-rsave tg-nrsave tg-rclob tg-rsave-mask))
(defun tg-gpr0 () (target-gpr0 *target*))
(defun tg-ngpr () (target-ngpr *target*))
(defun tg-fpr0 () (target-fpr0 *target*))
(defun tg-nfpr () (target-nfpr *target*))
(defun tg-rglob () (target-rglob *target*))
(defun tg-nrglob () (target-nrglob *target*))
(defun tg-rsave () (target-rsave *target*))
(defun tg-nrsave () (target-nrsave *target*))
(defun tg-rclob () (target-rclob *target*))
(defun tg-rsave-mask () (target-rsave-mask *target*))

(defun tg-apple () (target-apple *target*))
(defun tg-windows () (target-windows *target*))
(defun tg-asloc () (target-asloc *target*))
(defun tg-store-tmp () (target-store-tmp *target*))
(defun tg-litsec () (target-litsec *target*))
(defun tg-stack-probe () (target-stack-probe *target*))
(defun tg-objfmt () (target-objfmt *target*))

(defun tg-vararg-abi ()
  "How the current target passes variadic arguments, or NIL if nobody has
written that lowering yet."
  (target-vararg-abi *target*))

(defun tg-vararg-save ()
  "Bytes the callee reserves to spill the argument registers into, so that
va_list can walk one contiguous array.  Call it for its raising side effect
alone from the caller side too, where the value is unused but emitting the wrong
platform's rule would be a silent miscompile."
  (ecase (tg-vararg-abi)
    ((nil) (error "arm64: variadic calls/functions are not supported on target ~a"
                  (target-name *target*)))
    ;; Apple has no save area: every variadic argument arrives on the stack.
    (:stack 0)
    ;; Windows spills x0-x7 immediately below the incoming stack arguments, so
    ;; the register half and the stack half form one array.
    (:gpr 64)
    ;; Linux AAPCS64: x0-x7 (64 bytes) then q0-q7 (128 bytes), pushed between
    ;; the frame and the incoming stack arguments; va_list carries separate
    ;; gr/vr cursors into it.
    (:regsave 192)))

(defun tg-rg (id) (aref (target-regs *target*) id))
(defun tg-retregs (mask) (funcall (target-retregs *target*) mask))
(defun tg-argregs (mask) (funcall (target-argregs *target*) mask))
(defun tg-memargs (op) (funcall (target-memargs *target*) op))

(defun reg-fp-p (id)
  "Is register id ID a floating-point register on the current target?"
  (and (<= (tg-fpr0) id) (< id (+ (tg-fpr0) (tg-nfpr)))))

;;; Not upstream (qbcl #41, P7): register banks (target-banks).  Bank 0 is the
;;; general registers, 1 the float ones; on a target with BANKS 0 is what is
;;; not an object, and 2 holds objects.
(defconstant +oslot0+ (ash 1 20)
  "First number of the object slots (spill slots of class `o` on a target with
banks), counted in 4-byte units as the ordinary ones are, from 0 up.")

(defun tg-banks () (and (boundp '*target*) (target-banks *target*)))
(defun tg-nbanks () (if (tg-banks) 3 2))

(defun bank-count (k)
  "How many registers bank K has."
  (let ((banks (tg-banks)))
    (cond (banks (logcount (aref banks k)))
          ((= k 0) (tg-ngpr))
          (t (tg-nfpr)))))

(defun reg-bank (id)
  "The bank of register ID on a target with banks."
  (or (position-if (lambda (m) (logbitp id m)) (tg-banks))
      (error "qbe: register ~d is in no bank" id)))

(defun bank-nrsave (k)
  "How many caller-save registers bank K has."
  (let ((banks (tg-banks)))
    (if banks
        (logcount (logand (aref banks k) (tg-rsave-mask)))
        (aref (tg-nrsave) k))))

(defun regs-by-bank (regs ngp nfp)
  "How many of the registers REGS are in each bank; NGP and NFP, as the mask
decoder counted them, on a target without banks."
  (if (tg-banks)
      (let ((v (make-array 3 :initial-element 0)))
        (dolist (r regs v) (incf (aref v (reg-bank r)))))
      (vector ngp nfp)))

(defun lisp-target-p ()
  "Not upstream: does the current target implement SBCL's Lisp convention
(target-lisp-conv; amd64-sbcl.lisp, arm64-sbcl.lisp)?  NIL when no target is bound
(the mid-end tests).  Read by gvn too, so defined here."
  (and (boundp '*target*) (target-lisp-conv *target*) t))

;;; KWIDE (Kl/Kd occupy 8 bytes) is target-independent; it is defined once in
;;; gvn.lisp (cls-code variant) and used across the mid-end and backend.

;;; ------------------------------------------------------------ abs constants
(defun fn-abs-con (fn)
  "The first `abs` constant FN uses (an instruction operand, an extra list
operand, a phi argument or a jump argument), or NIL."
  (flet ((chk (r) (when (abscon-p r) (return-from fn-abs-con r))))
    (dolist (b (fn-blocks fn))
      (dolist (p (blk-phis b)) (dolist (a (phi-args p)) (chk (cdr a))))
      (dolist (i (blk-ins b))
        (chk (ins-arg0 i)) (chk (ins-arg1 i)) (mapc #'chk (ins-xargs i)))
      (chk (blk-jmp-arg b)))
    nil))

(defun check-abs-cons (fn)
  "Refuse FN if it uses an `abs` constant and the current target does not take
them (target-abs-cons).  Called first thing by each target's isel, so an IL
that does not use `abs` is selected exactly as before."
  (unless (target-abs-cons *target*)
    (let ((c (fn-abs-con fn)))
      (when c
        (error "qbe: abs $~a in ~a: target ~a does not support abs constants"
               (con-symname c) (fn-name fn) (target-name *target*))))))
