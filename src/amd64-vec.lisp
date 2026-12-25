;;;; amd64-vec.lisp --- SSE lane ops on class v (target-ops.lisp; qbcl #41)
;;;;
;;;; Not upstream QBE.  Loaded with the amd64 backend, after amd64-ops.
;;;;
;;;; Class v (qbcl decisions 241-243) is a whole 128-bit XMM register, on the
;;;; amd64 targets only.  The ops here are one IL op per SSE instruction,
;;;; named by its mnemonic (decision 244): a client that knows which
;;;; instructions it wants (qbcl's translator, copying SBCL's x86-64 VOPs)
;;;; writes them, and qbe-cl allocates the registers.
;;;;
;;;;   %r =v unpcklpd %a, %b    r = [a.0 b.0]          (66 0F 14)
;;;;   %r =v unpckhpd %a, %b    r = [a.1 b.1]          (66 0F 15)
;;;;   %r =v unpcklps %a, %b    r = [a.0 b.0 a.1 b.1]  (0F 14)
;;;;   %r =v shufpd %a, N       shufpd $N, a, a        (66 0F C6 ib)
;;;;   %r =v shufps %a, N       shufps $N, a, a        (0F C6 ib)
;;;;   %r =v movq %a            r = [a's low 64 bits, 0]  (F3 0F 7E)
;;;;   %r =v zeropd             xorpd r, r             (66 0F 57)
;;;;   %r =v zerops             xorps r, r             (0F 57)
;;;;
;;;;   movddup / movsldup / movshdup %a     (SSE3; F2 0F 12, F3 0F 12, F3 0F 16)
;;;;   addpd subpd mulpd divpd addps subps mulps divps addsubpd addsubps %a, %b
;;;;   xorpd xorps andpd andps pcmpeqd %a, %b
;;;;   cmpeqpd / cmpeqps %a, %b            cmppd / cmpps with predicate 0 (eq)
;;;;   %k =w movmskpd / movmskps %a       the lanes' sign bits in a word
;;;;
;;;; Lanes are numbered from the low end; [x y] lists them low first.  The
;;;; arithmetic and the compares may raise a SIMD floating-point exception
;;;; and take a `ctx N` mark (the encoder reports their operands, (:xmm :v n),
;;;; as for addsd).  Which of SSE3's ops a client may use is its business
;;;; (SBCL picks the /sse3 VOPs by *backend-subfeatures*).
;;;;
;;;; Operands.  An operand of class v may be a temp of class s or d as well:
;;;; the op reads its whole register, and the lanes above the value's own
;;;; are undefined (qbe-cl's s and d ops do not keep them zero; SBCL's do, a
;;;; difference the translator handles).  The result may be of class v, d or
;;;; s: the op writes the whole register and a d or s result is its lowest
;;;; lane (`%re =d unpcklpd %c, %z` is SBCL's realpart).  Every operand is a
;;;; temp in a register: an s or d constant is loaded into one first (isel,
;;;; as SBCL's load TN; zeropd / zerops give a zero).  shufpd / shufps take the same register
;;;; twice, the only form SBCL writes; N is an integer constant (0..3 for
;;;; shufpd, 0..255 for shufps).
;;;;
;;;; Two-address form.  The machine instruction overwrites its first operand;
;;;; the emitter copies a to r first (movapd, the whole register: movsd would
;;;; keep r's old upper lane) and, when r is b's register and not a's, b to
;;;; xmm15 before that, as stock's generators use a temporary.
;;;;
;;;; A 128-bit constant (stock's register-inline-constant :oword, the sign
;;;; masks) is written v_LO_HI (decision 246), each half 64 bits, and only as
;;;; the second operand of a two-operand op here (xorpd %y, v_0x8000000000000000_0),
;;;; where stock has it: isel puts its 16 bytes in the fp pool, 16-byte
;;;; aligned, and the op reads them RIP-relative.  Anywhere else a class v
;;;; constant is refused (fixarg).

(in-package #:qbe)

(defparameter *amd64-targets* '("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl"))

(defun vec-x15 () (rg (+ +xmm0+ 15)))

(defun vec-fp-tmp-p (r)
  (and (tmp-p r) (member (tmp-cls r) '(:s :d :v))))

(defun vec-check-reg-arg (name r)
  (unless (vec-fp-tmp-p r)
    (abi-unsupported
     (format nil "~a operand ~a: a class v operand must be a temp of class s, d or v~@[ (a constant goes to a temp first)~]"
             name (if (con-p r) "constant" "other") (con-p r)))))

(defun vec-con-p (r) (and (con-p r) (eq (con-kind r) :bits) (eql (con-flt r) 3)))

(defun vec-pool-ref (c)
  "Class v constant C (v_LO_HI, decision 246) as the RIP-relative memory
operand of its 16 bytes in the fp pool, 16-byte aligned (stock's
register-inline-constant :oword), as fixarg [A] does for s and d."
  (make-mem :offset (make-con :kind :addr
                              :symname (format nil "\"~afp~d\"" (tg-asloc) (stashbits (con-value c) 16))
                              :symtype nil :off 0)
            :base nil :index nil :scale 0))

(defun vec-scalar-con-p (r)
  (and (con-p r) (eq (con-kind r) :bits) (not (eql (con-flt r) 3))))

(defun vec-isel (name kind)
  "The isel function of a lane op of KIND (see define-vec-op): check the
operands, then select the op as it is (no fixarg: every operand stays a
register temp, the shuffle immediate a constant).  A scalar constant (a
float, or the bits gvn folded a cast to) goes to a fresh temp first, a load
from the fp pool, as SBCL loads such an operand into a register (its load
TN, movss / movsd); a class v constant may be the second operand of a
two-operand op (the pool, read by the op)."
  (lambda (i fn)
    (let ((ic (copy-ins i)) (loads '()))
      (flet ((reg-arg (n)
               (let ((a (if (zerop n) (ins-arg0 ic) (ins-arg1 ic))))
                 (cond ((vec-scalar-con-p a)
                        (let* ((k (if (eql (con-flt a) 1) :s :d))
                               (tm (newtmp "isel" k fn)))
                          (push (cons tm a) loads)
                          (if (zerop n) (setf (ins-arg0 ic) tm) (setf (ins-arg1 ic) tm))))
                       (t (vec-check-reg-arg name a))))))
        (ecase kind
          ((:bin :cmp)
           (reg-arg 0)
           (if (vec-con-p (ins-arg1 ic))
               (setf (ins-arg1 ic) (vec-pool-ref (ins-arg1 ic)))
               (reg-arg 1)))
          ((:un :mask) (reg-arg 0))
          (:shuf
           (reg-arg 0)
           (let* ((c (ins-arg1 ic)) (n (and (con-p c) (isconbits c)))
                  (hi (if (string= name "shufpd") 3 255)))
             (unless (and n (<= 0 n hi))
               (abi-unsupported (format nil "~a selector ~s: an integer constant 0..~d" name c hi)))))
          (:zero)))
      ;; isel emits backwards: the op, then the loads that come before it
      (emiti ic)
      (loop for (tm . c) in loads
            do (emit :copy (tmp-cls tm) tm c nil)
               (setf (ins-arg0 (car *emitted*))
                     (fixarg (ins-arg0 (car *emitted*)) :copy (tmp-cls tm) fn))))))

(defun vec-imm (i) (isconbits (ins-arg1 i)))

(defun tmp-or-reg-p (r) (or (tmp-p r) (reg-p r)))

(defun vec-prepare (i commutes)
  "The two-address operands of lane op I: (values dst src copies), COPIES
the (to . from) class-v copies to make first: a into dst, and before that b
into xmm15 when dst is b's register (unless the op COMMUTES: then a and b
trade places)."
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (pre '()))
    (when (and (tmp-or-reg-p a1) (ref= a1 to) (not (ref= a0 to)))
      (if commutes
          (rotatef a0 a1)
          (progn (push (cons (vec-x15) a1) pre)
                 (setf a1 (vec-x15)))))
    (unless (ref= a0 to) (push (cons to a0) pre))
    (values to a1 (nreverse pre))))

(defun vec-emit (mnem kind commutes)
  (lambda (i e)
    (flet ((r (x) (regtoa (reg-id x) +slong+)))
      (case kind
        (:zero (es-out e "~C~a %~a, %~a~%" (tab-char) (if (string= mnem "zeropd") "xorpd" "xorps")
                       (r (ins-to i)) (r (ins-to i))))
        ;; one operand, the whole destination written: no two-address copy
        (:un (es-out e "~C~a %~a, %~a~%" (tab-char) mnem (r (ins-arg0 i)) (r (ins-to i))))
        (:mask (es-out e "~C~a %~a, %~a~%" (tab-char) mnem (r (ins-arg0 i))
                       (regtoa (reg-id (ins-to i)) +sword+)))
        (t
         (multiple-value-bind (to a1 pre) (vec-prepare i commutes)
           (loop for (d . s) in pre do (be-emitcopy d s :v e))
           (ecase kind
             ((:bin :cmp)
              (es-out e "~C~a " (tab-char) mnem)
              (if (mem-p a1) (emit-mem a1 e) (es-out e "%~a" (r a1)))
              (es-out e ", %~a~%" (r to)))
             (:shuf (es-out e "~C~a $~d, %~a, %~a~%" (tab-char) mnem (vec-imm i) (r to) (r to))))))))))

(defun vec-encode (prefix opcode kind commutes)
  (lambda (e i)
    (let ((to (ins-to i)))
      (ecase kind
        (:zero (sse-rr e prefix opcode to to))
        ((:un :mask)
         (enc-note-ctx e i to (ins-cls i) (ins-arg0 i) :v)
         (sse-rr e prefix opcode to (ins-arg0 i)))
        ((:bin :shuf :cmp)
         (multiple-value-bind (to a1 pre) (vec-prepare i commutes)
           (loop for (d . s) in pre do (enc-vcopy e d s))
           ;; after the two-address copies: the context is the op's
           (enc-note-ctx e i to :v (if (eq kind :shuf) to a1) :v)
           (ecase kind
             (:bin (sse-op e prefix opcode to a1))      ; a1 a register or a pool constant
             ;; predicate 0: eq.  The byte follows a memory operand's
             ;; displacement, so a RIP-relative one counts it (:tail 1)
             (:cmp (if (mem-operand-p a1)
                       (enc-rm-mem e (rhw to) a1 0 (list #x0f opcode) :prefix prefix :tail 1)
                       (sse-rr e prefix opcode to a1))
                   (e8 e 0))
             (:shuf (sse-rr e prefix opcode to to) (e8 e (vec-imm i))))))))))

;;; KIND: :bin  r = a op b (two-address)      :shuf  r = op(a, a, N)
;;;       :un   r = op(a), all of r written   :zero  r = 0
;;;       :cmp  r = cmpeq(a, b) (the predicate byte 0)
;;;       :mask r (a word) = the lanes' sign bits (movmsk)
;;; COMMUTES: a and b may trade places (gvn, and the two-address copy).
;;; CTX: the op may raise a SIMD floating-point exception, so the IL may mark
;;; it `ctx N` (the encoder reports its operands, as for addsd).
(defmacro define-vec-op (op name kind prefix opcode &key commutes ctx)
  `(register-target-op ,op
     :il-name ,name :targets *amd64-targets*
     :result ',(if (eq kind :mask) :w '(:v :d :s))
     :args ',(ecase kind ((:bin :cmp) '(:v :v)) (:shuf '(:v :w)) ((:un :mask) '(:v)) (:zero '()))
     :effect :pure :commutes ,commutes
     ,@(when ctx '(:ctx :before))
     :isel (vec-isel ,name ,kind)
     :emit (vec-emit ,name ,kind ,commutes)
     :encode (vec-encode ,prefix ,opcode ,kind ,commutes)))

;;; lanes (step 2)
(define-vec-op :unpcklpd "unpcklpd" :bin #x66 #x14)
(define-vec-op :unpckhpd "unpckhpd" :bin #x66 #x15)
(define-vec-op :unpcklps "unpcklps" :bin nil #x14)
;;; qbcl #41 (decision 276): an integer simd-pack from two words (SBCL's
;;; %MAKE-SIMD-PACK-UB64: movq dst lo; movq tmp hi; punpcklqdq dst tmp)
(define-vec-op :punpcklqdq "punpcklqdq" :bin #x66 #x6c)
(define-vec-op :shufpd "shufpd" :shuf #x66 #xc6)
(define-vec-op :shufps "shufps" :shuf nil #xc6)
(define-vec-op :movq "movq" :un #xf3 #x7e)
(define-vec-op :zeropd "zeropd" :zero #x66 #x57)
(define-vec-op :zerops "zerops" :zero nil #x57)
;;; SSE3 duplicates (SBCL's */complex-*-float/sse3)
(define-vec-op :movddup "movddup" :un #xf2 #x12)
(define-vec-op :movsldup "movsldup" :un #xf3 #x12)
(define-vec-op :movshdup "movshdup" :un #xf3 #x16)

;;; packed arithmetic (step 3): SBCL's +, -, *, / on complex floats
(define-vec-op :addpd "addpd" :bin #x66 #x58 :commutes t :ctx t)
(define-vec-op :subpd "subpd" :bin #x66 #x5c :ctx t)
(define-vec-op :mulpd "mulpd" :bin #x66 #x59 :commutes t :ctx t)
(define-vec-op :divpd "divpd" :bin #x66 #x5e :ctx t)
(define-vec-op :addps "addps" :bin nil #x58 :commutes t :ctx t)
(define-vec-op :subps "subps" :bin nil #x5c :ctx t)
(define-vec-op :mulps "mulps" :bin nil #x59 :commutes t :ctx t)
(define-vec-op :divps "divps" :bin nil #x5e :ctx t)
(define-vec-op :addsubpd "addsubpd" :bin #x66 #xd0 :ctx t)
(define-vec-op :addsubps "addsubps" :bin #xf2 #xd0 :ctx t)
;;; bitwise (the sign masks of %negate / conjugate / abs; no exceptions)
(define-vec-op :xorpd "xorpd" :bin #x66 #x57 :commutes t)
(define-vec-op :xorps "xorps" :bin nil #x57 :commutes t)
(define-vec-op :andpd "andpd" :bin #x66 #x54 :commutes t)
(define-vec-op :andps "andps" :bin nil #x54 :commutes t)
;;; comparisons (SBCL's = and EQL on complex floats): a mask per lane, then
;;; its sign bits in a word
(define-vec-op :cmpeqpd "cmpeqpd" :cmp #x66 #xc2 :commutes t :ctx t)
(define-vec-op :cmpeqps "cmpeqps" :cmp nil #xc2 :commutes t :ctx t)
(define-vec-op :pcmpeqd "pcmpeqd" :bin #x66 #x76 :commutes t)
(define-vec-op :movmskpd "movmskpd" :mask #x66 #x50)
(define-vec-op :movmskps "movmskps" :mask nil #x50)

;;; ---------------------------------------------------------------- scalar
;;; `%i =l cvtsd2si %x` / `cvtss2si`: a double / single to a signed word,
;;; rounded by the current rounding mode (MXCSR), as SBCL's %UNARY-ROUND
;;; (x86-64/float.lisp:1234; QBE's dtosi / stosi truncate: cvttsd2si).  %x a
;;; float temp (a register or its spill slot) or a constant (loaded into a
;;; temp first).  May raise invalid (a value out of range): `ctx N`.
(defun vec-cvt-isel (cls)
  (lambda (i fn)
    (let ((ic (copy-ins i)) (a (ins-arg0 i)))
      (cond ((vec-scalar-con-p a)
             (let ((tm (newtmp "isel" cls fn)))
               (setf (ins-arg0 ic) tm)
               (emiti ic)
               (emit :copy cls tm a nil)
               (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy cls fn))))
            ((and (tmp-p a) (eq (tmp-cls a) cls)) (emiti ic))
            (t (abi-unsupported (format nil "the ~a operand of a scalar float op: ~s" cls a)))))))

(defmacro define-cvt2si (op name cls prefix)
  `(register-target-op ,op
     :il-name ,name :targets *amd64-targets*
     :result :l :args '(,cls) :effect :pure :ctx :before
     :isel (vec-cvt-isel ,cls)
     :emit (lambda (i e)
             (es-out e "~C~a " (tab-char) ,name)
             (let ((a (ins-arg0 i)))
               (if (reg-p a) (es-out e "%~a" (regtoa (reg-id a) +slong+)) (emit-mem a e)))
             (es-out e ", %~a~%" (regtoa (reg-id (ins-to i)) +slong+)))
     :encode (lambda (e i)
               (enc-note-ctx e i (ins-to i) :l (ins-arg0 i) ,cls)
               (sse-op e ,prefix #x2d (ins-to i) (ins-arg0 i) 1))))

(define-cvt2si :cvtsd2si "cvtsd2si" :d #xf2)
(define-cvt2si :cvtss2si "cvtss2si" :s #xf3)

;;; `%y =d sqrtsd %x` / `%y =s sqrtss %x`: the square root, as SBCL's FSQRT
;;; (x86-64/float.lisp: unless x is y, xorpd y, y first; sqrtsd y, x): the
;;; lanes above the result stay 0 (decision 247; sqrtsd keeps its
;;; destination's).  %x a float temp or a constant (loaded first).  May raise
;;; invalid (a negative %x): `ctx N`, the operand reported as stock's (sqrt x).
(defmacro define-sqrt (op name cls prefix)
  `(register-target-op ,op
     :il-name ,name :targets *amd64-targets*
     :result ,cls :args '(,cls) :effect :pure :ctx :before
     :isel (vec-cvt-isel ,cls)
     :emit (lambda (i e)
             (let ((to (ins-to i)) (a (ins-arg0 i)))
               (unless (ref= to a)
                 (es-out e "~C~a %~a, %~a~%" (tab-char) ,(if (eq cls :d) "xorpd" "xorps")
                         (regtoa (reg-id to) +slong+) (regtoa (reg-id to) +slong+)))
               (es-out e "~C~a " (tab-char) ,name)
               (if (reg-p a) (es-out e "%~a" (regtoa (reg-id a) +slong+)) (emit-mem a e))
               (es-out e ", %~a~%" (regtoa (reg-id to) +slong+))))
     :encode (lambda (e i)
               (let ((to (ins-to i)) (a (ins-arg0 i)))
                 (unless (ref= to a) (sse-rr e ,(if (eq cls :d) #x66 nil) #x57 to to))
                 (enc-note-ctx e i to ,cls a ,cls)
                 (sse-op e ,prefix #x51 to a 0)))))

(define-sqrt :sqrtsd "sqrtsd" :d #xf2)
(define-sqrt :sqrtss "sqrtss" :s #xf3)
