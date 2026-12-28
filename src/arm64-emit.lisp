;;;; arm64-emit.lisp --- arm64 (Apple / mach-o) assembly emission (G4).
;;;; Mirrors arm64/emit.c: omap table, emitf format interpreter, loadcon/
;;;; loadaddr, framelayout, and arm64_emitfn.  Replaces the naive arm64.lisp
;;;; path once spill/rega have produced a register-allocated function.
;;;;
;;;; Apple conventions (T_arm64_apple): `_`/`L` prefixes, `.balign`, `hint #34`,
;;;; stp/ldp x29,x30 frame, mach-o literal sections for the fp pool.

(in-package #:qbe)

(declaim (special *arm64-apple-target* *arm64-rclob*))    ; arm64-targ.lisp
(defvar *a64-refptrs* nil
  "Extern symbols this module reached through a COFF `.refptr` indirection.")

;;; ------------------------------------------------------------ register names
;;; arm64/emit.c rname: register id + class -> assembler name.  V31 is a scratch
;;; fp register used by the store-of-immediate fixup (isel never allocates it).
(defconstant +a64-v31+ #x1fffffff)

(defun a64-rname (r k)
  "arm64/emit.c rname."
  (cond
    ((= r +a64-sp+) "sp")
    ((<= +a64-r0+ r +a64-lr+)
     (ecase k (:w (format nil "w~d" (- r +a64-r0+)))
              ((:x :l :m) (format nil "x~d" (- r +a64-r0+)))))
    ((<= +a64-v0+ r (+ +a64-v0+ 30))
     (ecase k (:s (format nil "s~d" (- r +a64-v0+)))
              ((:x :d) (format nil "d~d" (- r +a64-v0+)))))
    ((= r +a64-v31+)
     (ecase k (:s "s31") (:d "d31")))
    (t (error "arm64 emit: invalid register ~d" r))))

;;; ------------------------------------------------------------------ E state
(defstruct (ae (:conc-name ae-)) stream fn (frame 0) (padding 0))

(defun ae-out (e fmt &rest args) (apply #'format (ae-stream e) fmt args))

(defun a64-scratch ()
  "The emitters' integer scratch register: IP1, unless the target says."
  (or (target-raw-scratch *target*) +a64-ip1+))

;;; ------------------------------------------------------------------ omap
;;; arm64/emit.c omap: (op cls fmt).  cls is :ki (Kw/Kl), :ka (all), or a
;;; specific class; a Ki entry matches an integer instruction class.
(defparameter *a64-omap*
  `((:add :ki "add %=, %0, %1") (:add :ka "fadd %=, %0, %1")
    (:sub :ki "sub %=, %0, %1") (:sub :ka "fsub %=, %0, %1")
    (:neg :ki "neg %=, %0")     (:neg :ka "fneg %=, %0")
    (:and :ki "and %=, %0, %1") (:or :ki "orr %=, %0, %1")
    (:xor :ki "eor %=, %0, %1")
    (:sar :ki "asr %=, %0, %1") (:shr :ki "lsr %=, %0, %1")
    (:shl :ki "lsl %=, %0, %1")
    (:mul :ki "mul %=, %0, %1") (:mul :ka "fmul %=, %0, %1")
    (:div :ki "sdiv %=, %0, %1") (:div :ka "fdiv %=, %0, %1")
    (:udiv :ki "udiv %=, %0, %1")
    (:rem :ki ,(format nil "sdiv %?, %0, %1~%~Cmsub~C%=, %?, %1, %0" (tab-char) (tab-char)))
    (:urem :ki ,(format nil "udiv %?, %0, %1~%~Cmsub~C%=, %?, %1, %0" (tab-char) (tab-char)))
    (:copy :ki "mov %=, %0") (:copy :ka "fmov %=, %0")
    (:swap :ki ,(format nil "mov %?, %0~%~Cmov~C%0, %1~%~Cmov~C%1, %?" (tab-char) (tab-char) (tab-char) (tab-char)))
    (:swap :ka ,(format nil "fmov %?, %0~%~Cfmov~C%0, %1~%~Cfmov~C%1, %?" (tab-char) (tab-char) (tab-char) (tab-char)))
    (:storeb :w "strb %W0, %M1") (:storeh :w "strh %W0, %M1")
    (:storew :w "str %W0, %M1")  (:storel :w "str %L0, %M1")
    (:stores :w "str %S0, %M1")  (:stored :w "str %D0, %M1")
    (:loadsb :ki "ldrsb %=, %M0") (:loadub :ki "ldrb %W=, %M0")
    (:loadsh :ki "ldrsh %=, %M0") (:loaduh :ki "ldrh %W=, %M0")
    (:loadsw :w "ldr %=, %M0")    (:loadsw :l "ldrsw %=, %M0")
    (:loaduw :ki "ldr %W=, %M0")  (:load :ka "ldr %=, %M0")
    (:extsb :ki "sxtb %=, %W0") (:extub :ki "uxtb %W=, %W0")
    (:extsh :ki "sxth %=, %W0") (:extuh :ki "uxth %W=, %W0")
    (:extsw :ki "sxtw %L=, %W0") (:extuw :ki "mov %W=, %W0")
    (:exts :d "fcvt %=, %S0") (:truncd :s "fcvt %=, %D0")
    (:cast :w "fmov %=, %S0") (:cast :l "fmov %=, %D0")
    (:cast :s "fmov %=, %W0") (:cast :d "fmov %=, %L0")
    (:stosi :ka "fcvtzs %=, %S0") (:stoui :ka "fcvtzu %=, %S0")
    (:dtosi :ka "fcvtzs %=, %D0") (:dtoui :ka "fcvtzu %=, %D0")
    (:swtof :ka "scvtf %=, %W0") (:uwtof :ka "ucvtf %=, %W0")
    (:sltof :ka "scvtf %=, %L0") (:ultof :ka "ucvtf %=, %L0")
    (:call :w "blr %L0")
    (:acmp :ki "cmp %0, %1") (:acmn :ki "cmn %0, %1")
    (:afcmp :ka "fcmpe %0, %1"))
  "arm64/emit.c omap (flag<cc> entries are generated separately).")

(defparameter *a64-omap-flags*
  ;; arm64/emit.c CMP(X): flag<cc> -> "cset %=, <cond>".  Index by the combined
  ;; compare code (matches *flag-ops* / *cmp-codes* ordering 0..17).
  #("eq" "ne" "ge" "gt" "le" "lt" "cs" "hi" "ls" "cc"
    "eq" "ge" "gt" "ls" "mi" "ne" "vc" "vs")
  "cset condition per compare code.")

(defun a64-omap-match (op cls)
  "Return the format string for OP at result class CLS (arm64/emit.c omap loop)."
  (let ((fi (position op *flag-ops*)))
    (when fi (return-from a64-omap-match
               (format nil "cset %=, ~a" (aref *a64-omap-flags* fi)))))
  (dolist (row *a64-omap* (error "arm64 emit: no omap match for ~s(~s)" op cls))
    (destructuring-bind (o c fmt) row
      (when (and (eq o op)
                 (or (eq c cls) (eq c :ka)
                     (and (eq c :ki) (= (cls-base cls) 0))))
        (return fmt)))))

;;; ------------------------------------------------------------------ slots
(defun a64-oslot-base (fn)
  "Not upstream: where FN's object slots start, above the ordinary ones."
  (logand (+ (fn-slot fn) 1) -2))

(defun a64-nslot (fn)
  "FN's slots, the object ones included, in 4-byte units."
  (if (zerop (fn-oslot fn)) (fn-slot fn) (+ (a64-oslot-base fn) (fn-oslot fn))))

(defun a64-swap-scratch (i)
  "The register the swap I goes through.  Not upstream: two objects swap
through the reserved boxed one, where the GC sees the one in passing."
  (cond ((/= (cls-base (ins-cls i)) 0) +a64-v31+)
        ((not (tg-banks)) (a64-scratch))
        (t (let ((k0 (reg-bank (reg-id (ins-arg0 i)))) (k1 (reg-bank (reg-id (ins-arg1 i)))))
             (unless (= k0 k1) (error "qbe: a swap of an object and a word"))
             (if (= k0 2) (target-boxed-scratch *target*) (a64-scratch))))))

(defun a64-slot (r e)
  "arm64/emit.c slot: RSlot R -> byte offset off x29."
  (let ((s (slot-ref-n r)) (fn (ae-fn e)))
    (cond
      ((lisp-fn-p fn) (nth-value 1 (sa-slot r fn))) ; not upstream (arm64-sbcl.lisp)
      ((>= s +oslot0+)                 ; not upstream (qbcl #41, P7): an object
       (+ 16 (ae-padding e) (* 4 (+ (a64-oslot-base fn) (- s +oslot0+)))))
      ((= s -1) (+ 16 (ae-frame e)))
      ((< s 0) (+ 16 (ae-frame e)
                  (if (fn-vararg fn) (tg-vararg-save) 0)
                  (- (+ s 2))))
      (t (+ 16 (ae-padding e) (* 4 s))))))

(defun a64-slot-base (r e)
  "The register slot R is addressed from: x29 (not upstream: a Lisp function's
ordinary slots, sp; arm64-sbcl.lisp)."
  (if (lisp-fn-p (ae-fn e)) (values (sa-slot r (ae-fn e))) +a64-fp+))

;;; ------------------------------------------------------------------ emitf
(defun a64-getarg (ch i)
  (ecase ch (#\0 (ins-arg0 i)) (#\1 (ins-arg1 i)) (#\= (ins-to i))))

(defun a64-emit1-imm (r e k)
  "Print the second operand of an add/sub/cmp (arm64/emit.c emitf '%1' RCon)."
  (declare (ignore k))
  (let* ((c r) (n (con-rawbits c)))
    (cond
      ((/= 0 (ash n -24)) (ae-out e "#~d" n))            ; logimm (asserted by qbe)
      ((/= 0 (logand n #xfff000)) (ae-out e "#~d, lsl #12" (ash n -12)))
      (t (ae-out e "#~d" n)))))

(defun a64-emitf (fmt i e)
  "arm64/emit.c emitf: interpret an omap format string for instruction I."
  (let ((s (ae-stream e)) (p 0) (n (length fmt)) (sp nil))
    (write-char (tab-char) s)
    (loop while (< p n) do
      (let ((c (char fmt p)) (k (ins-cls i)))    ; k resets to i->cls per '%' group
        (incf p)
        (cond
          ((char= c (tab-char)) (write-char (tab-char) s))         ; explicit tab from ~C
          ((char= c #\%)
           ;; a '%' introduces a spec that may be prefixed by class modifiers
           ;; W/L/S/D (arm64/emit.c goto Switch), so loop until the real spec.
           (loop
             (let ((d (char fmt p)))
               (incf p)
               (case d
                 (#\W (setf k :w)) (#\L (setf k :l)) (#\S (setf k :s)) (#\D (setf k :d))
                 (#\? (write-string (a64-rname (if (eq (ins-op i) :swap) (a64-swap-scratch i)
                                                    (if (= (cls-base (ins-cls i)) 0) (a64-scratch) +a64-v31+))
                                                (ins-cls i)) s)
                      (return))
                 ((#\= #\0) (write-string (a64-rname (reg-id (a64-getarg d i)) k) s) (return))
                 (#\1 (let ((r (ins-arg1 i)))
                        (if (reg-p r)
                            (write-string (a64-rname (reg-id r) k) s)
                            (if (member (ins-op i) '(:and :or :xor :shl :shr :sar)) ; not upstream (sa-sel-imm)
                                (ae-out e "#~d" (ldb (byte (if (kwide k) 64 32) 0) (con-rawbits r)))
                                (a64-emit1-imm r e k))))
                      (return))
                 (#\M (let* ((mc (char fmt p)) (r (a64-getarg mc i)))
                        (incf p)
                        (cond ((reg-p r) (ae-out e "[~a]" (a64-rname (reg-id r) :l)))
                              ((slot-ref-p r) (ae-out e "[~a, ~d]" (a64-rname (a64-slot-base r e) :l) (a64-slot r e)))
                              ;; not upstream (arm64-sbcl.lisp, sa-fold-addresses)
                              ((mem-p r) (ae-out e "[~a, ~a]" (a64-rname (reg-id (mem-base r)) :l)
                                                 (if (mem-index r)
                                                     (a64-rname (reg-id (mem-index r)) :l)
                                                     (con-value (mem-offset r)))))
                              (t (error "arm64 emit: unhandled %M ref ~s" r))))
                      (return))
                 (t (error "arm64 emit: bad spec %~a" d))))))
          ;; a space before the first operand column becomes a tab
          ((and (char= c #\Space) (not sp)) (write-char (tab-char) s) (setf sp t))
          (t (write-char c s)))))
    (write-char #\Newline s)))

;;; ------------------------------------------------------------------ loadaddr
(defun a64-loadaddr (c rn e)
  "arm64/emit.c loadaddr: materialize a symbol address into register name RN."
  (let* ((st (con-symtype c))
         (tmpl (cond
                 ((member :thr st)
                  (cond
                    ((tg-apple)
                     "~Cadrp~CR, S@tlvppage~%~Cldr~CR, [R, S@tlvppageoff]~%")
                    ;; SExtThr: upstream dies too ("extern thread unavailable")
                    ((member :ext st)
                     (error "arm64 emit: extern thread unavailable on arm64"))
                    ((eq (tg-objfmt) :elf)
                     ;; local-exec TLS: thread base out of tpidr_el0, then the
                     ;; symbol's offset in two tprel halves (arm64/emit.c).
                     "~Cmrs~CR, tpidr_el0~%~Cadd~CR, R, #:tprel_hi12:SO, lsl #12~%~Cadd~CR, R, #:tprel_lo12_nc:SO~%")
                    (t (error "arm64 emit: TLS unsupported on ~a"
                              (target-name *target*)))))
                 ((member :ext st)
                  ;; Reaching an extern symbol's address needs one indirection
                  ;; through a linker-built pointer.  Same two instructions
                  ;; everywhere; only the name of the pointer differs.
                  (ecase (tg-objfmt)
                    (:macho "~Cadrp~CR, S@gotpage~%~Cldr~CR, [R, S@gotpageoff]~%")
                    ;; COFF has no GOT; the linker synthesises a `.refptr.<sym>`
                    ;; COMDAT holding the address (a dllimport would be
                    ;; `__imp_<sym>`, but that needs source-level knowledge the
                    ;; IL does not carry, and .refptr works for both).
                    (:coff "~Cadrp~CR, .refptr.S~%~Cldr~CR, [R, #:lo12:.refptr.S]~%")
                    (:elf "~Cadrp~CR, :got:S~%~Cldr~CR, [R, #:got_lo12:S]~%")))
                 (t                              ; SGlo: plain global
                  (cond
                    ((lisp-target-p) "~Cadr~CR, SO~%") ; not upstream: near
                    ((tg-apple)
                      "~Cadrp~CR, S@pageO~%~Cadd~CR, R, S@pageoffO~%")
                    (t "~Cadrp~CR, SO~%~Cadd~CR, R, #:lo12:SO~%")))))
         (l (con-symname c))
         (pfx (if (and (> (length l) 0) (char= (char l 0) #\")) "" (target-assym *target*)))
         (out (ae-stream e)) (i 0) (m (length tmpl)))
    ;; a64-emit-fin defines the .refptr COMDATs this function referenced.
    (when (and (member :ext st) (eq (tg-objfmt) :coff))
      (pushnew (concatenate 'string pfx l) *a64-refptrs* :test #'string=))
    (loop while (< i m) do
      (let ((ch (char tmpl i)))
        (incf i)
        (cond
          ((char= ch #\~) (let ((d (char tmpl i))) (incf i)
                            (ecase d (#\C (write-char (tab-char) out)) (#\% (write-char #\Newline out)))))
          ((char= ch #\R) (write-string rn out))
          ((char= ch #\S) (write-string pfx out) (write-string l out))
          ((char= ch #\O) (unless (zerop (con-off c)) (ae-out e "+~d" (con-off c))))
          (t (write-char ch out)))))))

;;; ------------------------------------------------------------------ loadcon
(defun a64-emit-loadcon (c r k e)
  "arm64/emit.c loadcon: materialize constant C into register id R at class K."
  (let ((rn (a64-rname r k)))
    (when (eq (con-kind c) :addr)
      (a64-loadaddr c (a64-rname r :l) e)
      (return-from a64-emit-loadcon))
    (let* ((w (kwide k)) (n (con-rawbits c)))
      (unless w (setf n (s32* n)))
      (if (or (= (logior n #xffff) -1) (arm64-logimm n k))
          (ae-out e "~Cmov~C~a, #~d~%" (tab-char) (tab-char) rn n)
          (progn
            (ae-out e "~Cmov~C~a, #~d~%" (tab-char) (tab-char) rn (logand n #xffff))
            (let ((sh 16) (nn (ash n -16)))
              (loop while (/= nn 0) do
                (when (or (and (not w) (= sh 32)) (= sh 64)) (return))
                (ae-out e "~Cmovk~C~a, #0x~x, lsl #~d~%" (tab-char) (tab-char) rn (logand nn #xffff) sh)
                (setf nn (ash nn -16)) (incf sh 16))))))))

;;; ------------------------------------------------------------------ fixarg
(defun a64-emit-fixarg (i argn sz tid e)
  "arm64/emit.c fixarg: if arg ARGN is a far slot, materialize its address into
register TID (or return t when TID<0 = 'no scratch available')."
  (let ((r (if (= argn 0) (ins-arg0 i) (ins-arg1 i))))
    (when (slot-ref-p r)
      (let ((s (a64-slot r e)))
        (when (> s (* sz 4095))
          (when (< tid 0) (return-from a64-emit-fixarg t))
          (a64-emitins (make-ins :op :addr :cls :l :to (a64rg tid) :arg0 r :arg1 nil) e)
          (if (= argn 0) (setf (ins-arg0 i) (a64rg tid)) (setf (ins-arg1 i) (a64rg tid))))))
    nil))

;;; ------------------------------------------------------------------ emitins
(defun a64-emitins (i e)
  "arm64/emit.c emitins: emit one instruction, handling the special cases."
  (when (sa-literal-load-p i)           ; not upstream (arm64-sbcl.lisp)
    (multiple-value-bind (word name k) (sa-literal-load i)
      (declare (ignore word))
      (return-from a64-emitins
        (ae-out e "~C~a~C~a, ~a~%" (tab-char) name (tab-char) (a64-rname (reg-id (ins-to i)) k) (sa-symbol (ins-arg0 i))))))
  (when (a64-vec-move-p i)              ; not upstream (arm64-vec.lisp)
    (return-from a64-emitins (a64-vec-move e i)))
  (let ((op (ins-op i)))
    (case op
      ((:nop :keepalive :hold :holdready))
      (:blkaddr (sa-text (sa-blkaddr i (ae-fn e)) e))    ; not upstream (arm64-sbcl.lisp)
      (:dbgloc)                                          ; debug info: skipped
      (:copy (a64-emit-copyins i e))
      (:addr
       (let ((rn (a64-rname (reg-id (ins-to i)) :l)) (sl (a64-slot (ins-arg0 i) e))
             (base (a64-rname (a64-slot-base (ins-arg0 i) e) :l)))
         (cond
           ((<= sl 4095) (ae-out e "~Cadd~C~a, ~a, #~d~%" (tab-char) (tab-char) rn base sl))
           ((<= sl 65535)
            (ae-out e "~Cmov~C~a, #~d~%~Cadd~C~a, ~a, ~a~%" (tab-char) (tab-char) rn sl (tab-char) (tab-char) rn base rn))
           (t (ae-out e "~Cmov~C~a, #~d~%~Cmovk~C~a, #~d, lsl #16~%~Cadd~C~a, ~a, ~a~%"
                      (tab-char) (tab-char) rn (logand sl #xffff) (tab-char) (tab-char) rn (ash sl -16)
                      (tab-char) (tab-char) rn base rn)))))
      (:call
       (when (sa-call-p i)              ; not upstream: SBCL's Lisp call
         (return-from a64-emitins (sa-text (sa-call i) e)))
       (if (not (con-p (ins-arg0 i)))
           (a64-emitins-table i e)
           (let ((c (ins-arg0 i)))
             (when (or (not (eq (con-kind c) :addr)) (member :thr (con-symtype c))
                       (/= (con-off c) 0))
               (error "arm64 emit: invalid call argument"))
             (let* ((l (con-symname c))
                    (pfx (if (char= (char l 0) #\") "" (target-assym *target*))))
               (ae-out e "~Cbl~C~a~a~%" (tab-char) (tab-char) pfx l)))))
      (:salloc
       (a64-emitf "sub sp, sp, %0" i e)
       (when (ins-to i) (a64-emitf "mov %=, sp" i e)))
      (t (let ((impl (target-op-impl op :arm64))) ; declared (target-ops.lisp)
           (cond ((null impl) (a64-emitins-table i e))
                 ((stringp (target-impl-emit impl)) (a64-emitf (target-impl-emit impl) i e))
                 (t (funcall (target-impl-emit impl) i e))))))))

(defun a64-emitins-table (i e)
  "The default emitins path (arm64/emit.c `default:`): fix far load/store slots,
then look the op up in omap."
  (let ((op (ins-op i)))
    (when (isload-op op)
      (a64-emit-fixarg i 0 (loadsz i) (a64-scratch) e))
    (when (isstore-op op)
      (let ((tid (tg-store-tmp)))
        (when (a64-emit-fixarg i 1 (storesz i) tid e)
          ;; the address needs a scratch but only IP1 is free and it may hold the
          ;; value; bounce the value through V31, then re-fix with IP1.
          (when (and (reg-p (ins-arg0 i)) (= (reg-id (ins-arg0 i)) (a64-scratch)))
            (ae-out e "~Cfmov~C~a31, ~a~%" (tab-char) (tab-char)
                    (if (eq (ins-cls i) :w) "s" "d") (a64-rname (a64-scratch) (if (eq (ins-cls i) :w) :w :l)))
            (setf (ins-arg0 i) (a64rg +a64-v31+)
                  (ins-op i) (aref #(:storew :storel :stores :stored) (cls-code (ins-cls i)))))
          (a64-emit-fixarg i 1 (storesz i) (a64-scratch) e))))
    (a64-emitf (a64-omap-match (ins-op i) (ins-cls i)) i e)))

(defun a64-emit-copyins (i e)
  "arm64/emit.c emitins Ocopy case."
  (let ((to (ins-to i)) (a0 (ins-arg0 i)))
    (cond
      ((and to a0 (ref= to a0)))                         ; nop copy
      ((null to))                       ; not upstream: only keeps A0's register (arm64_sbcl isel)
      ((slot-ref-p to)                                   ; copy into a slot -> store
       (let ((r to))
         (unless (reg-p a0)
           (setf (ins-to i) (a64rg (a64-scratch)))
           (a64-emitins i e)
           (setf (ins-arg0 i) (ins-to i)))
         (setf (ins-op i) (aref #(:storew :storel :stores :stored) (cls-code (ins-cls i)))
               (ins-cls i) :w (ins-arg1 i) r)
         (a64-emitins i e)))
      (t
       (cond
         ((con-p a0) (a64-emit-loadcon a0 (reg-id to) (ins-cls i) e))
         ((slot-ref-p a0) (setf (ins-op i) :load) (a64-emitins i e))
         (t (a64-emitins-table i e)))))))

;;; ------------------------------------------------------------------ framelayout
(defun a64-framelayout (e)
  "arm64/emit.c framelayout: compute e->frame and e->padding from callee-saves,
spill slots, and locals."
  (let ((fn (ae-fn e)) (o 0))
    (loop for rc across *arm64-rclob*
          do (incf o (logand 1 (ash (fn-reg fn) (- rc)))))
    (let ((f (logand (+ (a64-nslot fn) 3) -4)))
      (incf o (logand o 1))
      (setf (ae-padding e) (* 4 (- f (a64-nslot fn)))
            (ae-frame e) (+ (* 4 f) (* 8 o))))))

;;; ------------------------------------------------------------------ fn emit
(defparameter *a64-jf-cc*
  ;; arm64/emit.c ctoa: #(taken untaken) condition suffixes per compare code.
  #(#("eq" "ne") #("ne" "eq") #("ge" "lt") #("gt" "le") #("le" "gt") #("lt" "ge")
    #("cs" "cc") #("hi" "ls") #("ls" "hi") #("cc" "cs")
    #("eq" "ne") #("ge" "lt") #("gt" "le") #("ls" "hi") #("mi" "pl") #("ne" "eq")
    #("vc" "vs") #("vs" "vc")))

(defvar *a64-id0* 0 "Running block-label counter across a module's functions.")

(defun a64-emit-prologue (e)
  (when (lisp-fn-p (ae-fn e))           ; not upstream (arm64-sbcl.lisp)
    (return-from a64-emit-prologue (sa-text (sa-prologue (ae-fn e)) e)))
  ;; The variadic register save area sits between the frame and the incoming
  ;; stack arguments, which is exactly where a64-slot already places slot -1, so
  ;; allocating it is just a bigger frame.
  (let* ((fn (ae-fn e))
         (vsave (if (fn-vararg fn) (tg-vararg-save) 0))
         ;; :gpr (win) carves its save area out of the stp-allocated frame;
         ;; :regsave (AAPCS64) pushes its own 192 bytes before the frame below.
         (frame (+ (ae-frame e)
                   (if (eq (tg-vararg-abi) :regsave) 0 vsave))))
    ;; Windows grows the stack through guard pages, so a frame of a page or more
    ;; must touch every page on the way down -- `mov x15,#(n/16); bl __chkstk;
    ;; sub sp,sp,x15,lsl #4` -- or the store that skips the guard page faults.
    ;; Implementing it here needs the prologue restructured: `bl` clobbers x30,
    ;; so the {x29,x30} pair has to be saved BEFORE the probe, which puts it at
    ;; the top of the frame (as clang does) and makes the frame sp-relative
    ;; rather than x29-relative.  Until then, refuse: a compile-time error beats
    ;; an access violation at run time.
    (let ((probe (tg-stack-probe)))
      (when (and probe (>= (+ frame 16) probe))
        (abi-unsupported
         (format nil "arm64_win frame of ~d bytes needs a __chkstk stack probe"
                 (+ frame 16)))))
    (ae-out e "~Chint~C#34~%" (tab-char) (tab-char))
    ;; AAPCS64 varargs: push the whole register save area -- q7..q0, then the
    ;; x-register pairs -- so it sits between the incoming stack arguments and
    ;; the frame (arm64/emit.c `if (e->fn->vararg && !T.apple)`).  Memory
    ;; ascending: x0..x7 (64 bytes), q0..q7 (128 bytes).
    (when (and (fn-vararg fn) (eq (tg-vararg-abi) :regsave))
      (loop for n from 7 downto 0
            do (ae-out e "~Cstr~Cq~d, [sp, -16]!~%" (tab-char) (tab-char) n))
      (loop for n from 7 downto 1 by 2
            do (ae-out e "~Cstp~Cx~d, x~d, [sp, -16]!~%" (tab-char) (tab-char) (1- n) n)))
    (cond
      ((<= (+ frame 16) 512)
       (ae-out e "~Cstp~Cx29, x30, [sp, -~d]!~%" (tab-char) (tab-char) (+ frame 16)))
      ((<= frame 4095)
       (ae-out e "~Csub~Csp, sp, #~d~%~Cstp~Cx29, x30, [sp, -16]!~%" (tab-char) (tab-char) frame (tab-char) (tab-char)))
      ((<= frame 65535)
       (ae-out e "~Cmov~Cx16, #~d~%~Csub~Csp, sp, x16~%~Cstp~Cx29, x30, [sp, -16]!~%"
               (tab-char) (tab-char) frame (tab-char) (tab-char) (tab-char) (tab-char)))
      (t (ae-out e "~Cmov~Cx16, #~d~%~Cmovk~Cx16, #~d, lsl #16~%~Csub~Csp, sp, x16~%~Cstp~Cx29, x30, [sp, -16]!~%"
                 (tab-char) (tab-char) (logand frame #xffff) (tab-char) (tab-char) (ash frame -16)
                 (tab-char) (tab-char) (tab-char) (tab-char))))
    (ae-out e "~Cmov~Cx29, sp~%" (tab-char) (tab-char))
    ;; Windows varargs: spill x0-x7 into that area, immediately below the
    ;; incoming stack arguments, so va_list walks one contiguous array of
    ;; 8-byte slots across the register half and the stack half.  x0-x7 are
    ;; still pristine here -- the par copies have not run yet.
    (when (and (fn-vararg fn) (eq (tg-vararg-abi) :gpr))
      (let ((base (+ 16 (ae-frame e))))            ; = a64-slot of S-1
        (unless (<= (+ base 56) 32760)             ; stp imm7 is scaled by 8
          (abi-unsupported "arm64_win vararg save area beyond stp range"))
        (loop for n from 0 below 8 by 2
              do (ae-out e "~Cstp~Cx~d, x~d, [x29, ~d]~%" (tab-char) (tab-char)
                         n (1+ n) (+ base (* 8 n))))))
    ;; save callee-clobbered registers into the top of the frame
    (let ((sc (floor (- (ae-frame e) (ae-padding e)) 4)))
      (loop for rc across *arm64-rclob*
            when (logbitp rc (fn-reg fn))
            do (decf sc 2)
               (a64-emitins (make-ins
                              :op (if (>= rc +a64-v0+) :stored :storel) :cls :w
                              :to nil :arg0 (a64rg rc) :arg1 (make-slot-ref sc)) e)))))

(defun a64-emit-epilogue (e)
  (let ((fn (ae-fn e)))
    (let ((sc (floor (- (ae-frame e) (ae-padding e)) 4)))
      (loop for rc across *arm64-rclob*
            when (logbitp rc (fn-reg fn))
            do (decf sc 2)
               (a64-emitins (make-ins
                              :op :load :cls (if (>= rc +a64-v0+) :d :l)
                              :to (a64rg rc) :arg0 (make-slot-ref sc) :arg1 nil) e)))
    (when (fn-dynalloc fn) (ae-out e "~Cmov sp, x29~%" (tab-char)))
    (let ((o (+ (ae-frame e) 16)))
      (when (fn-vararg fn) (incf o (tg-vararg-save)))
      (cond
        ((<= o 504) (ae-out e "~Cldp~Cx29, x30, [sp], ~d~%" (tab-char) (tab-char) o))
        ((<= (- o 16) 4095)
         (ae-out e "~Cldp~Cx29, x30, [sp], 16~%~Cadd~Csp, sp, #~d~%" (tab-char) (tab-char) (tab-char) (tab-char) (- o 16)))
        ((<= (- o 16) 65535)
         (ae-out e "~Cldp~Cx29, x30, [sp], 16~%~Cmov~Cx16, #~d~%~Cadd~Csp, sp, x16~%"
                 (tab-char) (tab-char) (tab-char) (tab-char) (- o 16) (tab-char) (tab-char)))
        (t (ae-out e "~Cldp~Cx29, x30, [sp], 16~%~Cmov~Cx16, #~d~%~Cmovk~Cx16, #~d, lsl #16~%~Cadd~Csp, sp, x16~%"
                   (tab-char) (tab-char) (tab-char) (tab-char) (logand (- o 16) #xffff) (tab-char) (tab-char) (ash (- o 16) -16)
                   (tab-char) (tab-char)))))
    (ae-out e "~Cret~%" (tab-char))))

(defun a64-block-label (e id) (declare (ignore e)) (format nil "~a~d" (tg-asloc) id))

;;; Not upstream (qbcl #11 S5): the gap a layout segment asks for
;;; (target-ops.lisp, blk-segment-gap), here whole instructions.
(defun a64-segment-gap (b)
  (let ((gap (blk-segment-gap b)))
    (unless (zerop (mod gap 4)) (error "qbe: a gap of ~d bytes, not whole instructions" gap))
    gap))

(defun a64-emit-jmp (b e lbl)
  "Emit B's terminator; return the next-block lbl flag (arm64/emit.c switch)."
  (declare (ignore lbl))
  (case (blk-jmp-type b)
    (:hlt (ae-out e "~Cbrk~C#1000~%" (tab-char) (tab-char)) t)
    (:ret0 (if (lisp-fn-p (ae-fn e))    ; not upstream (arm64-sbcl.lisp)
               (sa-text (sa-epilogue b (ae-fn e)) e)
               (a64-emit-epilogue e))
     t)
    (:nlxret (sa-text (sa-nlxret) e) t) ; not upstream, as :nlx and :argcheck
    ((:jmp :nlx :argcheck)              ; :nlx, :argcheck: s2 is reached otherwise
          (cond ((not (eq (blk-s1 b) (blk-fallthrough b)))
                 (ae-out e "~Cb~C~a~%" (tab-char) (tab-char)
                         (a64-block-label e (+ *a64-id0* (blk-id (blk-s1 b))))) t)
                (t nil)))
    (t (let ((cc (a64-jmp-code (blk-jmp-type b))) (n 1))
         (when (or (< cc 0) (> cc 17)) (error "arm64 emit: unhandled jump ~s" (blk-jmp-type b)))
         (if (eq (blk-fallthrough b) (blk-s2 b))
             (progn (rotatef (blk-s1 b) (blk-s2 b)) (setf n 0))
             (setf n 1))
         (ae-out e "~Cb~a~C~a~%" (tab-char) (aref (aref *a64-jf-cc* cc) n) (tab-char)
                 (a64-block-label e (+ *a64-id0* (blk-id (blk-s2 b)))))
         (cond ((not (eq (blk-s1 b) (blk-fallthrough b)))
                (ae-out e "~Cb~C~a~%" (tab-char) (tab-char)
                        (a64-block-label e (+ *a64-id0* (blk-id (blk-s1 b))))) t)
               (t nil))))))

(defun a64-jmp-code (jt)
  "Compare code (0..17) of a Jjf<cc> jump type, else -1."
  (or (position jt *jf-jumps-vec*) -1))

(defun a64-be-emit-fn (fn stream)
  "arm64/emit.c arm64_emitfn: emit one function."
  (let ((e (make-ae :stream stream :fn fn)))
    ;; function link (emitfnlnk / emitlnk): text section, Apple 4-byte align,
    ;; globl, label — all at column 0.
    (ae-out e ".text~%")
    (cond ((tg-apple) (ae-out e ".balign 4~%"))
          ((eq (tg-objfmt) :elf) (ae-out e ".balign 16~%")))
    (let* ((name (fn-name fn))
           (pfx (target-assym *target*)))
      (when (fn-export fn) (ae-out e ".globl ~a~a~%" pfx name))
      (ae-out e "~a~a:~%" pfx name))
    (a64-framelayout e)
    (a64-emit-prologue e)
    (let ((lbl nil))
      (loop for b = (fn-start fn) then (blk-link b) while b do
        (let ((gap (a64-segment-gap b)))  ; not upstream
          (when (plusp gap) (ae-out e ".rept ~d~%~Cnop~%.endr~%" (/ gap 4) (tab-char))))
        (when (or lbl (> (length (blk-preds b)) 1))
          (ae-out e "~a~d:~%" (tg-asloc) (+ *a64-id0* (blk-id b))))
        (dolist (i (blk-ins b)) (a64-emitins i e))
        (setf lbl (a64-emit-jmp b e lbl))))
    ;; elf_emitfnfin (arm64/emit.c: `if (!T.apple)`) -- ELF only; the COFF
    ;; assembler has no .type/.size and arm64_win never emitted them.
    (when (eq (tg-objfmt) :elf)
      (let ((sym (format nil "~a~a" (target-assym *target*) (fn-name fn))))
        (ae-out e ".type ~a, @function~%.size ~a, .-~a~%" sym sym sym))
      ;; main.c prints this for every target; only the ELF output is ever
      ;; diffed against the oracle, so only it carries the cosmetics.
      (ae-out e "/* end function ~a */~%~%" (fn-name fn)))
    (incf *a64-id0* (fn-nblk fn))))

;;; ------------------------------------------------------------ backend driver
(defun a64-backend-pipeline (fn)
  "Full arm64 backend (main.c func, T.cansel=0 -> NO ifconvert): abi0,
SSA, mid-end, abi1, isel, then spill/rega and simpljmp."
  ;; not upstream (class o, gcroots.lisp): class `o` is amd64 only until the bank split (stage 3)
  (when (and (gcr-has-o-p fn) (not (tg-banks)))
    (error "qbe: class o is not supported on ~a: ~a" (target-name *target*) (fn-name fn)))
  (funcall (target-abi0 *target*) fn)
  (fill-cfg fn) (fill-use fn)
  (when (gcr-has-o-p fn) (gcr-check-classes fn t))
  (promote fn) (fill-use fn)
  ;; not upstream (qbcl #11): the temps before SSA, for dbg-snapshot
  (let ((n0 (fn-ntmp fn)))
    (ssa fn) (fill-use fn)
    (dbg-snapshot fn n0))   ; not upstream (qbcl #11 S3): debug points, dbglive.lisp
  (fill-alias fn) (loadopt fn) (fill-use fn) (fill-alias fn) (coalesce fn)
  (fill-use fn) (fill-dom fn)
  (gvn fn) (fill-cfg fn) (simplcfg fn)
  (fill-use fn) (fill-dom fn) (gcm fn) (fill-use fn)
  (gcroots fn)                          ; not upstream: nothing without class `o`
  (funcall (target-abi1 *target*) fn) (simpl fn) (fill-cfg fn) (fill-use fn)
  (arm64-isel fn)
  (materialize-regs fn)
  (fill-cfg fn)
  (argholds-plan fn)                    ; not upstream (qbcl #11): `holdargs`
  (be-fill-live fn) (fill-loop fn) (fill-cost fn)
  (dbg-final-live fn) ; not upstream (qbcl #11 S3)
  (spill fn)
  (when (tg-banks) (gcr-check-spill fn)) ; not upstream (qbcl #41, P7)
  (rega fn)
  (argholds-check fn)                   ; not upstream
  (when (tg-banks) (gcr-lower-banks fn))
  (fill-cfg fn) (simpljmp fn) (fill-cfg fn))

(defun a64-emit-data (d s)
  "Emit one data definition for mach-o (arm64/emit.c emitdat / emitlnk apple)."
  (let ((pfx (target-assym *target*)) (name (dat-name d)))
    (cond
      ((and (dat-thread d) (tg-apple))
       ;; Apple thread-local: a $tlv$init that the __thread_vars descriptor
       ;; points at (arm64/emit.c emitlnk apple TLS).
       (format s ".section __DATA,__thread_vars,thread_local_variables~%")
       (format s "~a~a:~%~C.quad __tlv_bootstrap~%~C.quad 0~%~C.quad ~a~a$tlv$init~%~%"
               pfx name (tab-char) (tab-char) (tab-char) pfx name)
       (format s ".section __DATA,__thread_data,thread_local_regular~%")
       (format s ".balign ~d~%~a~a$tlv$init:~%" (dat-align d) pfx name))
      ((dat-thread d)
       (unless (eq (tg-objfmt) :elf)
         (error "emit: thread-local ~a unsupported on ~a" name (target-name *target*)))
       ;; emitlnk sec[1][SecData] = `.section .tdata,"awT"`
       (format s ".section .tdata,\"awT\"~%.balign ~d~%" (dat-align d))
       (when (dat-export d) (format s ".globl ~a~a~%" pfx name))
       (format s "~a~a:~%" pfx name))
      (t                                ; emitlnk sec[0][SecData] = ".data"
       (format s ".data~%.balign ~d~%" (dat-align d))
       (when (dat-export d) (format s ".globl ~a~a~%" pfx name))
       (format s "~a~a:~%" pfx name)))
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
                        pfx name (unless (zerop off) (format nil "~@d" off)))))
        (:zero (format s "~C.zero ~d~%" (tab-char) (second it)))))
    (format s "~%")))

(defun a64-be-emit-module (module &optional (*target* *arm64-apple-target*))
  "Run the arm64 backend per function and return the module's mach-o assembly."
  (let ((s (make-string-output-stream)) (*a64-id0* 0))
    (setf *tmp-counter* 0)
    (reset-stash) (setf *a64-refptrs* nil)
    (dolist (fn (module-funcs module))
      (a64-backend-pipeline fn)
      (a64-be-emit-fn fn s))
    (dolist (d (module-data module)) (a64-emit-data d s))
    (a64-emit-fin s)
    (get-output-stream-string s)))

;;; ------------------------------------------------------------ fp-const pool
(defparameter *a64-macho-litsec*
  #("__TEXT,__literal4,4byte_literals"
    "__TEXT,__literal8,8byte_literals"
    "__TEXT,__literal16,16byte_literals")
  "arm64/emit.c macho_emitfin sec[]: mach-o literal sections by log2 size-4.")

(defparameter *a64-elf-litsec*
  #(".rodata" ".rodata" ".rodata")
  "emit.c elf_emitfin sec[]: ELF puts every fp constant in .rodata.")

(defparameter *a64-coff-litsec*
  #(".rdata,\"dr\"" ".rdata,\"dr\"" ".rdata,\"dr\"")
  "COFF has no size-classed literal sections (mach-o's __literal4/8/16 exist so
the linker can dedupe fixed-width constants); everything read-only goes to
`.rdata` and .p2align does the rest.  Kept as a 3-vector so the emitter indexes
it exactly like the mach-o one.")

(defun a64-emit-refptrs (stream)
  "Define the `.refptr.<sym>` COMDATs that a64-loadaddr's COFF template reads.
One discardable .rdata section per symbol, holding its address -- the shape the
platform toolchain uses, so duplicates across objects fold together."
  (dolist (s (sort (copy-list *a64-refptrs*) #'string<))
    (format stream ".section~C.rdata$.refptr.~a,\"dr\",discard,.refptr.~a~%~
                    .p2align~C3, 0x0~%.globl~C.refptr.~a~%.refptr.~a:~%~C.xword~C~a~%"
            (tab-char) s s (tab-char) (tab-char) s s (tab-char) (tab-char) s)))

(defun a64-emit-fin (stream)
  "arm64/emit.c macho_emitfin -> emitfin: the fp-constant pool, grouped by size
(16/8/4) but labelled by insertion index, in the target's literal sections;
then any COFF .refptr indirections."
  (a64-emit-refptrs stream)
  (when (> (fill-pointer *stash*) 0)
    (format stream "/* floating point constants */~%")
    (loop for lg from 4 downto 2 do
      (dotimes (i (fill-pointer *stash*))
        (let ((b (aref *stash* i)))
          (when (= (cdr b) (ash 1 lg))
            (format stream ".section ~a~%.p2align ~d~%~afp~d:"
                    (aref (tg-litsec) (- lg 2)) lg (tg-asloc) i)
            (ecase lg
              (4 (format stream "~%~C.quad ~d~%~C.quad 0~%~%" (tab-char) (car b) (tab-char)))
              (3 (format stream "~%~C.quad ~d~%~%" (tab-char) (car b)))
              (2 (format stream "~%~C.int ~d~%~%" (tab-char) (s32* (car b))))))))))
  ;; elf_emitfin's trailer; macho_emitfin and pe_emitfin have none.
  (when (eq (tg-objfmt) :elf)
    (format stream ".section .note.GNU-stack,\"\",@progbits~%")))
