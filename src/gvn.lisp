;;;; gvn.lisp --- global value numbering (M2/C3), mirrors gvn.c
;;;;
;;;; INCREMENTAL: this first slice implements `normins` (the canonicalization
;;;; QBE applies to every instruction: 32-bit constant truncation for narrow
;;;; arg classes + commutative operand ordering) and the gvn driver skeleton.
;;;; copy propagation (copyref), constant folding (foldref), CSE (gvndup),
;;;; phi dedup (dedupphi), jnz simplification (dedupjmp), and narrowpars are
;;;; added in later slices.  Oracle: `qbe -dG` "> After GVN:".

(in-package #:qbe)

;;; class code + KWIDE (all.h: Kx=-1 Kw=0 Kl=1 Ks=2 Kd=3; parse.c Ke=-2 Km=Kl)
(defun cls-code (k) (ecase k (:w 0) (:l 1) (:s 2) (:d 3) (:x -1) (:e -2) (:m 1) ((:o :i) 1)
                         ;; not upstream (qbcl #41): class v is not KWIDE (it is
                         ;; no word); each place that sizes a value tests :v
                         (:v 4)))
(defun kwide (k) (= 1 (logand (cls-code k) 1)))

(defun isconbits (r)
  "The bits of the constant R as an integer, else NIL (util.c isconbits).  Also
of a constant interned as a float: newcon shares one con for equal bits, so an
integer 0 can be the con of d_0.  Not of a class v constant (qbcl #41)."
  (and (con-p r) (eq (con-kind r) :bits) (not (eql (con-flt r) 3)) (con-rawbits r)))

(defun getcon (v fn)
  "Intern the integer constant V (mirrors getcon(): dedup by value)."
  (let* ((v (norm-i64 v)) (key (list :bits v)))
    (or (gethash key (fn-cons fn))
        (let ((c (make-con :kind :bits :value v :idx (fn-ncon fn))))
          (incf (fn-ncon fn))
          (setf (gethash key (fn-cons fn)) c)))))

;;; rcmp: order refs by (type, val); RTmp(0) sorts before RCon(1), so the
;;; canonical commutative form keeps a temp in arg[0] and a constant in arg[1].
(defun ref-rank (r) (cond ((tmp-p r) 0) ((con-p r) 1) (t 2)))
(defun ref-val (r) (cond ((tmp-p r) (tmp-id r)) ((con-p r) (or (con-idx r) 0)) (t 0)))
(defun rcmp (a b)
  (if (/= (ref-rank a) (ref-rank b))
      (- (ref-rank a) (ref-rank b))
      (- (ref-val a) (ref-val b))))

(defun ins-arg (i n) (if (zerop n) (ins-arg0 i) (ins-arg1 i)))
(defun (setf ins-arg) (v i n) (if (zerop n) (setf (ins-arg0 i) v) (setf (ins-arg1 i) v)))

(defun normins (fn i)
  "Canonicalize instruction I in place (gvn.c normins)."
  ;; truncate constant bits to 32 for narrow (non-KWIDE) argument classes;
  ;; not upstream (qbcl #41): class v is no narrow class (a lane op's s or d
  ;; constant keeps its bits; amd64-vec.lisp loads it from the pool)
  (dotimes (n 2)
    (let ((arg (ins-arg i n)))
      (when (and arg (not (kwide (argcls (ins-op i) (ins-cls i) n)))
                 (not (eq (argcls (ins-op i) (ins-cls i) n) :v)))
        (let ((v (isconbits arg)))
          (when (and v (/= (logand v #xffffffff) v))
            (setf (ins-arg i n) (getcon (logand v #xffffffff) fn)))))))
  ;; order commutative operands: arg[0] <= arg[1]
  (when (and (op-commutes (ins-op i)) (ins-arg0 i) (ins-arg1 i)
             (> (rcmp (ins-arg0 i) (ins-arg1 i)) 0))
    (rotatef (ins-arg0 i) (ins-arg1 i))))

;;; ------------------------------------------------------- use rewriting
(defvar *con01* #(nil nil) "getcon 0 / 1 for the current fn (copyref identities).")

(defun add-use (tm type b payload)
  (incf (tmp-nuse tm))
  (push (make-use-rec type (blk-id b) payload) (tmp-use tm)))

(defun replaceuse (fn u r1 r2)
  "Rewrite one use U of R1 to R2 (gvn.c replaceuse)."
  (let ((b (aref (fn-rpo fn) (use-rec-bid u)))
        (t2 (when (tmp-p r2) r2)))
    (ecase (use-rec-type u)
      (:phi (let ((p (use-rec-payload u)))
              (setf (phi-args p)
                    (mapcar (lambda (pair) (if (eq (cdr pair) r1) (cons (car pair) r2) pair))
                            (phi-args p)))
              (when t2 (add-use t2 :phi b p))))
      (:ins (let ((i (use-rec-payload u)))
              (when (eq (ins-arg0 i) r1) (setf (ins-arg0 i) r2))
              (when (eq (ins-arg1 i) r1) (setf (ins-arg1 i) r2))
              (when t2 (add-use t2 :ins b i))))
      (:jmp (when (eq (blk-jmp-arg b) r1) (setf (blk-jmp-arg b) r2))
            (when t2 (add-use t2 :jmp b nil))))))

(defun replaceuses (fn r1 r2)
  (let ((t1 (aref (fn-tmp fn) (tmp-id r1))))
    (dolist (u (tmp-use t1)) (replaceuse fn u r1 r2))
    (setf (tmp-nuse t1) 0 (tmp-use t1) nil)
    ;; not upstream (qbcl #11 S3): a debug point that saw R1 live finds its
    ;; value in R2 now (dbglive.lisp)
    (when (fn-dbg-repl fn) (setf (gethash t1 (fn-dbg-repl fn)) r2))))

(defun killins (fn i r)
  (replaceuses fn (ins-to i) r)
  (setf (ins-op i) :nop (ins-cls i) :w (ins-to i) nil (ins-arg0 i) nil (ins-arg1 i) nil))

;;; ----------------------------------------------------------- copyref
;;; ----------------------------------------------------- copy.c width analysis
;;; usewidthle: do all uses of R read only its low W bits?  defwidthle: does
;;; R's definition guarantee only W significant bits?  Both drive copyref's
;;; extension elision (an ext that re-narrows an already-narrow value is a copy).
;;; phi.visit is scratch (reset after each query, mirroring copy.c visit()).

(defun bitwidth (v) (integer-length (u64* v)))   ; copy.c bitwidth (unsigned)

(defparameter *ext-descr*    ; per *ext-ops* index: (zext nopw usew)
  #((0 7 8) (1 8 8) (0 15 16) (1 16 16) (0 31 32) (1 32 32)))
(defun ext-descr (op)
  "(values zext nopw usew) if OP is an extension, else NIL."
  (let ((idx (position op *ext-ops*)))
    (when idx (values-list (aref *ext-descr* idx)))))

(defparameter *extcpy* (vector 0 42 84 40 80 32 64)
  "copy.c extcpy: per source width, the set of ext ops (BIT(Wxx)) that are copies.")

(defun phi-visit-reset (fn)
  (dolist (b (fn-blocks fn)) (dolist (p (blk-phis b)) (setf (phi-visit p) 0))))

(defun uwl (fn r w)
  "copy.c uwl: recursively, do all uses of temp R read only its low W bits?"
  (dolist (u (tmp-use r) t)
    (block cont
      (case (use-rec-type u)
        (:phi (let ((p (use-rec-payload u)))
                (when (or (/= (phi-visit p) 0) (null (phi-to p))) (return-from cont))
                (setf (phi-visit p) 1)
                (when (uwl fn (phi-to p) w) (return-from cont))))
        (:ins (let ((i (use-rec-payload u)))
                (when (and (eq (ins-op i) :copy) (uwl fn (ins-to i) w)) (return-from cont))
                (multiple-value-bind (z nopw usew) (ext-descr (ins-op i))
                  (declare (ignore z nopw))
                  (when usew
                    (when (<= usew w) (return-from cont))
                    (when (uwl fn (ins-to i) w) (return-from cont))))
                (when (eq (ins-op i) :and)
                  (let* ((rc (if (eq (ins-arg0 i) r) (ins-arg1 i) (ins-arg0 i)))
                         (v (isconbits rc)))
                    (when (and v (<= (bitwidth v) w)) (return-from cont)))))))
      (return-from uwl nil))))

(defun usewidthle (fn r w)
  (prog1 (uwl fn r w) (phi-visit-reset fn)))

(defun dwl (fn r w)
  "copy.c dwl: does R's definition guarantee no more than W significant bits?"
  (let ((v (isconbits r)))
    (when (and v (<= (bitwidth v) w)) (return-from dwl t)))
  (when (<= w 0) (return-from dwl nil))
  (when (not (tmp-p r)) (return-from dwl nil))
  (when (not (eq (tmp-cls r) :w)) (return-from dwl nil))
  (let ((i (tmp-def r)))
    (if (null i)
        (let ((p (find r (blk-phis (aref (fn-rpo fn) (tmp-bid r))) :key #'phi-to :test #'eq)))
          (when (and (/= (phi-visit p) 0) (<= (phi-visit p) w)) (return-from dwl t))
          (setf (phi-visit p) w)
          (dolist (pa (phi-args p) t)
            (unless (dwl fn (cdr pa) w) (return-from dwl nil))))
        (let ((op (ins-op i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)))
          (cond
            ((eq op :copy) (dwl fn a0 w))
            ((member op '(:shr :sar))
             (let ((sv (isconbits a1)))
               (when (and sv (< 0 sv) (<= sv 32))
                 (when (and (eq op :shr) (>= (+ w sv) 32)) (return-from dwl t))
                 (when (< w 32)
                   (setf w (if (eq op :sar) (min 31 (+ w sv)) (min 32 (+ w sv)))))))
             (dwl fn a0 w))
            ((iscmp-op op) (>= w 1))
            ((eq op :and) (or (dwl fn a0 w) (dwl fn a1 w)))
            ((member op '(:or :xor)) (and (dwl fn a0 w) (dwl fn a1 w)))
            (t (multiple-value-bind (z nopw usew) (ext-descr op)
                 (cond ((null usew) nil)
                       ((and (= z 1) (<= usew w)) t)
                       (t (dwl fn a0 (min w nopw)))))))))))

(defun defwidthle (fn r w)
  (prog1 (dwl fn r w) (phi-visit-reset fn)))

(defun isw1 (fn r) (defwidthle fn r 1))

;;; copy.c copyref: identity/idempotent/cmp folds + extension elision.

(defun copyref (fn b i)
  (let ((op (ins-op i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (cls (ins-cls i)))
    (block nil
      (when (eq op :copy) (return a0))
      ;; op identity value: x+0, x*1, x|0, ... (cmpeq/ne `x==1` needs isw1)
      (when (and (op-hasid op) (= (cls-base cls) 0)
                 (eq a1 (aref *con01* (op-idval op)))
                 (or (not (op-cmpeqwl op)) (isw1 fn a0)))
        (return a0))
      ;; idempotent with identical args: x&x, x|x
      (when (and (op-idemp op) (eq a0 a1)) (return a0))
      ;; integer cmp with identical args -> eqval
      (when (and (or (op-cmpeqwl op) (op-cmplgtewl op)) (eq a0 a1))
        (return (aref *con01* (op-eqval op))))
      ;; cmp eq/ne 0 where the operand is provably 0/non-0 at this point
      (when (and (op-cmpeqwl op) (eq a1 (aref *con01* 0)))
        (multiple-value-bind (found z) (zeroval fn b a0 (argcls op cls 0))
          (when found (return (aref *con01* (logxor (op-eqval op) z 1))))))
      ;; redundant and-mask: x & (2^k - 1) when x is already <= k bits
      (let ((v (isconbits a1)))
        (when (and (eq op :and) v (> v 0) (zerop (logand (1+ v) v))
                   (defwidthle fn a0 (bitwidth v)))
          (return a0)))
      ;; extsw/extuw producing a w result is a copy
      (when (and (eq cls :w) (member op '(:extsw :extuw))) (return a0))
      ;; extension elision (the byte/half case): an ext of an already-extended
      ;; value, or one whose result/arg widths make it a no-op
      (multiple-value-bind (z nopw usew) (ext-descr op)
        (declare (ignore z))
        (when (and usew (tmp-p a0))
          (when (> (if (kwide cls) 1 0) (if (kwide (tmp-cls a0)) 1 0))
            (return nil))
          (let ((w (1+ (position op *ext-ops*))))
            (when (logtest (ash 1 w) (aref *extcpy* (tmp-width a0)))
              (return a0)))
          (when (and (or (null (tmp-def a0)) (not (par-op-p (ins-op (tmp-def a0)))))
                     (usewidthle fn (ins-to i) usew))
            (return a0))
          (when (defwidthle fn a0 nopw) (return a0))))
      nil)))

;;; ----------------------------------------------------------- foldref
;;; fold.c: constant-fold an instruction whose args are all constants into a
;;; single con.  foldint handles integer arithmetic, ext/conv-from-float, and
;;; all comparisons (integer AND float — cmps return a w/l result so they go
;;; through the integer path); foldflt handles float arithmetic + int->float.

(defun newcon (c fn)
  "Intern a fully-formed con C (newcon(): dedup by con-key, assign idx)."
  (let ((key (con-key c)))
    (or (gethash key (fn-cons fn))
        (progn (setf (con-idx c) (fn-ncon fn)) (incf (fn-ncon fn))
               (setf (gethash key (fn-cons fn)) c)))))

(defun u32 (x) (logand x #xffffffff))
(defun u64* (x) (logand x #xffffffffffffffff))
(defun s32* (x) (let ((v (u32 x))) (if (>= v #x80000000) (- v #x100000000) v)))
(defun s64* (x) (norm-i64 x))

(defun bits->single (u) (sb-kernel:make-single-float (s32* u)))
(defun bits->double (u)
  (sb-kernel:make-double-float (s32* (ash (u64* u) -32)) (u32 u)))

(defun con-ibits (c)
  "The 64-bit integer union payload bits.i of con C (offset for addr)."
  (ecase (con-kind c)
    (:addr (con-off c))
    (:bits (con-rawbits c))))

;;; A float operand's value, decoded from its bits (upstream reads the union
;;; as bits.s / bits.d).  Not con-value: newcon dedups by bits and ignores
;;; `flt`, so a float-class operand can be an integer con.  `%k =w copy
;;; 1065353216; %f =s cast %k` folds the cast to the very con of the copy,
;;; whose value is the integer 1065353216, and a literal s_1 meets the same
;;; con when that integer was interned first.  Folding on con-value then
;;; computed on the integers: 1.0/2.0 gave 0.99.., -1.0 < 1.0 was false.
(defun con-single (c) (bits->single (con-ibits c)))
(defun con-double (c) (bits->double (con-ibits c)))

(defun symeq (a b)
  (and (equal (con-symname a) (con-symname b))
       (equal (con-symtype a) (con-symtype b))))

(defun iscon= (c w k)
  "Does con C's payload equal K at width W (t=64b / nil=32b)?  (fold.c iscon)"
  (let ((v (con-ibits c))) (if w (= (u64* v) (u64* k)) (= (u32 v) (u32 k)))))

(defun word-cmp-p (op)
  (member op '(:ceqw :cnew :csgew :csgtw :cslew :csltw
               :cugew :cugtw :culew :cultw)))
(defun int-cmp-p (op)
  (or (word-cmp-p op)
      (member op '(:ceql :cnel :csgel :csgtl :cslel :csltl
                   :cugel :cugtl :culel :cultl))))
(defun flt-cmp-p (op)
  (member op '(:ceqs :cges :cgts :cles :clts :cnes :cos :cuos
               :ceqd :cged :cgtd :cled :cltd :cned :cod :cuod)))

(defun icmp-result (op lu ls ru rs)
  (if (case op
        ((:ceqw :ceql) (= lu ru))
        ((:cnew :cnel) (/= lu ru))
        ((:csgew :csgel) (>= ls rs))
        ((:csgtw :csgtl) (> ls rs))
        ((:cslew :cslel) (<= ls rs))
        ((:csltw :csltl) (< ls rs))
        ((:cugew :cugel) (>= lu ru))
        ((:cugtw :cugtl) (> lu ru))
        ((:culew :culel) (<= lu ru))
        ((:cultw :cultl) (< lu ru)))
      1 0))

(defun fcmp-result (op cl cr)
  (let* ((dp (member op '(:ceqd :cged :cgtd :cled :cltd :cned :cod :cuod)))
         (lf (if dp (con-double cl) (con-single cl)))
         (rf (if dp (con-double cr) (con-single cr))))
   (if (case op
        ((:ceqs :ceqd) (= lf rf))
        ((:cnes :cned) (/= lf rf))
        ((:cges :cged) (>= lf rf))
        ((:cgts :cgtd) (> lf rf))
        ((:cles :cled) (<= lf rf))
        ((:clts :cltd) (< lf rf))
        ;; not (or (< a b) (>= a b)): SBCL folds that to true, NaNs too
        ((:cos :cod)   (not (or (sb-ext:float-nan-p lf) (sb-ext:float-nan-p rf)))) ; ordered
        ((:cuos :cuod) (or (sb-ext:float-nan-p lf) (sb-ext:float-nan-p rf))))      ; unordered
      1 0)))

;;; C casts a NaN or a value outside the integer's range as undefined;
;;; upstream, built on x86-64, folds it to what cvttsd2si gives (the
;;; "integer indefinite", only the top bit).  So does this.
(defun fold-truncate (x)
  "The float X as a 64-bit signed integer, or the integer indefinite."
  (if (< -9223372036854777856d0 x 9223372036854775808d0) (truncate x) #x-8000000000000000))

(defun fold-ftosi (x w)
  (let ((v (fold-truncate x)))
    (if (or w (typep v '(signed-byte 32))) v #x-80000000)))

(defun fold-ftoui (x)
  (if (and (>= x 9223372036854775808d0) (< x 18446744073709551616d0)) (truncate x) (fold-truncate x)))

(defmacro with-folding-floats (&body body)
  "Upstream folds with the C library's default environment: no traps, so 0/0 is
a NaN and an overflow an infinity.  SBCL starts with the traps enabled."
  `(sb-int:with-float-traps-masked (:invalid :divide-by-zero :overflow :underflow :inexact)
     ,@body))

(defun foldint (op w cl cr)
  "Fold integer/compare OP on cons CL,CR.  Returns (values ok x typ sym symt);
   ok=NIL means non-foldable (address illegality or div-by-zero)."
  (let ((cladr (eq (con-kind cl) :addr))
        (cradr (eq (con-kind cr) :addr))
        (typ :bits) (sym nil) (symt nil))
    ;; address-arithmetic legality (fold.c head)
    (cond
      ((eq op :add)
       (cond (cladr (when cradr (return-from foldint (values nil)))
                    (setf typ :addr sym (con-symname cl) symt (con-symtype cl)))
             (cradr (setf typ :addr sym (con-symname cr) symt (con-symtype cr)))))
      ((eq op :sub)
       (cond (cladr (if cradr
                        (unless (symeq cl cr) (return-from foldint (values nil)))
                        (setf typ :addr sym (con-symname cl) symt (con-symtype cl))))
             (cradr (return-from foldint (values nil)))))
      ((or cladr cradr) (return-from foldint (values nil))))
    ;; div/rem guards
    (when (member op '(:div :rem :udiv :urem))
      (when (iscon= cr w 0) (return-from foldint (values nil)))
      (when (member op '(:div :rem))
        (when (and (iscon= cr w -1)
                   (iscon= cl w (if w #x-8000000000000000 #x-80000000)))
          (return-from foldint (values nil)))))
    (let* ((la (con-ibits cl)) (ra (con-ibits cr))
           (lu (u64* la)) (ru (u64* ra))
           (ls (s64* la)) (rs (s64* ra))
           (mask (if w 63 31))
           (x
            (cond
              ((int-cmp-p op)
               (if (word-cmp-p op)
                   (icmp-result op (u64* (s32* la)) (s32* la) (u64* (s32* ra)) (s32* ra))
                   (icmp-result op lu ls ru rs)))
              ((flt-cmp-p op)
               (fcmp-result op cl cr))
              (t
               (ecase op
                 (:add (+ lu ru)) (:sub (- lu ru)) (:neg (- lu))
                 (:mul (* lu ru)) (:and (logand lu ru))
                 (:or (logior lu ru)) (:xor (logxor lu ru))
                 (:div (if w (truncate ls rs) (truncate (s32* la) (s32* ra))))
                 (:rem (if w (rem ls rs) (rem (s32* la) (s32* ra))))
                 (:udiv (if w (truncate lu ru) (truncate (u32 la) (u32 ra))))
                 (:urem (if w (rem lu ru) (rem (u32 la) (u32 ra))))
                 (:sar (ash (if w ls (s32* la)) (- (logand ru mask))))
                 (:shr (ash (if w lu (u32 la)) (- (logand ru mask))))
                 (:shl (ash lu (logand ru mask)))
                 ;; (int8) then widen: sign-extend from bit 7 (s32* only
                 ;; widens from bit 31, which left 156 as 156)
                 (:extsb (let ((v (logand la #xff))) (if (>= v #x80) (- v #x100) v)))
                 (:extub (logand la #xff))
                 (:extsh (let ((v (logand la #xffff))) (if (>= v #x8000) (- v #x10000) v)))
                 (:extuh (logand la #xffff))
                 (:extsw (s32* la)) (:extuw (u32 la))
                 (:stosi (fold-ftosi (con-single cl) w)) (:stoui (fold-ftoui (con-single cl)))
                 (:dtosi (fold-ftosi (con-double cl) w)) (:dtoui (fold-ftoui (con-double cl)))
                 (:cast lu))))))
      (declare (ignorable la ra lu ru ls rs))
      (values t x typ sym symt))))

(defun foldflt (op w cl cr)
  "Fold a float-result OP; returns a fresh flt con (W = double)."
  (if w
      (let ((ld (con-double cl)) (rd (con-double cr)))
        (declare (ignorable rd))
        (make-con :kind :bits :flt 2 :value
          (ecase op
            (:add (+ ld rd)) (:sub (- ld rd)) (:neg (- ld))
            (:div (/ ld rd)) (:mul (* ld rd))
            (:swtof (coerce (s32* (con-ibits cl)) 'double-float))
            (:uwtof (coerce (u32 (con-ibits cl)) 'double-float))
            (:sltof (coerce (s64* (con-ibits cl)) 'double-float))
            (:ultof (coerce (u64* (con-ibits cl)) 'double-float))
            (:exts (coerce (con-single cl) 'double-float))
            (:cast (bits->double (con-ibits cl))))))
      (let ((ls (con-single cl)) (rs (con-single cr)))
        (declare (ignorable rs))
        (make-con :kind :bits :flt 1 :value
          (coerce
           (ecase op
             (:add (+ ls rs)) (:sub (- ls rs)) (:neg (- ls))
             (:div (/ ls rs)) (:mul (* ls rs))
             (:swtof (coerce (s32* (con-ibits cl)) 'single-float))
             (:uwtof (coerce (u32 (con-ibits cl)) 'single-float))
             (:sltof (coerce (s64* (con-ibits cl)) 'single-float))
             (:ultof (coerce (u64* (con-ibits cl)) 'single-float))
             (:truncd (con-double cl))
             (:cast (bits->single (con-ibits cl))))
           'single-float)))))

;;; Not upstream (qbcl #31, #37 D22): SBCL's float environment.  SBCL runs
;;; with the invalid, overflow and divide-by-zero traps enabled, and the
;;; rounding and the traps follow the run-time MXCSR, which SBCL changes at run
;;; time (with-float-traps-masked).  Upstream QBE assumes masked exceptions and
;;; a fixed environment.  Where SBCL's environment holds -- in a `lisp`
;;; function, or anywhere on the amd64_sbcl target (its SysV functions run
;;; under SBCL's MXCSR too) -- two things differ from upstream:
;;;   - no float folding (opfold, qbcl #31).  Stock SBCL's float VOPs never
;;;     fold: addss/divss/ucomiss run at run time, so the trap
;;;     (FLOATING-POINT-OVERFLOW, DIVISION-BY-ZERO, INVALID) and the rounding
;;;     follow the run-time MXCSR.  SBCL's IR1 has already folded every
;;;     constant float operation that does not trap, so what reaches qbe-cl
;;;     with constant arguments is mostly the trapping ones, e.g. (* 1f30
;;;     1f30).  Float arithmetic, int<->float conversions and float compares
;;;     are left to run time.  `cast` is an exact bit reinterpretation and
;;;     still folds, as do integer operations.
;;;   - an instruction that can raise a float exception is pinned
;;;     (pinned-ins, fptrap-ins-p, qbcl #37 D22), so it runs only where the
;;;     source runs it.  GVN merging two branches' copies at their dominator,
;;;     GCM's schedule-early / loop hoisting, or if-conversion would run it on
;;;     a path stock SBCL never runs it on -- e.g. a CVTSS2SD of a fixnum's
;;;     high dword (a signalling NaN) ahead of the type test that keeps it to
;;;     floats.  Pinned the same way as an integer div/rem: kept in its block,
;;;     never CSE'd, but dropped when unused (canelim).
;;; Other targets fold and move float instructions as upstream.
(defun sbcl-float-env-p (fn)
  "Does SBCL's float environment hold in FN (see above): on amd64_sbcl, or in a
`lisp` function?"
  (or (lisp-target-p) (and fn (lisp-fn-p fn))))

(defun float-op-p (op cls)
  "Does OP of class CLS compute on floats (and so trap or round)?"
  (or (flt-cmp-p op)
      (member op '(:stosi :stoui :dtosi :dtoui))
      (and (member cls '(:s :d)) (not (eq op :cast)))))

(defun opfold (op cls cl cr fn)
  "fold.c opfold: fold OP to a con Ref, or NIL if non-foldable."
  (cond
    ((and (float-op-p op cls) (sbcl-float-env-p fn)) nil)
    ((member cls '(:w :l :i))           ; :i: not upstream (gcroots.lisp)
     (multiple-value-bind (ok x typ sym symt)
         (if (or (flt-cmp-p op) (member op '(:stosi :stoui :dtosi :dtoui)))
             (with-folding-floats (foldint op (kwide cls) cl cr))
             (foldint op (kwide cls) cl cr))
       (when ok
         (unless (kwide cls) (setf x (u32 x)))
         (newcon (if (eq typ :addr)
                     (make-con :kind :addr :symname sym :symtype symt
                               :off (norm-i64 x))
                     (make-con :kind :bits :value (norm-i64 x)))
                 fn))))
    (t (newcon (with-folding-floats (foldflt op (eq cls :d) cl cr)) fn))))

(defun foldref (fn i)
  "GVN constant folding: if all args of I are cons, return the folded con."
  (when (and (tmp-p (ins-to i)) (op-canfold (ins-op i)) (con-p (ins-arg0 i)))
    (let ((cr (or (ins-arg1 i) (aref *con01* 0))))
      (when (con-p cr)
        (opfold (ins-op i) (ins-cls i) (ins-arg0 i) cr fn)))))

;;; --------------------------------------------------------- gvndup (CSE)
(defvar *gvntbl* nil "equal-hash: value-key -> defining ins (CSE table).")

(defun ref-key (r)
  (cond ((tmp-p r) (cons :t (tmp-id r)))
        ((con-p r) (cons :c (con-idx r)))
        ((null r) nil)
        (t (cons :o r))))

(defun ins-key (i)
  (list (ins-op i) (ins-cls i) (ref-key (ins-arg0 i)) (ref-key (ins-arg1 i))))

(defun gvndup (i insert)
  "Return an existing equivalent ins, or NIL (inserting I when INSERT)."
  (let* ((k (ins-key i)) (found (gethash k *gvntbl*)))
    (or found (progn (when insert (setf (gethash k *gvntbl*) i)) nil))))

;;; --------------------------------------------------------- dedup driver

(defun isdivwl (i)
  "Integer div/rem (Kw/Kl): can trap, so GCM-pinned (gcm.c isdivwl)."
  (and (member (ins-op i) '(:div :rem :udiv :urem))
       (= 0 (cls-base (ins-cls i)))))

(defun fptrap-ins-p (i)
  "Not upstream (qbcl #37 D22): can I raise an IEEE floating-point exception?
Float add/sub/mul/div (addss .. divsd: invalid, overflow, underflow,
divide-by-zero, inexact), the int<->float and float<->float conversions
(cvtsi2s*, cvtts*2si, cvtss2sd, cvtsd2ss: invalid, overflow, underflow,
inexact; the unsigned forms are sequences around the same instructions) and
the float compares (ucomiss/ucomisd: invalid on a signalling NaN).  Not
`cast` (a bit move), float `neg` (an xor), copies, loads or stores.  Pinned
where SBCL's float environment holds (sbcl-float-env-p)."
  (let ((op (ins-op i)))
    (or (flt-cmp-p op)
        (member op '(:exts :truncd :stosi :stoui :dtosi :dtoui
                     :swtof :uwtof :sltof :ultof))
        (and (member op '(:add :sub :mul :div)) (member (ins-cls i) '(:s :d))))))

(defun moving-bits-p (i)
  "Not upstream (qbcl #41, P7): does I take the bits of an object that the GC may
move between two such instructions?  The producer keeps the object in place
only around each of them (SBCL's WITH-PINNED-OBJECTS), so I keeps its place and
is not merged with another.  On x86-64 the object's own word on the stack, live
as long as the bits are taken from it, keeps it."
  (and (eq (ins-op i) :objbits) (tg-banks) (tmp-p (ins-arg0 i)) (eq (tmp-cls (ins-arg0 i)) :o)))

(defun pinned-ins (i fn)
  "gcm.c pinned(): optab pinned flag OR an integer div/rem.  (Not upstream,
qbcl (ro): `mkobj` is pinned in the optab.  It tags a fresh allocation inside
pseudo-atomic; sunk past pa_end, the object would be visible only as its
untagged address, which the GC does not take as a root -- GCM had sunk it past
a second allocation's slow path, which can collect.)  Not upstream either
(qbcl #37 D22): on amd64_sbcl, an instruction that can raise a float
exception (fptrap-ins-p, sbcl-float-env-p); and an object's bits where the GC
is precise (moving-bits-p)."
  (or (op-pinned (ins-op i)) (isdivwl i) (moving-bits-p i)
      (and (fptrap-ins-p i) (sbcl-float-env-p fn))))

;;; gvn.c assoccon: reassociate `(x op c2) op c1` into `x op (c1 fold c2)` for
;;; an associative integer op (sub normalized to add), folding the two constants.
;;; The inner op becomes dead (removed by later DCE); a following copyref turns
;;; a resulting `x + 0` into a plain copy.

(defun negcon (w c)
  "0 - C via foldint; returns the negated con, or NIL if it cannot fold."
  (multiple-value-bind (ok x typ sym symt)
      (foldint :sub w (make-con :kind :bits :value 0) c)
    (when ok
      (if (eq typ :addr)
          (make-con :kind :addr :symname sym :symtype symt :off (norm-i64 x))
          (make-con :kind :bits :value (norm-i64 x))))))

(defun assoccon (fn b i1)
  (let ((op (ins-op i1)))
    (when (eq op :sub) (setf op :add))
    (when (and (op-assoc op) (= (cls-base (ins-cls i1)) 0)
               (tmp-p (ins-arg0 i1)) (con-p (ins-arg1 i1)))
      (let* ((c1 (ins-arg1 i1)) (i2 (tmp-def (ins-arg0 i1))) (w (kwide (ins-cls i1))))
        (when (and i2 (con-p (ins-arg1 i2))
                   (eq op (if (eq (ins-op i2) :sub) :add (ins-op i2))))
          (let ((c2 (ins-arg1 i2)))
            (when (eq (ins-op i1) :sub)
              (setf c1 (negcon w c1)) (unless c1 (return-from assoccon)))
            (when (eq (ins-op i2) :sub)
              (setf c2 (negcon w c2)) (unless c2 (return-from assoccon)))
            (multiple-value-bind (ok x typ sym symt) (foldint op w c1 c2)
              (unless ok (return-from assoccon))
              (let ((cc (if (eq typ :addr)
                            (make-con :kind :addr :symname sym :symtype symt :off (norm-i64 x))
                            (make-con :kind :bits :value (norm-i64 x)))))
                (when (and (eq op :add) (eq typ :bits)
                           (< (if w (s64* x) (s32* x)) 0))
                  (setf cc (negcon w cc) op :sub))
                (setf (ins-op i1) op
                      (ins-arg0 i1) (ins-arg0 i2)
                      (ins-arg1 i1) (newcon cc fn))
                (when (tmp-p (ins-arg0 i1))
                  (incf (tmp-nuse (ins-arg0 i1)))
                  (push (make-use-rec :ins (blk-id b) i1)
                        (tmp-use (ins-arg0 i1))))))))))))

(defun dedupins (fn b i)
  (normins fn i)
  (when (or (eq (ins-op i) :nop) (pinned-ins i fn))
    (return-from dedupins))
  (assoccon fn b i)
  (let ((r (copyref fn b i)))
    (when r (killins fn i r) (return-from dedupins)))
  (let ((r (foldref fn i)))
    (when r (killins fn i r) (return-from dedupins)))
  (let ((i1 (gvndup i t)))
    (when i1 (killins fn i (ins-to i1)) (return-from dedupins))))

;;; ---------------------------------------------------------- dedupphi
;;; copy.c phicopyref, core: identical args, or same as an earlier phi.

(defun phi-eq (pa pb)
  "Do phis PA and PB have identical (blk->arg) mappings?"
  (and (= (length (phi-args pa)) (length (phi-args pb)))
       (every (lambda (pair)
                (let ((other (assoc (car pair) (phi-args pb) :test #'eq)))
                  (and other (eq (cdr pair) (cdr other)))))
              (phi-args pa))))

(defun phicopyref (b p)
  ;; identical args (ignoring self-references to p->to)
  (let ((r nil) (all t))
    (dolist (pair (phi-args p))
      (let ((a (cdr pair)))
        (unless (eq a (phi-to p))
          (cond ((null r) (setf r a))
                ((not (eq a r)) (setf all nil) (return))))))
    (when all (return-from phicopyref (or r (phi-to p)))))
  ;; same as a previous phi in this block
  (dolist (p1 (blk-phis b))
    (when (eq p1 p) (return))
    (when (phi-eq p1 p) (return-from phicopyref (phi-to p1))))
  nil)

(defun dedupphi (fn b)
  (setf (blk-phis b)
        (remove nil
                (mapcar (lambda (p)
                          (let ((r (phicopyref b p)))
                            (if r (progn (replaceuses fn (phi-to p) r) nil) p)))
                        (blk-phis b)))))

;;; ---------------------------------------------------------- narrowpars
;;; copy.c narrowpars: for functions with loops, insert early extub/extuh for
;;; params used only narrowly (factoring extensions out of loops).  We stub the
;;; width analysis (usewidthle) to NIL — the common case where a param is used
;;; at full width — so each leading par gets a `nop` slot.  (Narrowing rename
;;; for genuinely narrow params is a later refinement.)

(defun par-op-p (op) (member op '(:par :parsb :parub :parsh :paruh :parc :pare)))

(defun has-loop-p (fn)
  "Does FN's CFG contain a back edge (natural loop)?"
  (dolist (b (fn-blocks fn) nil)
    (when (or (and (blk-s1 b) (dom (blk-s1 b) b))
              (and (blk-s2 b) (dom (blk-s2 b) b)))
      (return t))))

(defun narrowpars (fn)
  (when (has-loop-p fn)
    (let ((start (fn-start fn)) (pars '()) (rest '()))
      (dolist (i (blk-ins start))
        (if (and (null rest) (par-op-p (ins-op i))) (push i pars) (push i rest)))
      (setf pars (nreverse pars) rest (nreverse rest))
      (when pars
        ;; a Kw param used only in its low 16 (or 8) bits gets an early extuh/
        ;; extub, so extensions inside loops become redundant (copy.c narrowpars)
        (let ((slots (mapcar
                      (lambda (i)
                        (if (and (eq (ins-cls i) :w) (usewidthle fn (ins-to i) 16))
                            (let* ((op (if (usewidthle fn (ins-to i) 8) :extub :extuh))
                                   (r (newtmp "vw" (ins-cls i) fn))
                                   (ext (make-ins :op op :cls (ins-cls i)
                                                       :to (ins-to i) :arg0 r :arg1 nil)))
                              (setf (ins-to i) r)
                              ext)
                            (make-ins :op :nop)))
                      pars)))
          (setf (blk-ins start) (append pars slots rest)))))))

;;; ---------------------------------------------------------- dedupjmp
;;; gvn.c dedupjmp + supporting inference: collapse a jnz to a jmp when its
;;; condition is provably constant (literal, s1==s2, or 0/non-0 inferred from a
;;; dominating branch), and propagate the known-0 value into the dominated
;;; branch so later dedupins can fold.

(defun cmpeqz (fn r)
  "If R is defined by a `<cmp>eq/ne <x>, 0` (cmpeqwl op with arg1==0), return
   (values t x argcls eqval); else NIL.  (gvn.c cmpeqz)"
  (declare (ignore fn))
  (when (tmp-p r)
    (let ((i (tmp-def r)))
      (when (and i (op-cmpeqwl (ins-op i)) (eq (ins-arg1 i) (aref *con01* 0)))
        (values t (ins-arg0 i) (argcls (ins-op i) (ins-cls i) 0)
                (op-eqval (ins-op i)))))))

;;; reachability (cfg.c reaches/reachrec/reachesnotvia) via blk-visit scratch.
(defun reachrec (b to)
  (cond ((eq b to) t)
        ((or (null b) (not (zerop (blk-visit b)))) nil)
        (t (setf (blk-visit b) 1)
           (or (reachrec (blk-s1 b) to) (reachrec (blk-s2 b) to)))))

(defun reaches (fn b to)
  (prog1 (reachrec b to)
    (dolist (x (fn-blocks fn)) (setf (blk-visit x) 0))))

(defun reachesnotvia (fn b to excl)
  "Can B reach TO without passing through EXCL?  (cfg.c reachesnotvia)"
  (setf (blk-visit excl) 1)
  (reaches fn b to))

(defun branchdom (fn bif bbr1 bbr2 b)
  "Is B exclusively in the BBR1 branch of the jnz at BIF?  (gvn.c branchdom)"
  (and (not (eq b bif))
       (dom bbr1 b)
       (not (reachesnotvia fn bbr2 b bif))))

(defun domzero (fn d b)
  "If B is dominated by exactly one branch of jnz D, return (values t z) with
   z=0 for the s1 (true) branch, z=1 for the s2 (false) branch."
  (cond ((branchdom fn d (blk-s1 d) (blk-s2 d) b) (values t 0))
        ((branchdom fn d (blk-s2 d) (blk-s1 d) b) (values t 1))
        (t (values nil nil))))

(defun zeroval (fn b r cls)
  "Infer a 0/non-0 value for R at block B from a dominating jnz.  Returns
   (values t z), z=1 meaning R is provably 0 here.  (gvn.c zeroval)"
  (loop for d = (blk-idom b) then (blk-idom d) while d do
    (when (eq (blk-jmp-type d) :jnz)
      (when (and (eq r (blk-jmp-arg d)) (eq cls :w))
        (multiple-value-bind (ok z) (domzero fn d b)
          (when ok (return-from zeroval (values t z)))))
      (multiple-value-bind (ok arg cls1 eqval) (cmpeqz fn (blk-jmp-arg d))
        (when (and ok (eq r arg) (eq cls cls1))
          (multiple-value-bind (dz z) (domzero fn d b)
            (when dz (return-from zeroval (values t (logxor z eqval)))))))))
  (values nil nil))

(defun usecls (u r cls)
  "Class at which use U references R (gvn.c usecls); Km normalized to Kl."
  (ecase (use-rec-type u)
    (:ins (let* ((i (use-rec-payload u)) (k :x))
            (when (eq (ins-arg0 i) r) (setf k (argcls (ins-op i) (ins-cls i) 0)))
            (when (and (eq (ins-arg1 i) r) (or (eq k :x) (not (kwide k))))
              (setf k (argcls (ins-op i) (ins-cls i) 1)))
            (setf k (if (eq k :m) :l k))
            (if (eq k :x) cls k)))
    (:phi (let ((p (use-rec-payload u))) (if (null (phi-to p)) cls (phi-cls p))))
    (:jmp :w)))

(defun propjnz0 (fn bif s0 snon0 r cls)
  "Replace uses of R by 0 in blocks that are exclusively in BIF's S0 branch,
   when S0 is entered only from BIF and the use width matches.  (gvn.c propjnz0)"
  (when (and (= 1 (length (blk-preds s0))) (tmp-p r))
    (dolist (u (copy-list (tmp-use r)))
      (let ((b (aref (fn-rpo fn) (use-rec-bid u))))
        (when (and (eq (usecls u r cls) cls)
                   (branchdom fn bif s0 snon0 b))
          (replaceuse fn u r (aref *con01* 0)))))))

(defun dedupjmp (fn b)
  (when (eq (blk-jmp-type b) :jnz)
    (let ((arg (blk-jmp-arg b)))
      ;; propagate jmp arg as 0 through the s2 (false) branch
      (propjnz0 fn b (blk-s2 b) (blk-s1 b) arg :w)
      ;; propagate the compared value as 0 through a cmp-eq/ne-0 def
      (multiple-value-bind (ok carg ccls ceqval) (cmpeqz fn arg)
        (when ok
          (let ((ps (vector (blk-s1 b) (blk-s2 b))))
            (propjnz0 fn b (aref ps (logxor ceqval 1)) (aref ps ceqval) carg ccls))))
      ;; collapse trivial/constant jnz to jmp
      (let ((v 1) (z 0) (collapse nil) (cv (isconbits arg)))
        (cond
          ((eq (blk-s1 b) (blk-s2 b)) (setf collapse t))
          (cv (setf v cv collapse t))
          (t (multiple-value-bind (found zz) (zeroval fn b arg :w)
               (when found (setf z zz collapse t)))))
        (when collapse
          (when (or (eql v 0) (/= z 0))
            (setf (blk-s1 b) (blk-s2 b)))
          (setf (blk-s2 b) nil (blk-jmp-type b) :jmp (blk-jmp-arg b) nil))))))

;;; ---------------------------------------------------------- rebuildcfg
;;; cfg.c fixphis + gvn.c rebuildcfg: after collapses, refill the CFG (pruning
;;; now-dead blocks) and hoist still-active instructions from dead blocks into
;;; start so their (already CSE'd) values survive.

(defun fixphis (fn live)
  "Drop phi args from predecessors that are dead or no longer branch to B."
  (dolist (b (fn-blocks fn))
    (dolist (p (blk-phis b))
      (setf (phi-args p)
            (remove-if-not
             (lambda (pair)
               (let ((bp (car pair)))
                 (and (gethash bp live)
                      (or (eq (blk-s1 bp) b) (eq (blk-s2 bp) b)))))
             (phi-args p))))))

(defun rebuildcfg (fn)
  (let ((old-rpo (copy-seq (fn-rpo fn))) (start (fn-start fn)))
    (fill-cfg fn)                       ; prunes dead blocks, renumbers, preds
    (let ((live (make-hash-table :test 'eq)))
      (dolist (b (fn-blocks fn)) (setf (gethash b live) t))
      (fixphis fn live)
      ;; hoist active ins out of killed blocks, in rpo order
      (loop for b across old-rpo unless (gethash b live) do
        (dolist (i (blk-ins b))
          (when (and (not (op-pinned (ins-op i))) (eq (gvndup i nil) i))
            (setf (blk-ins start) (nconc (blk-ins start) (list i)))))))))

(defun gvn (fn)
  "Global value numbering (C3): canonicalization + copy-prop + const-fold + CSE
+ phi-dedup + jnz simplification, then rebuild the CFG.  Requires fill-cfg."
  (let ((*con01* (vector (getcon 0 fn) (getcon 1 fn)))
        (*gvntbl* (make-hash-table :test 'equal)))
    (narrowpars fn)
    (fill-use fn)
    (dolist (b (fn-blocks fn)) (setf (blk-visit b) 0))
    (loop for n below (fn-nblk fn)
          for b = (aref (fn-rpo fn) n) do
      (dedupphi fn b)
      (dolist (i (blk-ins b)) (dedupins fn b i))
      (dedupjmp fn b))
    (rebuildcfg fn)))
