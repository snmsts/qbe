;;;; arm64-vec.lisp --- class v on arm64: a whole 128-bit SIMD register (qbcl #41, P7)
;;;;
;;;; Not upstream QBE.  Loaded with the arm64 backend, after arm64-ops.
;;;;
;;;; The ops are amd64-vec.lisp's, by their names and with their meaning (one
;;;; SSE instruction each); here is how arm64 does them.  NEON has three
;;;; operands, so no copies come first.  Not here: addsubpd and addsubps (SBCL
;;;; writes them only for a processor with SSE3).
;;;;
;;;; cvtsd2si and cvtss2si round to the nearest, ties to even, whatever the
;;;; rounding mode: `fcvtns`, SBCL's %UNARY-ROUND on arm64.
;;;;
;;;; What an op needs besides its operands goes through v31 and the emitter's
;;;; scratch register (a64-scratch).  Every instruction is written once
;;;; (vec-insns), with its text and its word.

(in-package #:qbe)

(defun a64-vn (r) "The number of the SIMD register R, an operand or 31." (if (integerp r) r (a64-hw r)))

(defun a64v (e text word rd rn &optional (rm 0))
  "One instruction to E, an AE (text) or an AENC (code): TEXT takes the register
numbers by position (~0@*), WORD has their fields 0."
  (if (ae-p e)
      (ae-out e "~C~?~%" (tab-char) text (list rd rn rm))
      (aw e (logior word (ash rm 16) (ash rn 5) rd))))

(defun a64v-mov (e to from) (a64v e "mov v~d.16b, v~d.16b" #x4ea01c00 to from from))
;; `mov` is `orr` with the operand twice: its text names it once

(defun a64v-const (e con)
  "The class v constant CON into v31."
  (let* ((bits (con-value con)) (tmp (a64-scratch)) (n (- tmp +a64-r0+)))
    (flet ((half (v)
             (let ((c (make-con :kind :bits :value (if (logbitp 63 v) (- v (ash 1 64)) v))))
               (if (ae-p e) (a64-emit-loadcon c tmp :l e) (a64-enc-loadcon-bits e c (a64rg tmp) :l)))))
      (half (ldb (byte 64 0) bits))
      (a64v e "fmov d~d, x~d" #x9e670000 31 n)
      (unless (zerop (ldb (byte 64 64) bits))
        (half (ldb (byte 64 64) bits))
        (a64v e "mov v~d.d[1], x~d" #x4e181c00 31 n))
      31)))

;;; ------------------------------------------------------ moves and memory
(defun a64v-mem (e loadp v m)
  "Load or store the whole register number V at M, a slot, a register or an
address of arm64-sbcl.lisp's (base + offset or base + index)."
  (let ((what (if loadp "ldr" "str")) (l (if loadp #x400000 0)))
    (flet ((at (base off)
             (cond ((and (<= 0 off 65520) (zerop (mod off 16)))
                    (if (ae-p e)
                        (ae-out e "~C~a q~d, [~a, #~d]~%" (tab-char) what v (a64-rname base :l) off)
                        (aw e (logior #x3d800000 l (ash (ash off -4) 10) (ash (a64-hw (a64rg base)) 5) v)))
                    t)
                   ((<= -256 off 255)
                    (if (ae-p e)
                        (ae-out e "~C~a q~d, [~a, #~d]~%" (tab-char) (if loadp "ldur" "stur") v (a64-rname base :l) off)
                        (aw e (logior #x3c800000 l (ash (ldb (byte 9 0) off) 12) (ash (a64-hw (a64rg base)) 5) v)))
                    t)
                   (t nil))))
      (cond
        ((slot-ref-p m)
         (let ((es (if (ae-p e) e (aenc-es e))))
           (unless (at (a64-slot-base m es) (a64-slot m es))
             (let ((i (make-ins :op :addr :cls :l :to (a64rg (a64-scratch)) :arg0 m)))
               (if (ae-p e) (a64-emitins i e) (aenc-ins e i)))
             (at (a64-scratch) 0))))
        ((reg-p m) (at (reg-id m) 0))
        ((and (mem-p m) (mem-index m))
         (if (ae-p e)
             (ae-out e "~C~a q~d, [~a, ~a]~%" (tab-char) what v
                     (a64-rname (reg-id (mem-base m)) :l) (a64-rname (reg-id (mem-index m)) :l))
             (aw e (logior #x3ca06800 l (ash (a64-hw (mem-index m)) 16) (ash (a64-hw (mem-base m)) 5) v))))
        ((mem-p m) (or (at (reg-id (mem-base m)) (con-value (mem-offset m)))
                       (error "arm64: a class v access at offset ~d" (con-value (mem-offset m)))))
        (t (error "arm64: a class v access at ~s" m))))))

(defun a64-vec-move-p (i)
  (or (eq (ins-op i) :storev) (and (eq (ins-cls i) :v) (member (ins-op i) '(:copy :load :swap)) t)))

(defun a64-vec-move (e i)
  "The copy, load, store or swap I of class v."
  (let ((to (ins-to i)) (a (ins-arg0 i)) (b (ins-arg1 i)))
    (ecase (ins-op i)
      (:storev (a64v-mem e nil (a64-vn a) b))
      (:load (a64v-mem e t (a64-vn to) a))
      (:swap (a64v-mov e 31 (a64-vn a)) (a64v-mov e (a64-vn a) (a64-vn b)) (a64v-mov e (a64-vn b) 31))
      (:copy (cond ((or (null to) (ref= to a)))
                   ((and (reg-p to) (reg-p a)) (a64v-mov e (a64-vn to) (a64-vn a)))
                   ((reg-p to) (a64v-mem e t (a64-vn to) a))
                   ((reg-p a) (a64v-mem e nil (a64-vn a) to))
                   (t (a64v-mem e t 31 a) (a64v-mem e nil 31 to)))))))

;;; ------------------------------------------------------------------- ops
(defun a64-vec-con-p (r) (and (con-p r) (eq (con-kind r) :bits) (eql (con-flt r) 3)))

(defun a64-vec-isel (nargs shuf vconst)
  "Operands of class s, d or v in registers, a scalar constant loaded into one
first; SHUF: the last one the integer that selects the lanes; VCONST: the
second may be a class v constant."
  (lambda (i fn)
    (let ((ic (copy-ins i)))
      (emiti ic)
      (flet ((arg (a)
               (cond ((and (con-p a) (eq (con-kind a) :bits) (not (eql (con-flt a) 3)))
                      (a64-fixarg a (if (eql (con-flt a) 1) :s :d) nil fn))
                     ((and (tmp-p a) (member (tmp-cls a) '(:s :d :v))) a)
                     (t (abi-unsupported (format nil "~(~a~) operand ~s" (ins-op i) a))))))
        (when (plusp nargs) (setf (ins-arg0 ic) (arg (ins-arg0 ic))))
        (cond (shuf (unless (and (con-p (ins-arg1 ic)) (isconbits (ins-arg1 ic)))
                      (abi-unsupported (format nil "~(~a~) selector" (ins-op i)))))
              ((and vconst (a64-vec-con-p (ins-arg1 ic))))
              ((= nargs 2) (setf (ins-arg1 ic) (arg (ins-arg1 ic)))))))))

(defmacro define-arm64-vec (op name result args (&key shuf vconst (effect :pure) ctx commutes) &body insns)
  "The op OP: amd64-vec.lisp's declaration, or if that is not loaded the same
here, and INSNS, which write its instructions to E with the numbers TO, A, B."
  (let ((gen (gensym)))
    `(progn
       (unless (target-op ,op)
         (register-target-op ,op :il-name ,name :targets '() :result ',result :args ',args
                                 :effect ,effect :commutes ,commutes ,@(when ctx '(:ctx :before))))
       (flet ((,gen (e i)
                (let* ((to (a64-hw (ins-to i)))
                       (a ,(if args '(a64-hw (ins-arg0 i)) nil))
                       (b ,(cond (shuf '(isconbits (ins-arg1 i)))
                                 ((cdr args) '(if (a64-vec-con-p (ins-arg1 i)) (a64v-const e (ins-arg1 i)) (a64-hw (ins-arg1 i)))))))
                  (declare (ignorable a b))
                  ,@insns)))
         (define-target-impl ,op :arm64
           :targets ("arm64" "arm64_apple" "arm64_win" "arm64_sbcl")
           :isel (a64-vec-isel ,(if shuf 1 (length args)) ,shuf ,vconst)
           :emit (lambda (i e) (,gen e i))
           :encode #',gen)))))

(macrolet ((three (op name text word &rest keys)
             `(define-arm64-vec ,op ,name (:v :d :s) (:v :v) (:vconst t ,@keys) (a64v e ,text ,word to a b))))
  (three :unpcklpd "unpcklpd" "zip1 v~d.2d, v~d.2d, v~d.2d" #x4ec03800)
  (three :unpckhpd "unpckhpd" "zip2 v~d.2d, v~d.2d, v~d.2d" #x4ec07800)
  (three :unpcklps "unpcklps" "zip1 v~d.4s, v~d.4s, v~d.4s" #x4e803800)
  (three :punpcklqdq "punpcklqdq" "zip1 v~d.2d, v~d.2d, v~d.2d" #x4ec03800)
  (three :addpd "addpd" "fadd v~d.2d, v~d.2d, v~d.2d" #x4e60d400 :commutes t :ctx t)
  (three :subpd "subpd" "fsub v~d.2d, v~d.2d, v~d.2d" #x4ee0d400 :ctx t)
  (three :mulpd "mulpd" "fmul v~d.2d, v~d.2d, v~d.2d" #x6e60dc00 :commutes t :ctx t)
  (three :divpd "divpd" "fdiv v~d.2d, v~d.2d, v~d.2d" #x6e60fc00 :ctx t)
  (three :addps "addps" "fadd v~d.4s, v~d.4s, v~d.4s" #x4e20d400 :commutes t :ctx t)
  (three :subps "subps" "fsub v~d.4s, v~d.4s, v~d.4s" #x4ea0d400 :ctx t)
  (three :mulps "mulps" "fmul v~d.4s, v~d.4s, v~d.4s" #x6e20dc00 :commutes t :ctx t)
  (three :divps "divps" "fdiv v~d.4s, v~d.4s, v~d.4s" #x6e20fc00 :ctx t)
  (three :xorpd "xorpd" "eor v~d.16b, v~d.16b, v~d.16b" #x6e201c00 :commutes t)
  (three :xorps "xorps" "eor v~d.16b, v~d.16b, v~d.16b" #x6e201c00 :commutes t)
  (three :andpd "andpd" "and v~d.16b, v~d.16b, v~d.16b" #x4e201c00 :commutes t)
  (three :andps "andps" "and v~d.16b, v~d.16b, v~d.16b" #x4e201c00 :commutes t)
  (three :cmpeqpd "cmpeqpd" "fcmeq v~d.2d, v~d.2d, v~d.2d" #x4e60e400 :commutes t :ctx t)
  (three :cmpeqps "cmpeqps" "fcmeq v~d.4s, v~d.4s, v~d.4s" #x4e20e400 :commutes t :ctx t)
  (three :pcmpeqd "pcmpeqd" "cmeq v~d.4s, v~d.4s, v~d.4s" #x6ea08c00 :commutes t))

(define-arm64-vec :movq "movq" (:v :d :s) (:v) () (a64v e "fmov d~d, d~d" #x1e604000 to a))
(define-arm64-vec :zeropd "zeropd" (:v :d :s) () () (a64v e "movi v~d.2d, #0" #x6f00e400 to 0))
(define-arm64-vec :zerops "zerops" (:v :d :s) () () (a64v e "movi v~d.2d, #0" #x6f00e400 to 0))
(define-arm64-vec :movddup "movddup" (:v :d :s) (:v) () (a64v e "dup v~d.2d, v~d.d[0]" #x4e080400 to a))
(define-arm64-vec :movsldup "movsldup" (:v :d :s) (:v) ()
  (a64v e "trn1 v~d.4s, v~d.4s, v~d.4s" #x4e802800 to a a))
(define-arm64-vec :movshdup "movshdup" (:v :d :s) (:v) ()
  (a64v e "trn2 v~d.4s, v~d.4s, v~d.4s" #x4e806800 to a a))

;;; the lanes of a the selector names, from the low end
(define-arm64-vec :shufpd "shufpd" (:v :d :s) (:v :w) (:shuf t)
  (ecase b
    (0 (a64v e "dup v~d.2d, v~d.d[0]" #x4e080400 to a))
    (1 (a64v e "ext v~d.16b, v~d.16b, v~d.16b, #8" #x6e004000 to a a))
    (2 (a64v-mov e to a))
    (3 (a64v e "dup v~d.2d, v~d.d[1]" #x4e180400 to a))))
(define-arm64-vec :shufps "shufps" (:v :d :s) (:v :w) (:shuf t)
  (unless (<= 0 b 255) (error "arm64: shufps selector ~d" b))
  (dotimes (k 4)
    (let ((j (ldb (byte 2 (* 2 k)) b)))
      (a64v e (format nil "mov v~~d.s[~d], v~~d.s[~d]" k j)
            (logior #x6e000400 (ash (+ (* 8 k) 4) 16) (ash (* 4 j) 11)) 31 a)))
  (a64v-mov e to 31))

;;; the lanes' sign bits in a word
(define-arm64-vec :movmskpd "movmskpd" :w (:v) ()
  (let ((n (- (a64-scratch) +a64-r0+)))
    (a64v e "ushr v~d.2d, v~d.2d, #63" #x6f410400 31 a)
    (a64v e "fmov x~d, d~d" #x9e660000 to 31)
    (a64v e "mov x~d, v~d.d[1]" #x4e183c00 n 31)
    (a64v e "orr x~d, x~d, x~d, lsl #1" #xaa000400 to to n)))
(define-arm64-vec :movmskps "movmskps" :w (:v) ()
  (let ((n (- (a64-scratch) +a64-r0+)))
    (a64v e "ushr v~d.4s, v~d.4s, #31" #x6f210400 31 a)
    (a64v e "fmov w~d, s~d" #x1e260000 to 31)
    (loop for k from 1 to 3
          do (a64v e (format nil "mov w~~d, v~~d.s[~d]" k) (logior #x0e003c00 (ash (+ (* 8 k) 4) 16)) n 31)
             (a64v e (format nil "orr x~~d, x~~d, x~~d, lsl #~d" k) (logior #xaa000000 (ash k 10)) to to n))))

;;; ---------------------------------------------------------------- scalar
(macrolet ((one (op name result cls text word)
             `(define-arm64-vec ,op ,name ,result (,cls) (:ctx t) (a64v e ,text ,word to a))))
  (one :cvtsd2si "cvtsd2si" :l :d "fcvtns x~d, d~d" #x9e600000)
  (one :cvtss2si "cvtss2si" :l :s "fcvtns x~d, s~d" #x9e200000)
  (one :sqrtsd "sqrtsd" :d :d "fsqrt d~d, d~d" #x1e61c000)
  (one :sqrtss "sqrtss" :s :s "fsqrt s~d, s~d" #x1e21c000))
