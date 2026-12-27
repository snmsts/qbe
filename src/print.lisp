;;;; print.lisp --- module -> QBE IL text  (mirrors printfn/printref)
;;;;
;;;; Output is byte-compatible with `qbe -dP` (the after-parsing dump), which
;;;; is the M0 diff oracle.  Note printfn prints the *internal* form:
;;;; `function $name() {`, no linkage, params already lowered to par ins, etc.

(in-package #:qbe)

(defparameter *ret-types*
  '(:retw :retl :rets :retd :retsb :retub :retsh :retuh :retc :ret0))

;;; isel flag-conditioned jump terminators (all.h JMPS jf* entries).
(defparameter *jf-jumps*
  '(:jfieq :jfine :jfisge :jfisgt :jfisle :jfislt :jfiuge :jfiugt :jfiule :jfiult
    :jffeq :jffge :jffgt :jffle :jfflt :jffne :jffo :jffuo :jfio))

(defun jf-jump-p (jt) (and (member jt *jf-jumps*) t))

(defun fmt-c-float (x)
  "C printf %f / %lf: fixed notation, 6 fractional digits."
  (format nil "~,6F" x))

(defun print-con (c stream)
  (when (eq c *undef*) (return-from print-con (write-string "UNDEF" stream)))
  (ecase (con-kind c)
    (:bits
     (case (con-flt c)
       (1 (format stream "s_~a" (fmt-c-float (con-value c))))
       (2 (format stream "d_~a" (fmt-c-float (con-value c))))
       (3 (format stream "v_0x~x_0x~x" (ldb (byte 64 0) (con-value c)) (ldb (byte 64 64) (con-value c))))
       (t (format stream "~d" (con-value c)))))
    (:addr
     (when (member :ext (con-symtype c)) (write-string "extern " stream))
     (when (member :thr (con-symtype c)) (write-string "thread " stream))
     (when (member :abs (con-symtype c)) (write-string "abs " stream))
     (format stream "$~a" (con-symname c))
     (unless (zerop (con-off c)) (format stream "~@d" (con-off c))))
    (:undef (write-string "UNDEF" stream))))

(defun print-ref (r stream)
  (cond
    ((null r)         (write-string "R" stream))
    ((tmp-p r)        (format stream "%~a" (tmp-name r)))
    ((con-p r)        (print-con r stream))
    ((typep r 'typ)   (format stream ":~a" (typ-name r)))
    ((integerp r)     (format stream "~d" r))
    ((reg-p r)        (format stream "R~d" (reg-id r)))
    ((call-ref-p r)   (format stream "~(~4,'0x~)" (call-ref-val r)))  ; %04x (lowercase)
    ((slot-ref-p r)   (format stream "S~d" (slot-ref-n r)))
    ((mem-p r)        (print-mem r stream))
    ((eq r :lisp)     (write-string "lisp" stream))   ; a not-yet-lowered `call lisp`
    ((eq r :lisp-tail) (write-string "lisp tail" stream))
    ((eq r :lisp-push) (write-string "lisp pushed" stream))
    ((eq r :lisp-counted) (write-string "lisp counted" stream))
    ((eq r :lisp-unboxed) (write-string "lisp unboxed" stream))
    ((eq r :lisp-fixed) (write-string "lisp fixed" stream))
    ((eq r :lisp-fixed-mv) (write-string "lisp fixed" stream))   ; internal (qbcl #41)
    ((eq r :lisp-fixed-tail) (write-string "lisp fixed tail" stream))
    ((eq r :lisp-fixed-unboxed) (write-string "lisp fixed unboxed" stream))
    (t (error "qbe: cannot print ref ~s" r))))

(defun print-mem (m stream)
  "printref RMem: `[offset + base + scale * index]` (parse.c printref)."
  (write-char #\[ stream)
  (let ((sep nil))
    (let ((off (mem-offset m)))
      (when (and off (not (eq (con-kind off) :undef)))
        (print-con off stream) (setf sep t)))
    (when (mem-base m)
      (when sep (write-string " + " stream))
      (print-ref (mem-base m) stream) (setf sep t))
    (when (mem-index m)
      (when sep (write-string " + " stream))
      (format stream "~d * " (mem-scale m))
      (print-ref (mem-index m) stream)))
  (write-char #\] stream))

(defun print-phi (p stream)
  (write-char (tab-char) stream)
  (print-ref (phi-to p) stream)
  (format stream " =~c phi " (class-char (phi-cls p)))
  (loop for rest on (phi-args p)
        for (blk . ref) = (car rest) do
          (format stream "@~a " (blk-name blk))
          (print-ref ref stream)
          (when (cdr rest) (write-string ", " stream)))
  (write-char #\Newline stream))

(defvar *print-blk* nil "The block print-fn is printing (for blkaddr).")

(defun print-ins (i stream &optional pending-xargs)
  "PENDING-XARGS: the values of the `xarg` instructions right before I (qbcl
#27 option (c)), printed at the end of I's list."
  (write-char (tab-char) stream)
  (let ((to (ins-to i)))
    (unless (null to)
      (print-ref to stream)
      (format stream " =~c " (class-char (ins-cls i))))
    (write-string (op-name (ins-op i)) stream)
    (when (and (null to) (classchar-op-p (ins-op i)))
      (write-char (class-char (ins-cls i)) stream))
    ;; amd64_sbcl (qbcl #18): blkaddr names its block's invisible second edge
    (when (and (eq (ins-op i) :blkaddr) *print-blk*)
      (format stream " @~a" (blk-name (blk-s2 *print-blk*))))
    (cond
      ((target-op-list-args-p (ins-op i))   ; not upstream: `name (a, b)` (target-ops.lisp)
       (write-string " (" stream)
       (unless (null (ins-arg0 i)) (print-ref (ins-arg0 i) stream))
       (unless (null (ins-arg1 i))
         (write-string ", " stream)
         (print-ref (ins-arg1 i) stream))
       (dolist (x (append pending-xargs (ins-xargs i)))   ; qbcl #27 option (c)
         (write-string ", " stream)
         (print-ref x stream))
       (write-char #\) stream))
      (t
       (unless (null (ins-arg0 i))
         (write-char #\Space stream)
         (print-ref (ins-arg0 i) stream))
       (unless (null (ins-arg1 i))
         (write-string ", " stream)
         (print-ref (ins-arg1 i) stream))))
    (when (ins-ctx i) (format stream " ctx ~d" (ins-ctx i)))   ; not upstream (qbcl #31)
    (write-char #\Newline stream)))

(defun print-jmp (b fn stream)
  (let ((jt (blk-jmp-type b)) (arg (blk-jmp-arg b)))
    (cond
      ((member jt *ret-types*)
       (format stream "~c~a" (tab-char) (string-downcase (symbol-name jt)))
       (unless (and (eq jt :ret0) (null arg))
         (write-char #\Space stream)
         (print-ref arg stream))
       (when (eq jt :retc)
         (format stream ", :~a" (typ-name (fn-rettyp fn))))
       (write-char #\Newline stream))
      ((eq jt :hlt) (format stream "~chlt~%" (tab-char)))
      ;; amd64_sbcl (qbcl #18): after a blkaddr, control goes on to s1; the
      ;; edge to s2 (the jump-in entry) is only for the analyses
      ((eq jt :nlx)
       (unless (eq (blk-s1 b) (blk-link b))
         (format stream "~cjmp @~a~%" (tab-char) (blk-name (blk-s1 b)))))
      ;; not upstream (qbcl #11): the entry's argument-count check (parse.lisp)
      ((eq jt :argcheck)
       (let ((ck (fn-argcheck fn)))
         (format stream "~cargcheck ~d, ~@[~d, ~]@~a, @~a~%" (tab-char) (car ck) (cdr ck)
                 (blk-name (blk-s2 b)) (blk-name (blk-s1 b)))))
      ((target-jump jt)                 ; declared target terminators (target-ops.lisp)
       (format stream "~c~a~%" (tab-char) (target-jump-il-name (target-jump jt))))
      ((eq jt :jmp)
       (unless (eq (blk-s1 b) (blk-link b))
         (format stream "~cjmp @~a~%" (tab-char) (blk-name (blk-s1 b)))))
      ((eq jt :jnz)
       (format stream "~cjnz " (tab-char))
       (print-ref arg stream)
       (format stream ", @~a, @~a~%" (blk-name (blk-s1 b)) (blk-name (blk-s2 b))))
      ;; isel flag-conditioned jumps: no arg (condition lives in the flags).
      ((jf-jump-p jt)
       (format stream "~c~a @~a, @~a~%" (tab-char) (string-downcase (symbol-name jt))
               (blk-name (blk-s1 b)) (blk-name (blk-s2 b))))
      (t (error "qbe: cannot print jmp ~s" jt)))))

(defun print-fn (fn &optional (stream *standard-output*))
  (format stream "function $~a() {~%" (fn-name fn))
  (dolist (b (fn-blocks fn))
    (format stream "@~a~%" (blk-name b))
    (dolist (p (blk-phis b)) (print-phi p stream))
    (let ((*print-blk* b) (pending '()))
      ;; `xarg`s print inside the list op that follows them, as written
      ;; (qbcl #27 option (c)); one not followed by a list op prints as is
      (dolist (i (blk-ins b))
        (cond ((eq (ins-op i) :xarg) (push i pending))
              ((and pending (target-op-list-args-p (ins-op i)))
               (print-ins i stream (mapcar #'ins-arg0 (reverse pending)))
               (setf pending '()))
              (t (dolist (x (reverse pending)) (print-ins x stream))
                 (setf pending '())
                 (print-ins i stream))))
      (dolist (x (reverse pending)) (print-ins x stream)))
    (print-jmp b fn stream))
  (format stream "}~%"))

(defun print-fn-to-string (fn)
  (with-output-to-string (s) (print-fn fn s)))
