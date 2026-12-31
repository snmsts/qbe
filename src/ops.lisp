;;;; ops.lisp --- opcode data, transliterated from QBE's ops.h
;;;;
;;;; DESIGN decision (see DESIGN.md §4.1): opcodes are NOT CLOS subclasses.
;;;; QBE itself keeps `Ins` a single struct with an `op` field + a shared
;;;; property table `optab[]`.  We mirror that: an opcode is a keyword and
;;;; its properties live in a data table.  M0 only needs names + the
;;;; keyword-recognition table for the parser and the print-name mapping.

(in-package #:qbe)

;;; The tab, as a call: SBCL's cross-compiler (qbcl #41, P6e e3) takes no
;;; literal character outside the standard ones.  For the same reason the
;;; docstrings are ASCII and no file but driver.lisp tests #+sbcl.
(declaim (inline tab-char))
(defun tab-char () (code-char 9))

;;; ---- what the standard leaves out: the only calls into the implementation ----
;;; No other file of src/ names a package of the implementation.  On SBCL its
;;; own functions; on dotcl its contrib dotcl-float; on any other Lisp standard
;;; code, which reads and makes finite floats only.

;;; The environment variable NAME, or NIL.  UIOP's getenv when qbe-cl was
;;; built with UIOP (packages.lisp); without it, the implementation's own.
(defun qbe-getenv (name)
  #+qbe-cl-uiop (uiop:getenv name)
  #-(or qbe-cl-uiop qbe-cl-not-sbcl) (sb-ext:posix-getenv name)
  #+(and qbe-cl-not-sbcl (not qbe-cl-uiop)) (progn name nil))

(defun process-id ()
  "A number for this process: its id, or without a way to ask, a random one."
  #-qbe-cl-not-sbcl (sb-unix:unix-getpid)
  #+qbe-cl-not-sbcl (random 1000000000 (make-random-state t)))

(defun utf8-octets (s i)
  "The octets in UTF-8 of the character at I in the string S, a vector.  Where
a Lisp's characters are UTF-16 (dotcl), a surrogate pair's four octets come at
its first half and none at its second."
  #-qbe-cl-not-sbcl (sb-ext:string-to-octets (string (char s i)) :external-format :utf-8)
  #+qbe-cl-not-sbcl
  (let ((n (char-code (char s i))))
    (flet ((code (k) (if (< -1 k (length s)) (char-code (char s k)) 0))
           (tail (shift) (logior #x80 (ldb (byte 6 shift) n))))
      (cond ((and (<= #xdc00 n #xdfff) (<= #xd800 (code (1- i)) #xdbff)) (vector))
            (t (when (and (<= #xd800 n #xdbff) (<= #xdc00 (code (1+ i)) #xdfff))
                 (setf n (+ #x10000 (ash (- n #xd800) 10) (- (code (1+ i)) #xdc00))))
               (cond ((< n #x80) (vector n))
                     ((< n #x800) (vector (logior #xc0 (ash n -6)) (tail 0)))
                     ((< n #x10000) (vector (logior #xe0 (ash n -12)) (tail 6) (tail 0)))
                     (t (vector (logior #xf0 (ash n -18)) (tail 12) (tail 6) (tail 0)))))))))

(declaim (inline vector-storage))
(defun vector-storage (v)
  "The elements of the adjustable vector V as a simple vector, to read from: V's
own storage, or a copy."
  #-qbe-cl-not-sbcl (the simple-vector (sb-ext:array-storage-vector v))
  #+qbe-cl-not-sbcl (coerce v 'simple-vector))

;;; Floats and their IEEE bits, unsigned.  FRACTION: the bits of the fraction;
;;; BIAS: what INTEGER-DECODE-FLOAT's exponent is off by.
#+(and qbe-cl-not-sbcl (not dotcl))
(progn
  (defun finite-float-bits (x fraction bias)
    (multiple-value-bind (m e sign) (integer-decode-float x)
      (logior (if (minusp sign) (ash 1 (if (= fraction 52) 63 31)) 0)
              (cond ((zerop m) 0)
                    ;; a subnormal may come with its leading zeros taken off
                    ((or (< (+ e bias) 1) (not (logbitp fraction m))) (ash m (+ e bias -1)))
                    (t (logior (ash (+ e bias) fraction) (ldb (byte fraction 0) m)))))))
  (defun bits-finite-float (u fraction bias one)
    (let* ((wide (= fraction 52))
           (e (ldb (byte (if wide 11 8) fraction) u))
           (m (ldb (byte fraction 0) u)))
      (when (= e (if wide 2047 255))
        (error "qbe-cl: an infinity or a NaN (bits ~x), which it cannot make on ~a" u (lisp-implementation-type)))
      (let ((x (scale-float (float (if (zerop e) m (logior m (ash 1 fraction))) one) (- (max e 1) bias))))
        (if (logbitp (if wide 63 31) u) (- x) x)))))

(defun single->bits (f)
  #-qbe-cl-not-sbcl (ldb (byte 32 0) (sb-kernel:single-float-bits f))
  #+dotcl (dotcl-float:single-float-bits f)
  #+(and qbe-cl-not-sbcl (not dotcl)) (finite-float-bits f 23 150))

(defun double-bits (d)
  #-qbe-cl-not-sbcl
  (logior (ash (ldb (byte 32 0) (sb-kernel:double-float-high-bits d)) 32)
          (sb-kernel:double-float-low-bits d))
  #+dotcl (dotcl-float:double-float-bits d)
  #+(and qbe-cl-not-sbcl (not dotcl)) (finite-float-bits d 52 1075))

(defun bits->single (u)
  "The single whose bits are the low 32 of the integer U."
  (let ((u (ldb (byte 32 0) u)))
    #-qbe-cl-not-sbcl (sb-kernel:make-single-float (if (logbitp 31 u) (- u #x100000000) u))
    #+dotcl (dotcl-float:bits-single-float u)
    #+(and qbe-cl-not-sbcl (not dotcl)) (bits-finite-float u 23 150 1f0)))

(defun bits->double (u)
  "The double whose bits are the low 64 of the integer U."
  (let ((u (ldb (byte 64 0) u)))
    #-qbe-cl-not-sbcl
    (let ((high (ash u -32)))
      (sb-kernel:make-double-float (if (logbitp 31 high) (- high #x100000000) high) (ldb (byte 32 0) u)))
    #+dotcl (dotcl-float:bits-double-float u)
    #+(and qbe-cl-not-sbcl (not dotcl)) (bits-finite-float u 52 1075 1d0)))

(defun nan-p (x)
  #-qbe-cl-not-sbcl (sb-ext:float-nan-p x)
  #+dotcl (dotcl-float:float-nan-p x)
  #+(and qbe-cl-not-sbcl (not dotcl)) (progn x nil))

(defun infinity-p (x)
  #-qbe-cl-not-sbcl (sb-ext:float-infinity-p x)
  #+dotcl (dotcl-float:float-infinity-p x)
  #+(and qbe-cl-not-sbcl (not dotcl)) (progn x nil))

(defmacro with-folding-floats (&body body)
  "Upstream folds with the C library's default environment: no traps, so 0/0 is
a NaN and an overflow an infinity.  SBCL starts with the traps enabled."
  #-qbe-cl-not-sbcl
  `(sb-int:with-float-traps-masked (:invalid :divide-by-zero :overflow :underflow :inexact)
     ,@body)
  #+qbe-cl-not-sbcl `(progn ,@body))

;;; Public operations a user may write as instructions (ops.h, before Onop).
;;; Order preserved for reference; only names matter at M0.
(defparameter *public-op-names*
  '("add" "sub" "neg" "div" "rem" "udiv" "urem" "mul"
    "and" "or" "xor" "sar" "shr" "shl"
    "ceqw" "cnew" "csgew" "csgtw" "cslew" "csltw" "cugew" "cugtw" "culew" "cultw"
    "ceql" "cnel" "csgel" "csgtl" "cslel" "csltl" "cugel" "cugtl" "culel" "cultl"
    "ceqs" "cges" "cgts" "cles" "clts" "cnes" "cos" "cuos"
    "ceqd" "cged" "cgtd" "cled" "cltd" "cned" "cod" "cuod"
    ;; not upstream (qbcl #41): signaling
    ;; ordered compares (comis: invalid on any NaN), as SBCL's < > <= >=;
    ;; QBE's own clt etc. stay quiet (ucomis)
    "sclts" "scles" "scgts" "scges" "scltd" "scled" "scgtd" "scged"
    "storeb" "storeh" "storew" "storel" "stores" "stored"
    ;; not upstream (qbcl #41, decisions 241-243): class v, a whole 128-bit
    ;; vector register (amd64 only: target-vec128).  `storev %v, %p` writes
    ;; its 16 bytes; `%v =v loadv %p` (an alias of load) reads them.
    "storev"
    "loadsb" "loadub" "loadsh" "loaduh" "loadsw" "loaduw" "load"
    "extsb" "extub" "extsh" "extuh" "extsw" "extuw"
    "exts" "truncd" "stosi" "stoui" "dtosi" "dtoui"
    "swtof" "uwtof" "sltof" "ultof" "cast"
    "alloc4" "alloc8" "alloc16"
    "vaarg" "vastart"
    "copy"
    "dbgloc"
    ;; not upstream (class o, gcroots.lisp): `keepalive %obj` keeps a Lisp object live
    ;; where a pointer derived from it is (gcroots.lisp); it emits nothing
    "keepalive"
    ;; not upstream (class o, gcroots.lisp): the two conversions between a word and a Lisp
    ;; object (gcroots.lisp).  `%o =o mkobj %w`: from here on the word is a
    ;; Lisp object (a fresh allocation just tagged, or an immediate).
    ;; `%w =l objbits %o`: the object's bits as a word that is no pointer (an
    ;; immediate's bits).  Both become copies when gcroots lowers `o`.
    "mkobj" "objbits"))

;;; Token-level aliases the parser normalizes at parse time (parse.c parseline).
;;; alias-name -> final op keyword.
(defparameter *op-aliases*
  '(("loadw" . :loadsw)
    ("loadl" . :load)
    ("loads" . :load)
    ("loadd" . :load)
    ("loadv" . :load)                   ; not upstream (qbcl #41): class v
    ("alloc1" . :alloc4)
    ("alloc2" . :alloc4)
    ;; amd64_sbcl: Lisp multiple values and argument count (amd64-sbcl.lisp)
    ("lispval" . :lispval)
    ("asmval" . :asmval)
    ("lispcount" . :lispcount)
    ("lispargc" . :lispargc)
    ("lispsetval" . :lispsetval)
    ("lispsetcount" . :lispsetcount)
    ("lispmvstart" . :lispmvstart)
    ("lispsetreg" . :lispsetreg)
    ("lispretasm" . :lispretasm)
    ;; amd64_sbcl: what an unwinder hands a jump-in entry (qbcl #18 decision 4)
    ("nlxstart" . :nlxstart)
    ("nlxcount" . :nlxcount)
    ;; amd64_sbcl: a `&more` function's extra arguments (qbcl #17)
    ("moreargs" . :moreargs)
    ;; (umulh/smulh, the high half of a full product (qbcl #20), are declared
    ;; target ops now: amd64-ops.lisp)
    ))

;;; name string -> op keyword, for the generic-instruction parse path.
;;; (phi / call / blit are handled specially by the parser, not here.)
(defparameter *writable-op*
  (let ((h (make-hash-table :test 'equal)))
    (dolist (n *public-op-names*)
      (setf (gethash n h) (intern (string-upcase n) :keyword)))
    (loop for (name . kw) in *op-aliases* do (setf (gethash name h) kw))
    h))

(defun writable-op (name)
  "Op keyword for an instruction mnemonic NAME, or NIL if not a known op."
  (values (gethash name *writable-op*)))

;;; Ops whose keyword is not itself a mnemonic print the alias that names
;;; them (:rthread -> "thread").  Without this a -d dump printed `rthread`,
;;; which the parser does not accept.  Aliases of ops that have their own
;;; mnemonic (loadw -> :loadsw prints "loadsw") are left alone.
(defparameter *alias-print-names*
  (let ((h (make-hash-table :test 'eq)))
    (loop for (name . kw) in *op-aliases*
          unless (gethash (string-downcase (symbol-name kw)) *writable-op*)
            do (setf (gethash kw h) name))
    h))

(defun op-name (op-keyword)
  "The textual mnemonic printed for an op keyword (matches optab[].name).
A declared target op prints its IL name (target-ops.lisp); an op known only
by an alias prints that alias."
  (declare (notinline target-op-il-name)) ; its DEFSTRUCT comes later
  (let ((d (target-op op-keyword)))     ; target-ops.lisp, loaded later
    (cond
      (d (target-op-il-name d))
      ((gethash op-keyword *alias-print-names*))
      (t (string-downcase (symbol-name op-keyword))))))

;;; Result-less ops that printfn suffixes with the class char (ktoc[cls]).
;;; Of these only :arg occurs pre-isel; the rest are backend-generated.
(defparameter *classchar-ops*
  '(:arg :swap :xcmp :xscmp :acmp :acmn :afcmp :xtest :xdiv :xidiv))

(defun classchar-op-p (op) (and (member op *classchar-ops*) t))

;;; Value classes.  Keywords mirror Kw/Kl/Ks/Kd and the sub-word/aggregate
;;; classes used by params/args/returns.
(defun class-char (cls)
  "The ktoc[] character for a base class."
  (ecase cls (:w #\w) (:l #\l) (:s #\s) (:d #\d)
         ;; not upstream (class o, gcroots.lisp): a Lisp object, `l` on the machine (gcroots.lisp)
         (:o #\o) (:i #\i)
         ;; not upstream (qbcl #41): a whole 128-bit vector register
         (:v #\v)))

;;; ------------------------------------------------------- op property table
;;; The `Op optab[]` of ops.h/all.h: per-opcode argument classes + the boolean
;;; flags the mid-end passes read.  argcls0/1 are indexed by result class
;;; (:w=0 :l=1 :s=2 :d=3) and hold a class keyword or :e (none) / :m (memory)
;;; / :x (any).  Rows are transliterated verbatim from ops.h:
;;;   (:op (a0.w a0.l a0.s a0.d) (a1...) canfold hasid idval commutes assoc
;;;        idemp cmpeqwl cmplgtewl eqval pinned)

(defstruct (opdesc (:constructor %make-opdesc))
  argcls0 argcls1
  canfold hasid idval commutes assoc idemp cmpeqwl cmplgtewl eqval pinned)

(defparameter *optab-data*
  '((:add (:w :l :s :d) (:w :l :s :d) 1 1 0 1 1 0 0 0 0 0)
    (:sub (:w :l :s :d) (:w :l :s :d) 1 1 0 0 0 0 0 0 0 0)
    (:neg (:w :l :s :d) (:x :x :x :x) 1 0 0 0 0 0 0 0 0 0)
    (:div (:w :l :s :d) (:w :l :s :d) 1 1 1 0 0 0 0 0 0 0)
    (:rem (:w :l :e :e) (:w :l :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:udiv (:w :l :e :e) (:w :l :e :e) 1 1 1 0 0 0 0 0 0 0)
    (:urem (:w :l :e :e) (:w :l :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:mul (:w :l :s :d) (:w :l :s :d) 1 1 1 1 0 0 0 0 0 0)
    (:and (:w :l :e :e) (:w :l :e :e) 1 0 0 1 1 1 0 0 0 0)
    (:or (:w :l :e :e) (:w :l :e :e) 1 1 0 1 1 1 0 0 0 0)
    (:xor (:w :l :e :e) (:w :l :e :e) 1 1 0 1 1 0 0 0 0 0)
    (:sar (:w :l :e :e) (:w :w :e :e) 1 1 0 0 0 0 0 0 0 0)
    (:shr (:w :l :e :e) (:w :w :e :e) 1 1 0 0 0 0 0 0 0 0)
    (:shl (:w :l :e :e) (:w :w :e :e) 1 1 0 0 0 0 0 0 0 0)
    (:ceqw (:w :w :e :e) (:w :w :e :e) 1 1 1 1 0 0 1 0 1 0)
    (:cnew (:w :w :e :e) (:w :w :e :e) 1 1 0 1 0 0 1 0 0 0)
    (:csgew (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:csgtw (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:cslew (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:csltw (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:cugew (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:cugtw (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:culew (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:cultw (:w :w :e :e) (:w :w :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:ceql (:l :l :e :e) (:l :l :e :e) 1 0 0 1 0 0 1 0 1 0)
    (:cnel (:l :l :e :e) (:l :l :e :e) 1 0 0 1 0 0 1 0 0 0)
    (:csgel (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:csgtl (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:cslel (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:csltl (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:cugel (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:cugtl (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:culel (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 1 0)
    (:cultl (:l :l :e :e) (:l :l :e :e) 1 0 0 0 0 0 0 1 0 0)
    (:ceqs (:s :s :e :e) (:s :s :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:cges (:s :s :e :e) (:s :s :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cgts (:s :s :e :e) (:s :s :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cles (:s :s :e :e) (:s :s :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:clts (:s :s :e :e) (:s :s :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cnes (:s :s :e :e) (:s :s :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:cos (:s :s :e :e) (:s :s :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:cuos (:s :s :e :e) (:s :s :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:ceqd (:d :d :e :e) (:d :d :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:cged (:d :d :e :e) (:d :d :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cgtd (:d :d :e :e) (:d :d :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cled (:d :d :e :e) (:d :d :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cltd (:d :d :e :e) (:d :d :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:cned (:d :d :e :e) (:d :d :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:cod (:d :d :e :e) (:d :d :e :e) 1 0 0 1 0 0 0 0 0 0)
    (:cuod (:d :d :e :e) (:d :d :e :e) 1 0 0 1 0 0 0 0 0 0)
    ;; not upstream (qbcl #41): signaling compares, never folded (a NaN
    ;; operand must still raise invalid at run time)
    (:sclts (:s :s :e :e) (:s :s :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scles (:s :s :e :e) (:s :s :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scgts (:s :s :e :e) (:s :s :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scges (:s :s :e :e) (:s :s :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scltd (:d :d :e :e) (:d :d :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scled (:d :d :e :e) (:d :d :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scgtd (:d :d :e :e) (:d :d :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:scged (:d :d :e :e) (:d :d :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:storeb (:w :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:storeh (:w :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:storew (:w :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:storel (:l :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:stores (:s :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:stored (:d :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; not upstream (qbcl #41): parsed with class w, as every store
    (:storev (:v :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:loadsb (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:loadub (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:loadsh (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:loaduh (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:loadsw (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:loaduw (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:load (:m :m :m :m) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:extsb (:w :w :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:extub (:w :w :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:extsh (:w :w :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:extuh (:w :w :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:extsw (:e :w :e :e) (:e :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:extuw (:e :w :e :e) (:e :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:exts (:e :e :e :s) (:e :e :e :x) 1 0 0 0 0 0 0 0 0 0)
    (:truncd (:e :e :d :e) (:e :e :x :e) 1 0 0 0 0 0 0 0 0 0)
    (:stosi (:s :s :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:stoui (:s :s :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:dtosi (:d :d :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:dtoui (:d :d :e :e) (:x :x :e :e) 1 0 0 0 0 0 0 0 0 0)
    (:swtof (:e :e :w :w) (:e :e :x :x) 1 0 0 0 0 0 0 0 0 0)
    (:uwtof (:e :e :w :w) (:e :e :x :x) 1 0 0 0 0 0 0 0 0 0)
    (:sltof (:e :e :l :l) (:e :e :x :x) 1 0 0 0 0 0 0 0 0 0)
    (:ultof (:e :e :l :l) (:e :e :x :x) 1 0 0 0 0 0 0 0 0 0)
    (:cast (:s :d :w :l) (:x :x :x :x) 1 0 0 0 0 0 0 0 0 0)
    (:alloc4 (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:alloc8 (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:alloc16 (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:vaarg (:m :m :m :m) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:vastart (:m :e :e :e) (:x :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:copy (:w :l :s :d) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 0)
    (:dbgloc (:w :e :e :e) (:w :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:keepalive (:l :l :l :l) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    ;; not upstream (qbcl #11, backend.lisp argholds-plan): never written in
    ;; IL; made after isel for `holdargs`.  `hold` reads the registers in its
    ;; xargs (each a held home) where the entry's range ends; `holdready`
    ;; marks where every home holds its value (the encoder reports the homes
    ;; there).  Both emit nothing.
    (:hold (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:holdready (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    ;; not upstream (qbcl #27 option (c)): one value of the declared list op
    ;; that follows it, past that op's first two (ir.lisp ins-xargs).  Not
    ;; written in IL (parse makes it from `name (a, b, c)`); pinned so it
    ;; keeps its place before the op.
    (:xarg (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; mkobj is pinned: it tags a fresh allocation inside pseudo-atomic and
    ;; must stay there (gvn.lisp pinned-ins, gcroots.lisp)
    (:mkobj (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:objbits (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:nop (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 0)
    (:addr (:m :m :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:blit0 (:m :e :e :e) (:m :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:blit1 (:w :e :e :e) (:x :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:sel0 (:w :e :e :e) (:x :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:sel1 (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:swap (:w :l :s :d) (:w :l :s :d) 0 0 0 0 0 0 0 0 0 0)
    (:sign (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:salloc (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xidiv (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    ;; isel-internal: one-operand mul / imul, RDX:RAX = RAX * arg0 (for umulh/smulh)
    (:xumul (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xsmul (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xdiv (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xcmp (:w :l :s :d) (:w :l :s :d) 0 0 0 0 0 0 0 0 0 0)
    ;; not upstream (qbcl #41): the signaling float compare (comiss / comisd)
    (:xscmp (:e :e :s :d) (:e :e :s :d) 0 0 0 0 0 0 0 0 0 0)
    (:xtest (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:acmp (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:acmn (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:afcmp (:e :e :s :d) (:e :e :s :d) 0 0 0 0 0 0 0 0 0 0)
    (:reqz (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:rnez (:w :l :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:par (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:parsb (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:parub (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:parsh (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:paruh (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:parc (:e :x :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:pare (:e :x :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:arg (:w :l :s :d) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:argsb (:w :e :e :e) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:argub (:w :e :e :e) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:argsh (:w :e :e :e) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:arguh (:w :e :e :e) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:argc (:e :x :e :e) (:e :l :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:arge (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:argv (:x :x :x :x) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    (:call (:m :m :m :m) (:x :x :x :x) 0 0 0 0 0 0 0 0 0 1)
    ;; (amd64_sbcl's thread/nil/setthread/setnil/getsp/setsp/getfp are
    ;; declared target ops: amd64-sbcl-ops.lisp.)
    ;; amd64_sbcl: `%v =l lispval %call, N` / `%n =l lispcount %call` read a
    ;; Lisp call's extra results; `%n =l lispargc` the incoming count;
    ;; `lispsetval N, %v` / `lispsetcount %n` set a Lisp return's.  Pinned:
    ;; abi1 finds them by position (next to their call / their ret).
    ;; (qbcl #41) a lispval of an unboxed call may be a float (=d / =s), and
    ;; abi1 makes it :lispfixval (the N-th fixed-call register of its class)
    (:lispval      (:e :l :l :l) (:e :l :l :l) 0 0 0 0 0 0 0 0 0 1)
    (:lispfixval   (:e :l :l :l) (:e :l :l :l) 0 0 0 0 0 0 0 0 0 1)
    ;; amd64_sbcl (qbcl #37 D1): `%w =l asmval %v, 1` right after the declared
    ;; target op defining %v reads the second result (RSI) of the
    ;; assembly-routine call that op becomes (asmcall-mask bit 21).  Pinned,
    ;; and never dropped: it must stay right after its op through gvn, gcm and
    ;; gcroots until isel lowers the pair (amd64-isel).
    (:asmval       (:e :l :e :e) (:e :l :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:lispcount    (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:lispargc     (:e :x :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:lispsetval   (:w :e :e :e) (:l :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:lispsetcount (:l :e :e :e) (:x :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; qbcl #14: `%s =l lispmvstart %call` makes the call receive unknown
    ;; values and reads where they start (RBX; the count is `lispcount`);
    ;; `lispsetreg R, %v` loads register R (an amd64_sbcl register number) and
    ;; `lispretasm DISP` makes the block's ret a jump to the SBCL assembly
    ;; routine whose NIL-relative cell is at DISP (return-multiple,
    ;; tail-call-variable, unwind), reading the registers lispsetreg loaded.
    (:lispmvstart  (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:lispsetreg   (:w :e :e :e) (:l :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:lispretasm   (:l :e :e :e) (:x :e :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; amd64_sbcl: `%s =l nlxstart` / `%n =l nlxcount` at the head of a jump-in
    ;; entry read what the unwinder passed (SBCL: start of the values in RBX,
    ;; their count in RCX).  Pinned: abi1 turns them into copies right after
    ;; the entry's pseudo-call (amd64-sbcl.lisp lisp-nlx-entries).
    (:nlxstart     (:e :x :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    (:nlxcount     (:e :x :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; amd64_sbcl (qbcl #17): `%ctx =l moreargs N` in the start block of a
    ;; `lisp` function with N fixed arguments.  The prologue moves the
    ;; arguments past the N-th out of the frame (as SBCL's COPY-MORE-ARG) to
    ;; a region below it and leaves %ctx pointing at the first of them; the
    ;; i-th is at [%ctx - 8i] (amd64-sbcl.lisp).  Pinned; abi1 removes it.
    (:moreargs     (:e :l :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; (umulh/smulh: declared target ops, amd64-ops.lisp)
    ;; amd64_sbcl, non-local exits (qbcl #18): `%pc =l blkaddr @L` is L's
    ;; address, L being a jump-in entry (amd64-sbcl.lisp).  Pinned: blkaddr
    ;; closes its block, whose invisible second edge leads to L.  (getfp is a
    ;; declared target op: amd64-sbcl-ops.lisp.)
    (:blkaddr      (:e :x :e :e) (:e :x :e :e) 0 0 0 0 0 0 0 0 0 1)
    ;; isel-internal flag-setting ops (result of a compare feeding a value).
    (:flagieq  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagine  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagisge (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagisgt (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagisle (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagislt (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagiuge (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagiugt (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagiule (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagiult (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfeq  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfge  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfgt  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfle  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagflt  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfne  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfo   (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:flagfuo  (:x :x :e :e) (:x :x :e :e) 0 0 0 0 0 0 0 0 0 0)
    ;; isel-internal conditional-select (cmov) ops.
    (:xselieq  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xseline  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselisge (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselisgt (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselisle (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselislt (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xseliuge (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xseliugt (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xseliule (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xseliult (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    ;; after a float compare: the values are still words (cmov), their
    ;; classes w / l (qbcl #41, run204: the float classes here put an
    ;; integer constant in a 4-byte .Lfp slot that an 8-byte cmov read)
    (:xselfeq  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselfge  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselfgt  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselfle  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselflt  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselfne  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselfo   (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    (:xselfuo  (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0)
    ;; not upstream (qbcl #41): on a signed overflow (amd64-isel selsel)
    (:xselio   (:w :l :e :e) (:w :l :e :e) 0 0 0 0 0 0 0 0 0 0))
  "ops.h optab rows.  (Remaining isel-internal ops are omitted; not needed
pre-isel.)")

(defparameter *optab-v-column*
  '((:copy :v :x) (:load :m :x))
  "Not upstream (qbcl #41): the fifth column of the argcls rows, for an
instruction of class v (cls-idx 4): (op arg0 arg1).  Every op not listed takes
no class-v instruction (:e :e).  The upstream rows above stay four wide.")

(defparameter *optab*
  (let ((h (make-hash-table :test 'eq)))
    (dolist (row *optab-data* h)
      (destructuring-bind (name a0 a1 cf hi id co as im ic lg cv pn) row
        (let ((vcol (cdr (assoc name *optab-v-column*))))
          (setf a0 (append a0 (list (or (first vcol) :e)))
                a1 (append a1 (list (or (second vcol) :e)))))
        (setf (gethash name h)
              (%make-opdesc
               :argcls0 (coerce a0 'vector) :argcls1 (coerce a1 'vector)
               :canfold (= cf 1) :hasid (= hi 1) :idval id
               :commutes (= co 1) :assoc (= as 1) :idemp (= im 1)
               :cmpeqwl (= ic 1) :cmplgtewl (= lg 1) :eqval cv :pinned (= pn 1)))))))

(defun opdesc (op)
  (or (gethash op *optab*) (error "qbe: no optab entry for ~s" op)))

(defun op-canfold   (op) (opdesc-canfold   (opdesc op)))
(defun op-hasid     (op) (opdesc-hasid     (opdesc op)))
(defun op-idval     (op) (opdesc-idval     (opdesc op)))   ; 0/1 value
(defun op-commutes  (op) (opdesc-commutes  (opdesc op)))
(defun op-assoc     (op) (opdesc-assoc     (opdesc op)))
(defun op-idemp     (op) (opdesc-idemp     (opdesc op)))
(defun op-cmpeqwl   (op) (opdesc-cmpeqwl   (opdesc op)))
(defun op-cmplgtewl (op) (opdesc-cmplgtewl (opdesc op)))
(defun op-eqval     (op) (opdesc-eqval     (opdesc op)))   ; 0/1 value
(defun op-pinned    (op) (opdesc-pinned    (opdesc op)))

(defun cls-idx (cls) (ecase cls (:w 0) (:l 1) (:s 2) (:d 3) ((:o :i) 1)   ; :o, :i read l's row
                         (:v 4)))     ; not upstream (qbcl #41): *optab-v-column*

(defun argcls (op cls n)
  "Class of arg N (0/1) of an OP whose result class is CLS (mirrors argcls())."
  (aref (if (zerop n) (opdesc-argcls0 (opdesc op)) (opdesc-argcls1 (opdesc op)))
        (cls-idx cls)))

;;; ---------------------------------------------------------- width lattice
;;; copy.c width analysis: a temp's `width` records the narrowest signed/
;;; unsigned byte/half/word range its definition guarantees.
;;;   0=WFull 1=Wsb 2=Wub 3=Wsh 4=Wuh 5=Wsw 6=Wuw
(defparameter *ext-ops*     #(:extsb :extub :extsh :extuh :extsw :extuw))
(defparameter *par-bh-ops*  #(:parsb :parub :parsh :paruh))
(defun iscmp-op (op)
  (case op
    ((:ceqw :cnew :csgew :csgtw :cslew :csltw :cugew :cugtw :culew :cultw
    :ceql :cnel :csgel :csgtl :cslel :csltl :cugel :cugtl :culel :cultl
    :ceqs :cges :cgts :cles :clts :cnes :cos :cuos
    :ceqd :cged :cgtd :cled :cltd :cned :cod :cuod
    :sclts :scles :scgts :scges :scltd :scled :scgtd :scged)
     t)))

(defun def-width (op cls)
  "copy.c filluse: the width class implied by defining OP with result CLS."
  (let ((w (case op
             ((:extsb :loadsb :parsb) 1) ((:extub :loadub :parub) 2)
             ((:extsh :loadsh :parsh) 3) ((:extuh :loaduh :paruh) 4)
             ((:extsw :loadsw) 5) ((:extuw :loaduw) 6)
             (t (if (iscmp-op op) 2 0)))))  ; Wub
    ;; a signed/unsigned WORD range in a Kw result is just full width
    (if (and (member w '(5 6)) (eq cls :w)) 0 w)))
