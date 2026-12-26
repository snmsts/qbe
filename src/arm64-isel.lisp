;;;; arm64-isel.lisp --- arm64 instruction selection (G3), mirrors arm64/isel.c.
;;;;
;;;; Verified against `qbe -t arm64_apple -dI` ("> After instruction selection:").
;;;; Much smaller than amd64/isel.c: no address-matching (arm64 has no complex
;;;; addressing to fold), so it is mostly imm/logimm classification, fixarg
;;;; (constants -> registers / fp-pool loads, fast-local slots -> addr), selcmp
;;;; (Oacmp/Oacmn/Oafcmp + flag/jump-code fixup), and fast-alloc slot assignment.
;;;;
;;;; As elsewhere QBE emits backward; our `emit`/`emiti` push onto *emitted*,
;;;; so emitting in QBE's order yields QBE's final block order.

(in-package #:qbe)

;;; ------------------------------------------------------------------- imm
;;; arm64/isel.c enum Imm: how a constant fits an add/sub/cmp immediate.

(defconstant +a64-iother+ 0)
(defconstant +a64-iplo12+ 1) (defconstant +a64-iphi12+ 2) (defconstant +a64-iplo24+ 3)
(defconstant +a64-inlo12+ 4) (defconstant +a64-inhi12+ 5) (defconstant +a64-inlo24+ 6)

(defun a64-imm (c k)
  "arm64/isel.c imm: classify con C at class K.  Returns (values enum n) where
n is the (possibly negated) magnitude."
  (if (not (eq (con-kind c) :bits))
      (values +a64-iother+ 0)
      (let ((n (con-rawbits c)) (i +a64-iplo12+))
        (when (eq k :w) (setf n (s32* n)))
        (when (< n 0) (setf i +a64-inlo12+ n (u64* (- n))))
        (cond
          ((= (logand n #x000fff) n) (values i n))
          ((= (logand n #xfff000) n) (values (+ i 1) n))
          ((= (logand n #xffffff) n) (values (+ i 2) n))
          (t (values +a64-iother+ n))))))

(defun arm64-logimm (x k)
  "arm64/isel.c arm64_logimm: t if X is a valid logical (and/or/xor) immediate."
  (let ((x (u64* x)))
    (when (eq k :w) (setf x (u64* (logior (logand x #xffffffff) (ash x 32)))))
    (when (logbitp 0 x) (setf x (u64* (lognot x))))
    (cond
      ((= x 0) nil)
      ((= x #xaaaaaaaaaaaaaaaa) t)
      (t (let ((n (block find
                    (let ((n (logand x #xf)))
                      (when (= (u64* (* #x1111111111111111 n)) x) (return-from find n)))
                    (let ((n (logand x #xff)))
                      (when (= (u64* (* #x0101010101010101 n)) x) (return-from find n)))
                    (let ((n (logand x #xffff)))
                      (when (= (u64* (* #x0001000100010001 n)) x) (return-from find n)))
                    (let ((n (logand x #xffffffff)))
                      (when (= (u64* (* #x0000000100000001 n)) x) (return-from find n)))
                    x)))
           (= (logand n (u64* (+ n (logand n (- n))))) 0))))))

;;; ------------------------------------------------------------------ fixarg
;;; arm64/isel.c fixarg: rewrite one operand so the emitter can encode it.
;;; QBE mutates *pr; we return the (possibly new) ref and let callers assign it.

(defun a64-fixarg (r k phi fn)
  "arm64/isel.c fixarg (operand R, class K).  Returns the operand to use."
  ;; QBE's Km (memory-pointer arg class of load/store/addr/call) is #defined to
  ;; Kl, so a Km operand class is just Kl; normalize the distinct :m keyword.
  (when (eq k :m) (setf k :l))
  (cond
    ((con-p r)
     (cond
       ;; extern (GOT, SExt) or Apple thread-local (SThr) address operand.
       ((and (eq (con-kind r) :addr)
             (or (member :ext (con-symtype r))
                 (and (tg-apple) (member :thr (con-symtype r)))))
        (let ((r1 (newtmp "isel" :l fn)) (result nil))
          (setf result r1)
          (when (/= (con-off r) 0)             ; nonzero addend: add it back on
            (let ((r2 (newtmp "isel" :l fn))
                  (r3 (newcon (make-con :kind :bits :value (con-off r)) fn)))
              (emit :add :l r1 r2 r3)
              (setf r1 r2)))
          (when (and (tg-apple) (member :thr (con-symtype r)))
            ;; Apple TLS: call the variable's descriptor (in x0) via tlv helper.
            (emit :copy :l r1 (a64rg +a64-r0+) nil)
            (let ((nr1 (newtmp "isel" :l fn)) (r2 (newtmp "isel" :l fn)))
              (emit :call :w nil nr1 (make-call-ref 33))
              (emit :copy :l (a64rg +a64-r0+) r2 nil)
              (emit :load :l nr1 r2 nil)
              (setf r1 r2)))
          ;; the address itself, with a zeroed addend
          (let ((cc (make-con :kind :addr :symname (con-symname r)
                              :symtype (con-symtype r) :off 0)))
            (emit :copy :l r1 (newcon cc fn) nil))
          result))
       ;; an integer constant destined for a phi in an int class is left alone
       ((and (= (cls-base k) 0) phi) r)
       ((= (cls-base k) 0)
        (let ((r1 (newtmp "isel" k fn)))
          (emit :copy k r1 r nil)
          r1))
       (t
        ;; a float constant is loaded from the "<asloc>fpN" pool slot
        (let* ((n (stashbits (con-rawbits r) (if (kwide k) 8 4)))
               (r1 (newtmp "isel" k fn))
               (r2 (newtmp "isel" :l fn))
               (cc (make-con :kind :addr
                             :symname (format nil "\"~afp~d\"" (tg-asloc) n)
                             :symtype nil :off 0)))
          (cond ((lisp-target-p) (emit :load k r1 (newcon cc fn) nil)) ; not upstream: near
                (t (emit :load k r1 r2 nil)
                   (emit :copy :l r2 (newcon cc fn) nil)))
          r1))))
    ((and (tmp-p r) (/= (tmp-slot r) -1))
     (let ((r1 (newtmp "isel" :l fn)))
       (emit :addr :l r1 (make-slot-ref (tmp-slot r)) nil)
       r1))
    (t r)))

;;; ------------------------------------------------------------------ selcmp
(defun a64-selcmp (a0 a1 k fn)
  "arm64/isel.c selcmp: emit the Oacmp/Oacmn/Oafcmp for compare operands A0/A1
at class K.  Returns t if the operands were swapped (caller adjusts the code)."
  (if (= (cls-base k) 1)
      (progn
        (emit :afcmp k nil a0 a1)
        (let ((ci (car *emitted*)))
          (setf (ins-arg0 ci) (a64-fixarg (ins-arg0 ci) k nil fn)
                (ins-arg1 ci) (a64-fixarg (ins-arg1 ci) k nil fn)))
        nil)
      (let ((swap (con-p a0)) (fix t) (cmp :acmp) r)
        (when swap (rotatef a0 a1))
        (setf r a1)
        (when (con-p r)
          (multiple-value-bind (enum n) (a64-imm r k)
            (cond
              ((or (= enum +a64-iplo12+) (= enum +a64-iphi12+)) (setf fix nil))
              ((or (= enum +a64-inlo12+) (= enum +a64-inhi12+))
               (setf cmp :acmn r (getcon n fn) fix nil)))))
        (emit cmp k nil a0 r)
        (let ((ci (car *emitted*)))
          (setf (ins-arg0 ci) (a64-fixarg (ins-arg0 ci) k nil fn))
          (when fix (setf (ins-arg1 ci) (a64-fixarg (ins-arg1 ci) k nil fn))))
        swap)))

;;; ------------------------------------------------------------------ sel
(defun a64-callable (r fn)
  "arm64/isel.c callable: t if R is a direct-callable call target."
  (declare (ignore fn))
  (or (tmp-p r)
      (and (con-p r) (eq (con-kind r) :addr) (= (con-off r) 0))))

(defparameter *a64-alloc-slot*
  '((:alloc4 . 4) (:alloc8 . 8) (:alloc16 . 16))
  "arm64/isel.c fast-alloc slot loop: alloc op -> its byte alignment n.")

(defun a64-sel-in-regs (i fn)
  "Not upstream (qbcl #41): emit I with every operand in a register, its xargs
(target-ops.lisp, a list op's values past the second) included."
  (let ((op (ins-op i)) (ic (copy-ins i)))
    (emiti ic)
    (setf (ins-arg0 ic) (a64-fixarg (ins-arg0 ic) (argcls op (ins-cls i) 0) nil fn)
          (ins-arg1 ic) (a64-fixarg (ins-arg1 ic) (argcls op (ins-cls i) 1) nil fn)
          (ins-xargs ic) (mapcar (lambda (r) (a64-fixarg r :l nil fn)) (ins-xargs ic)))
    ic))

(defun a64-sel-in-regs-but (i fn keep1)
  "Not upstream (qbcl #41): as a64-sel-in-regs, but with KEEP1 the second
operand (a constant the instruction holds) stays as it is."
  (let* ((a1 (ins-arg1 i)) (ic (copy-ins i)))
    (when keep1 (setf (ins-arg1 ic) nil))
    (setf ic (a64-sel-in-regs ic fn))
    (when keep1 (setf (ins-arg1 ic) a1))
    ic))

(defun a64-take-xargs (vec k)
  "Not upstream (qbcl #41): the instruction VEC[K] and how many `xarg`s right
before it are its own; a copy that holds them if there are any (amd64-isel)."
  (let* ((i (aref vec k)) (nx (target-op-nxargs (ins-op i))))
    (if (zerop nx)
        (values i 0)
        (let ((ic (copy-ins i)))
          (unless (and (>= (- k nx) 0)
                       (loop for j from (- k nx) below k always (eq (ins-op (aref vec j)) :xarg)))
            (error "qbe: ~a: its ~d values past the second are not right before it"
                   (op-name (ins-op i)) nx))
          (setf (ins-xargs ic) (loop for j from (- k nx) below k collect (ins-arg0 (aref vec j))))
          (values ic nx)))))

;;; Not upstream (qbcl #41): `%w =l asmval %v, 1` right after the target op that
;;; defines %v, whose machine code leaves a second result in a register
;;; (target-impl :second-result; amd64-isel's sel-asmval).
(defvar *a64-second-result-copied* nil "While such an op is selected: the copy out is there.")
(defun a64-sel-asmval (fn vec k)
  "Select VEC[K], an asmval, and its op before it.  Returns how many instructions that was."
  (let* ((i (aref vec k)) (op (and (> k 0) (aref vec (1- k))))
         (impl (and op (target-op-impl (ins-op op) :arm64))) (r (and impl (target-impl-second-result impl)))
         (n (ins-arg1 i)))
    (unless (and r (tmp-p (ins-arg0 i)) (eq (ins-to op) (ins-arg0 i)) (con-p n) (eql (con-value n) 1))
      (error "qbe: asmval not of the one second result of the op right before it"))
    (emit :copy :l (ins-to i) (a64rg r) nil)
    (multiple-value-bind (ic nx) (a64-take-xargs vec (1- k))
      (let ((*a64-second-result-copied* t)) (a64-sel ic fn))
      (+ 2 nx))))

(defun a64-sel (i fn)
  "arm64/isel.c sel: lower one instruction I (already popped from the block)."
  (let ((op (ins-op i)))
    (cond
      ((member op '(:alloc4 :alloc8 :alloc16))
       (salloc (ins-to i) (ins-arg0 i) fn)
       ;; salloc emitted a :salloc; fix its size operand (curi-1 in C)
       (let ((i0 (car *emitted*)))
         (setf (ins-arg0 i0) (a64-fixarg (ins-arg0 i0) :l nil fn))))
      ((iscmp op)
       ;; emit Oflag+cc (arm64/isel.c); selcmp runs after and may swap the code.
       ;; We emit a placeholder flag ins, then set its op from the final cc.
       (multiple-value-bind (cc ck) (iscmp op)
         (emit (aref *flag-ops* cc) (ins-cls i) (ins-to i) nil nil)
         (let ((i0 (car *emitted*)))
           (when (a64-selcmp (ins-arg0 i) (ins-arg1 i) ck fn)
             (setf (ins-op i0) (aref *flag-ops* (aref *cmpop-swap* cc)))))))
      ((sa-literal-load-p i) (emiti i)) ; not upstream (arm64-sbcl.lisp)
      ((sa-call-p i) (emiti i))         ; not upstream: its callee is no operand
      ((and (eq op :call) (a64-callable (ins-arg0 i) fn))
       (emiti i))
      ;; not upstream (qbcl #41): a declared target op (target-ops.lisp)
      ((target-op op)
       (let ((impl (or (target-op-impl op :arm64)
                       (error "arm64 isel: `~a` has no arm64 code" (target-op-il-name (target-op op))))))
         (if (target-impl-isel impl)
             (funcall (target-impl-isel impl) i fn)
             (a64-sel-in-regs i fn))))
      ((eq op :xarg) (error "qbe: an xarg not followed by the list op it belongs to"))
      ((and (lisp-target-p) (sa-sel-imm i fn)))   ; not upstream
      ((not (eq op :nop))
       (emiti i)
       (let ((i0 (car *emitted*)))
         (setf (ins-arg0 i0) (a64-fixarg (ins-arg0 i0)
                                         ;; not upstream: a tagged constant goes
                                         ;; straight to an object's register
                                         (if (and (eq op :copy) (cls-boxed-p (ins-cls i))) (ins-cls i) (argcls op (ins-cls i) 0))
                                         nil fn)
               (ins-arg1 i0) (a64-fixarg (ins-arg1 i0) (argcls op (ins-cls i) 1) nil fn)))))))

;;; ------------------------------------------------------------------ seljmp
;;; Not upstream (qbcl #41): a jump on the overflow, the carry or the borrow of
;;; the add / sub / neg before it (amd64-isel's OVERFLOW-TESTS) reads that
;;; instruction's own flags, as SBCL's does: adds / subs, then b.vs, b.cs
;;; (carry) or b.cc (borrow).  A trap handler reads the flags from the context.
;;; Nothing register allocation puts between them touches the flags.  A product's
;;; overflow stays a compare of its high word (as SBCL's here).
(define-target-op :addsf :il-name "addsf" :targets () :result :l :args (:l :l))
(define-target-op :subsf :il-name "subsf" :targets () :result :l :args (:l :l))
(define-target-op :negsf :il-name "negsf" :targets () :result :l :args (:l))
(defun a64-sel-flags (i fn)
  "Select the adds / subs I: a constant second operand in it, if it fits (the
other one of the two for a negative constant: the same flags)."
  (let ((ic (copy-ins i)))
    (when (and (eq (ins-op ic) :addsf) (con-p (ins-arg0 ic))) (rotatef (ins-arg0 ic) (ins-arg1 ic)))
    (let ((c (ins-arg1 ic)))
      (multiple-value-bind (enum n) (if (and (con-p c) (eq (con-kind c) :bits)) (a64-imm c :l) +a64-iother+)
        (cond ((member enum (list +a64-iplo12+ +a64-iphi12+)) (setf (ins-arg1 ic) (getcon n fn)))
              ((member enum (list +a64-inlo12+ +a64-inhi12+))
               (setf (ins-op ic) (if (eq (ins-op ic) :addsf) :subsf :addsf) (ins-arg1 ic) (getcon n fn)))
              (t (setf c nil)))
        (emiti ic)
        (setf (ins-arg0 ic) (a64-fixarg (ins-arg0 ic) :l nil fn))
        (unless c (setf (ins-arg1 ic) (a64-fixarg (ins-arg1 ic) :l nil fn)))))))
(flet ((impl (op text setsub)
         (register-target-impl
          op :arm64 :targets '("arm64" "arm64_apple" "arm64_win" "arm64_sbcl") :isel #'a64-sel-flags
          :emit text
          :encode (lambda (e i)
                    (let ((to (ins-to i)) (x (ins-arg0 i)) (y (ins-arg1 i)))
                      (cond ((not (con-p y))
                             (aw e (logior (if setsub #xeb000000 #xab000000) (ash (a64-hw y) 16) (ash (a64-hw x) 5) (a64-hw to))))
                            ((< (con-value y) 4096) (a64-addsub-imm e (if setsub 1 0) :l to x (con-value y) 1))
                            (t (a64-addsub-imm e (if setsub 1 0) :l to x (ash (con-value y) -12) 1 1))))))))
  (impl :addsf "adds %=, %0, %1" nil)
  (impl :subsf "subs %=, %0, %1" t))
(define-target-impl :negsf :arm64
  :targets ("arm64" "arm64_apple" "arm64_win" "arm64_sbcl")
  :emit "negs %=, %0"
  :encode (lambda (e i) (aw e (logior #xeb0003e0 (ash (a64-hw (ins-arg0 i)) 16) (a64-hw (ins-to i))))))

(defun a64-overflow-jump (b r fn)
  "B's jnz on R as a jump on the flags of the instruction R tests, if it is one."
  (let* ((ins (remove-if (lambda (i) (member (ins-op i) '(:mkobj :copy :nop :keepalive))) (blk-ins b)))
         (tests (overflow-tests ins r
                                (lambda (x &aux (d (and (tmp-p x) (find x (blk-ins b) :key #'ins-to))))
                                  (if (and d (member (ins-op d) '(:mkobj :copy)) (tmp-p (ins-arg0 d))) (ins-arg0 d) x))))
         (iop (car tests)) (io (cdr tests)))
    (when (and tests (not (eq (ins-op iop) :mul)))
      (let ((jf (aref *jf-jumps-vec* (cond ((eq (ins-op io) :csltl) 17) ((eq (ins-op iop) :add) 6) (t 9)))))
        ;; the tests go: isel removes no dead code here
        (loop for i in (rest (member iop ins))
              do (chuse (ins-arg0 i) -1) (chuse (ins-arg1 i) -1)
                 (setf (ins-op i) :nop (ins-cls i) :w (ins-to i) nil (ins-arg0 i) nil (ins-arg1 i) nil))
        (if (eq (ins-op iop) :neg)
            (setf (ins-op iop) :negsf)
            (setf (ins-op iop) (if (eq (ins-op iop) :add) :addsf :subsf)))
        (chuse (ins-to iop) 1)
        (setf (blk-jmp-arg b) (ins-to iop) (blk-jmp-type b) jf)))))

(defun a64-seljmp (b fn)
  "arm64/isel.c seljmp: lower B's conditional jump (fold a feeding compare)."
  (let ((jt (blk-jmp-type b)))
    (unless (member jt '(:ret0 :jmp :hlt :nlx :argcheck :nlxret))
      (let* ((r (blk-jmp-arg b)) (vec (coerce (blk-ins b) 'vector))
             (ir nil) (use -1))
        (when (a64-overflow-jump b r fn) (return-from a64-seljmp)) ; not upstream
        (setf (blk-jmp-arg b) nil)
        (loop for k from (1- (length vec)) downto 0
              for i = (aref vec k)
              when (eq (ins-to i) r)
                do (setf use (tmp-nuse r) ir i) (return))
        (if (and ir (= use 1) (iscmp (ins-op ir)))
            (multiple-value-bind (cc ck) (iscmp (ins-op ir))
              (when (a64-selcmp (ins-arg0 ir) (ins-arg1 ir) ck fn)
                (setf cc (aref *cmpop-swap* cc)))
              (setf (blk-jmp-type b) (aref *jf-jumps-vec* cc))
              (setf (ins-op ir) :nop (ins-to ir) nil
                    (ins-arg0 ir) nil (ins-arg1 ir) nil (ins-cls ir) :w))
            (progn
              (a64-selcmp r (getcon 0 fn) :w fn)   ; CON_Z
              (setf (blk-jmp-type b) :jfine)))))))

;;; ------------------------------------------------------------------ driver
(defun a64-assign-fast-allocs (fn)
  "arm64/isel.c fast-alloc slots: turn constant-size allocs in the start block
into stack slots (NAlign == 3, so slot units are 4 bytes)."
  (let ((b (fn-start fn)))
    (dolist (entry *a64-alloc-slot*)
      (let ((al (car entry)) (n (cdr entry)))
        (block per-op
          (dolist (i (blk-ins b))
            (when (eq (ins-op i) al)
              (unless (con-p (ins-arg0 i)) (return-from per-op))
              (let ((sz (con-value (ins-arg0 i))))
                (when (or (< sz 0) (>= sz (- most-positive-fixnum 15)))
                  (abi-unsupported "invalid alloc size"))
                (setf sz (floor (logand (+ sz n -1) (- n)) 4))
                (setf (tmp-slot (ins-to i)) (fn-slot fn))
                (incf (fn-slot fn) sz)
                (setf (ins-op i) :nop (ins-to i) nil
                      (ins-arg0 i) nil (ins-arg1 i) nil (ins-cls i) :w)))))))))

(defun arm64-isel (fn)
  "arm64/isel.c arm64_isel: instruction selection.  Rewrites FN."
  (check-abs-cons fn)                   ; `abs $x` is not taken here (target.lisp)
  (a64-assign-fast-allocs fn)
  (sa-assign-oallocs fn)                ; not upstream (arm64-sbcl.lisp)
  (when (lisp-target-p) (sa-fold-addresses fn))
  (dolist (b (fn-blocks fn))
    (let ((*emitted* nil))
      ;; fix phi arguments flowing out of B into successor phis
      (dolist (sb (remove nil (list (blk-s1 b) (blk-s2 b))))
        (dolist (p (blk-phis sb))
          (let ((cell (assoc b (phi-args p) :test #'eq)))
            (when cell
              (setf (cdr cell) (a64-fixarg (cdr cell) (phi-cls p) t fn))))))
      (a64-seljmp b fn)
      (let ((vec (coerce (blk-ins b) 'vector)))
        (loop with k = (1- (length vec)) while (>= k 0)
              do (if (eq (ins-op (aref vec k)) :asmval)
                     (decf k (a64-sel-asmval fn vec k))
                     (multiple-value-bind (i nx) (a64-take-xargs vec k)
                       (a64-sel i fn)
                       (decf k (1+ nx))))))
      (setf (blk-ins b) *emitted*))))
