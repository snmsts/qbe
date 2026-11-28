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
;;;; Lanes are numbered from the low end; [x y] lists them low first.
;;;;
;;;; Operands.  An operand of class v may be a temp of class s or d as well:
;;;; the op reads its whole register, and the lanes above the value's own
;;;; are undefined (qbe-cl's s and d ops do not keep them zero; SBCL's do, a
;;;; difference the translator handles).  The result may be of class v, d or
;;;; s: the op writes the whole register and a d or s result is its lowest
;;;; lane (`%re =d unpcklpd %c, %z` is SBCL's realpart).  Every operand is a
;;;; temp in a register: a constant is refused (copy it to a temp first;
;;;; zeropd / zerops give a zero).  shufpd / shufps take the same register
;;;; twice, the only form SBCL writes; N is an integer constant (0..3 for
;;;; shufpd, 0..255 for shufps).
;;;;
;;;; Two-address form.  The machine instruction overwrites its first operand;
;;;; the emitter copies a to r first (movapd, the whole register: movsd would
;;;; keep r's old upper lane) and, when r is b's register and not a's, b to
;;;; xmm15 before that, as stock's generators use a temporary.
;;;;
;;;; None of these raise a floating-point exception, so none takes a `ctx`
;;;; mark.  Packed arithmetic (addpd ..) comes with the SBCL complex VOPs
;;;; that use it.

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

(defun vec-isel (name kind)
  "The isel function of a lane op of KIND (:bin :shuf :un :zero): check the
operands, then select the op as it is (no fixarg: every operand stays a
register temp, the shuffle immediate a constant)."
  (lambda (i fn)
    (declare (ignore fn))
    (ecase kind
      (:bin (vec-check-reg-arg name (ins-arg0 i)) (vec-check-reg-arg name (ins-arg1 i)))
      (:un (vec-check-reg-arg name (ins-arg0 i)))
      (:shuf
       (vec-check-reg-arg name (ins-arg0 i))
       (let* ((c (ins-arg1 i)) (n (and (con-p c) (isconbits c)))
              (hi (if (string= name "shufpd") 3 255)))
         (unless (and n (<= 0 n hi))
           (abi-unsupported (format nil "~a selector ~s: an integer constant 0..~d" name c hi)))))
      (:zero))
    (emiti (copy-ins i))))

(defun vec-imm (i) (isconbits (ins-arg1 i)))

(defun vec-prepare (i)
  "The two-address operands of lane op I: (values dst src), after the
copies that put a (and, when it must be saved, b) in place are planned.
Returns the list of (to . from) class-v copies to make first."
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (pre '()))
    (when (and (tmp-or-reg-p a1) (ref= a1 to) (not (ref= a0 to)))
      (push (cons (vec-x15) a1) pre)
      (setf a1 (vec-x15)))
    (unless (ref= a0 to) (push (cons to a0) pre))
    (values to a1 (nreverse pre))))

(defun tmp-or-reg-p (r) (or (tmp-p r) (reg-p r)))

(defun vec-emit (mnem kind)
  (lambda (i e)
    (flet ((r (x) (regtoa (reg-id x) +slong+)))
      (case kind
        (:zero (es-out e "~C~a %~a, %~a~%" #\Tab (if (string= mnem "zeropd") "xorpd" "xorps")
                       (r (ins-to i)) (r (ins-to i))))
        ;; one operand, the whole destination written: no two-address copy
        (:un (es-out e "~C~a %~a, %~a~%" #\Tab mnem (r (ins-arg0 i)) (r (ins-to i))))
        (t
         (multiple-value-bind (to a1 pre) (vec-prepare i)
           (loop for (d . s) in pre do (be-emitcopy d s :v e))
           (ecase kind
             (:bin (es-out e "~C~a %~a, %~a~%" #\Tab mnem (r a1) (r to)))
             (:shuf (es-out e "~C~a $~d, %~a, %~a~%" #\Tab mnem (vec-imm i) (r to) (r to))))))))))

(defun vec-encode (prefix opcode kind)
  (lambda (e i)
    (let ((to (ins-to i)))
      (ecase kind
        (:zero (sse-rr e prefix opcode to to))
        (:un (sse-rr e prefix opcode to (ins-arg0 i)))
        ((:bin :shuf)
         (multiple-value-bind (to a1 pre) (vec-prepare i)
           (loop for (d . s) in pre do (enc-vcopy e d s))
           (if (eq kind :bin)
               (sse-rr e prefix opcode to a1)
               (progn (sse-rr e prefix opcode to to) (e8 e (vec-imm i))))))))))

(defmacro define-vec-op (op name kind prefix opcode)
  `(register-target-op ,op
     :il-name ,name :targets *amd64-targets*
     :result '(:v :d :s)
     :args ',(ecase kind (:bin '(:v :v)) (:shuf '(:v :w)) (:un '(:v)) (:zero '()))
     :effect :pure
     :isel (vec-isel ,name ,kind)
     :emit (vec-emit ,name ,kind)
     :encode (vec-encode ,prefix ,opcode ,kind)))

(define-vec-op :unpcklpd "unpcklpd" :bin #x66 #x14)
(define-vec-op :unpckhpd "unpckhpd" :bin #x66 #x15)
(define-vec-op :unpcklps "unpcklps" :bin nil #x14)
(define-vec-op :shufpd "shufpd" :shuf #x66 #xc6)
(define-vec-op :shufps "shufps" :shuf nil #xc6)
(define-vec-op :movq "movq" :un #xf3 #x7e)
(define-vec-op :zeropd "zeropd" :zero #x66 #x57)
(define-vec-op :zerops "zerops" :zero nil #x57)
