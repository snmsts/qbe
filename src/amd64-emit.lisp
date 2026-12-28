;;;; amd64-emit.lisp --- M4 final assembly emission (amd64/emit.c), post-rega.
;;;;
;;;; Emits AT&T-syntax x86-64 for the register-allocated IR: function prologue
;;;; (endbr64 / frame / callee-save pushes), per-block labels + instructions via
;;;; the omap[] format-string table (with the 3->2 address conversion emitf
;;;; performs), conditional/unconditional jumps, and the epilogue.
;;;;
;;;; Scope = the isel/rega-supported scalar subset (int arithmetic, cmov, float
;;;; compares, int<->float conv).  Loads/stores/RMem, float-const memory, aggregate
;;;; args/returns, varargs are out of scope (unreached by the supported corpus).

(in-package #:qbe)

;;; register name table (amd64/emit.c rname): id -> #(quad long word byte).
(defparameter *rname*
  (let ((v (make-array 17 :initial-element nil)))
    (loop for (id q d w b) in
          '((1 "rax" "eax" "ax" "al") (2 "rcx" "ecx" "cx" "cl")
            (3 "rdx" "edx" "dx" "dl") (4 "rsi" "esi" "si" "sil")
            (5 "rdi" "edi" "di" "dil") (6 "r8" "r8d" "r8w" "r8b")
            (7 "r9" "r9d" "r9w" "r9b") (8 "r10" "r10d" "r10w" "r10b")
            (9 "r11" "r11d" "r11w" "r11b") (10 "rbx" "ebx" "bx" "bl")
            (11 "r12" "r12d" "r12w" "r12b") (12 "r13" "r13d" "r13w" "r13b")
            (13 "r14" "r14d" "r14w" "r14b") (14 "r15" "r15d" "r15w" "r15b")
            (15 "rbp" "ebp" "bp" "bpl") (16 "rsp" "esp" "sp" "spl"))
          do (setf (aref v id) (vector q d w b)))
    v))

(defun regtoa (id sz)
  (if (>= id +xmm0+) (format nil "xmm~d" (- id +xmm0+))
      (aref (aref *rname* id) sz)))

;;; callee-save registers (amd64_sysv_rclob) for frame parity + save/restore.
(defparameter *rclob* #(10 11 12 13 14))    ; RBX R12 R13 R14 R15

;;; comparison code -> #(true-suffix false-suffix) setcc/jcc (emit.c CMP table,
;;; reindexed to the CL c-encoding: 0 eq,1 ne,2 sge,3 sgt,4 sle,5 slt,6 uge,
;;; 7 ugt,8 ule,9 ult, 10 feq,11 fge,12 fgt,13 fle,14 flt,15 fne,16 fo,17 fuo).
(defparameter *cc-suffix*
  #(#("z" "nz") #("nz" "z") #("ge" "l") #("g" "le") #("le" "g") #("l" "ge")
    #("ae" "b") #("a" "be") #("be" "a") #("b" "ae")
    #("z" "nz") #("ae" "b") #("a" "be") #("?" "?") #("?" "?")
    #("nz" "z") #("np" "p") #("p" "np")
    #("o" "no")))                       ; 18 :jfio (amd64-isel OVERFLOW-JUMP-TESTS)
(defparameter *flag-op-code*
  (let ((h (make-hash-table))) (loop for op across *flag-ops* for c from 0
                                     do (setf (gethash op h) c)) h))
(defparameter *jf-jump-code*
  (let ((h (make-hash-table))) (loop for op across *jf-jumps-vec* for c from 0
                                     do (setf (gethash op h) c)) h))

;;; omap (amd64/emit.c): (op cls-key fmt).  cls-key :a=all, :i=int(w/l), or w/l/s/d.
(defparameter *omap*
  '((:add :a "+add%k %1, %=") (:sub :a "-sub%k %1, %=")
    (:and :i "+and%k %1, %=") (:or :i "+or%k %1, %=") (:xor :i "+xor%k %1, %=")
    (:sar :i "-sar%k %B1, %=") (:shr :i "-shr%k %B1, %=") (:shl :i "-shl%k %B1, %=")
    (:mul :i "+imul%k %1, %=") (:mul :s "+mulss %1, %=") (:mul :d "+mulsd %1, %=")
    (:div :a "-div%k %1, %=")
    (:storel :a "movq %L0, %M1") (:storew :a "movl %W0, %M1")
    (:storeh :a "movw %H0, %M1") (:storeb :a "movb %B0, %M1")
    (:stores :a "movss %S0, %M1") (:stored :a "movsd %D0, %M1")
    ;; not upstream (qbcl #41): class v, unaligned as SBCL's complex-double
    ;; stack slots
    (:storev :a "movupd %D0, %M1")
    (:load :a "mov%k %M0, %=")
    (:loadsw :l "movslq %M0, %L=") (:loadsw :w "movl %M0, %W=") (:loaduw :i "movl %M0, %W=")
    (:loadsh :i "movsw%k %M0, %=") (:loaduh :i "movzw%k %M0, %=")
    (:loadsb :i "movsb%k %M0, %=") (:loadub :i "movzb%k %M0, %=")
    (:extsw :l "movslq %W0, %L=") (:extuw :l "movl %W0, %W=")
    (:extsh :i "movsw%k %H0, %=") (:extuh :i "movzw%k %H0, %=")
    (:extsb :i "movsb%k %B0, %=") (:extub :i "movzb%k %B0, %=")
    (:exts :d "cvtss2sd %0, %=") (:truncd :s "cvtsd2ss %0, %=")
    (:stosi :i "cvttss2si%k %0, %=") (:dtosi :i "cvttsd2si%k %0, %=")
    (:swtof :a "cvtsi2%k %W0, %=") (:sltof :a "cvtsi2%k %L0, %=")
    (:cast :i "movq %D0, %L=") (:cast :a "movq %L0, %D=")
    (:addr :i "lea%k %M0, %=") (:swap :i "xchg%k %0, %1")
    (:sign :l "cqto") (:sign :w "cltd")
    (:xdiv :i "div%k %0") (:xidiv :i "idiv%k %0")
    (:xumul :i "mul%k %0") (:xsmul :i "imul%k %0")
    (:xcmp :s "ucomiss %S0, %S1") (:xcmp :d "ucomisd %D0, %D1") (:xcmp :i "cmp%k %0, %1")
    ;; not upstream (qbcl #41): the signaling compare
    (:xscmp :s "comiss %S0, %S1") (:xscmp :d "comisd %D0, %D1")
    (:xtest :i "test%k %0, %1")))

(defun cls-base* (cls) (if (member cls '(:w :l)) 0 1))
(defun omap-match (op cls)
  (dolist (e *omap*)
    (when (and (eq (first e) op)
               (let ((k (second e)))
                 (or (eq k cls) (and (eq k :i) (= (cls-base* cls) 0)) (eq k :a))))
      (return (third e)))))

;;; emit state
(defstruct (es (:conc-name es-)) stream fn (fp +rsp+) (fsz 0) (nclob 0) leaf (xsave '())
  zero-lanes)                           ; fn-zero-lanes-p

(defun fn-zero-lanes-p (fn)
  "Not upstream (qbcl #41, decision 247): must the lanes above a single or a
double in an XMM register be 0?  SBCL's float code relies on it, and so does a
function that also uses the register whole (class v).  Everywhere else the
scalar moves and conversions are upstream's (movss / movsd, a bare cvt*)."
  (or (lisp-target-p)
      (some (lambda (b) (some (lambda (i) (or (eq (ins-cls i) :v) (eq (ins-op i) :storev)))
                              (blk-ins b)))
            (fn-blocks fn))))

(defvar *amd64-refptrs* nil
  "Extern symbols this module reached through a COFF `.refptr` indirection.")

(defun es-out (e fmt &rest args) (apply #'format (es-stream e) fmt args))

(defun be-emitcon (con e)
  (ecase (con-kind con)
    (:bits (es-out e "~d" (con-rawbits con)))   ; raw bits (a stored fp const)
    (:addr (when (and (thrcon-p con) (tg-elf)) (es-out e "%fs:"))
           (write-string (be-sym-prefix (con-symname con)) (es-stream e))
           (write-string (con-symname con) (es-stream e))
           (when (and (thrcon-p con) (tg-elf)) (es-out e "@tpoff"))
           (unless (zerop (con-off con)) (es-out e "~@d" (con-off con))))))

(defun tg-elf () (not (or (tg-apple) (tg-windows))))

(defun rip-con-p (con)
  "Is CON's symbol addressed from RIP?  Not an `abs` constant, and not a
thread-local on ELF, which is an offset from %fs (amd64/emit.c, SThr)."
  (not (or (abscon-p con) (and (thrcon-p con) (tg-elf)))))

(defun thr-addr-con (i)
  "The thread-local symbol whose address instruction I (:addr, :copy) puts in a
register, on ELF: no `lea` can (it ignores %fs), so the thread's base is read
from %fs:0 first, as amd64/emit.c does.  Nil for any other I."
  (let ((c (ins-arg0 i)))
    (when (tg-elf)
      (when (and (mem-p c) (eq (ins-op i) :addr) (thrcon-p (mem-offset c)))
        (error "emit: address of a thread-local with a register beside it"))
      (when (and (thrcon-p c) (or (eq (ins-op i) :addr) (reg-p (ins-to i))))
        (unless (reg-p (ins-to i)) (error "emit: address of a thread-local into ~s" (ins-to i)))
        c))))

(defun getarg (ch i)
  (ecase ch (#\0 (ins-arg0 i)) (#\1 (ins-arg1 i)) (#\= (ins-to i))))

(defun emit-addr (m e)
  "Render an RMem addressing mode `disp(%base, %index, scale)` (emit.c Mem).
   A slot base folds into the frame-pointer-relative displacement."
  (when (slot-ref-p (mem-base m))
    (let ((offc (mem-offset m)))
      (unless (and offc (not (eq (con-kind offc) :undef)))
        (setf offc (make-con :kind :undef :value 0) (mem-offset m) offc))
      (addcon offc (make-con :kind :bits :value (be-slot (mem-base m) e)) 1)
      (setf (mem-base m) (rg (es-fp e)))))
  (let ((off (mem-offset m)))
    (when (and off (not (eq (con-kind off) :undef))) (be-emitcon off e)))
  (write-char #\( (es-stream e))
  (cond ((mem-base m) (es-out e "%~a" (regtoa (reg-id (mem-base m)) +slong+)))
        ;; an `abs` displacement is absolute, never RIP-relative
        ((let ((o (mem-offset m))) (and o (eq (con-kind o) :addr) (rip-con-p o)))
         (es-out e "%~a" "rip")))
  (when (mem-index m)
    (es-out e ", %~a, ~d" (regtoa (reg-id (mem-index m)) +slong+) (mem-scale m)))
  (write-char #\) (es-stream e)))

(defun emit-ref (ref sz e)
  "Print operand REF at size SZ (emit.c emitf Ref case)."
  (cond
    ((reg-p ref) (es-out e "%~a" (regtoa (reg-id ref) sz)))
    ((slot-ref-p ref) (es-out e "~d(%~a)" (be-slot ref e) (regtoa (es-fp e) +slong+)))
    ((mem-p ref) (emit-addr ref e))
    ((con-p ref) (write-char #\$ (es-stream e)) (be-emitcon ref e))
    (t (error "emit-ref: unhandled ~s" ref))))

(defun emit-mem (ref e)
  "Print a memory operand (%M spec): RMem, RSlot, RCon (rip-relative), or reg."
  (cond
    ((mem-p ref) (emit-addr ref e))
    ((slot-ref-p ref) (es-out e "~d(%~a)" (be-slot ref e) (regtoa (es-fp e) +slong+)))
    ((con-p ref) (be-emitcon ref e)
     (when (and (eq (con-kind ref) :addr) (rip-con-p ref)) (es-out e "(%~a)" "rip")))
    ((reg-p ref) (es-out e "(%~a)" (regtoa (reg-id ref) +slong+)))
    (t (error "emit-mem: unhandled ~s" ref))))

(defun be-slot (ref e)
  "RSlot -> byte offset off the frame pointer (emit.c slot)."
  (let ((s (slot-ref-n ref)) (fn (es-fn e)))
    (cond
      ;; Lisp convention (amd64-sbcl.lisp): incoming stack arguments are below
      ;; rbp (slot -(4+2j) -> -16-8j), and the locals below those.
      ((lisp-fn-p fn)
       (if (< s 0) (* -4 (- s))
           (- (* -4 (- (fn-slot fn) s)) (lisp-argarea fn))))
      ((< s 0) (if (= (es-fp e) +rsp+)
                   (+ (* 4 (- s)) -8 (es-fsz e) (* (es-nclob e) 8))
                   (* 4 (- s))))
      ((= (es-fp e) +rsp+) (+ (* 4 s) (* (es-nclob e) 8)))
      ;; A SysV vararg frame puts the 176-byte register-save area below rbp, so
      ;; locals sit below that.  Win64 spills its four argument registers into
      ;; the caller's shadow space instead, above rbp, so nothing moves here.
      ((and (fn-vararg fn) (not (tg-windows))) (+ -176 (* -4 (- (fn-slot fn) s))))
      (t (* -4 (- (fn-slot fn) s))))))

(defparameter *clstoa* #("l" "q" "ss" "sd" "upd"))   ; %k by cls w/l/s/d (v: qbcl #41)
(defun class-str (cls) (aref *clstoa* (ecase cls (:w 0) (:l 1) (:s 2) (:d 3) (:v 4))))

(defun be-emitf (fmt i e)
  "Interpret an omap format string for instruction I (emit.c emitf)."
  (let ((s (es-stream e)) (p 0) (n (length fmt)))
    (when (and (> n 0) (member (char fmt 0) '(#\+ #\-)))
      (when (and (char= (char fmt 0) #\+) (ref= (ins-arg1 i) (ins-to i)))
        (rotatef (ins-arg0 i) (ins-arg1 i)))
      (be-emitcopy (ins-to i) (ins-arg0 i) (ins-cls i) e)
      (setf p 1))
    (write-char (tab-char) s)
    (flet ((arg-at () (prog1 (getarg (char fmt p) i) (incf p))))
      (loop while (< p n) do
        (let ((c (char fmt p)))
          (incf p)
          (if (char/= c #\%)
              (write-char c s)
              (let ((d (char fmt p)))
                (incf p)
                (case d
                  (#\% (write-char #\% s))
                  (#\k (write-string (class-str (ins-cls i)) s))
                  ((#\0 #\1 #\=) (decf p)
                   (emit-ref (arg-at) (if (kwide (ins-cls i)) +slong+ +sword+) e))
                  ((#\D #\S) (emit-ref (arg-at) +slong+ e))
                  (#\L (emit-ref (arg-at) +slong+ e))
                  (#\W (emit-ref (arg-at) +sword+ e))
                  (#\H (emit-ref (arg-at) +sshort+ e))
                  (#\B (emit-ref (arg-at) +sbyte+ e))
                  (#\M (emit-mem (arg-at) e))
                  (t (error "bad spec %~a" d))))))))
    (write-char #\Newline s)))

(defvar *emit-blk* nil "The block whose instructions are being emitted.")
(defvar *emit-id0* 0 "The function's first block label number.")

(defun nlx-target (b)
  "The jump-in entry that block B's blkaddr names: its :nlx edge's s2."
  (unless (eq (blk-jmp-type b) :nlx) (error "emit: blkaddr in a block not ending in :nlx"))
  ;; nothing may run before the clobber: the jump in would skip no code, but
  ;; any move placed ahead of it would read garbage registers
  (let ((l (blk-s2 b)))
    (unless (and (blk-ins l) (nlx-entry-call-p (first (blk-ins l))))
      (error "emit: jump-in entry @~a does not start with its clobber" (blk-name l)))
    l))

(defun nlx-targets (fn)
  (loop for b in (fn-blocks fn) when (eq (blk-jmp-type b) :nlx) collect (blk-s2 b)))

(defun test-imm-class (i)
  "How narrow the test I with a constant can be (amd64_sbcl only, qbcl #41):
:b for 0..127, :w for a non-negative 32-bit one, whose flags are those of the
wide test; else I's own class.  SBCL writes its tag tests so (test dl, 15)."
  (let ((c (if (con-p (ins-arg0 i)) (ins-arg0 i) (ins-arg1 i))))
    (if (and (string= (target-name *target*) "amd64_sbcl")
             (con-p c) (eq (con-kind c) :bits) (integerp (con-value c)))
        (cond ((<= 0 (con-value c) 127) :b)
              ((<= 0 (con-value c) #x7fffffff) :w)
              (t (ins-cls i)))
        (ins-cls i))))

(defun be-emitcopy (to arg0 cls e)
  (be-emitins (make-ins :op :copy :cls cls :to to :arg0 arg0 :arg1 nil) e))

(defun be-emitins (i e)
  "Emit one instruction (amd64/emit.c emitins), handling special cases."
  (let ((op (ins-op i)))
    (cond
      ((and (member op '(:copy :addr)) (thr-addr-con i))
       (let ((c (ins-arg0 i)) (r (regtoa (reg-id (ins-to i)) +slong+)))
         (es-out e "~Cmovq %fs:0, %~a~%~Cleaq ~a~a@tpoff~:[~@d~;~*~](%~a), %~a~%" (tab-char) r (tab-char)
                 (be-sym-prefix (con-symname c)) (con-symname c) (zerop (con-off c)) (con-off c) r r)))
      ;; keepalive: gcroots.lisp; hold, holdready: backend.lisp (qbcl #11)
      ((member op '(:nop :keepalive :hold :holdready)))
      ((target-op op)                    ; declared target ops (target-ops.lisp)
       (let ((emit (target-op-emit (target-op op))))
         (when (ins-saves i) (emit-saves i e))     ; qbcl #41 decision 280 (amd64-ops.lisp)
         (if (stringp emit) (be-emitf emit i e) (funcall emit i e))
         (when (ins-saves i) (emit-restores i e))))
      ((eq op :copy) (be-emit-copyins i e))
      ((eq op :mul) (be-emit-mul i e))
      ((eq op :sub) (be-emit-sub i e))
      ((eq op :neg) (be-emit-neg i e))
      ((eq op :div) (be-emit-div i e))
      ((eq op :call) (be-emit-call i e))
      ;; non-local exits (amd64-sbcl.lisp, qbcl #18)
      ((eq op :blkaddr)
       (unless (reg-p (ins-to i)) (error "emit: blkaddr into ~s" (ins-to i)))
       (es-out e "~Cleaq ~abb~d(%rip), %~a~%" (tab-char) (tg-asloc)
               (+ *emit-id0* (blk-id (nlx-target *emit-blk*)))
               (regtoa (reg-id (ins-to i)) +slong+)))
      ((eq op :salloc)                    ; dynamic stack alloc: rsp -= size
       (be-emitf "subq %L0, %%rsp" i e)
       (when (ins-to i) (be-emitcopy (ins-to i) (rg +rsp+) :l e)))
      ((and (eq op :addr) (be-emit-addr-op i e)))   ; NIL => fall to the table
      ((eq op :swap) (be-emit-swap i e))
      ((and (eq op :xtest) (not (eq (test-imm-class i) (ins-cls i))))
       (when (con-p (ins-arg1 i)) (rotatef (ins-arg0 i) (ins-arg1 i)))
       (be-emitf (if (eq (test-imm-class i) :b) "testb %B0, %B1" "testl %W0, %W1") i e))
      ((and (es-zero-lanes e) (member op '(:swtof :sltof :exts :truncd)) (member (ins-cls i) '(:s :d)))
       (be-emit-fconv i e))
      ;; not upstream (qbcl #41, decision 247): a word cast to a single is movd,
      ;; 32 bits, the lanes above it 0 (QBE's movq puts the word's high half in
      ;; lane 1: a sign-extended MAKE-SINGLE-FLOAT argument)
      ((and (es-zero-lanes e) (eq op :cast) (eq (ins-cls i) :s)) (be-emitf "movd %W0, %S=" i e))
      ((find op *xsel-ops*) (be-emit-xsel i e))
      ((gethash op *flag-op-code*)
       (let ((suf (aref (aref *cc-suffix* (gethash op *flag-op-code*)) 0)))
         (be-emitf (format nil "set~a %B=~C~Cmovzb%k %B=, %=" suf #\Newline (tab-char)) i e)))
      (t (let ((fmt (omap-match op (ins-cls i))))
           (unless fmt (error "emit: no omap match for ~s(~s)" op (ins-cls i)))
           (be-emitf fmt i e))))))

(defun be-emit-copyins (i e)
  (let ((to (ins-to i)) (a0 (ins-arg0 i)))
    (unless (or (null to) (null a0) (ref= to a0))
      (let ((t0 a0))
        (cond
          ;; not upstream (qbcl #41): class v as SBCL moves complex doubles:
          ;; movapd between registers, movupd to and from memory, memory to
          ;; memory through xmm15 (the encoder's enc-vcopy)
          ((eq (ins-cls i) :v)
           (cond ((and (reg-p to) (reg-p t0)) (be-emitf "movapd %D0, %D=" i e))
                 ((and (slot-ref-p to) (or (slot-ref-p t0) (mem-ref-p t0)))
                  (setf (ins-arg1 i) (rg (+ +xmm0+ 15)))
                  (be-emitf "movupd %0, %1" i e)
                  (be-emitf "movupd %1, %=" i e))
                 (t (be-emitf "movupd %D0, %D=" i e))))
          ;; big / small integer constants into a register: movl for the low half
          ((and (eq (ins-cls i) :l) (con-p t0) (eq (con-kind t0) :bits)
                (reg-p to) (<= 0 (con-rawbits t0) #xffffffff))
           (be-emitf "movl %W0, %W=" i e))
          ;; emit.c: a constant outside imm32 into a slot is two movl
          ((and (eq (ins-cls i) :l) (con-p t0) (eq (con-kind t0) :bits) (slot-ref-p to)
                (not (<= (- (expt 2 31)) (con-rawbits t0) (1- (expt 2 31)))))
           (let ((v (con-rawbits t0)))
             (flet ((s32 (x) (if (>= x #x80000000) (- x #x100000000) x))
                    (half (bits fmt)
                      (be-emitf fmt (make-ins :op :copy :cls :w :to to
                                                        :arg0 (make-con :kind :bits :value bits)
                                                        :arg1 nil)
                                e)))
               (half (s32 (ldb (byte 32 0) v)) "movl %0, %=")
               (half (s32 (ldb (byte 32 32) v)) "movl %0, 4+%="))))
          ;; an `abs` constant is an integer, not an address: `mov%k $s` (the
          ;; t case), which `as` encodes with a 4-byte field
          ((and (reg-p to) (con-p t0) (eq (con-kind t0) :addr) (not (abscon-p t0)))
           (be-win-check-sym t0)
           (be-emitf "lea%k %M0, %=" i e))
          ;; slot<-slot/mem: x86 has no mem->mem mov; bounce through xmm15
          ((and (slot-ref-p to) (or (slot-ref-p t0) (mem-ref-p t0)))
           (setf (ins-cls i) (if (kwide (ins-cls i)) :d :s)
                 (ins-arg1 i) (rg (+ +xmm0+ 15)))
           (be-emitf "mov%k %0, %1" i e)
           (be-emitf "mov%k %1, %=" i e))
          ;; not upstream (qbcl #41, decision 247): a float between registers
          ;; moves the whole register, movaps / movapd as SBCL's float moves
          ;; (enc-fcopy), so the lanes above a single or a double stay 0
          ((and (es-zero-lanes e) (member (ins-cls i) '(:s :d)) (reg-p to) (reg-p t0))
           (be-emitf (if (eq (ins-cls i) :s) "movaps %0, %=" "movapd %0, %=") i e))
          (t (be-emitf "mov%k %0, %=" i e)))))))

(defun be-emit-mul (i e)
  (when (con-p (ins-arg1 i)) (rotatef (ins-arg0 i) (ins-arg1 i)))
  (if (and (= (cls-base* (ins-cls i)) 0) (con-p (ins-arg0 i)) (reg-p (ins-arg1 i)))
      (be-emitf "imul%k %0, %1, %=" i e)
      (be-emitf (omap-match :mul (ins-cls i)) i e)))

(defun be-emit-sub (i e)
  ;; a float sub with to = arg1: as be-emit-div, through xmm15 (the neg+add
  ;; below needs a stashed sign mask for floats)
  (when (and (/= (cls-base* (ins-cls i)) 0)
             (ref= (ins-to i) (ins-arg1 i)) (not (ref= (ins-arg0 i) (ins-to i))))
    (setf (ins-arg1 i) (rg (+ +xmm0+ 15)))
    (be-emitcopy (ins-arg1 i) (ins-to i) (ins-cls i) e)
    (be-emitcopy (ins-to i) (ins-arg0 i) (ins-cls i) e)
    (setf (ins-arg0 i) (ins-to i))
    (return-from be-emit-sub (be-emitf (omap-match :sub (ins-cls i)) i e)))
  (if (and (ref= (ins-to i) (ins-arg1 i)) (not (ref= (ins-arg0 i) (ins-to i))))
      (progn (be-emitins (make-ins :op :neg :cls (ins-cls i)
                                        :to (ins-to i) :arg0 (ins-to i)) e)
             (be-emitf "add%k %0, %=" i e))
      (be-emitf (omap-match :sub (ins-cls i)) i e)))

;;; not upstream (qbcl #41 P6b): the sub an overflow jump (:jfio, :jfiult,
;;; amd64-isel OVERFLOW-JUMP-TESTS) reads the flags of.  Where register
;;; allocation gave its result the subtrahend's register, BE-EMIT-SUB and
;;; ENC-SUB would write neg + add, whose OF and CF are not the sub's (SBCL's
;;; trap handlers read them).  After register allocation it becomes
;;;   xchg to, x     ; to = x, x's register = y
;;;   sub to, x      ; to = x - y, the sub's own flags
;;;   lea x, [to+x]  ; x's register = x again (lea leaves the flags)
;;; isel puts a constant x in a temp; an x in memory is not written that way
;;; (an error: SBCL then keeps stock's code for the component).
(defparameter *overflow-flag-ops* '(:add :sub :neg :mul)
  "The ops OVERFLOW-JUMP-TESTS leaves the flags of to the jump.")

(defun flag-exact-subs (fn)
  (dolist (b (fn-blocks fn))
    (when (member (blk-jmp-type b) '(:jfio :jfiult))
      (let ((cell (let ((last nil))
                    (loop for c on (blk-ins b)
                          when (member (ins-op (car c)) *overflow-flag-ops*) do (setf last c)
                          ;; an ordinary unsigned compare's jump is :jfiult
                          ;; too: it reads the compare's flags, not a sub's
                          when (member (ins-op (car c)) '(:xcmp :xtest)) do (setf last nil))
                    last)))
        (when cell
          (let* ((i (car cell)) (to (ins-to i)) (x (ins-arg0 i)) (cls (ins-cls i)))
            (when (and (eq (ins-op i) :sub) (ref= to (ins-arg1 i)) (not (ref= x to)))
              (unless (reg-p x)
                (error "flag-exact sub: the minuend ~s is no register" x))
              (setf (car cell) (make-ins :op :swap :cls cls :arg0 to :arg1 x)
                    (cdr cell) (list* (make-ins :op :sub :cls cls :to to :arg0 to :arg1 x)
                                      (make-ins :op :addr :cls cls :to x
                                                :arg0 (make-mem :base to :index x :scale 1))
                                      (cdr cell))))))))))

;;; not upstream (qbcl #41): an add whose result is in another register than its
;;; operands is one lea, SBCL's own + VOPs' choice (x86-64/arith.lisp,
;;; FAST-+/FIXNUM=>FIXNUM: ADD where the result shares a register, else LEA),
;;; in place of upstream's mov and add.  lea leaves the flags alone, so an add
;;; whose flags something may read stays: the next instruction that has to do
;;; with flags must be one that sets them, or the block ends in a jump that
;;; reads none.
(defun flags-dead-p (rest b)
  "True if no instruction of the list REST, nor B's jump, reads the flags as
they are before it."
  (dolist (i rest (or (null (blk-jmp-type b))
                      (not (eql 0 (search "JF" (symbol-name (blk-jmp-type b)))))))
    (case (ins-op i)
      ((:xcmp :xtest :add :sub :and :or :xor :mul :neg :call) (return t))
      ((:copy :addr :keepalive :nop :extsw :extuw :extsb :extub :extsh :extuh
        :load :loaduw :loadsw :loadsh :loaduh :loadsb :loadub
        :storel :storew :storeh :storeb :stores :stored :storev))
      (t (return nil)))))

(defun adds-by-lea (fn)
  (flet ((gpr (x) (and (reg-p x) (< (reg-id x) +xmm0+))))
    (dolist (b (fn-blocks fn))
      (loop for c on (blk-ins b)
            for i = (car c) for x = (ins-arg0 i) for y = (ins-arg1 i) for to = (ins-to i)
            when (and (eq (ins-op i) :add) (member (ins-cls i) '(:w :l)) (null (ins-ctx i)))
              do (when (and (con-p x) (gpr y)) (rotatef x y))
                 (when (and (gpr to) (gpr x) (not (ref= to x))
                            (or (and (gpr y) (not (ref= to y)))
                                (and (con-p y) (eq (con-kind y) :bits)
                                     (<= (- (ash 1 31)) (con-rawbits y) (1- (ash 1 31)))))
                            (flags-dead-p (cdr c) b))
                   (when (and (reg-p y) (= (reg-id y) +rsp+)) (rotatef x y)) ; rsp is no index
                   (setf (car c) (make-ins :op :addr :cls (ins-cls i) :to to
                                           :arg0 (if (con-p y)
                                                     (make-mem :base x :offset y)
                                                     (make-mem :base x :index y)))))))))

(defun be-emit-neg (i e)
  (cond ((= (cls-base* (ins-cls i)) 0)
         (unless (ref= (ins-to i) (ins-arg0 i)) (be-emitf "mov%k %0, %=" i e))
         (be-emitf "neg%k %=" i e))
        ;; a float: flip the sign bit with a mask from the pool (emit.c Oneg)
        (t (be-emitcopy (ins-to i) (ins-arg0 i) (ins-cls i) e)
           (es-out e "~Cxorp~a ~afp~d(%rip), %~a~%" (tab-char)
                   (if (eq (ins-cls i) :s) "s" "d") (tg-asloc) (neg-mask (ins-cls i))
                   (regtoa (reg-id (ins-to i)) +slong+)))))

(defun neg-mask (cls)
  "The pool index of the sign bit of class CLS, 16 bytes for xorps / xorpd
(emit.c negmask).  Signed, as con-rawbits gives a constant's bits."
  (stashbits (if (eq cls :s) #x80000000 (- (ash 1 63))) 16))

(defun be-emit-div (i e)
  (when (ref= (ins-to i) (ins-arg1 i))
    (setf (ins-arg1 i) (rg (+ +xmm0+ 15)))
    (be-emitcopy (ins-arg1 i) (ins-to i) (ins-cls i) e)
    (be-emitcopy (ins-to i) (ins-arg0 i) (ins-cls i) e)
    (setf (ins-arg0 i) (ins-to i)))
  (be-emitf (omap-match :div (ins-cls i)) i e))

(defun be-win-check-sym (con)
  "amd64/emit.c: `if (T.windows && con->sym.type != SGlo) die(...)`.  We do
better than upstream for extern (see be-emit-addr-op), but an extern symbol
must reach here as its own :addr instruction -- a bare `lea` of one would be a
link-time constant, which is exactly what it is not.  TLS stays refused."
  (when (and (tg-windows) (con-symtype con))
    (error "emit: extern/thread symbol ~a unsupported here on amd64_win"
           (con-symname con))))

(defun be-sym-prefix (sym)
  "The assembler's symbol prefix, unless the name is already quoted (a quoted
name is emitted verbatim, which is how the fp-pool labels dodge Apple's `_`)."
  (if (and (plusp (length sym)) (char= (char sym 0) #\")) "" (target-assym *target*)))

(defun be-emit-addr-op (i e)
  "amd64/emit.c Oaddr: an address that is NOT a link-time constant, so it cannot
be an `lea` of the symbol.  Returns T when it emitted the load, NIL to leave the
instruction to the omap table (which is the plain-global case).

Upstream dies here for anything but SGlo on amd64_win.  COFF does have an
answer, though, and arm64_win already uses it: the linker synthesises a
`.refptr.<sym>` COMDAT holding the address.  (`__imp_<sym>` would be the
dllimport form, but that needs source-level knowledge the IL does not carry;
`.refptr` works for both.)"
  (let ((c (ins-arg0 i)) (to (ins-to i)))
    (when (and (con-p c) (eq (con-kind c) :addr) (reg-p to) (con-symtype c))
      (let* ((st (con-symtype c))
             (sym (concatenate 'string (be-sym-prefix (con-symname c)) (con-symname c)))
             (rn (regtoa (reg-id to) +slong+)))
        (cond
          ;; mach-o TLS: the operand is the address of the symbol's tlv
          ;; descriptor; isel has already arranged the __tlv_get_addr call
          ;; that turns it into the variable's address (amd64/emit.c Oaddr,
          ;; `T.apple && (sym.type & SThr)`).
          ((and (tg-apple) (member :thr st))
           (es-out e "~Cmovq ~a@tlvp(%rip), %~a~%" (tab-char) sym rn)
           t)
          ((tg-windows)
           (when (member :thr st)
             (error "emit: thread-local ~a unsupported on amd64_win" sym))
           (pushnew sym *amd64-refptrs* :test #'string=)
           (es-out e "~Cmovq .refptr.~a(%rip), %~a~%" (tab-char) sym rn)
           t)
          ;; SExt: load the address out of the GOT.  Shared by ELF and mach-o
          ;; (amd64/emit.c Oaddr case SExt is not apple-gated).  The two ELF TLS
          ;; forms, SThr and SExtThr, are not written here -- isel refuses
          ;; SExtThr, and plain SThr still falls through to the table.
          ((and (member :ext st) (not (member :thr st)))
           (es-out e "~Cmovq ~a@gotpcrel(%rip), %~a~%" (tab-char) sym rn)
           t))))))

(defparameter *mv-receive-text*
  '("jc 1f" "movq %rsp, %rbx" "pushq %rdi" "movl $2, %ecx" "jmp 3f"
    "1: cmpl $6, %ecx" "jg 2f" "movl %ecx, %eax" "shll $2, %eax" "subq %rax, %rsp"
    "2: movq %rdi, -8(%rbx)" "movq %rsi, -16(%rbx)" "movq %rdx, -24(%rbx)" "3:")
  "The receive sequence after an unknown-values call (be-emit-call); its bytes
are *mv-receive-bytes* (amd64-encode.lisp).")

(defun asm-disp-out (d e)
  "Print an assembly routine's NIL-relative displacement D: an integer, a :bits
con, or an `abs` con (`name+off`, a 4-byte field fixed at load time)."
  (cond ((integerp d) (es-out e "~d" d))
        ((abscon-p d) (be-emitcon d e))
        ((and (con-p d) (eq (con-kind d) :bits)) (es-out e "~d" (con-value d)))
        (t (error "emit: assembly routine displacement ~s" d))))

(defun be-emit-call (i e)
  (when (nlx-entry-call-p i) (return-from be-emit-call))   ; emits nothing
  (when (asmcall-p i)                    ; SBCL assembly routine (amd64-sbcl.lisp)
    (let ((cc (asmcall-cc (call-ref-val (ins-arg1 i)))))
      (es-out e "~Ccallq *" (tab-char))
      (asm-disp-out (ins-arg0 i) e)
      (es-out e "(%r12)~%")
      (when cc
        (es-out e "~Cset~a %al~%~Cmovzbl %al, %eax~%" (tab-char)
                (aref #("o" "no" "b" "ae" "e" "ne" "be" "a" "s" "ns" "p" "np" "l" "ge" "le" "g") cc)
                (tab-char))))
    (return-from be-emit-call))
  (let ((a0 (ins-arg0 i)))
    ;; Lisp call: only now hand the callee its frame (amd64-sbcl.lisp) -- the
    ;; allocator may have put rbp-relative reloads anywhere before this point.
    (when (lisp-call-ins-p i)
      (es-out e "~Cmovq %~a, %rbp~%" (tab-char) (regtoa +lisp-newfp-reg+ +slong+)))
    (cond
      ((con-p a0)
       ;; A call needs no indirection on COFF: the linker resolves a direct
       ;; `callq` to another object, and synthesises the thunk when the target
       ;; turns out to be imported.  Only TLS has no answer.
       (when (and (eq (con-kind a0) :addr) (tg-windows) (member :thr (con-symtype a0)))
         (error "emit: thread-local ~a unsupported on amd64_win" (con-symname a0)))
       (es-out e "~Ccallq " (tab-char)) (be-emitcon a0 e)
       ;; mach-o resolves through a stub the linker synthesises, so `@plt` is an
       ;; ELF-only decoration (emit.c: SExt && !T.apple).
       (when (and (eq (con-kind a0) :addr) (member :ext (con-symtype a0))
                  (not (tg-apple)) (not (tg-windows)))
         (es-out e "@plt"))
       (write-char #\Newline (es-stream e)))
      ((reg-p a0) (be-emitf "callq *%L0" i e))
      (t (error "emit: invalid call argument")))
    ;; Lisp call: a callee returning multiple values (CF set) has left RSP
    ;; below the values it put on the stack and RBX at RSP-before-the-frame;
    ;; reset RSP there, as SBCL's single-value callers do (default-unknown-
    ;; values, x86-64/call.lisp).  Without it each such call leaks stack.
    (when (lisp-call-ins-p i)
      (if (lisp-mask-mvrecv-p (call-ref-val (ins-arg1 i)))
          ;; an unknown-values call (qbcl #14): SBCL's receive-unknown-values
          ;; (x86-64/call.lisp, not tls-based-mv-return) -- one value (CF
          ;; clear) is pushed; 0-3 values (RSP = RBX, the frame burnt) get
          ;; room below RBX; then the register values are stored there.
          ;; After it: RBX = start, RCX = count, values at [RBX-8], ...,
          ;; RSP = RBX - 8*count.
          (dolist (l *mv-receive-text*) (es-out e "~C~a~%" (tab-char) l))
          (unless (lisp-mask-unboxed-p (call-ref-val (ins-arg1 i)))
            (es-out e "~Ccmovcq %rbx, %rsp~%" (tab-char)))))))


(defun fconv-zero-first-p (i)
  "Does conversion I zero its destination first (decision 247; the encoder too)?"
  (and (member (ins-op i) '(:swtof :sltof :exts :truncd))
       (not (ref= (ins-to i) (ins-arg0 i)))))

(defun fconv-shuf-after-p (i)
  (and (eq (ins-op i) :truncd) (ref= (ins-to i) (ins-arg0 i))))

(defun be-emit-fconv (i e)
  "Not upstream (qbcl #41, decision 247): a conversion to a float as SBCL's
VOPs write it, so the lanes above the result are 0 (enc-fconv): xorps /
xorpd of the destination first unless it is the source, and after a
cvtsd2ss in place a shufps $252."
  (let ((z (if (eq (ins-cls i) :s) "xorps" "xorpd")))
    (when (fconv-zero-first-p i) (be-emitf (format nil "~a %=, %=" z) i e))
    (be-emitf (omap-match (ins-op i) (ins-cls i)) i e)
    (when (fconv-shuf-after-p i) (be-emitf "shufps $252, %=, %=" i e))))

(defun be-emit-swap (i e)
  (if (= (cls-base* (ins-cls i)) 0)
      (be-emitf (omap-match :swap (ins-cls i)) i e)
      (let ((x15 (rg (+ +xmm0+ 15))))
        (be-emitcopy x15 (ins-arg0 i) (ins-cls i) e)
        (be-emitcopy (ins-arg0 i) (ins-arg1 i) (ins-cls i) e)
        (be-emitcopy (ins-arg1 i) x15 (ins-cls i) e))))

(defun be-emit-xsel (i e)
  (let* ((c (position (ins-op i) *xsel-ops*))
         (suf0 (aref (aref *cc-suffix* c) 0))
         (suf1 (aref (aref *cc-suffix* c) 1)))
    (if (ref= (ins-to i) (ins-arg1 i))
        (be-emitf (format nil "cmov~a %0, %=" suf0) i e)
        (progn (unless (ref= (ins-to i) (ins-arg0 i)) (be-emitf "mov %0, %=" i e))
               (be-emitf (format nil "cmov~a %1, %=" suf1) i e)))))

;;; ------------------------------------------------------- frame + prologue
;;; sysv_framesz and winabi_framesz are the same computation over a different
;;; callee-save set, minus one term: the SysV vararg register-save area lives
;;; inside the frame, Win64's spill target is the caller's shadow space.
;;; Win64 makes xmm6-xmm15 callee-save, but the register model (amd64_winabi_rsave, upstream
;;; too) counts XMM6-XMM14 among the caller-save ones and takes xmm15 as the scratch: a function
;;; called from C would hand back its caller's xmm6-xmm15 changed. Those of them a function
;;; touches are saved whole (movups, 16 bytes each) below its slots, and come back before `leave`.
;;; Calls between QBE functions do not need it (every xmm is clobbered across a call there).
(defun be-uses-xmm15-p (fn)
  "Whether FN may go through xmm15: every float instruction may (a reversed sub or div, a
negation, a swap, a copy into a slot), and so does an integer copy from memory into a slot."
  (loop for b = (fn-start fn) then (blk-link b) while b
        thereis (some (lambda (i)
                        (or (member (ins-cls i) '(:s :d :v))
                            (and (eq (ins-op i) :copy) (slot-ref-p (ins-to i))
                                 (or (slot-ref-p (ins-arg0 i)) (mem-p (ins-arg0 i))))))
                      (blk-ins b))))

(defun be-win-xsave (fn)
  "The xmm registers (ids) FN saves in its frame: none outside Win64."
  (when (tg-windows)
    (append (let ((used '()))            ; fn-reg has the call-clobbered ones too: the operands
              (loop for b = (fn-start fn) then (blk-link b) while b
                    do (dolist (i (blk-ins b))
                         (dolist (r (list (ins-to i) (ins-arg0 i) (ins-arg1 i)))
                           (when (and (reg-p r) (<= (+ +xmm0+ 6) (reg-id r) (+ +xmm0+ 14)))
                             (pushnew (reg-id r) used)))))
              (sort used #'<))
            (when (be-uses-xmm15-p fn) (list +xmm15+)))))

(defun be-xsave-offset (e j)
  "The rbp offset of the J-th saved xmm register: below the slots, 16 bytes each."
  (- (* -4 (logand (+ (fn-slot (es-fn e)) 3) -4)) (* 16 (1+ j))))

(defun be-framesz (e)
  "amd64/emit.c sysv_framesz / winabi_framesz: stack bytes to reserve (and the xmm registers
a Win64 function saves, see be-win-xsave)."
  (when (lisp-fn-p (es-fn e))
    ;; slot 2 + incoming stack args + locals, 16-aligned so rsp stays aligned
    ;; (rbp is 16-aligned on entry: newFP = the caller's aligned rsp - 16)
    (return-from be-framesz
      (setf (es-fsz e) (logand (+ (lisp-argarea (es-fn e)) (* 4 (fn-slot (es-fn e))) 15)
                               -16))))
  (setf (es-xsave e) (be-win-xsave (es-fn e)))
  (let* ((fn (es-fn e)) (o 0) (f (fn-slot fn)) (rclob (tg-rclob)))
    (unless (es-leaf e)
      (loop for rc across rclob do (setf o (logxor o (ash (fn-reg fn) (- rc)))))
      (setf o (logand o 1)))
    (setf f (logand (+ f 3) -4))
    (when (and (> f 0) (= (es-fp e) +rsp+) (= (fn-salign fn) 4)) (incf f 2))
    (setf (es-fsz e)
          (+ (* 4 f) (* 8 o) (* 16 (length (es-xsave e)))
             (if (tg-windows) 0 (* 176 (if (fn-vararg fn) 1 0)))))))

(defun be-emit-epilogue (e &optional retref)
  (let ((s (es-stream e)) (fn (es-fn e)) (rclob (tg-rclob)))
    ;; Lisp convention: no callee-saves; `leave` also undoes any salloc.  CF
    ;; tells a CF-reading caller (SBCL's own code) single (0) or multiple (1)
    ;; values; leave and ret keep the flags.  RCX holds the count as a fixnum,
    ;; and r11 is free here, so CF = (RCX != fixnum 1) is `neg (rcx - 2)`.
    (when (and (lisp-fn-p fn) retref (keywordp (call-ref-con retref)))
      ;; qbcl #41 decision 295: an inline terminator (amd64-sbcl.lisp)
      (dolist (l (fourth (inline-terminator-of (call-ref-con retref)))) (format s "~C~a~%" (tab-char) l))
      (return-from be-emit-epilogue))
    (when (and (lisp-fn-p fn) retref (lisp-mask-asmjmp-p (call-ref-val retref)))
      ;; a return through an SBCL assembly routine (qbcl #14): it takes the
      ;; frame down itself (return-multiple, tail-call-variable, unwind)
      (format s "~Cjmpq *" (tab-char))
      (asm-disp-out (or (call-ref-con retref) (asmjmp-disp (call-ref-val retref))) e)
      (format s "(%r12)~%")
      (return-from be-emit-epilogue))
    (when (and (lisp-fn-p fn) retref (lisp-mask-tail-p (call-ref-val retref)))
      ;; a tail call (amd64-sbcl.lisp): the callee reuses this frame
      (format s "~Cpushq 8(%rbp)~%~Cjmpq *%r11~%" (tab-char) (tab-char))
      (return-from be-emit-epilogue))
    (when (lisp-fn-p fn)
      (ecase (if retref (lisp-mask-cf (call-ref-val retref)) 0)
        (0 (format s "~Cleave~%~Cclc~%" (tab-char) (tab-char)))
        ;; a `lisp unboxed function` (qbcl #41): KNOWN-RETURN, CF untouched
        (3 (format s "~Cleave~%" (tab-char)))
        ;; multiple values: RBX = RSP before our frame (rbp+16), which a
        ;; caller resets RSP to when CF is set (SBCL's convention:
        ;; return-multiple sets it, assembly/x86-64/assem-rtns.lisp)
        (1 (format s "~Cleaq 16(%rbp), %rbx~%~Cleave~%~Cstc~%" (tab-char) (tab-char) (tab-char)))
        (2 (format s "~Cleaq 16(%rbp), %rbx~%~Cleaq -2(%rcx), %r11~%~Cnegq %r11~%~Cleave~%" (tab-char) (tab-char) (tab-char) (tab-char))))
      (format s "~Cret~%" (tab-char))
      (return-from be-emit-epilogue))
    ;; a dynalloc function moved rsp; restore it to the fixed frame before leave
    (when (fn-dynalloc fn)
      (format s "~Cmovq %rbp, %rsp~%~Csubq $~d, %rsp~%" (tab-char) (tab-char)
              (+ (es-fsz e) (* (es-nclob e) 8))))
    (loop for k from (1- (length rclob)) downto 0
          for rc = (aref rclob k)
          when (logbitp rc (fn-reg fn))
          do (format s "~Cpopq %~a~%" (tab-char) (regtoa rc +slong+)))
    (loop for x in (es-xsave e) for j from 0
          do (format s "~Cmovups ~d(%rbp), %~a~%" (tab-char) (be-xsave-offset e j) (regtoa x +slong+)))
    (cond ((= (es-fp e) +rbp+) (format s "~Cleave~%" (tab-char)))
          ((> (es-fsz e) 0) (format s "~Caddq $~d, %rsp~%" (tab-char) (es-fsz e))))
    (format s "~Cret~%" (tab-char))))

(defconstant +ncmpi+ 10 "NCmpI: integer comparison codes come before the float ones.")

(defun be-emit-jmp (b e id0)
  "Emit B's terminator; return the lbl flag for the next block (emit.c switch)."
  (let ((s (es-stream e)) (l (tg-asloc)))
    (case (blk-jmp-type b)
      (:hlt (format s "~Cud2~%" (tab-char)) t)
      (:ret0 (be-emit-epilogue e (blk-jmp-arg b)) t)
      ;; :nlx (after a blkaddr) goes on to s1 only; s2 is the jump-in entry.
      ;; :argcheck (qbcl #11) likewise: the prologue jumps to s2
      ((:jmp :nlx :argcheck) (cond ((not (eq (blk-s1 b) (blk-fallthrough b)))
                          (format s "~Cjmp ~abb~d~%" (tab-char) l (+ id0 (blk-id (blk-s1 b)))) t)
                         (t nil)))
      (t (let ((c (gethash (blk-jmp-type b) *jf-jump-code*)) (n 1))
           (let ((d (target-jump (blk-jmp-type b)))) ; declared (target-ops.lisp)
             (when d
               (format s "~C~a~%" (tab-char) (target-jump-emit d))
               (return-from be-emit-jmp t)))
           (unless c (error "emit: unhandled jump ~s" (blk-jmp-type b)))
           ;; amd64_winabi_emitfn additionally always takes the swapped form for
           ;; a float comparison (`|| c >= NCmpI`): the negated float condition
           ;; is not the complement, since unordered makes both false.
           (if (or (eq (blk-fallthrough b) (blk-s2 b))
                   (and (tg-windows) (>= c +ncmpi+))
                   ;; not upstream (qbcl #41, worklog 283; the encoder's
                   ;; plan-term likewise): neither falls through and s1 is a
                   ;; loop's back edge, s2 not -- the jcc takes the back edge
                   (and (lisp-target-p)
                        (not (eq (blk-fallthrough b) (blk-s1 b)))
                        (<= (blk-id (blk-s1 b)) (blk-id b))
                        (> (blk-id (blk-s2 b)) (blk-id b))))
               (progn (rotatef (blk-s1 b) (blk-s2 b)) (setf n 0))
               (setf n 1))
           (format s "~Cj~a ~abb~d~%" (tab-char) (aref (aref *cc-suffix* c) n) l
                   (+ id0 (blk-id (blk-s2 b))))
           (cond ((not (eq (blk-s1 b) (blk-fallthrough b)))
                  (format s "~Cjmp ~abb~d~%" (tab-char) l (+ id0 (blk-id (blk-s1 b)))) t)
                 (t nil)))))))

(defun be-emit-fn (fn stream id0)
  "Emit one function's assembly; returns the next label counter (id0)."
  (let* ((leaf (notany (lambda (b) (some (lambda (i) (eq (ins-op i) :call)) (blk-ins b)))
                       (fn-blocks fn)))
         (e (make-es :stream stream :fn fn :leaf leaf :zero-lanes (fn-zero-lanes-p fn))))
    (format stream ".text~%.balign 16~%")
    (let ((pfx (be-sym-prefix (fn-name fn))))
      (when (fn-export fn) (format stream ".globl ~a~a~%" pfx (fn-name fn)))
      ;; a `lisp` function has no endbr64: SBCL's own code has none, and its
      ;; disassembler cannot decode it, which breaks every tool that walks
      ;; code as instructions (editcore's ELF split, qbcl P3 elfcore.test)
      (if (lisp-fn-p fn)
          (format stream "~a~a:~%" pfx (fn-name fn))
          (format stream "~a~a:~%~Cendbr64~%" pfx (fn-name fn) (tab-char))))
    ;; Win64 varargs: the four integer argument registers go into the shadow
    ;; space the CALLER reserved, i.e. above the return address -- so this has
    ;; to happen before the rbp frame is pushed, and the ABI pass has already
    ;; duplicated float arguments into those registers.
    (when (and (tg-windows) (fn-vararg fn))
      (loop for rid in (list +rcx+ +rdx+ +r8+ +r9+)
            for off from #x8 by 8
            do (format stream "~Cmovq %~a, 0x~x(%rsp)~%" (tab-char) (regtoa rid +slong+) off)))
    (cond
      ;; Lisp convention: the caller already set rbp to our frame and stored
      ;; its own rbp at [rbp]; move the return address `call` pushed into the
      ;; slot above it, then put rsp below the frame.
      ((lisp-fn-p fn)
       (setf (es-fp e) +rbp+)
       (format stream "~Cpopq 8(%rbp)~%" (tab-char))
       ;; not upstream (qbcl #11): `argcheck`, before rsp moves (amd64-sbcl.lisp)
       (let ((bad (lisp-argcheck-target fn)))
         (when bad
           (write-string (lisp-argcheck-text (fn-argcheck fn)
                                             (format nil "~abb~d" (tg-asloc) (+ id0 (blk-id bad))))
                         stream))))
      ((or (not leaf) (fn-vararg fn) (fn-dynalloc fn) (be-win-xsave fn))
       (setf (es-fp e) +rbp+)
       (format stream "~Cpushq %rbp~%~Cmovq %rsp, %rbp~%" (tab-char) (tab-char)))
      (t (setf (es-fp e) +rsp+)))
    (be-framesz e)
    (cond ((lisp-fn-p fn)
           ;; `&more` (qbcl #17, amd64-sbcl.lisp): the prologue sets rsp itself,
           ;; never above an argument it has not moved yet
           (if (fn-lispmore fn)
               (write-string (lisp-more-prologue-text (es-fsz e) (fn-lispmore fn)) stream)
               (format stream "~Cleaq -~d(%rbp), %rsp~%" (tab-char) (es-fsz e))))
          ((> (es-fsz e) 0) (format stream "~Csubq $~d, %rsp~%" (tab-char) (es-fsz e))))
    ;; SysV variadic: save the argument registers into the frame's register-save
    ;; area (amd64/emit.c: RDI..R9 at -176(%rbp), XMM0..7 above them)
    (when (and (fn-vararg fn) (not (tg-windows)))
      (let ((o -176))
        (dolist (rid (list +rdi+ +rsi+ +rdx+ +rcx+ +r8+ +r9+))
          (format stream "~Cmovq %~a, ~d(%rbp)~%" (tab-char) (regtoa rid +slong+) o)
          (incf o 8))
        (dotimes (n 8)
          (format stream "~Cmovaps %xmm~d, ~d(%rbp)~%" (tab-char) n o)
          (incf o 16))))
    (loop for x in (es-xsave e) for j from 0
          do (format stream "~Cmovups %~a, ~d(%rbp)~%" (tab-char) (regtoa x +slong+) (be-xsave-offset e j)))
    (unless (lisp-fn-p fn)                ; the Lisp convention saves nothing
      (loop for rc across (tg-rclob)
            when (logbitp rc (fn-reg fn))
            do (format stream "~Cpushq %~a~%" (tab-char) (regtoa rc +slong+))
               (incf (es-nclob e))))
    (let ((lbl nil) (l (tg-asloc)) (*emit-id0* id0)
          ;; jump-in entries, and argcheck's @bad (qbcl #11): reached from
          ;; outside the block order, so always labelled
          (entries (let ((bad (and (fn-argcheck fn) (blk-s2 (fn-start fn)))))
                     (if bad (cons bad (nlx-targets fn)) (nlx-targets fn)))))
      (loop for b = (fn-start fn) then (blk-link b) while b do
        ;; not upstream (qbcl #11 S5): the gap a layout segment asks for, as
        ;; the encoder leaves it (one-byte NOPs); the block before jumps
        (let ((gap (blk-segment-gap b)))
          (when (plusp gap) (format stream ".skip ~d, 0x90~%" gap)))
        (when (or lbl (> (length (blk-preds b)) 1) (member b entries))
          ;; amd64_winabi_emitfn has no loop-header alignment; only the SysV
          ;; emitter pads a block that a back edge reaches.
          ;; not upstream (qbcl #41, worklog 283): on amd64_sbcl only after a
          ;; block that does not fall through (LBL), so the padding is never
          ;; executed
          (when (and (not (tg-windows)) (or lbl (not (lisp-target-p)))
                     (some (lambda (p) (>= (blk-id p) (blk-id b))) (blk-preds b)))
            (format stream ".p2align 4~%"))
          (format stream "~abb~d:~%" l (+ id0 (blk-id b))))
        (let ((*emit-blk* b)) (dolist (i (blk-ins b)) (be-emitins i e)))
        (setf lbl (be-emit-jmp b e id0))))
    ;; elf_emitfnfin -- ELF only: amd64_winabi_emitfn emits no symbol-size
    ;; footer at all, and the shared emitfn skips it when T.apple.
    (when (eq (tg-objfmt) :elf)
      (format stream ".type ~a, @function~%.size ~a, .-~a~%" (fn-name fn) (fn-name fn) (fn-name fn)))
    (format stream "/* end function ~a */~%~%" (fn-name fn))
    (+ id0 (fn-nblk fn))))

;;; ------------------------------------------------------------ module driver
(defun be-backend-pipeline (fn)
  "Full amd64 backend (mirrors main.c for T.cansel=1), through simpljmp."
  (fill-cfg fn) (fill-use fn)
  ;; not upstream (class o, gcroots.lisp): class `o` as written, before copies go away
  (when (gcr-has-o-p fn) (gcr-check-classes fn t))
  ;; not upstream (qbcl #14/#18): a function with jump-in entries keeps its
  ;; stack slots in memory.  An entry sees what was live at its blkaddr;
  ;; a value stored after that point reaches the entry only through memory
  ;; (C's volatile-across-setjmp rule, nlx-design.md), so slots are not
  ;; promoted to temps, loads are not forwarded from stores, and slots are
  ;; not coalesced: none of those passes sees the unwinder's edges.
  (let ((nlx (some (lambda (b) (eq (blk-jmp-type b) :nlx)) (fn-blocks fn))))
    (unless nlx (promote fn)) (fill-use fn)
    ;; not upstream (qbcl #11): the temps before SSA, for dbg-snapshot
    (let ((n0 (fn-ntmp fn)))
      (ssa fn) (fill-use fn)
      (dbg-snapshot fn n0))   ; not upstream (qbcl #11 S3): debug points, dbglive.lisp
    (fill-alias fn) (unless nlx (loadopt fn)) (fill-use fn) (fill-alias fn)
    (unless nlx (coalesce fn)))
  (fill-use fn) (fill-dom fn)
  (gvn fn) (fill-cfg fn)
  ;; not upstream (qbcl #41, worklog 285): before simplcfg and ifconvert
  ;; amd64_sbcl only: the other amd64 targets stay upstream's pipeline
  (when (string= (target-name *target*) "amd64_sbcl")
    (fill-use fn) (when (thread-phi-const-jnz fn) (fill-cfg fn) (fill-use fn))
    (when (thread-repeated-jnz fn) (fill-cfg fn) (fill-use fn)))
  (simplcfg fn)
  (fill-use fn) (fill-dom fn) (gcm fn) (fill-use fn)
  (ifconvert fn) (fill-cfg fn) (fill-use fn) (fill-dom fn)
  ;; not upstream (class o, gcroots.lisp): objects and derived pointers, `o` lowered to `l`
  (gcroots fn)
  ;; not upstream (qbcl #41, worklog 285): after gcroots, where mkobj /
  ;; objbits are copies; not with jump-in entries (memory is how a value
  ;; reaches them, as loadopt above)
  (unless (or (not (string= (target-name *target*) "amd64_sbcl"))
              (some (lambda (b) (eq (blk-jmp-type b) :nlx)) (fn-blocks fn)))
    (when (plusp (drop-redundant-frame-stores fn)) (fill-use fn)))
  ;; abi1/isel through the target, as main.c's func() does -- amd64_sysv and
  ;; amd64_win share every other pass but differ here.
  (funcall (target-abi1 *target*) fn) (simpl fn) (fill-cfg fn) (fill-use fn)
  (funcall (target-isel *target*) fn)
  (materialize-regs fn)
  (fill-cfg fn)
  (argholds-plan fn)  ; not upstream (qbcl #11): `holdargs` (backend.lisp)
  (be-fill-live fn) (fill-loop fn) (fill-cost fn)
  (dbg-final-live fn) ; not upstream (qbcl #11 S3)
  (spill fn)
  ;; not upstream (qbcl #41, worklog 294): amd64_sbcl only
  (when (string= (target-name *target*) "amd64_sbcl") (sink-reloads fn))
  (rega fn)
  (flag-exact-subs fn) ; not upstream (qbcl #41 P6b): an overflow jump's sub
  (when (string= (target-name *target*) "amd64_sbcl") (adds-by-lea fn)) ; not upstream (qbcl #41)
  (argholds-check fn) ; not upstream (qbcl #11): nothing wrote a held home
  ;; not upstream (gcroots.lisp): measurement only
  (gcr-write-stats fn)
  (fill-cfg fn) (simpljmp fn) (fill-cfg fn)
  ;; not upstream (qbcl #41, worklog 291): amd64_sbcl only
  (when (string= (target-name *target*) "amd64_sbcl") (place-blocks fn)))

(defun emit-refptrs (stream)
  "Define the `.refptr.<sym>` COMDATs that be-emit-addr-op's COFF form reads.
One discardable .rdata section per symbol, holding its address -- the shape the
platform toolchain uses, so duplicates across objects fold together.

The arm64_win twin (a64-emit-refptrs) declares the COMDAT through `.section`
attributes (`,discard,.refptr.<sym>`).  That is aarch64 gas; the i386/x86-64 PE
backend does not parse it and reports `junk at end of line` on the .section
line.  There the COMDAT is a separate `.linkonce discard` directive, which is
also what mingw's own gcc emits.  Both produce the same LINK_ONCE_DISCARD
section, so the difference is purely assembler dialect."
  (dolist (s (sort (copy-list *amd64-refptrs*) #'string<))
    (format stream ".section~C.rdata$.refptr.~a,\"dr\"~%.globl~C.refptr.~a~%~
                    .linkonce~Cdiscard~%.p2align~C3~%.refptr.~a:~%~C.quad~C~a~%"
            (tab-char) s (tab-char) s (tab-char) (tab-char) s (tab-char) (tab-char) s)))

(defparameter *macho-litsec*
  #("__TEXT,__literal4,4byte_literals"
    "__TEXT,__literal8,8byte_literals"
    "__TEXT,__literal16,16byte_literals")
  "macho_emitfin: read-only literal sections, indexed by log2(size)-2.")

(defun emit-fin (stream)
  "emit.c elf_emitfin / macho_emitfin / pe_emitfin: the pool of stashed fp
   constants, grouped by size (16/8/4) but labelled by insertion index.  ELF and
   PE put everything in .rodata; mach-o has one literal section per size.  The
   trailing GNU-stack note is be-emit-module's business."
  (when (> (fill-pointer *stash*) 0)
    (format stream "/* floating point constants */~%")
    (loop for lg from 4 downto 2 do
      (dotimes (i (fill-pointer *stash*))
        (let ((b (aref *stash* i)))
          (when (= (cdr b) (ash 1 lg))
            (format stream ".section ~a~%.p2align ~d~%~afp~d:"
                    (if (eq (tg-objfmt) :macho)
                        (aref *macho-litsec* (- lg 2))
                        ".rodata")
                    lg (tg-asloc) i)
            (ecase lg
              ;; the upper quad: a class v constant's (qbcl #41), else 0
              (4 (format stream "~%~c.quad ~d~%~c.quad ~d~%~%" (tab-char) (norm-i64 (ldb (byte 64 0) (car b)))
                         (tab-char) (ldb (byte 64 64) (max 0 (car b)))))
              (3 (format stream "~%~c.quad ~d~%~%" (tab-char) (car b)))
              (2 (format stream "~%~c.int ~d~%~%" (tab-char) (s32* (car b)))))))))))

(defun be-emit-data (d s)
  "Emit one data definition (emit.c emitdat / emitlnk), everything to .data.
Apple thread-locals get the mach-o tlv machinery (emit.c emitlnk, `T.apple &&
l->thread`): the symbol itself is a descriptor record in __thread_vars whose
resolver __tlv_bootstrap hands out the address of the `$tlv$init` template."
  (let ((pfx (be-sym-prefix (dat-name d)))
        (sfx (if (and (tg-apple) (dat-thread d)) "$tlv$init" "")))
    (cond
      ((and (tg-apple) (dat-thread d))
       (format s ".section __DATA,__thread_vars,thread_local_variables~%")
       (format s "~a~a:~%~C.quad __tlv_bootstrap~%~C.quad 0~%~C.quad ~a~a~a~%~%"
               pfx (dat-name d) (tab-char) (tab-char) (tab-char) pfx (dat-name d) sfx)
       (format s ".section __DATA,__thread_data,thread_local_regular~%"))
      ((dat-thread d) (format s ".section .tdata,\"awT\",@progbits~%"))
      (t (format s ".data~%")))
    (format s ".balign ~d~%" (dat-align d))
    (when (dat-export d) (format s ".globl ~a~a~%" pfx (dat-name d)))
    (format s "~a~a~a:~%" pfx (dat-name d) sfx))
  (dolist (it (dat-items d))
    (ecase (first it)
      (:int (destructuring-bind (size value) (rest it)
              (let ((decl (ecase size (1 ".byte") (2 ".short") (4 ".int") (8 ".quad")))
                    (v (if (= size 8) (norm-i64 value)
                           (logand value (1- (ash 1 (* 8 size)))))))
                (format s "~C~a ~d~%" (tab-char) decl v))))
      (:str (format s "~C.ascii ~a~%" (tab-char) (second it)))
      (:ref (destructuring-bind (size name off) (rest it)
              (format s "~C~a ~a~a~@[~a~]~%" (tab-char) (if (= size 8) ".quad" ".int")
                      (be-sym-prefix name) name
                      (unless (zerop off) (format nil "~@d" off)))))
      (:zero (format s "~C.zero ~d~%" (tab-char) (second it)))))
  (format s "~%"))

(defvar *amd64-sysv-target*)             ; amd64-targ.lisp gives it its value
(defun be-emit-module (module &optional (*target* *amd64-sysv-target*))
  "Run the backend per function and return the module's assembly string.
*target* selects the machine (defaults to amd64 SysV)."
  (let ((s (make-string-output-stream)) (id0 0))
    (setf *tmp-counter* 0)
    (reset-stash) (setf *amd64-refptrs* nil)
    (dolist (fn (module-funcs module))
      (be-backend-pipeline fn)
      (setf id0 (be-emit-fn fn s id0)))
    (dolist (d (module-data module)) (be-emit-data d s))
    (emit-refptrs s)
    (emit-fin s)
    ;; elf_emitfin's trailer; pe_emitfin and macho_emitfin have none.
    (when (eq (tg-objfmt) :elf)
      (format s ".section .note.GNU-stack,\"\",@progbits~%"))
    (get-output-stream-string s)))
