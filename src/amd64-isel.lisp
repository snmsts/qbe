;;;; amd64-isel.lisp --- amd64 instruction selection (M3/B3), mirrors amd64/isel.c
;;;;
;;;; Scalar path: pass-through arithmetic/logic/conversion, constant and
;;;; variable shifts, div/rem, sel (cmov), compare selection (standalone ->
;;;; xcmp + flag; feeding jnz -> xcmp + jf<cc>), and dead-code elimination.
;;;;
;;;; SLICE d adds memory: fast-local slot assignment + dynamic salloc, and the
;;;; table-driven addressing-mode recognizer (anumber/refn/opn/runmatch/adisp/
;;;; amatch/seladdr) that folds base + scale*index + displacement into an RMem
;;;; for loads and stores.  fixarg gains the fast-local, indirect-call and
;;;; RMem-elimination cases.  Extern/thread-local symbols and fp-constant
;;;; memory slots remain deferred (abi-unsupported).
;;;;
;;;; Oracle: `qbe -dI`'s "> After instruction selection:" dump.

(in-package #:qbe)

;;; ---- comparison encoding (all.h CmpI/CmpF; iscmp; cmptab swap; flag/jf order)

(defparameter *cmp-codes*
  (let ((h (make-hash-table :test 'eq))
        (iw '(:ceqw :cnew :csgew :csgtw :cslew :csltw :cugew :cugtw :culew :cultw))
        (il '(:ceql :cnel :csgel :csgtl :cslel :csltl :cugel :cugtl :culel :cultl))
        (fs '(:ceqs :cges :cgts :cles :clts :cnes :cos :cuos))
        (fd '(:ceqd :cged :cgtd :cled :cltd :cned :cod :cuod)))
    (loop for op in iw for c from 0 do (setf (gethash op h) (cons c :w)))
    (loop for op in il for c from 0 do (setf (gethash op h) (cons c :l)))
    (loop for op in fs for c from 10 do (setf (gethash op h) (cons c :s)))
    (loop for op in fd for c from 10 do (setf (gethash op h) (cons c :d)))
    ;; not upstream (qbcl #41): the signaling compares, the codes of their
    ;; quiet twins (cge cgt cle clt); SIGNALING-CMP-P tells them apart
    (loop for (op . twin) in '((:scges . :cges) (:scgts . :cgts) (:scles . :cles) (:sclts . :clts)
                               (:scged . :cged) (:scgtd . :cgtd) (:scled . :cled) (:scltd . :cltd))
          do (setf (gethash op h) (gethash twin h)))
    h))

(defun signaling-cmp-p (op)
  "Is OP a signaling float compare (qbcl #41: comis, invalid on any NaN)?"
  (and (member op '(:sclts :scles :scgts :scges :scltd :scled :scgtd :scged)) t))

(defun iscmp (op)
  "If OP is a comparison return (values c k): c the combined CmpI/CmpF code
   (0..17), k the operand class; else NIL."
  (let ((e (gethash op *cmp-codes*)))
    (when e (values (car e) (cdr e)))))

(defparameter *flag-ops*
  #(:flagieq :flagine :flagisge :flagisgt :flagisle :flagislt
    :flagiuge :flagiugt :flagiule :flagiult
    :flagfeq :flagfge :flagfgt :flagfle :flagflt :flagfne :flagfo :flagfuo))
(defparameter *jf-jumps-vec*
  #(:jfieq :jfine :jfisge :jfisgt :jfisle :jfislt :jfiuge :jfiugt :jfiule :jfiult
    :jffeq :jffge :jffgt :jffle :jfflt :jffne :jffo :jffuo
    ;; 18: signed overflow of the add / sub / mul before it (OVERFLOW-JUMP-TESTS)
    :jfio))
(defparameter *xsel-ops*
  #(:xselieq :xseline :xselisge :xselisgt :xselisle :xselislt
    :xseliuge :xseliugt :xseliule :xseliult
    :xselfeq :xselfge :xselfgt :xselfle :xselflt :xselfne :xselfo :xselfuo
    ;; not upstream (qbcl #41): 18, a signed overflow (cmovo / cmovno), a
    ;; sel0 on OVERFLOW-TESTS' shape (selsel); *cc-suffix* 18 is "o" / "no"
    :xselio))

;; cmptab[c][1] — comparison code when the two operands are swapped.
(defparameter *cmpop-swap*
  #(0 1 4 5 2 3 8 9 6 7 10 13 14 11 12 15 16 17))
(defconstant +cine+ 1)      ; Cine, for "jump if nonzero"

;; amd64_op zflag/lflag (amd64/targ.c via ops.h X()) — for flagi.
(defparameter *zflag-ops*
  '(:add :sub :neg :and :or :xor :sar :shr :shl :blit0 :blit1 :xcmp :xtest
    :ceqw :cnew :csgew :csgtw :cslew :csltw :cugew :cugtw :culew :cultw
    :ceql :cnel :csgel :csgtl :cslel :csltl :cugel :cugtl :culel :cultl
    :ceqs :cges :cgts :cles :clts :cnes :cos :cuos
    :ceqd :cged :cgtd :cled :cltd :cned :cod :cuod
    :sclts :scles :scgts :scges :scltd :scled :scgtd :scged :xscmp))
(defun op-zflag (op) (and (member op *zflag-ops*) t))
(defun op-lflag (op)
  (or (isload-op op) (isstore-op op)
      (member op '(:extsb :extub :extsh :extuh :extsw :extuw :exts :truncd
                   :stosi :stoui :dtosi :dtoui :swtof :uwtof :sltof :ultof
                   :cast :copy :dbgloc :nop :addr
                   ;; not upstream (qbcl (ロ), gcroots.lisp): emits nothing.
                   ;; gcroots puts one after a compare, before the jnz (qbcl
                   ;; #41 P6b: fixnum tests were and/cmp/setne/cmp/jne)
                   :keepalive))
      (and (>= (length (symbol-name op)) 4)
           (string= (symbol-name op) "FLAG" :end1 4))))

;;; ---------------------------------------------------------------- helpers

(defun noimm (r)
  "Is R a constant that can't be an x86 immediate (not a 32-bit signed int)?"
  (and (con-p r)
       (ecase (con-kind r)
         (:addr nil)
         ;; the payload, not the value: sel-store turns `stored d_1.5` into a
         ;; storel of the float's bits (upstream compares bits.i too)
         (:bits (let ((v (con-rawbits r)))
                  (or (< v #x-80000000) (> v #x7fffffff)))))))

(defun chuse (r du)
  (when (tmp-p r) (incf (tmp-nuse r) du)))

(defun emiti (i) (push i *emitted*))

(defun rslot (r)
  "The stack slot of R if it is a fast-local temp, else NIL (amd64/isel.c rslot)."
  (and (tmp-p r) (/= (tmp-slot r) -1) (tmp-slot r)))

(defun hascon (r)
  "The con backing operand R (RCon -> itself, RMem -> its offset), else NIL."
  (cond ((con-p r) r) ((mem-p r) (mem-offset r)) (t nil)))

;;; ------------------------------------------------------------------ fixarg

(defun abs-imm-ok-p (op argn)
  "May an `abs` constant stay operand ARGN of OP (amd64_sbcl, qbcl fasl step 3)?
Yes where the encoder has an imm32 form, which it always takes for `abs`: the
group-1 ALU ops, cmp, test, copy, the value of a 4- or 8-byte store.  A
declared target op gets it as it is: its encoder writes the field
(enc-abs32).  Not as a load/store address, a call target, nor a byte or
halfword store: those are 4-byte fields only as a displacement, which
seladdr builds."
  (cond ((member op '(:copy :add :sub :and :or :xor :xcmp :xtest)) t)
        ((member op '(:storel :storew)) (eql argn 0))
        ((target-op op) t)
        (t nil)))

(defun fixarg (r op k fn &optional argn icls)
  "Fix operand R (arg ARGN, class K) of an OP instruction, emitting any load it
   needs, and return the ref to use (amd64/isel.c fixarg).  Branch order mirrors
   the C so mutually-exclusive cases resolve identically."
  ;; Km is #defined to Kl in QBE (parse.c), as arm64/rv64 fixarg already note.
  ;; Without this, [C] missed a load/store address that is a constant past 32
  ;; bits: it stayed a disp32 memory operand, which `as` rejects (non-RAX) or
  ;; turns into movabs (RAX), and which the encoder silently truncated.
  (when (eq k :m) (setf k :l))
  ;; not upstream (qbcl #41): a class v constant (v_LO_HI, decision 246) is
  ;; an operand only where stock has one, the second operand of a lane op
  ;; (amd64-vec.lisp vec-isel puts it in the pool); here it is refused
  (when (and (eq k :v) (con-p r))
    (abi-unsupported "a constant as a class v operand"))
  (let ((s (rslot r)))
    (cond
      ((null r) r)
      ;; not upstream (qbcl #41): a global register's value compared or
      ;; stored (*GLOBAL-REG-TMPS*); RBP is left to its own temp
      ((and (or (member op '(:xcmp :xtest)) (and (eq op :storel) (eql argn 0)))
            (global-reg-of r) (/= (reg-id (global-reg-of r)) +rbp+))
       (chuse r -1)
       (global-reg-of r))
      ;; [abs] not upstream (qbcl fasl step 3): an `abs` constant is a 32-bit
      ;; integer fixed at load time, never an address, so [E]/[F] must not
      ;; touch it.  It stays an operand where the encoder writes a 4-byte
      ;; immediate (abs-imm-ok-p); elsewhere it goes into a temporary first,
      ;; like a constant past 32 bits ([C]).
      ((abscon-p r)
       (cond ((= (cls-base k) 1)
              (abi-unsupported (format nil "abs $~a as a floating-point operand"
                                       (con-symname r))))
             ((abs-imm-ok-p op argn) r)
             (t (let ((tm (newtmp "isel" k fn))) (emit :copy k tm r nil) tm))))
      ;; [A] a constant in a float-class slot is loaded from a .Lfp memory slot
      ;; (x86 has no fp immediates); stash its bits and address them rip-relative
      ((and (con-p r) (= (cls-base k) 1))
       (let ((n (stashbits (con-rawbits r) (if (kwide k) 8 4))))
         (make-mem :offset (make-con :kind :addr
                                     :symname (format nil "\"~afp~d\"" (tg-asloc) n)
                                     :symtype nil :off 0)
                   :base nil :index nil :scale 0)))
      ;; [B] a constant (non-address) call target becomes an indirect call
      ((and (eq op :call) (eql argn 0) (con-p r) (not (eq (con-kind r) :addr)))
       (let ((tm (newtmp "isel" :l fn))) (emit :copy :l tm r nil) tm))
      ;; [C] a constant too large for a 32-bit immediate must live in a register
      ((and (not (eq op :copy)) (eq k :l) (noimm r))
       (let ((tm (newtmp "isel" :l fn))) (emit :copy :l tm r nil) tm))
      ;; [D] load a fast local's address into a temporary right before the use
      (s
       (let ((tm (newtmp "isel" :l fn))) (emit :addr :l tm (make-slot-ref s) nil) tm))
      ;; [E] an extern symbol's address is not a link-time constant: it has to
      ;; be loaded through an indirection the linker builds (a GOT entry on ELF
      ;; and mach-o, a `.refptr` COMDAT on COFF).  So the symbol goes into its
      ;; own :addr instruction, and any byte offset it carried becomes a
      ;; separate add -- the indirection can only name the symbol itself.
      ;; Apple TLS rides the same path (amd64/isel.c: `(c->sym.type & SExt) ||
      ;; (T.apple && c->sym.type == SThr)`): the :addr yields the tlv
      ;; descriptor's address, and the pthread key dance behind it is a call
      ;; through the descriptor's first quad, rdi = descriptor, result in rax.
      ;; On ELF, thread-local SThr falls through to [F] and is relocated at
      ;; emit time.
      ((and (not (eq op :call)) (hascon r)
            (eq (con-kind (hascon r)) :addr)
            (or (member :ext (con-symtype (hascon r)))
                (and (tg-apple) (member :thr (con-symtype (hascon r))))))
       (when (and (member :thr (con-symtype (hascon r))) (not (tg-apple)))
         ;; SExtThr (initial-exec TLS) needs the thread-base dance as well.
         (abi-unsupported "initial-exec TLS address operand"))
       (let* ((c (hascon r))
              (r1 (newtmp "isel" :l fn))
              (r2 r1))
         (unless (zerop (con-off c))
           (setf r2 (newtmp "isel" :l fn))
           (emit :add :l r1 r2 (getcon (con-off c) fn)))
         (when (and (tg-apple) (member :thr (con-symtype c)))
           (emit :copy :l r2 (rg +rax+) nil)
           (let ((rd (newtmp "isel" :l fn))     ; descriptor address
                 (rf (newtmp "isel" :l fn)))    ; its resolver function
             (emit :call :w nil rf (make-call-ref 17))
             (emit :copy :l (rg +rdi+) rd nil)
             (emit :load :l rf rd nil)
             (setf r2 rd)))
         (emit :addr :l r2
               (newcon (make-con :kind :addr :symname (con-symname c)
                                 :symtype (con-symtype c) :off 0)
                       fn)
               nil)
         ;; If the operand was a memory reference, the symbol was its
         ;; displacement; it becomes the base register instead.
         (cond ((mem-p r)
                (setf (mem-offset r) (make-con :kind :undef :value 0)
                      (mem-base r) r1)
                r)
               (t r1))))
      ;; [F] turn a (local) address operand into an lea/mov into a temporary
      ((and (con-p r) (eq (con-kind r) :addr)
            (not (eq op :call)) (not (isload-op op))
            (not (and (isstore-op op) (eql argn 1))))
       (let ((tm (newtmp "isel" :l fn))) (emit :addr :l tm r nil) tm))
      ;; [G] eliminate a memory operand of the form $foo(%rip, ...).  An
      ;; `abs` displacement takes any base and index (disp32 + fixup); with
      ;; neither it would be an absolute address, so it moves into a base
      ;; register, as the `abs` operand of a load or store does ([abs]).
      ((mem-p r)
       (when (and (null (mem-base r)) (mem-offset r)
                  (eq (con-kind (mem-offset r)) :addr)
                  (or (not (abscon-p (mem-offset r))) (null (mem-index r))))
         (let ((tm (newtmp "isel" :l fn)))
           (if (abscon-p (mem-offset r))
               (emit :copy :l tm (newcon (mem-offset r) fn) nil)
               (emit :addr :l tm (newcon (mem-offset r) fn) nil))
           (setf (mem-offset r) (make-con :kind :undef :value 0)
                 (mem-base r) tm)))
       r)
      ;; [H] a conditional-move (cmov) can't take an immediate operand
      ((and (con-p r) (find op *xsel-ops*))
       (let ((tm (newtmp "isel" (or icls k) fn))) (emit :copy (or icls k) tm r nil) tm))
      (t r))))

;;; ------------------------------------------------------------------ compares

(defun cmpswap (c arg0)
  "Should the two compare operands be swapped?  (amd64/isel.c cmpswap)"
  (cond ((or (= c 13) (= c 14)) 1)          ; float le / lt
        ((or (= c 11) (= c 12)) 0)          ; float ge / gt
        ((con-p arg0) 1)
        (t 0)))

(defun selcmp (a0 a1 k swap fn &optional ctx signaling)
  "Emit the xcmp for a comparison of A0,A1 at class K (amd64/isel.c selcmp).
CTX, the compare's context mark (ins-ctx), goes on the xcmp: the ucomis is
the instruction that can trap (not upstream, qbcl #31)."
  (when (= swap 1) (rotatef a0 a1))
  ;; SIGNALING (qbcl #41): comis, not ucomis
  (emit (if (and signaling (member k '(:s :d))) :xscmp :xcmp) k nil a1 a0) ; note: xcmp reverses the operands
  (let ((icmp (car *emitted*)))
    (setf (ins-ctx icmp) ctx)
    (when (con-p a0)
      (let ((tm (newtmp "isel" k fn)))
        (setf (ins-arg1 icmp) tm)
        (emit :copy k tm a0 nil)
        (setf (ins-arg0 (car *emitted*))
              (fixarg (ins-arg0 (car *emitted*)) :copy k fn))))
    (setf (ins-arg0 icmp) (fixarg (ins-arg0 icmp) (ins-op icmp) k fn))
    (setf (ins-arg1 icmp) (fixarg (ins-arg1 icmp) (ins-op icmp) k fn))))

;;; ------------------------------------------------ addressing-mode recognition
;;; amd64/isel.c seladdr/amatch/adisp/anumber/opn/refn/runmatch + util.c addcon.
;;; A per-block `Num` array (indexed by temp id) numbers each temp by the shape
;;; of its defining add/mul, driving a table-driven matcher (mgen output).

(defstruct (num (:constructor make-num)) (n 0) (nl 0) (nr 0) (l nil) (r nil))

(defvar *num-none* (make-num)
  "The Num of a temp the block has not numbered; never written.")
(defvar *num-leaf* (make-num :n 2)
  "The Num of a temp the block only uses (refn); never written.")

(defvar *num* nil "Current block's Num array (temp id -> num).")

(defvar *global-reg-tmps* nil
  "Temp id -> register id, for the temps that a declared op in
*GLOBAL-REG-OPS* defines in the function isel is selecting, or NIL.  Not
upstream (qbcl #11, #41): such a temp only holds the value of a register no
pass allocates, so as an address's base (AMATCH), a compare's operand or a
stored value (FIXARG) it is the register itself.  As a temp of its own it
was spilled over every call and loaded again at every use.")

(defun global-reg-of (r)
  "The register whose value the temp R only holds (*GLOBAL-REG-TMPS*), or NIL."
  (and (tmp-p r) *global-reg-tmps*
       (let ((id (gethash (tmp-id r) *global-reg-tmps*))) (and id (rg id)))))

(defconstant +addr-int-min+ -1000000000
  "Sentinel for refn's INT_MIN (regs/other): never a valid match index.")

;; addressing pattern ids (amd64/isel.c enum Pob..Pobi1).
(defconstant +pob+ 0) (defconstant +pbis+ 1) (defconstant +pois+ 2)
(defconstant +pobis+ 3) (defconstant +pbi1+ 4) (defconstant +pobi1+ 5)

(defun addcon (c0 c1 m)
  "util.c addcon: fold constant/symbol C1 (scaled by M) into accumulator C0.
   Returns NIL (0) on an impossible combination, else T."
  (labels ((biti (c) (ecase (con-kind c) (:bits (con-rawbits c)) (:addr (con-off c)) (:undef 0)))
           (set-biti (c v) (ecase (con-kind c)
                             (:bits (setf (con-value c) (norm-i64 v)))
                             (:addr (setf (con-off c) (norm-i64 v))))))
    (cond
      ((and (/= m 1) (eq (con-kind c1) :addr)) nil)
      ((eq (con-kind c0) :undef)
       ;; as an integer: C1 may be the float constant of the same bits
       (setf (con-kind c0) (con-kind c1) (con-flt c0) nil
             (con-value c0) (if (eq (con-kind c1) :bits) (con-rawbits c1) (con-value c1))
             (con-off c0) (con-off c1)
             (con-symname c0) (con-symname c1) (con-symtype c0) (con-symtype c1))
       (set-biti c0 (* (biti c0) m))
       t)
      (t
       (let ((add (* (biti c1) m)))
         (when (eq (con-kind c1) :addr)
           (when (eq (con-kind c0) :addr) (return-from addcon nil))
           (let ((old (biti c0)))
             (setf (con-kind c0) :addr
                   (con-symname c0) (con-symname c1) (con-symtype c0) (con-symtype c1)
                   (con-off c0) (norm-i64 old))))
         (set-biti c0 (+ (biti c0) add)))
       t))))

(defun refn (r tn)
  "amd64/isel.c refn: number a ref for the addressing matcher."
  (cond
    ((tmp-p r)
     (let ((nm (aref tn (tmp-id r))))
       (when (= (num-n nm) 0) (setf nm *num-leaf* (aref tn (tmp-id r)) nm))
       (num-n nm)))
    ((con-p r)
     (if (not (eq (con-kind r) :bits)) 1
         (if (member (con-rawbits r) '(8 4 2 1)) 0 1)))
    (t +addr-int-min+)))

(defparameter *oaddtbl*
  #(2
    2 2
    4 4 5
    6 6 8 8
    4 4 9 10 9
    7 7 5 8 9 5
    4 4 12 10 12 12 12
    4 4 9 10 9 9 12 9
    11 11 5 8 9 5 12 9 5
    7 7 5 8 9 5 12 9 5 5
    11 11 5 8 9 5 12 9 5 5 5
    4 4 9 10 9 9 12 9 9 9 9 9
    7 7 5 8 9 5 12 9 5 5 5 9 5))

(defun opn (op l r)
  "amd64/isel.c opn: numbering for an add/mul from its operand numbers."
  (when (< l r) (rotatef l r))
  (case op
    (:mul (if (and (<= 2 l) (= r 0)) 3 2))
    (:add (let ((idx (+ (truncate (+ l (* l l)) 2) r)))
            (if (<= 0 idx 90) (aref *oaddtbl* idx) 2)))
    (t 2)))

(defun anumber (tn b)
  "amd64/isel.c anumber: fill TN for block B's temps (forward order)."
  (dolist (i (blk-ins b))
    (when (tmp-p (ins-to i))
      (let ((nm (make-num)))
        (setf (aref tn (tmp-id (ins-to i))) nm
              (num-l nm) (ins-arg0 i) (num-r nm) (ins-arg1 i)
              (num-nl nm) (refn (ins-arg0 i) tn)
              (num-nr nm) (refn (ins-arg1 i) tn)
              (num-n nm) (opn (ins-op i) (num-nl nm) (num-nr nm)))))))

(defparameter *match*
  (let ((v (make-array 13 :initial-element 0)))
    (flet ((b (p) (ash 1 p)))
      (setf (aref v 4)  (b +pob+)
            (aref v 5)  (b +pbi1+)
            (aref v 6)  (logior (b +pob+) (b +pois+))
            (aref v 7)  (logior (b +pob+) (b +pobi1+))
            (aref v 8)  (logior (b +pbi1+) (b +pbis+))
            (aref v 9)  (logior (b +pbi1+) (b +pobi1+))
            (aref v 10) (logior (b +pbi1+) (b +pbis+) (b +pobi1+) (b +pobis+))
            (aref v 11) (logior (b +pob+) (b +pobi1+) (b +pobis+))
            (aref v 12) (logior (b +pbi1+) (b +pobi1+) (b +pobis+))))
    v))

(defun matchbits (n) (if (<= 0 n 12) (aref *match* n) 0))

(defparameter *matcher*
  (let ((v (make-array 6)))
    (setf (aref v +pbi1+)  #(1 3 1 3 2 0)
          (aref v +pbis+)  #(5 1 8 5 27 1 5 1 2 5 13 3 1 1 3 3 3 2 0 1
                             3 3 3 2 3 1 0 1 29)
          (aref v +pob+)   #(1 3 0 3 1 0)
          (aref v +pobi1+) #(5 3 9 9 10 33 12 35 45 1 5 3 11 9 7 9 4 9
                             17 1 3 0 3 1 3 2 0 3 1 1 3 0 34 1 37 1 5 2
                             5 7 2 7 8 37 29 1 3 0 1 32)
          (aref v +pobis+) #(5 2 10 7 11 19 49 1 1 3 3 3 2 1 3 0 3 1 0
                             1 3 0 5 1 8 5 25 1 5 1 2 5 13 3 1 1 3 3 3
                             2 0 1 3 3 3 2 26 1 51 1 5 1 6 5 9 1 3 0 51
                             3 1 1 3 0 45)
          (aref v +pois+)  #(1 3 0 1 3 3 3 2 0))
    v))

(defun runmatch (code tn ref var)
  "util.c runmatch: interpret the mgen bytecode, filling VAR (a 4-vector)."
  (let ((stk (make-array 20)) (sp 0) (pc 0))
    (loop
      (let ((bc (aref code pc)))
        (when (= bc 0) (return))
        (cond
          ((or (= bc 1) (= bc 2))            ; pushsym / push
           (let* ((nm (aref tn (tmp-id ref))) (nl (num-nl nm)) (nr (num-nr nm)))
             (if (and (= bc 1) (> nl nr))
                 (progn (setf (aref stk sp) (num-l nm)) (setf ref (num-r nm)))
                 (progn (setf (aref stk sp) (num-r nm)) (setf ref (num-l nm))))
             (incf sp) (incf pc)))
          ((= bc 3)                          ; set (maybe fall through to pop)
           (incf pc)
           (setf (aref var (aref code pc)) ref)
           (if (= (aref code (1+ pc)) 0)
               (return)
               (progn (decf sp) (setf ref (aref stk sp)) (incf pc))))
          ((= bc 4)                          ; pop
           (decf sp) (setf ref (aref stk sp)) (incf pc))
          ((= bc 5)                          ; switch
           (let ((n (num-n (aref tn (tmp-id ref)))) (s (1+ pc)))
             (let ((cnt (aref code s)))
               (incf s)
               (dotimes (k cnt)
                 (if (= n (aref code s)) (progn (incf s) (return)) (incf s 2)))
               (incf pc (aref code s)))))
          (t (setf pc (- bc 10))))))))       ; jump

(defun adisp (c tn r fn s)
  "amd64/isel.c adisp: peel constant displacements off address chain R into C."
  (declare (ignore fn))
  (loop while r do
    (let ((n (refn r tn)))
      (unless (logtest (matchbits n) (ash 1 +pob+)) (return))
      (let ((v (make-array 4 :initial-element nil)))
        (runmatch (aref *matcher* +pob+) tn r v)
        (addcon c (aref v 0) s)
        (setf r (aref v 1)))))
  r)

(defun amatch (a tn r fn)
  "amd64/isel.c amatch: fill addressing struct A for address R; T on success."
  (when (not (tmp-p r)) (return-from amatch nil))
  (let ((n (refn r tn)) (v (make-array 4 :initial-element nil)) (found nil))
    (dolist (p (list +pobis+ +pobi1+ +pbis+ +pois+ +pbi1+))
      (when (logtest (matchbits n) (ash 1 p))
        (runmatch (aref *matcher* p) tn r v) (setf found t) (return)))
    (unless found (setf (aref v 1) r))
    (let* ((co (make-con :kind :undef :value 0 :off 0))
           (ro (aref v 0))
           (rb (adisp co tn (aref v 1) fn 1))
           (ri (aref v 2))
           (rs (aref v 3))
           (s 1))
      (when (and (not found) (not (eq (con-kind co) :undef)))
        (when (amatch a tn rb fn)
          (return-from amatch (addcon (mem-offset a) co 1))))
      (when ro (unless (addcon co ro 1) (return-from amatch nil)))
      (when rs (setf s (con-rawbits rs)))
      (setf ri (adisp co tn ri fn s))
      (setf (mem-offset a) co (mem-base a) rb (mem-index a) ri (mem-scale a) s)
      ;; a stack slot can only be the base, and only at scale 1
      (when (and (tmp-p ri) (/= (tmp-slot ri) -1))
        (when (or (/= (mem-scale a) 1) (and (tmp-p rb) (/= (tmp-slot rb) -1)))
          (return-from amatch nil))
        (setf (mem-base a) ri (mem-index a) rb))
      (let ((b (mem-base a)))
        (when (and (tmp-p b) (/= (tmp-slot b) -1))
          (setf (mem-base a) (make-slot-ref (tmp-slot b))))
        ;; not upstream (qbcl #11): a base that is `getfp`'s result is RBP
        ;; itself, so [RBP+off] without the copy (the getfp then unused);
        ;; `thread`'s and `nil`'s likewise (qbcl #41)
        (let ((g (global-reg-of b))) (when g (setf (mem-base a) g)))
        (let ((g (global-reg-of (mem-index a)))) (when g (setf (mem-index a) g))))
      t)))

(defun seladdr (r fn)
  "amd64/isel.c seladdr: rewrite address operand R into an RMem if it matches."
  (if (not (tmp-p r))
      r
      (let ((a (make-mem :offset (make-con :kind :undef :value 0) :scale 0)))
        (if (not (amatch a *num* r fn))
            r
            (progn
              ;; a symbol offset combined with a base register: rewrite
              ;; $foo(%base) into $foo(,%base,1), or bail if impossible.  An
              ;; `abs` displacement is not RIP-relative: base and index stay.
              (when (and (mem-base a) (mem-offset a)
                         (eq (con-kind (mem-offset a)) :addr)
                         (not (abscon-p (mem-offset a))))
                (if (or (mem-index a) (not (tmp-p (mem-base a))))
                    (return-from seladdr r)
                    (setf (mem-index a) (mem-base a) (mem-scale a) 1 (mem-base a) nil)))
              (chuse r -1)
              (chuse (mem-base a) 1)
              (chuse (mem-index a) 1)
              a)))))

;;; ------------------------------------------------------------------- salloc
;;; util.c salloc: lower a non-fast (dynamic-size or overflow) alloc.

(defun salloc (rt rs fn)
  (setf (fn-dynalloc fn) t)
  (if (con-p rs)
      (let ((sz (con-rawbits rs)))
        (when (or (< sz 0) (>= sz (- most-positive-fixnum 15)))
          (abi-unsupported "invalid alloc size"))
        (setf sz (logand (+ sz 15) -16))
        (emit :salloc :l rt (getcon sz fn) nil))
      (let ((r0 (newtmp "isel" :l fn)) (r1 (newtmp "isel" :l fn)))
        (emit :salloc :l rt r0 nil)
        (emit :and :l r0 r1 (getcon -16 fn))
        (emit :add :l r1 rs (getcon 15 fn))
        (when (and (tmp-p rs) (/= (tmp-slot rs) -1))
          (abi-unsupported "unlikely alloc argument")))))

;;; --------------------------------------------------------------------- sel

(defparameter *sel-passthrough*
  '(:copy :add :sub :neg :mul :and :or :xor :xtest
    :stosi :dtosi :swtof :sltof :exts :truncd :cast
    :extsb :extub :extsh :extuh :extsw :extuw :call :dbgloc :salloc
    ;; not upstream (qbcl (ロ)): emits nothing; its use keeps the base live
    :keepalive
    ;; not upstream: amd64_sbcl's blkaddr (its target ops are declared:
    ;; target-ops.lisp)
    :blkaddr))

(defun emit-fix (ic fn)
  "Emit already-prepared instruction IC, then fix up both operands (the C
   `Emit:` label: emiti(i) then fixarg(&arg[0]) / fixarg(&arg[1]))."
  (let ((op (ins-op ic)) (k (ins-cls ic)))
    (emiti ic)
    (setf (ins-arg0 ic) (fixarg (ins-arg0 ic) op (argcls op k 0) fn 0 k))
    (setf (ins-arg1 ic) (fixarg (ins-arg1 ic) op (argcls op k 1) fn 1 k))))

(defun sel-emit (i fn) (emit-fix (copy-ins i) fn))

;; loads / stores: recognize a complex addressing mode on the address operand
;; (amd64/isel.c sel Oload / Ostore cases -> seladdr -> goto Emit).
(defun sel-load (i fn)
  (let ((ic (copy-ins i)))
    (setf (ins-arg0 ic) (seladdr (ins-arg0 ic) fn))
    (emit-fix ic fn)))

(defun sel-store (i fn)
  (let ((ic (copy-ins i)))
    ;; an fp immediate can't be stored directly: reinterpret its bits and
    ;; store as the same-width integer instead
    (when (con-p (ins-arg0 ic))
      (case (ins-op ic)
        (:stored (setf (ins-op ic) :storel))
        (:stores (setf (ins-op ic) :storew))))
    (setf (ins-arg1 ic) (seladdr (ins-arg1 ic) fn))
    (emit-fix ic fn)))

;; x86 integer division: dividend in RAX, sign/zero-extended into RDX, quotient
;; back in RAX and remainder in RDX (amd64/isel.c sel Odiv/Orem case).
(defun sel-divrem (i fn)
  (let* ((op (ins-op i)) (k (ins-cls i))
         (signed (member op '(:div :rem)))
         (quo (member op '(:div :udiv)))
         (r0 (if quo (rg 1) (rg 3)))          ; result register (RAX / RDX)
         (r1 (if quo (rg 3) (rg 1)))          ; the other (clobbered) register
         (divisor (ins-arg1 i)) (dcon (con-p divisor))
         (dvr (if dcon (newtmp "isel" k fn) divisor)))
    (emit :copy k (ins-to i) r0 nil)
    (emit :copy k nil r1 nil)
    (if signed
        (progn (emit :xidiv k nil dvr nil)
               (emit :sign k (rg 3) (rg 1) nil))
        (progn (emit :xdiv k nil dvr nil)
               (emit :copy k (rg 3) (getcon 0 fn) nil)))
    (emit :copy k (rg 1) (ins-arg0 i) nil)
    (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy k fn))
    (when dcon (emit :copy k dvr divisor nil))))

;; not upstream (qbcl #41): a div and a rem (or udiv and urem) of the same
;; operands, one right after the other, share one division: x86's idiv / div
;; leaves the quotient in RAX and the remainder in RDX, as SBCL's TRUNCATE
;; VOPs use it (x86-64/arith.lisp truncate/signed=>signed: cqo; idiv y; then
;; both registers).  Upstream selects each alone (two divisions).  I1 and I2
;; are the pair in program order; emitted backward, so the copies out come
;; first.  RDX and RAX stay live from the division to their copies, so the
;; register allocator keeps the first copy's result out of the second's
;; register.
(defun divrem-pair-p (i1 i2)
  (let ((o1 (ins-op i1)) (o2 (ins-op i2)))
    (and (= 0 (cls-base (ins-cls i1)))
         (eq (ins-cls i1) (ins-cls i2))
         (or (and (eq o1 :div) (eq o2 :rem)) (and (eq o1 :rem) (eq o2 :div))
             (and (eq o1 :udiv) (eq o2 :urem)) (and (eq o1 :urem) (eq o2 :udiv)))
         (ins-to i1) (ins-to i2)
         (same-ref-p (ins-arg0 i1) (ins-arg0 i2))
         (same-ref-p (ins-arg1 i1) (ins-arg1 i2))
         ;; the first's result is not an operand of the second
         (not (eq (ins-to i1) (ins-arg0 i2)))
         (not (eq (ins-to i1) (ins-arg1 i2))))))

(defun sel-divrem-pair (i1 i2 fn)
  (let* ((k (ins-cls i1))
         (signed (member (ins-op i1) '(:div :rem)))
         (divisor (ins-arg1 i1)) (dcon (con-p divisor))
         (dvr (if dcon (newtmp "isel" k fn) divisor)))
    (dolist (i (list i2 i1))
      (emit :copy k (ins-to i) (if (member (ins-op i) '(:div :udiv)) (rg 1) (rg 3)) nil))
    (if signed
        (progn (emit :xidiv k nil dvr nil)
               (emit :sign k (rg 3) (rg 1) nil))
        (progn (emit :xdiv k nil dvr nil)
               (emit :copy k (rg 3) (getcon 0 fn) nil)))
    (emit :copy k (rg 1) (ins-arg0 i1) nil)
    (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy k fn))
    (when dcon (emit :copy k dvr divisor nil))))

;; not upstream (qbcl #41): a mul and an smulh / umulh of the same operands
;; (in either order: both commute), both results used: one one-operand imul /
;; mul, the low word from RAX, the high from RDX -- SBCL's
;; SIGNED-MULTIPLY-LOW-HIGH (mov rax, x; imul y).  (OVERFLOW-JUMP-TESTS' mul +
;; smulh, whose smulh dies, is not a pair: its smulh has no use.)
(defun mulh-pair-p (i1 i2)
  (flet ((hi-op (i) (member (ins-op i) '(:smulh :umulh))))
    (let ((m (cond ((and (eq (ins-op i1) :mul) (hi-op i2)) i1)
                   ((and (eq (ins-op i2) :mul) (hi-op i1)) i2)))
          (h (if (hi-op i1) i1 i2)))
      (and m (not (eq m h))
           (member (ins-cls i1) '(:w :l)) (eq (ins-cls i1) (ins-cls i2))
           (tmp-p (ins-to i1)) (tmp-p (ins-to i2))
           (plusp (tmp-nuse (ins-to i1))) (plusp (tmp-nuse (ins-to i2)))
           (or (and (same-ref-p (ins-arg0 m) (ins-arg0 h)) (same-ref-p (ins-arg1 m) (ins-arg1 h)))
               (and (same-ref-p (ins-arg0 m) (ins-arg1 h)) (same-ref-p (ins-arg1 m) (ins-arg0 h))))
           (not (eq (ins-to i1) (ins-arg0 i2)))
           (not (eq (ins-to i1) (ins-arg1 i2)))))))

(defun sel-mulh-pair (i1 i2 fn)
  (let* ((m (if (eq (ins-op i1) :mul) i1 i2)) (h (if (eq m i1) i2 i1))
         (k (ins-cls m))
         (x (ins-arg0 h)) (y (ins-arg1 h))
         (ycon (con-p y)) (yt (if ycon (newtmp "isel" k fn) y)))
    ;; backwards: the copies out, the multiply, RAX loaded
    (emit :copy k (ins-to h) (rg 3) nil)          ; RDX: the high word
    (emit :copy k (ins-to m) (rg 1) nil)          ; RAX: the low word
    ;; the multiply defines RDX (its `to`: the emitter and the encoder read
    ;; only the operand), so no dummy definition of RDX is needed before it
    (emit (if (eq (ins-op h) :smulh) :xsmul :xumul) k (rg 3) yt nil)
    (emit :copy k (rg 1) x nil)
    (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy k fn))
    (when ycon (emit :copy k yt y nil))))

;; not upstream: a declared target op (target-ops.lisp).  Without pinned
;; operands it is selected as it is.  With :fixed-regs it is lowered to its
;; :lower op the way sel-divrem lowers div: the result is copied out of its
;; register, the :clobbers are marked after, the lowered op takes the operands
;; that are not pinned (a constant goes through a fresh temp first), the result
;; register gets a dummy definition first so the allocator keeps it free (when
;; no operand lives there), and pinned operands are copied in.  umulh/smulh
;; (amd64-ops.lisp, qbcl #20) are the shape this was written for.  An op
;; that declares :isel selects itself (qbcl's storegc, #12).
(defun sel-target-op (i fn d)
  (cond
    ((target-op-isel d) (funcall (target-op-isel d) i fn))
    ((ins-xargs i)
     ;; qbcl #27 option (c): each extra value in a temp of its own (a constant
     ;; or a fast-local slot is copied first), as fixarg does for operands
     (let ((ic (copy-ins i)) (pre '()))
       (setf (ins-xargs ic)
             (mapcar (lambda (a)
                       (if (and (tmp-p a) (not (rslot a)))
                           a
                           (let ((tm (newtmp "isel" :l fn))) (push (cons tm a) pre) tm)))
                     (ins-xargs ic)))
       (emit-fix ic fn)
       (dolist (p pre)
         (emit :copy :l (car p) (cdr p) nil)
         (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))))
    ((null (target-op-fixed-regs d))
      (sel-emit i fn))
    (t
      (let* ((k (ins-cls i))
             (fixed (target-op-fixed-regs d))
             (rres (cdr (assoc :result fixed)))
             (rargs (list (cdr (assoc :arg0 fixed)) (cdr (assoc :arg1 fixed))))
             (args (list (ins-arg0 i) (ins-arg1 i)))
             (free '()) (cmoves '()))
        (loop for a in args for r in rargs
              when (and a (null r))
                do (if (con-p a)
                       (let ((tm (newtmp "isel" k fn))) (push tm free) (push (cons tm a) cmoves))
                       (push a free)))
        (setf free (nreverse free) cmoves (nreverse cmoves))
        (when rres (emit :copy k (ins-to i) (rg rres) nil))
        (dolist (c (target-op-clobbers d))
          (unless (eql c rres) (emit :copy k nil (rg c) nil)))
        (emit (target-op-lower d) k (if rres nil (ins-to i)) (first free) (second free))
        (when (and rres (not (member rres rargs))) (emit :copy k (rg rres) (getcon 0 fn) nil))
        (loop for a in args for r in rargs
              when (and a r)
                do (emit :copy k (rg r) a nil)
                   (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy k fn)))
        (dolist (m cmoves) (emit :copy k (car m) (cdr m) nil))))))

;; variable shift amounts must be in CL (RCX) (amd64/isel.c sel Osar/Oshr/Oshl).
(defun sel-shift (i fn)
  (let ((k (ins-cls i)) (amt (ins-arg1 i)) (ic (copy-ins i)))
    (setf (ins-arg1 ic) (rg 2))               ; RCX
    (emit :copy :w nil (rg 2) nil)            ; clobber RCX
    (emiti ic)
    (emit :copy :w (rg 2) amt nil)            ; load the shift amount into RCX
    (setf (ins-arg0 ic)
          (fixarg (ins-arg0 ic) (ins-op ic) (argcls (ins-op ic) k 0) fn))))

;; unsigned word -> float: zero-extend to long, then signed long->float.
(defun sel-uwtof (i fn)
  (let ((k (ins-cls i)) (r0 (newtmp "utof" :l fn)))
    (emit :sltof k (ins-to i) r0 nil)
    (emit :extuw :l r0 (ins-arg0 i) nil)
    (let ((cur (car *emitted*)))
      (setf (ins-arg0 cur) (fixarg (ins-arg0 cur) (ins-op cur) k fn)))))

;; unsigned long -> float (amd64/isel.c Oultof): halve-if-big then signed
;; convert and fix up, so the top bit doesn't misread as a sign.
(defun sel-ultof (i fn)
  (let* ((k (ins-cls i)) (r0 (newtmp "utof" k fn))
         (kc (if (eq k :s) :w :l)) (sh (if (eq k :s) 23 52))
         (tp (make-array 7)))
    (dotimes (j 4) (setf (aref tp j) (newtmp "utof" :l fn)))
    (loop for j from 4 to 6 do (setf (aref tp j) (newtmp "utof" kc fn)))
    (emit :cast k (ins-to i) (aref tp 6) nil)
    (emit :add kc (aref tp 6) (aref tp 4) (aref tp 5))
    (emit :shl kc (aref tp 5) (aref tp 1) (getcon sh fn))
    (emit :cast kc (aref tp 4) r0 nil)
    (emit :sltof k r0 (aref tp 3) nil)
    (emit :or :l (aref tp 3) (aref tp 0) (aref tp 2))
    (emit :shr :l (aref tp 2) (ins-arg0 i) (aref tp 1))
    (sel (pop *emitted*) fn)                ; re-select the variable shift
    (emit :shr :l (aref tp 1) (ins-arg0 i) (getcon 63 fn))
    (let ((cur (car *emitted*)))
      (setf (ins-arg0 cur) (fixarg (ins-arg0 cur) :shr :l fn)))
    (emit :and :l (aref tp 0) (ins-arg0 i) (getcon 1 fn))
    (let ((cur (car *emitted*)))
      (setf (ins-arg0 cur) (fixarg (ins-arg0 cur) :and :l fn)))))

;; float -> unsigned int (amd64/isel.c Ostoui/Odtoui): x86 only has signed
;; float->int, so subtract 2^63 (a magic fp const), convert, and fix up the
;; sign.  A word result just converts as long then truncates.
(defun sel-ftoui (i fn)
  (let* ((op (ins-op i)) (k (ins-cls i)) (a0 (ins-arg0 i))
         (kc (if (eq op :stoui) :s :d))
         (sop (if (eq op :stoui) :stosi :dtosi))
         (magic (getcon (if (eq op :stoui) #xdf000000 #xc3e0000000000000) fn)))
    (if (eq k :w)
        (let ((r0 (newtmp "ftou" :l fn)))
          (emit :copy :w (ins-to i) r0 nil)
          (emit sop :l r0 a0 nil)
          (let ((cur (car *emitted*)))
            (setf (ins-arg0 cur) (fixarg (ins-arg0 cur) sop (argcls sop :l 0) fn 0 :l))))
        (let ((r0 (newtmp "ftou" kc fn)) (tp (make-array 4)))
          (dotimes (j 4) (setf (aref tp j) (newtmp "ftou" :l fn)))
          (emit :or :l (ins-to i) (aref tp 0) (aref tp 3))
          (emit :and :l (aref tp 3) (aref tp 2) (aref tp 1))
          (emit sop :l (aref tp 2) r0 nil)
          (emit :add kc r0 magic a0)
          (let ((cur (car *emitted*)))
            (setf (ins-arg0 cur) (fixarg (ins-arg0 cur) :add kc fn 0 kc))
            (setf (ins-arg1 cur) (fixarg (ins-arg1 cur) :add kc fn 1 kc)))
          (emit :sar :l (aref tp 1) (aref tp 0) (getcon 63 fn))
          (emit sop :l (aref tp 0) a0 nil)
          (let ((cur (car *emitted*)))
            (setf (ins-arg0 cur) (fixarg (ins-arg0 cur) sop :l fn 0 :l)))))))

(defun sel (i fn)
  ;; dead-code elimination: an unused pure result is dropped (a declared
  ;; target op only if its :effect allows it -- target-ops.lisp)
  (when (and (tmp-p (ins-to i))
             (target-op-removable-p (ins-op i))
             (not (reg-p (ins-to i)))
             (not (reg-p (ins-arg0 i))) (not (reg-p (ins-arg1 i)))
             (= 0 (tmp-nuse (ins-to i))))
    (chuse (ins-arg0 i) -1) (chuse (ins-arg1 i) -1)
    (return-from sel))
  (let ((op (ins-op i)) (k (ins-cls i)))
    (cond
      ((eq op :nop))
      ;; not upstream (qbcl #41): what a global register holds needs nothing
      ;; to keep it alive (gcroots.lisp marks `nil`'s uses as a base)
      ((and (eq op :keepalive) (global-reg-of (ins-arg0 i)))
       (chuse (ins-arg0 i) -1))
      ;; not upstream (qbcl #41, worklog 284): `add rsp, c` (a Lisp call's
      ;; new frame pointer, amd64-sbcl.lisp) is one `lea c(%rsp)`, not a copy
      ;; of rsp and an add
      ((and (eq op :add) (eq k :l) (reg-p (ins-arg0 i)) (eql (reg-id (ins-arg0 i)) +rsp+)
            (con-p (ins-arg1 i)) (eq (con-kind (ins-arg1 i)) :bits) (null (con-flt (ins-arg1 i)))
            (typep (con-value (ins-arg1 i)) '(signed-byte 32)))
       (emit :addr :l (ins-to i)
             (make-mem :base (rg +rsp+) :offset (make-con :kind :bits :value (con-value (ins-arg1 i))))
             nil))
      ((eq op :xarg)                    ; folded into its list op (amd64-isel)
       (error "qbe: an xarg not followed by the list op it belongs to"))
      ((member op *sel-passthrough*) (sel-emit i fn))
      ((target-op op) (sel-target-op i fn (target-op op)))   ; target-ops.lisp
      ((member op '(:div :rem :udiv :urem))
       (if (= (cls-base k) 1) (sel-emit i fn) (sel-divrem i fn)))
      ((member op '(:sar :shr :shl))
       (if (con-p (ins-arg1 i)) (sel-emit i fn) (sel-shift i fn)))
      ((iscmp op)
       (multiple-value-bind (c kc) (iscmp op)
         (let ((to (ins-to i)))
           ;; float eq/ne must also test orderedness (NaN): eq = feq AND fo,
           ;; ne = fne OR fuo (amd64/isel.c sel cmp case)
           (cond
             ((= c 10)
              (let ((r0 (newtmp "isel" :w fn)) (r1 (newtmp "isel" :w fn)))
                (emit :and :w to r0 r1) (emit :flagfo k r1 nil nil) (setf to r0)))
             ((= c 15)
              (let ((r0 (newtmp "isel" :w fn)) (r1 (newtmp "isel" :w fn)))
                (emit :or :w to r0 r1) (emit :flagfuo k r1 nil nil) (setf to r0))))
           (let* ((swap (cmpswap c (ins-arg0 i)))
                  (cc (if (= swap 1) (aref *cmpop-swap* c) c)))
             (emit (aref *flag-ops* cc) k to nil nil)
             (selcmp (ins-arg0 i) (ins-arg1 i) kc swap fn (ins-ctx i) (signaling-cmp-p op))))))
      ((member op '(:xselieq :xseline :xselisge :xselisgt :xselisle :xselislt
                    :xseliuge :xseliugt :xseliule :xseliult
                    :xselfeq :xselfge :xselfgt :xselfle :xselflt :xselfne
                    :xselfo :xselfuo :xselio))
       (sel-emit i fn))
      ((member op '(:sel0 :sel1)) (abi-unsupported "stray sel"))
      ((isload-op op) (sel-load i fn))
      ((isstore-op op) (sel-store i fn))
      ((member op '(:alloc4 :alloc8 :alloc16)) (salloc (ins-to i) (ins-arg0 i) fn))
      ((eq op :uwtof) (sel-uwtof i fn))
      ((eq op :ultof) (sel-ultof i fn))
      ((member op '(:stoui :dtoui)) (sel-ftoui i fn))
      (t (abi-unsupported (format nil "isel op ~a" op))))))

;;; --------------------------------------------------------------------- seljmp

(defun flagi (ins)
  "Last flag-setting instruction in INS (a list, program order), skipping
   flag-transparent ops; NIL if an opaque op intervenes (amd64/isel.c flagi)."
  (dolist (i (reverse ins) nil)
    (cond ((op-zflag (ins-op i)) (return i))
          ((op-lflag (ins-op i)))
          (t (return nil)))))

;;; Signed overflow (qbcl #41 P6b, the user's decision 2026-11-26).  The
;;; producer writes the overflow test of an add or sub as plain IL, the same
;;; on every target:
;;;   r =l add x, y ; a =l xor x, r ; b =l xor y, r ; c =l and a, b ; o =w csltl c, 0
;;;   r =l sub x, y ; a =l xor x, y ; b =l xor x, r ; c =l and a, b ; o =w csltl c, 0
;;; and `jnz o` (and for a doubling, r =l add x, x, the shorter
;;;   a =l xor x, r ; o =w csltl a, 0).  When those are the block's last instructions and a, b,
;;; c, o have no other use, the jump becomes `jo` on the add's / sub's own
;;; flags (the four tests die): x86's instruction, and the flags a trap
;;; handler then reads (SBCL's ADD-SUB-OVERFLOW-ERROR takes OF and CF from
;;; the context).  Nothing between the add and the jump touches the flags:
;;; the tests are gone, and what register allocation adds is moves.

(defun same-ref-p (p q)
  (or (eq p q)
      (and (con-p p) (con-p q) (eq (con-kind p) :bits) (eq (con-kind q) :bits)
           (eql (con-value p) (con-value q)))))

(defun overflow-jump-tests (b r)
  "If B's jnz on R tests the overflow of the add / sub / neg / mul before it
(the shapes above), (IOP . IO): that op and the csltl / cnel / cultl, else NIL."
  (overflow-tests (blk-ins b) r))

(defun overflow-tests (ins r &optional (word #'identity))
  "OVERFLOW-JUMP-TESTS on the instruction list INS (its last ones) and R, the
test's result: (IOP . IO), else NIL.  Not upstream (qbcl #41): selsel reads
a sel0's condition with it too.  WORD: from an operand of a test to the one
whose word it is (arm64: from a mkobj of the sum to the sum)."
  (progn
    (flet ((args-are (i p q)
             (flet ((is (a p) (or (same-ref-p a p) (same-ref-p (funcall word a) p))))
               (or (and (is (ins-arg0 i) p) (is (ins-arg1 i) q))
                   (and (is (ins-arg0 i) q) (is (ins-arg1 i) p)))))
           (one-use-p (x) (and (tmp-p x) (= 1 (tmp-nuse x))))
           (sign-test-p (io v)          ; io: r =w csltl v, 0
             (and (eq (ins-to io) r) (eq (ins-op io) :csltl) (eq (ins-cls io) :w)
                  (eq (ins-arg0 io) v)
                  (let ((z (ins-arg1 io))) (and (con-p z) (eq (con-kind z) :bits) (eql (con-value z) 0)))))
           (op-p (iop)
             (and (member (ins-op iop) '(:add :sub)) (eq (ins-cls iop) :l) (tmp-p (ins-to iop))))
           (xor-p (i) (and (eq (ins-op i) :xor) (eq (ins-cls i) :l))))
      (or
       ;; the five-instruction shape (an add's operands in either order: the
       ;; add may have been commuted before isel)
       (when (>= (length ins) 5)
         (destructuring-bind (iop ia ib ic io) (last ins 5)
           (let ((res (ins-to iop)) (x (ins-arg0 iop)) (y (ins-arg1 iop))
                 (a (ins-to ia)) (bb (ins-to ib)) (c (ins-to ic)))
             (and (sign-test-p io c) (op-p iop) (xor-p ia) (xor-p ib)
                  (eq (ins-op ic) :and) (eq (ins-cls ic) :l)
                  (one-use-p a) (one-use-p bb) (one-use-p c) (one-use-p r)
                  (args-are ic a bb)
                  (if (eq (ins-op iop) :add)
                      (or (and (args-are ia x res) (args-are ib y res))
                          (and (args-are ia y res) (args-are ib x res)))
                      (and (args-are ia x y) (args-are ib x res)))
                  (cons iop io)))))
       ;; r = add x, x (a doubling: the shl 1 of a tagging): it overflows
       ;; when r's sign differs from x's, (x^r) < 0
       (when (>= (length ins) 3)
         (destructuring-bind (iop ia io) (last ins 3)
           (let ((res (ins-to iop)) (x (ins-arg0 iop)))
             (and (sign-test-p io (ins-to ia)) (op-p iop) (eq (ins-op iop) :add)
                  (same-ref-p (ins-arg1 iop) x) (xor-p ia)
                  (one-use-p (ins-to ia)) (one-use-p r)
                  (args-are ia x res)
                  (cons iop io)))))
       ;; r = neg x; a = and x, r; o = csltl a, 0: only the most negative x
       ;; has both negative (neg + jo)
       (when (>= (length ins) 3)
         (destructuring-bind (iop ia io) (last ins 3)
           (let ((res (ins-to iop)) (x (ins-arg0 iop)))
             (and (sign-test-p io (ins-to ia)) (eq (ins-op iop) :neg) (eq (ins-cls iop) :l)
                  (tmp-p res) (eq (ins-op ia) :and) (eq (ins-cls ia) :l)
                  (one-use-p (ins-to ia)) (one-use-p r)
                  (args-are ia x res)
                  (cons iop io)))))
       ;; r = mul x, y; h = smulh x, y; s = sar r, 63; o = cnel h, s: the
       ;; product overflows when its high word is not the low word's sign
       ;; (imul + jo; the smulh, the sar and the cnel die).  The mul, the
       ;; smulh and the sar in any order before the cnel
       (when (>= (length ins) 4)
         (destructuring-bind (i1 i2 i3 io) (last ins 4)
           (let* ((three (list i1 i2 i3))
                  (iop (find-if (lambda (i) (and (eq (ins-op i) :mul) (eq (ins-cls i) :l) (tmp-p (ins-to i)))) three))
                  (ih (find :smulh three :key #'ins-op))
                  (is (find :sar three :key #'ins-op)))
             (and iop ih is (eq (ins-to io) r) (eq (ins-op io) :cnel) (eq (ins-cls io) :w)
                  (eq (ins-cls ih) :l) (eq (ins-cls is) :l)
                  (one-use-p (ins-to ih)) (one-use-p (ins-to is)) (one-use-p r)
                  (args-are io (ins-to ih) (ins-to is))
                  (args-are ih (ins-arg0 iop) (ins-arg1 iop))
                  (eq (ins-arg0 is) (ins-to iop))
                  (let ((k (ins-arg1 is))) (and (con-p k) (eq (con-kind k) :bits) (eql (con-value k) 63)))
                  (cons iop io)))))
       ;; unsigned: r = add x, y; c = cultl r, x (or r, y): the carry; r =
       ;; sub x, y; c = cultl x, r: the borrow (add / sub + jb, the cultl
       ;; dies; SBCL's handlers read CF from the context).  cugtl with the
       ;; operands swapped is the same test.  (The borrow written x < y
       ;; would not use r, and GCM sinks the sub out of the block)
       (when (>= (length ins) 2)
         (destructuring-bind (iop io) (last ins 2)
           (let ((res (ins-to iop)) (x (ins-arg0 iop)) (y (ins-arg1 iop)))
             (multiple-value-bind (lo hi)
                 (case (ins-op io)
                   (:cultl (values (ins-arg0 io) (ins-arg1 io)))
                   (:cugtl (values (ins-arg1 io) (ins-arg0 io))))
               (and lo (eq (ins-to io) r) (eq (ins-cls io) :w) (op-p iop) (one-use-p r)
                    (if (eq (ins-op iop) :add)
                        (and (eq lo res) (or (same-ref-p hi x) (same-ref-p hi y)))
                        (and (same-ref-p lo x) (eq hi res)))
                    (cons iop io))))))))))

(defun tag-test-by-lea (b r fn)
  "Not upstream (qbcl #41): R, the block's jnz argument, is ceq / cne t, K with
t = and x, M, both in B and used by nothing else, M low bits (2^n-1 < 128) and
0 < K <= M: test x-K instead, which has the bits M clear exactly when x's are
K.  Then the add is a lea and the and a test (AND-TESTED-AGAINST-ZERO), SBCL's
own lowtag test (%TEST-LOWTAG, LOWTAG-TEST: lea, test, jcc) in place of mov,
and, cmp."
  (flet ((bits (c) (and (con-p c) (eq (con-kind c) :bits) (integerp (con-value c)) (con-value c)))
         (def (r) (find r (blk-ins b) :key #'ins-to :test #'eq)))
    (let ((c (and (string= (target-name *target*) "amd64_sbcl")
                  (tmp-p r) (= 1 (tmp-nuse r)) (def r))))
      (multiple-value-bind (cc kc) (if c (iscmp (ins-op c)) nil)
        (when (and cc (member cc '(0 1)) (member kc '(:w :l)))
          (when (con-p (ins-arg0 c)) (rotatef (ins-arg0 c) (ins-arg1 c)))
          (let* ((tv (ins-arg0 c)) (k (bits (ins-arg1 c)))
                 (a (and k (tmp-p tv) (= 1 (tmp-nuse tv)) (def tv))))
            (when (and a (eq (ins-op a) :and) (eq (ins-cls a) kc))
              (when (con-p (ins-arg0 a)) (rotatef (ins-arg0 a) (ins-arg1 a)))
              (let ((x (ins-arg0 a)) (m (bits (ins-arg1 a))))
                (when (and m (< 0 k (1+ m) 129) (zerop (logand m (1+ m))) (tmp-p x)
                           (not (global-reg-of x)))
                  (let ((u (newtmp "isel" kc fn)))
                    (setf (tmp-nuse u) 0)
                    (chuse u 1)
                    (setf (ins-arg0 a) u
                          (ins-arg1 c) (getcon 0 fn)
                          (blk-ins b)
                          (loop for i in (blk-ins b)
                                when (eq i a)
                                  collect (make-ins :op :add :cls kc :to u :arg0 x :arg1 (getcon (- k) fn))
                                collect i))))))))))))

(defun and-tested-against-zero (b fi tm)
  "If FI (the jnz's flag setter, its result TM used only by the jump) is an
integer ceq / cne of an `and`'s result and 0, that result used only by FI and
the and the flag setter right before FI: the and, else NIL."
  (multiple-value-bind (c kc) (iscmp (ins-op fi))
    (when (and c (member c '(0 1)) (member kc '(:w :l)) (= 1 (tmp-nuse tm)))
      (let* ((a0 (ins-arg0 fi)) (a1 (ins-arg1 fi))
             (tv (cond ((and (con-p a1) (eq (con-kind a1) :bits) (eql (con-value a1) 0)) a0)
                       ((and (con-p a0) (eq (con-kind a0) :bits) (eql (con-value a0) 0)) a1))))
        (when (and tv (tmp-p tv) (= 1 (tmp-nuse tv)))
          (let* ((before (ldiff (blk-ins b) (member fi (blk-ins b) :test #'eq)))
                 (ti (flagi before)))
            (when (and ti (eq (ins-op ti) :and) (eq (ins-to ti) tv) (eq (ins-cls ti) kc)
                       (or (tmp-p (ins-arg0 ti)) (tmp-p (ins-arg1 ti))))
              ti)))))))

(defun sink-jnz-compare (b r)
  "Not upstream (qbcl #41, worklog 288): when R, the block's jnz argument, is
a integer compare in B used by nothing else and some flag-setting instruction comes
after it, move the compare to B's end, so the jump reads its flags (cmp; jcc)
instead of a setcc'd value tested again (cmp; setb; movzx; ...; cmp; je).
SSA: its operands are the same values there.  Not past a call (its operands
would live across it)."
  ;; amd64_sbcl only: amd64_sysv / amd64_win stay byte-exact with upstream
  ;; QBE's isel (test/isel.lisp, live, spill)
  (when (and (string= (target-name *target*) "amd64_sbcl")
             (tmp-p r) (= 1 (tmp-nuse r)))
    (let* ((ins (blk-ins b))
           (cell (member-if (lambda (i) (eq (ins-to i) r)) ins)))
      (when (and cell (iscmp (ins-op (car cell))) (rest cell)
                 ;; an integer compare without a context mark (a float one
                 ;; may trap: it stays where the program put it)
                 (null (ins-ctx (car cell)))
                 (multiple-value-bind (c kc) (iscmp (ins-op (car cell)))
                   (declare (ignore c)) (= 0 (cls-base kc)))
                 (notany (lambda (i) (eq (ins-op i) :call)) (rest cell))
                 (not (eq (flagi ins) (car cell))))
        (let ((c (car cell)))
          (setf (blk-ins b) (nconc (remove c ins :test #'eq :count 1) (list c))))))))

(defun sink-sel-compares (b)
  "SINK-JNZ-COMPARE for the block's `sel0`s: the integer compare whose result a
sel0 alone reads goes right before it, past what if-conversion left between
them (cmp; load; add ...; sel0), so the cmovs read its flags."
  (when (string= (target-name *target*) "amd64_sbcl")
    (dolist (s (remove :sel0 (blk-ins b) :key #'ins-op :test-not #'eq))
      (let* ((ins (blk-ins b)) (r (ins-arg0 s))
             (cell (and (tmp-p r) (= 1 (tmp-nuse r)) (member r ins :key #'ins-to :test #'eq)))
             (c (car cell)) (between (and cell (ldiff (cdr cell) (member s cell :test #'eq)))))
        (when (and between (iscmp (ins-op c)) (null (ins-ctx c))
                   (= 0 (cls-base (nth-value 1 (iscmp (ins-op c)))))
                   (notany (lambda (i) (eq (ins-op i) :call)) between)
                   (some (lambda (i) (op-zflag (ins-op i))) between))
          (setf (blk-ins b)
                (loop for i in ins
                      when (eq i s) collect c
                      unless (eq i c) collect i)))))))

(defun seljmp (b fn)
  (when (eq (blk-jmp-type b) :jnz)
    (let* ((r (blk-jmp-arg b)) (tm r))
      (setf (blk-jmp-arg b) nil)
      (cond
        ((eq (blk-s1 b) (blk-s2 b))
         (chuse r -1) (setf (blk-jmp-type b) :jmp (blk-s2 b) nil))
        ((overflow-jump-tests b r)
         ;; the csltl goes; its operand's last use with it, so the and and the
         ;; xors die in SEL (dead-code elimination, last first)
         (let* ((tests (overflow-jump-tests b r)) (io (cdr tests))
                ;; jo, or jb on an unsigned carry / borrow
                (jf (if (member (ins-op io) '(:cultl :cugtl)) :jfiult :jfio))
                (res (ins-to (car tests))))
           (chuse (ins-arg0 io) -1)
           (chuse (ins-arg1 io) -1)     ; a mul's cnel: the sar; a cultl's operands
           (setf (ins-op io) :nop (ins-to io) nil (ins-arg0 io) nil (ins-arg1 io) nil)
           ;; the jump reads the add's flags: it uses the add's result (as
           ;; its argument, which liveness and register allocation see and
           ;; the jf emitters ignore), so the add stays when its value has
           ;; no other use (GCM may have sunk a copy of it into the successor
           ;; that uses the value); nothing a later pass puts before the
           ;; jump for it (a reload, a move) touches the flags
           (chuse res 1)
           (setf (blk-jmp-arg b) res)
           ;; a sub whose result lands in y's register would be emitted neg
           ;; y; add x (BE-EMIT-SUB), whose flags are not the sub's (run177:
           ;; (- 1 b) missed the overflow; run183: an unsigned borrow taken
           ;; where there was none).  FLAG-EXACT-SUBS (after register
           ;; allocation) writes such a sub as xchg / sub / lea instead, which
           ;; needs x in a register: a constant x goes in a temp here.  (A
           ;; keepalive of y after the sub, run177's fix, did not hold:
           ;; register allocation copied y elsewhere and gave the result y's
           ;; old register.)
           (let* ((iop (car tests)) (x (ins-arg0 iop)))
             (when (and (eq (ins-op iop) :sub) (con-p x))
               (let ((tx (newtmp "isel" :l fn))
                     (cell (member iop (blk-ins b) :test #'eq)))
                 (setf (tmp-nuse tx) 0)
                 ;; the copy right before the sub (IOP's place, the sub after it)
                 (setf (cdr cell) (cons iop (cdr cell))
                       (car cell) (make-ins :op :copy :cls :l :to tx :arg0 x))
                 (setf (ins-arg0 iop) tx)
                 (chuse tx 1))))
           (setf (blk-jmp-type b) jf)))
        (t
         (sink-jnz-compare b r)
         (let ((fi (flagi (blk-ins b))))
           (cond
             ((or (null fi) (not (eq (ins-to fi) r)))
              (selcmp r (getcon 0 fn) :w 0 fn)
              (setf (blk-jmp-type b) (aref *jf-jumps-vec* +cine+)))
             ;; not upstream (qbcl #41): t = and x, y; c = ceq/cne t, 0; jnz c,
             ;; with t and c used by nothing else and the and the flag setter
             ;; before the compare: test x, y and je / jne (stock's fixnum and
             ;; lowtag tests are test + jcc; this was and + cmp 0 + jcc)
             ((let ((ti (and-tested-against-zero b fi tm)))
                (when ti
                  (let ((c (iscmp (ins-op fi))))
                    (setf (ins-op ti) :xtest (ins-to ti) nil)
                    (when (con-p (ins-arg1 ti)) (rotatef (ins-arg0 ti) (ins-arg1 ti)))
                    (setf (ins-op fi) :nop (ins-to fi) nil (ins-arg0 fi) nil (ins-arg1 fi) nil)
                    (setf (blk-jmp-type b) (aref *jf-jumps-vec* c)))
                  t)))
             ((multiple-value-bind (c kc) (iscmp (ins-op fi))
                (and c (/= c 10) (/= c 15)   ; not float eq/ne (see sel)
                     (progn
                       (let* ((swap (cmpswap c (ins-arg0 fi)))
                              (cc (if (= swap 1) (aref *cmpop-swap* c) c)))
                         (when (= 1 (tmp-nuse tm))
                           (selcmp (ins-arg0 fi) (ins-arg1 fi) kc swap fn (ins-ctx fi) (signaling-cmp-p (ins-op fi)))
                           (setf (ins-op fi) :nop (ins-to fi) nil
                                 (ins-arg0 fi) nil (ins-arg1 fi) nil))
                         (setf (blk-jmp-type b) (aref *jf-jumps-vec* cc)))
                       t))))
             ((and (eq (ins-op fi) :and) (= 1 (tmp-nuse tm))
                   (or (tmp-p (ins-arg0 fi)) (tmp-p (ins-arg1 fi))))
              (setf (ins-op fi) :xtest (ins-to fi) nil
                    (blk-jmp-type b) (aref *jf-jumps-vec* +cine+))
              (when (con-p (ins-arg1 fi)) (rotatef (ins-arg0 fi) (ins-arg1 fi))))
             (t
              (when (= 1 (tmp-nuse tm)) (emit :copy :w nil r nil))
              (setf (blk-jmp-type b) (aref *jf-jumps-vec* +cine+))))))))))

;;; ----------------------------------------------------------------- selsel
;;; amd64/isel.c selsel: turn an ifconvert sel0/sel1 group into conditional
;;; moves (xsel<cc>), taking the condition from the flag-setter before sel0.

(defun selsel (fn b vec k)
  "Lower the sel0/sel1 group ending at VEC[k] (a sel1); return the sel0 index."
  (declare (ignore b))
  (let ((i0 k))
    (loop while (and (> i0 0) (not (eq (ins-op (aref vec i0)) :sel0))) do (decf i0))
    (let* ((sel0 (aref vec i0))
           (r (ins-arg0 sel0)) (rt r)
           (fi (flagi (coerce (subseq vec 0 i0) 'list)))
           (cr0 nil) (cr1 nil) (cctx nil) (csig nil) (gencmp nil) (gencpy nil) (swap 0) (kc :w) (c +cine+)
           ;; not upstream (qbcl #41): a signed overflow test of an add (the
           ;; doubling of MOVE-FROM-FIXNUM+1, OVERFLOW-TESTS' shapes) as the
           ;; condition, the add's result used besides: cmovo / cmovno on
           ;; the add's own flags, as SBCL's MOVE-FROM-FIXNUM+1 (shl;
           ;; cmovo).  The csltl goes (its xors and and then die), the add
           ;; stays (it has another use); nothing between the add and the cmovs
           ;; touches the flags (moves and reloads only, as for SELJMP's jo).
           ;; the shape read past moves that leave the flags alone (qbcl's
           ;; mkobj of the doubled word sits between the add and its xor)
           (ovf (let ((tests (and (tmp-p rt) (= 1 (tmp-nuse rt)) fi (eq (ins-to fi) r)
                                  (overflow-tests (remove-if (lambda (i) (member (ins-op i) '(:mkobj :copy :nop)))
                                                             (coerce (subseq vec 0 i0) 'list))
                                                  r))))
                  ;; the add's result has a use besides the test's xor (a sel1,
                  ;; or a mkobj of it before the branch): the add stays
                  (and tests (eq (ins-op (car tests)) :add) (eq (ins-op (cdr tests)) :csltl)
                       (> (tmp-nuse (ins-to (car tests))) 1)
                       tests))))
      (cond
        (ovf
         (let ((io (cdr ovf)))
           (chuse (ins-arg0 io) -1)
           (chuse (ins-arg1 io) -1)
           (setf (ins-op io) :nop (ins-to io) nil (ins-arg0 io) nil (ins-arg1 io) nil)
           (setf c 18)))
        ((or (null fi) (not (eq (ins-to fi) r)))
         (setf gencmp t cr0 r cr1 (getcon 0 fn)))
        ((iscmp (ins-op fi))
         (multiple-value-bind (cc k2) (iscmp (ins-op fi))
           (if (or (= cc 10) (= cc 15))       ; float eq/ne -> checked with Cine
               (when (= 1 (tmp-nuse rt)) (setf gencpy t))
               (progn
                 (setf swap (cmpswap cc (ins-arg0 fi)))
                 (setf c (if (= swap 1) (aref *cmpop-swap* cc) cc) kc k2)
                 (when (= 1 (tmp-nuse rt))
                   (setf gencmp t cr0 (ins-arg0 fi) cr1 (ins-arg1 fi) cctx (ins-ctx fi)
                         csig (signaling-cmp-p (ins-op fi)))
                   (setf (ins-op fi) :nop (ins-to fi) nil
                         (ins-arg0 fi) nil (ins-arg1 fi) nil))))))
        ((and (eq (ins-op fi) :and) (= 1 (tmp-nuse rt))
              (or (tmp-p (ins-arg0 fi)) (tmp-p (ins-arg1 fi))))
         (setf (ins-op fi) :xtest (ins-to fi) nil)
         (when (con-p (ins-arg1 fi)) (rotatef (ins-arg0 fi) (ins-arg1 fi))))
        (t (when (= 1 (tmp-nuse rt)) (setf gencpy t))))
      ;; each sel1 (from k down to i0+1) becomes an xsel<c>
      ;; not upstream (qbcl #41, run221): only the sel1s become xsel<c>; an
      ;; instruction between them (a keepalive gcroots put after a sel1's
      ;; def: INTEGER-/-INTEGER) is selected as it is (it emits no code, so
      ;; the flags stay); made an xsel it became a cmov of nothing
      (loop for j from k downto (1+ i0) do
        (when (eq (ins-op (aref vec j)) :sel1)
          (setf (ins-op (aref vec j)) (aref *xsel-ops* c)))
        (sel (aref vec j) fn))
      (when gencmp (selcmp cr0 cr1 kc swap fn cctx csig))
      (when gencpy (emit :copy :w nil r nil))
      i0)))

;;; ---------------------------------------------------------------------- simpl
;;; simpl.c runs between abi1 and isel.  The scalar-relevant transform: an
;;; unsigned divide/remainder by a constant power of two becomes a shift/mask.
;;; (blit expansion is deferred — blit isn't in the scalar isel subset.)

(defun ispow2 (v) (and (> v 0) (zerop (logand v (1- v)))))
(defun ulog2 (v) (1- (integer-length v)))

(defparameter *blit-tbl*
  '((:storel :load :l 8) (:storew :load :w 4) (:storeh :loaduh :w 2) (:storeb :loadub :w 1)))

(defun simpl-blit (blit0 sz fn)
  "simpl.c blit: expand a struct copy of SZ bytes (src=arg0, dst=arg1 of BLIT0)
   into a descending run of load/store pairs (negative SZ = overlapping/backward)."
  (let* ((src (ins-arg0 blit0)) (dst (ins-arg1 blit0))
         (fwd (>= sz 0)) (asz (abs sz)) (off (if fwd asz 0)))
    (dolist (entry *blit-tbl*)
      (destructuring-bind (st ld cls n) entry
        (loop while (>= asz n) do
          (when fwd (decf off n))
          (let ((r (newtmp "blt" :l fn)) (r1 (newtmp "blt" :l fn)) (ro (getcon off fn)))
            (emit st :w nil r r1)
            (emit :add :l r1 dst ro)
            (setf r1 (newtmp "blt" :l fn))
            (emit ld cls r r1 nil)
            (emit :add :l r1 src ro))
          (unless fwd (incf off n))
          (decf asz n))))))

(defun simpl (fn)
  "simpl.c simpl (backward emit): expand blits into load/store runs and rewrite
   unsigned div/rem by a power of two into shr/and."
  (dolist (b (fn-blocks fn))
    (let ((vec (coerce (blk-ins b) 'vector)) (*emitted* nil) (new nil))
      (let ((k (length vec)))
        (loop while (> k 0) do
          (decf k)
          (let ((i (aref vec k)))
            (cond
              ((eq (ins-op i) :blit1)
               (unless new
                 (setf *emitted* (coerce (subseq vec (1+ k) (length vec)) 'list) new t))
               (simpl-blit (aref vec (1- k)) (ins-arg0 i) fn)
               (decf k))
              ((and (member (ins-op i) '(:udiv :urem)) (= 0 (cls-base (ins-cls i)))
                    (con-p (ins-arg1 i)) (eq (con-kind (ins-arg1 i)) :bits)
                    (null (con-flt (ins-arg1 i))) (ispow2 (con-value (ins-arg1 i))))
               (let ((n (ulog2 (con-value (ins-arg1 i)))))
                 (if (eq (ins-op i) :urem)
                     (setf (ins-op i) :and (ins-arg1 i) (getcon (1- (ash 1 n)) fn))
                     (setf (ins-op i) :shr (ins-arg1 i) (getcon n fn))))
               (when new (push i *emitted*)))
              (t (when new (push i *emitted*)))))))
      (when new (setf (blk-ins b) *emitted*)))))

;;; --------------------------------------------------------------------- driver

(defun assign-fast-locals (fn)
  "amd64_isel prologue: give the leading run of constant-size allocX in the
   start block a stack slot (fn-slot / fn-salign) and nop the instruction.
   A non-constant size stops that alloc class (it becomes a dynamic salloc)."
  (let ((b (fn-start fn)))
    (loop for al in '(:alloc4 :alloc8 :alloc16)
          for n in '(4 8 16)
          for align from 2 do
      (block scan
        (dolist (i (blk-ins b))
          (when (eq (ins-op i) al)
            (unless (con-p (ins-arg0 i)) (return-from scan))
            (let ((sz (con-rawbits (ins-arg0 i))))
              (when (or (< sz 0) (>= sz (- most-positive-fixnum 15)))
                (abi-unsupported "invalid alloc size"))
              (setf sz (truncate (logand (+ sz (1- n)) (- n)) 4))
              (setf (tmp-slot (ins-to i)) (fn-slot fn))
              (incf (fn-slot fn) sz)
              (setf (fn-salign fn) align)
              (setf (ins-op i) :nop (ins-to i) nil
                    (ins-arg0 i) nil (ins-arg1 i) nil))))))))

(defparameter *global-reg-ops* (list (cons :rgetfp +rbp+))
  "Declared op -> the global register it reads; amd64-sbcl-ops.lisp adds
`thread` and `nil`.")

(defun global-reg-tmps (fn)
  "*GLOBAL-REG-TMPS* for FN (each temp is defined once: SSA), or NIL.  A
function that writes one of the registers (`setthread`, `setnil`) keeps the
temps: a read before the write is not the register after it."
  (let ((h nil) (writes nil))
    (dolist (b (fn-blocks fn))
      (dolist (i (blk-ins b))
        (when (member (ins-op i) '(:rsetthread :rsetnil)) (setf writes t))
        (let ((e (assoc (ins-op i) *global-reg-ops*)))
          (when (and e (tmp-p (ins-to i)))
            (unless h (setf h (make-hash-table)))
            (setf (gethash (tmp-id (ins-to i)) h) (cdr e))))))
    (when (and h writes)
      (maphash (lambda (k v) (unless (= v +rbp+) (remhash k h))) h))
    h))

(defun drop-read-keepalives (ins)
  "The instruction list INS without the keepalives (gcroots.lisp) that follow a
load or store reading their object itself (not upstream, qbcl #41): once the
address is folded into the instruction ([obj+1]) the object is live until the
instruction has read it, and nothing uses the address after that.  Kept
alive past a load, the object could not give its register to the result."
  (let ((out '()) (reader nil))
    (dolist (i ins (nreverse out))
      (cond ((not (eq (ins-op i) :keepalive))
             (setf reader (and (or (isload-op (ins-op i)) (isstore-op (ins-op i))) i))
             (push i out))
            ((and reader
                  (flet ((reads-p (a)
                           (or (eq a (ins-arg0 i))
                               (and (mem-p a) (or (eq (mem-base a) (ins-arg0 i))
                                                  (eq (mem-index a) (ins-arg0 i)))))))
                    (or (reads-p (ins-arg0 reader)) (reads-p (ins-arg1 reader))))))
            (t (push i out))))))

(defun amd64-isel (fn)
  "amd64 instruction selection (M3/B3 + slice d: addressing modes / fast locals)."
  ;; `abs $x` only where the target takes it (amd64_sbcl; target.lisp)
  (check-abs-cons fn)
  ;; declared target ops that need an rbp frame: getfp reads this function's
  ;; rbp (a Lisp frame always has one); setsp moves rsp under the function's
  ;; feet, so like salloc it needs an epilogue that does not trust rsp
  (when (some (lambda (b) (some (lambda (i) (let ((d (target-op (ins-op i))))
                                              (and d (target-op-needs-frame d))))
                                (blk-ins b)))
              (fn-blocks fn))
    (setf (fn-dynalloc fn) t))
  (assign-fast-locals fn)
  (let ((ntmp (fn-ntmp fn))
        (*global-reg-tmps* (global-reg-tmps fn)))
    (dolist (b (fn-blocks fn))
      (let ((*emitted* nil)
            (*num* (make-array ntmp :initial-element *num-none*)))
        ;; fix up phi arguments coming from this block
        (dolist (s (remove-duplicates (remove nil (list (blk-s1 b) (blk-s2 b)))))
          (dolist (p (blk-phis s))
            (let ((pair (assoc b (phi-args p) :test #'eq)))
              (when pair (setf (cdr pair) (fixarg (cdr pair) :copy (phi-cls p) fn))))))
        (sink-sel-compares b)
        (anumber *num* b)
        (when (eq (blk-jmp-type b) :jnz) (tag-test-by-lea b (blk-jmp-arg b) fn))
        (seljmp b fn)
        (let* ((vec (coerce (blk-ins b) 'vector)) (k (1- (length vec))))
          (loop while (>= k 0) do
            (let ((i (aref vec k)))
              (cond
                ((eq (ins-op i) :sel1)
                 (setf k (1- (selsel fn b vec k))))
                ;; not upstream (qbcl #27 option (c)): a list op takes the
                ;; values of the `xarg`s right before it as its xargs
                ((plusp (target-op-nxargs (ins-op i)))
                 (let ((nx (target-op-nxargs (ins-op i))))
                   (unless (and (>= (- k nx) 0)
                                (loop for j from (- k nx) below k
                                      always (eq (ins-op (aref vec j)) :xarg)))
                     (error "qbe: ~a: its ~d values past the second are not right before it"
                            (op-name (ins-op i)) nx))
                   (let ((ic (copy-ins i)))
                     (setf (ins-xargs ic) (loop for j from (- k nx) below k
                                                collect (ins-arg0 (aref vec j))))
                     (sel ic fn))
                   (decf k (1+ nx))))
                ;; not upstream (qbcl #37 D1): `asmval %v, 1` right after the
                ;; target op defining %v -- the op's isel makes an
                ;; assembly-routine call with a second result, read from RSI
                ;; by a copy right after the call's own result copy
                ((eq (ins-op i) :asmval) (decf k (sel-asmval fn vec k)))
                ;; not upstream (qbcl #41): a div and a rem of the same operands
                ((and (> k 0) (divrem-pair-p (aref vec (1- k)) i))
                 (sel-divrem-pair (aref vec (1- k)) i fn)
                 (decf k 2))
                ;; not upstream (qbcl #41): a mul and an smulh / umulh of the
                ;; same operands
                ((and (> k 0) (mulh-pair-p (aref vec (1- k)) i))
                 (sel-mulh-pair (aref vec (1- k)) i fn)
                 (decf k 2))
                (t (sel i fn) (decf k))))))
        (setf (blk-ins b) (drop-read-keepalives *emitted*))))))

(defvar *second-result-copied* nil
  "Not upstream (qbcl #41): while SEL-ASMVAL selects an op whose second
results it copies out (target-op :second-result), the registers it copies
out of: the op's isel then marks no use of those itself.")

(defun sel-asmval (fn vec k)
  "VEC[K] is `%w =l asmval %v, N`; VEC[K-1] must be the target op defining %v
(or, for an op declaring several second results, the asmvals of %v right
after it, VEC[K] the last).  Emit (backward) the copies out, then select the
op.  Without a declared second result: N is 1, the copy out of RSI, and the
op's isel must have made an assembly-routine call whose mask says RSI is a
result (asmcall-rsi-p), which is checked.  Returns how many instructions of
VEC it took."
  (let* ((i (aref vec k))
         (j (let ((j (1- k)))
              (loop while (and (>= j 0) (eq (ins-op (aref vec j)) :asmval)
                               (eq (ins-arg0 (aref vec j)) (ins-arg0 i)))
                    do (decf j))
              j))
         (vals (loop for x from (1+ j) to k collect (aref vec x)))
         (op (and (>= j 0) (aref vec j))))
    (unless (and op (target-op (ins-op op)) (tmp-p (ins-arg0 i))
                 (eq (ins-to op) (ins-arg0 i)))
      (error "qbe: asmval not right after the target op that defines ~a"
             (if (tmp-p (ins-arg0 i)) (tmp-name (ins-arg0 i)) (ins-arg0 i))))
    ;; not upstream (qbcl #37): an op that declares a second-result
    ;; register (cmpxchg16b's RDX) leaves it there; its isel keeps that
    ;; register busy from before the op to here (it puts a value in it first).
    ;; qbcl #41: a list of registers, the values 1, 2, ... (cpuid's)
    (let* ((r2 (target-op-second-result (target-op (ins-op op))))
           (regs (if (listp r2) r2 (list r2))))
      (dolist (a vals)
        (let ((n (ins-arg1 a)))
          (unless (and (con-p n) (<= 1 (con-value n) (if r2 (length regs) 1)))
            (error "qbe: asmval index ~a out of range for ~a" n (op-name (ins-op op))))))
      (when r2
        ;; the op's values past the second ride in the `xarg`s before it,
        ;; as the loop of sel collects them for a list op
        (let* ((nx (target-op-nxargs (ins-op op))) (j0 (- j nx)) (ic (copy-ins op)) (copied '()))
          (unless (and (>= j0 0) (loop for x from j0 below j always (eq (ins-op (aref vec x)) :xarg)))
            (error "qbe: ~a: its ~d values past the second are not right before it" (op-name (ins-op op)) nx))
          (setf (ins-xargs ic) (loop for x from j0 below j collect (ins-arg0 (aref vec x))))
          (dolist (a (reverse vals))
            (let ((r (nth (1- (con-value (ins-arg1 a))) regs)))
              (emit :copy :l (ins-to a) (rg r) nil)
              (push r copied)))
          ;; the op's isel needs no use of a copied register of its own
          ;; after it (udiv2): this copy is one, and two copies out of one
          ;; register in a run of register copies are one too many for
          ;; rega's dopm (it moved the second-result temp off R2)
          (let ((*second-result-copied* copied)) (sel ic fn))
          (return-from sel-asmval (+ 1 (length vals) nx)))))
    (when (cdr vals) (error "qbe: several asmvals of ~a, which declares no second results" (op-name (ins-op op))))
    (emit :copy :l (ins-to i) (rg +rsi+) nil)
    (let ((mark *emitted*))
      (sel op fn)
      (unless (loop for e on *emitted* until (eq e mark)
                    thereis (and (eq (ins-op (car e)) :call) (call-ref-p (ins-arg1 (car e)))
                                 (asmcall-rsi-p (call-ref-val (ins-arg1 (car e))))))
        (error "qbe: asmval after ~a, whose isel makes no assembly-routine call with a second result"
               (op-name (ins-op op))))))
  2)
