;;;; arm64-ops.lisp --- arm64 code of the target ops amd64-ops.lisp declares
;;;;
;;;; Not upstream QBE (qbcl #41, P7).  Each op means what its declaration says
;;;; (amd64-ops.lisp); here is how arm64 writes it.  Not here, because no arm64
;;;; instruction does it: udiv2 (a 128 / 64 division; SBCL's arm64 backend
;;;; divides in software too), cpuid, rdtsc.

(in-package #:qbe)

(defmacro define-arm64-op (op &body options)
  `(define-target-impl ,op :arm64
     :targets ("arm64" "arm64_apple" "arm64_win" "arm64_sbcl") ,@options))

(defun a64-dp1 (e rd rn opcode6)
  "Data-processing (1 source), 64 bits: 1|1|0|11010110|00000|opcode|Rn|Rd."
  (aw e (logior #xdac00000 (ash opcode6 10) (ash (a64-hw rn) 5) (a64-hw rd))))

;;; umulh / smulh.  Class w: the 64-bit product (umull / smull), its high half.
(flet ((mulh (signed)
         (values
          (lambda (i e)
            (if (eq (ins-cls i) :l)
                (a64-emitf (if signed "smulh %=, %0, %1" "umulh %=, %0, %1") i e)
                (progn (a64-emitf (if signed "smull %L=, %W0, %W1" "umull %L=, %W0, %W1") i e)
                       (a64-emitf "lsr %L=, %L=, #32" i e))))
          (lambda (e i)
            (let ((to (ins-to i)) (a (ins-arg0 i)) (b (ins-arg1 i)) (xzr (a64rg +a64-sp+)))
              (if (eq (ins-cls i) :l)
                  (a64-dp3 e :l to a b xzr (if signed #b010 #b110) 0)
                  (progn (a64-dp3 e :l to a b xzr (if signed #b001 #b101) 0)
                         (a64-bfm e #b10 :l to to 32 63 1))))))))
  (multiple-value-bind (emit encode) (mulh nil)
    (define-arm64-op :umulh :emit emit :encode encode))
  (multiple-value-bind (emit encode) (mulh t)
    (define-arm64-op :smulh :emit emit :encode encode)))

;;; msb: 63 - clz.  %x is not 0, so clz is 0..63 and the subtraction is an xor
;;; with 63.
(define-arm64-op :msb
  :emit (lambda (i e) (a64-emitf "clz %=, %0" i e) (a64-emitf "eor %=, %=, #63" i e))
  :encode (lambda (e i)
            (a64-dp1 e (ins-to i) (ins-arg0 i) #b000100)
            (a64-enc-logic-imm e #b10 :l (ins-to i) (ins-to i) 63)))

;;; ctz: the bits reversed, then clz, which is 64 for 0.
(define-arm64-op :ctz
  :emit (lambda (i e) (a64-emitf "rbit %=, %0" i e) (a64-emitf "clz %=, %=" i e))
  :encode (lambda (e i)
            (a64-dp1 e (ins-to i) (ins-arg0 i) #b000000)
            (a64-dp1 e (ins-to i) (ins-to i) #b000100)))

(define-arm64-op :bswap
  :emit "rev %=, %0"
  :encode (lambda (e i) (a64-dp1 e (ins-to i) (ins-arg0 i) #b000011)))

;;; extr Rd, Rn, Rm, #n: Rn:Rm shifted right by n.
(defun a64-extr (e rd rn rm n)
  (aw e (logior #x93c00000 (ash (a64-hw rm) 16) (ash n 10) (ash (a64-hw rn) 5) (a64-hw rd))))

;;; rotr: a constant count (mod 64) is an extr of the register with itself.
(define-arm64-op :rotr
  :isel (lambda (i fn)
          (let* ((n (ins-arg1 i)) (ic (a64-sel-in-regs-but i fn (con-bits-p n))))
            (when (con-bits-p n)
              (setf (ins-arg1 ic) (getcon (logand (con-rawbits n) 63) fn)))))
  :emit (lambda (i e)
          (if (con-p (ins-arg1 i))
              (a64-emitf (format nil "ror %=, %0, #~d" (con-rawbits (ins-arg1 i))) i e)
              (a64-emitf "ror %=, %0, %1" i e)))
  :encode (lambda (e i)
            (let ((to (ins-to i)) (a (ins-arg0 i)) (n (ins-arg1 i)))
              (if (con-p n)
                  (a64-extr e to a a (con-rawbits n))
                  (a64-dp2 e :l to a n #b001011)))))

;;; shrd (%lo, %hi, N), N constant: extr.
(define-arm64-op :shrd
  :isel (lambda (i fn)
          (let ((n (first (ins-xargs i))))
            (unless (and (con-bits-p n) (<= 1 (con-rawbits n) 63))
              (error "qbe: shrd needs a constant count 1..63, not ~s" n))
            (let ((ic (copy-ins i)))
              (setf (ins-xargs ic) nil)
              (setf ic (a64-sel-in-regs ic fn))
              (setf (ins-xargs ic) (list n)))))
  :emit (lambda (i e)
          (ae-out e "~Cextr~C~a, ~a, ~a, #~d~%" (tab-char) (tab-char) (a64-rname (reg-id (ins-to i)) :l)
                  (a64-rname (reg-id (ins-arg1 i)) :l) (a64-rname (reg-id (ins-arg0 i)) :l)
                  (con-rawbits (first (ins-xargs i)))))
  :encode (lambda (e i)
            (a64-extr e (ins-to i) (ins-arg1 i) (ins-arg0 i) (con-rawbits (first (ins-xargs i))))))

;;; popcnt: the vector unit's cnt, through V31 (the emitter's own scratch).
(define-arm64-op :popcnt
  :emit (lambda (i e)
          (a64-emitf "fmov d31, %L0" i e)
          (ae-out e "~Ccnt~Cv31.8b, v31.8b~%~Caddv~Cb31, v31.8b~%" (tab-char) (tab-char) (tab-char) (tab-char))
          (a64-emitf "fmov %L=, d31" i e))
  :encode (lambda (e i)
            (aw e (logior #x9e670000 (ash (a64-hw (ins-arg0 i)) 5) 31))
            (aw e #x0e205bff)
            (aw e #x0e31bbff)
            (aw e (logior #x9e660000 (ash 31 5) (a64-hw (ins-to i))))))
