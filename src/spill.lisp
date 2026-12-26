;;;; spill.lisp --- M4 spill code insertion (spill.c), post-fillcost.
;;;;
;;;; Restricts register pressure to the target's gp/fp register counts by
;;;; spilling excess temporaries to stack slots: inserts loads/stores, assigns
;;;; slots (packed 4/8-byte), and REPLACES liveness in/out with the set of
;;;; temporaries that must be in registers at block borders (rega consumes it).
;;;;
;;;; Emission mirrors QBE's backward `emit`: pushing onto *emitted* in QBE's
;;;; emit()-call order yields the block's forward instruction list (see abi).
;;;;
;;;; Oracle: `qbe -dS` "> After spilling:" printfn dump.

(in-package #:qbe)

;;; spill-local statics (spill.c file-scope): bound per spill() call.
(defvar *sp-fn*)
(defvar *sp-mask*)      ; #(gp-mask fp-mask), class masks over the id space; one per bank (target.lisp)
(defvar *sp-oslot* 0)   ; not upstream: next object slot (target-banks)
(defvar *sp-locs*)      ; stack bytes already used by locals (fn->slot)
(defvar *sp-slot4*)     ; next 4-byte slot
(defvar *sp-slot8*)     ; next 8-byte slot
(defvar *sp-fst*)       ; BSet to prioritise in registers (tcmp1)

(defun sp-tmp (tid) (aref (fn-tmp *sp-fn*) tid))

;;; ---------------------------------------------------------------- slot(t)
;;; Not upstream (qbcl #31): in a `lisp` function a single-float (class s)
;;; spill temp gets an 8-byte slot of its own, as a double does, instead of
;;; sharing an 8-byte unit with another 4-byte slot.  Every SBCL backend
;;; gives a single-stack TN one word, and SBCL's debug info can name only a
;;; word-aligned stack slot (sub-access-debug-var-slot reads single-stack n at
;;; fp + (1-n)*8), so a single in the upper half of a packed unit could not be
;;; named in a float trap's error context (qbcl
;;; bench/results/2026-11-08-float-contexts/odd-slot-options.md, option 1b).
;;; Word (class w) spills keep packing; C functions on every target keep
;;; upstream's packing, so golden and parity tests are unchanged.
(defun sp-slot8-p (tm)
  "Does temp TM take an 8-byte spill slot?"
  (or (kwide (tmp-cls tm))
      (and (eq (tmp-cls tm) :s) (lisp-fn-p *sp-fn*))))

(defun sp-slot (tid)
  "Assign (or reuse) TID's stack slot, returning an RSlot ref (spill.c slot)."
  (assert (>= tid +tmp0+) () "cannot spill register")
  (let* ((tm (sp-tmp tid)) (s (tmp-slot tm)))
    (when (= s -1)
      (when (tmp-bases tm)              ; not upstream (qbcl #41, P7)
        (error "qbe: ~a: ~a points into an object and has no register" (fn-name *sp-fn*) (tmp-name tm)))
      (when (= (cls-bank (tmp-cls tm)) 2)
        (setf (tmp-slot tm) (+ +oslot0+ *sp-oslot*))
        (incf *sp-oslot* 2)
        (return-from sp-slot (make-slot-ref (tmp-slot tm))))
      (cond
        ;; not upstream (qbcl #41): class v takes 16 bytes, from the 8-byte
        ;; units (8-byte aligned, as SBCL's complex-double-stack: the code
        ;; reads and writes it with movupd)
        ((eq (tmp-cls tm) :v)
         (setf s *sp-slot8*)
         (when (= *sp-slot4* *sp-slot8*) (incf *sp-slot4* 4))
         (incf *sp-slot8* 4))
        ((sp-slot8-p tm)
          (progn
            (setf s *sp-slot8*)
            (when (= *sp-slot4* *sp-slot8*) (incf *sp-slot4* 2))
            (incf *sp-slot8* 2)))
        (t
          (progn
            (setf s *sp-slot4*)
            (if (= *sp-slot4* *sp-slot8*)
                (progn (incf *sp-slot8* 2) (incf *sp-slot4* 1))
                (setf *sp-slot4* *sp-slot8*)))))
      (incf s *sp-locs*)
      (setf (tmp-slot tm) s))
    (make-slot-ref s)))

;;; --------------------------------------------------------------- tcmp / limit
(defun tcmp0-lt (a b)
  "spill.c tcmp0: order by cost DESCENDING (higher-cost kept in registers).
Not upstream: a register (cost most-positive-fixnum, fill-cost) comes before
every temp.  A temp's cost is an integer here, not spill.c's wrapping uint,
and in deep loop nests it grows past most-positive-fixnum; ranked above a
register, it made sp-limit try to spill that register (\"cannot spill
register\").  The kept set differs only where that happened."
  (let ((ra (< a +tmp0+)) (rb (< b +tmp0+)))
    (if (or ra rb)
        (and ra (not rb))
        (> (tmp-cost (sp-tmp a)) (tmp-cost (sp-tmp b))))))

(defun tcmp1-lt (a b)
  "spill.c tcmp1: members of *sp-fst* first, then by tcmp0."
  (let ((ha (if (bs-has *sp-fst* a) 1 0)) (hb (if (bs-has *sp-fst* b) 1 0)))
    (cond ((/= ha hb) (> ha hb))
          (t (tcmp0-lt a b)))))

(defun sp-limit (bs k f)
  "Restrict BS to at most K temps, preferring those in F then highest cost;
spill the rest (spill.c limit)."
  (let ((nt (bs-count bs)))
    (when (<= nt k) (return-from sp-limit))
    (let ((tarr (make-array nt)) (i 0))
      (do-bset (tid bs) (bs-clr bs tid) (setf (aref tarr i) tid) (incf i))
      (when (> nt 1)
        (if (null f)
            (setf tarr (stable-sort tarr #'tcmp0-lt))
            (progn (setf *sp-fst* f) (setf tarr (stable-sort tarr #'tcmp1-lt)))))
      ;; k may be negative (n-(l-j) at a loop header): spill everything then.
      (let ((lim (max 0 (min k nt))))
        (loop for j from 0 below lim do (bs-set bs (aref tarr j)))
        (loop for j from lim below nt do (sp-slot (aref tarr j)))))))

(defun sp-limit-banks (b1 less f)
  "sp-limit2 on a target with banks: each limited to its registers but LESS."
  (let ((parts (loop for k from 0 below 3
                     collect (let ((p (bs-copy-new b1))) (bs-inter p (aref *sp-mask* k)) p))))
    (bs-zero b1)
    (loop for p in parts for k from 0
          do (sp-limit p (- (bank-count k) (aref less k)) f)
             (bs-union b1 p))))

(defun sp-limit2 (b1 k1 k2 f)
  "spill.c limit2: split B1 by class, limit gp to ngpr-k1 and fp to nfpr-k2."
  (when (tg-banks)                      ; not upstream (qbcl #41, P7)
    (return-from sp-limit2 (sp-limit-banks b1 (vector k1 k2 0) f)))
  (let ((b2 (bs-copy-new b1)))
    (bs-inter b1 (aref *sp-mask* 0))
    (bs-inter b2 (aref *sp-mask* 1))
    (sp-limit b1 (- (tg-ngpr) k1) f)
    (sp-limit b2 (- (tg-nfpr) k2) f)
    (bs-union b1 b2)))

;;; ------------------------------------------------------- hints / reloads / store
(defun sp-sethint (u r)
  "OR register-mask R into hint.m of every temp's phi-class rep in U (spill.c)."
  (do-bset (tid u +tmp0+)
    (let ((pc (phicls tid (fn-tmp *sp-fn*))))
      (setf (tmp-hint-m (sp-tmp pc)) (logior (tmp-hint-m (sp-tmp pc)) r)))))

(defun sp-reloads (u v)
  "Emit a load for each temp in U not in V (reload from its slot)."
  (do-bset (tid u +tmp0+)
    (unless (bs-has v tid)
      (emit :load (tmp-cls (sp-tmp tid)) (tid-ref tid *sp-fn*) (sp-slot tid) nil))))

(defun sp-store (r s)
  "Emit a store of temp R to slot S (spill.c store; no-op if S=-1)."
  (when (/= s -1)
    (emit (ecase (tmp-cls (sp-tmp (ref-tid r)))
            (:w :storew) ((:l :o :i) :storel) (:s :stores) (:d :stored) (:v :storev))   ; :v: qbcl #41
          :w nil r (make-slot-ref s))))

(defun sp-regcpy (i) (and (eq (ins-op i) :copy) (reg-p (ins-arg0 i))))

;;; ----------------------------------------------------------------- merge / dopm
(defun sp-merge (u bu v bv)
  "spill.c merge: at a forward edge, either union V into U (if BU is at least as
loopy as BV) or bring only V's still-unspilled temps."
  (if (<= (blk-loop bu) (blk-loop bv))
      (bs-union u v)
      (do-bset (tid v)
        (when (= (tmp-slot (sp-tmp tid)) -1)
          (bs-set u tid)))))

(defun sp-dopm (vec k v)
  "Handle a run of consecutive register-copies ending at VEC[K] as one unit
(spill.c dopm).  Returns the index of the first copy in the run."
  (let ((u (bs-make (fn-ntmp *sp-fn*))) (i k) (r 0))
    ;; scan the run backward, storing spilled copy results, marking sources live
    (loop
      (let* ((ins (aref vec i)) (to (ins-to ins)) (tid (ref-tid to)))
        (when (and tid (bs-has v tid))
          (bs-clr v tid)
          (sp-store to (tmp-slot (sp-tmp tid))))
        (bs-set v (ref-tid (ins-arg0 ins))))
      (if (and (> i 0) (sp-regcpy (aref vec (1- i)))) (decf i) (return)))
    (bs-copy u v)
    (if (and (> i 0) (eq (ins-op (aref vec (1- i))) :call))
        (let ((mask (call-ref-val (ins-arg1 (aref vec (1- i))))))
          (dolist (rid (tg-retregs mask)) (bs-clr v rid))
          (if (tg-banks)
              (sp-limit-banks v (vector (bank-nrsave 0) (bank-nrsave 1) (bank-nrsave 2)) nil)
              (sp-limit2 v (aref (tg-nrsave) 0) (aref (tg-nrsave) 1) nil))
          (setf r (tg-rsave-mask))
          (dolist (rid (tg-argregs mask)) (bs-set v rid)))
        (progn (sp-limit2 v 0 0 nil) (setf r (bs-regmask v))))
    (sp-sethint v r)
    (sp-reloads u v)
    (loop for j from k downto i do (emiti (aref vec j)))   ; emit copies in order
    i))

;;; --------------------------------------------------------------------- spill
(defun spill (fn)
  "Spill code insertion (requires spill costs, rpo, liveness).  Rewrites blocks
in place and replaces in/out with register-resident sets (spill.c spill)."
  (let* ((*sp-fn* fn) (nt (fn-ntmp fn))
         (*sp-mask* (coerce (loop repeat (tg-nbanks) collect (bs-make nt)) 'vector)) (*sp-oslot* (fn-oslot fn))
         (*sp-locs* (fn-slot fn)) (*sp-slot4* 0) (*sp-slot8* 0) (*sp-fst* nil)
         (u (bs-make nt)) (v (bs-make nt)) (w (bs-make nt)))
    ;; class masks: reg gp/fp by id range, user temps by KBASE(cls)
    (dotimes (tid nt)
      (let ((k 0))
        (when (and (>= tid (tg-fpr0)) (< tid (+ (tg-fpr0) (tg-nfpr)))) (setf k 1))
        ;; not upstream: with banks, register ids no mask names stay in 0
        (when (and (tg-banks) (< tid +tmp0+) (logbitp tid (aref (tg-banks) 2))) (setf k 2))
        (when (>= tid +tmp0+) (setf k (cls-bank (tmp-cls (aref (fn-tmp fn) tid)))))
        (bs-set (aref *sp-mask* k) tid)))
    (loop for n from (1- (fn-nblk fn)) downto 0
          for b = (aref (fn-rpo fn) n) do
      ;; 1. registers live at the end of b -> v
      (let ((s1 (blk-s1 b)) (s2 (blk-s2 b)) (hd nil))
        (when (and s1 (<= (blk-id s1) (blk-id b))) (setf hd s1))
        (when (and s2 (<= (blk-id s2) (blk-id b)) (or (null hd) (>= (blk-id s2) (blk-id hd))))
          (setf hd s2))
        (cond
          (hd                             ; back-edge into a loop header
           (bs-zero v)
           (bs-set-regmask (blk-gen hd) (tg-rglob))                  ; don't spill regs
           (dotimes (k (tg-nbanks))
             (let ((count (bank-count k)))
               (bs-copy u (blk-out b)) (bs-inter u (aref *sp-mask* k))
               (bs-copy w u) (bs-inter u (blk-gen hd)) (bs-diff w (blk-gen hd))
               (if (< (bs-count u) count)
                   (let ((j (bs-count w)) (l (nth k (blk-nlive hd))))
                     (sp-limit w (- count (- l j)) nil)
                     (bs-union u w))
                   (sp-limit u count nil))
               (bs-union v u))))
          (s1                             ; forward edge(s)
           (bs-zero v)
           (live-on w b s1) (sp-merge v b w s1)
           (when s2 (live-on u b s2) (sp-merge v b u s2) (bs-inter w u))
           (sp-limit2 v 0 0 w))
          (t                              ; return / no successor
           (bs-copy v (blk-out b))
           (when (call-ref-p (blk-jmp-arg b))
             (dolist (rid (tg-retregs (call-ref-val (blk-jmp-arg b)))) (bs-set v rid))))))
      ;; jump argument (jnz/switch cond) must be in a register
      (let ((ja (blk-jmp-arg b)))
        (when (tmp-p ja)
          (let ((tid (tmp-id ja)))
            (assert (= (cls-base (tmp-cls (sp-tmp tid))) 0))
            (bs-set v tid)
            (sp-limit2 v 0 0 nil)
            (unless (bs-has v tid) (setf (blk-jmp-arg b) (sp-slot tid))))))
      ;; spill temps live-out but not register-resident
      (loop for tid from +tmp0+ below nt
            when (and (bs-has (blk-out b) tid) (not (bs-has v tid)))
            do (sp-slot tid))
      (bs-copy (blk-out b) v)
      ;; 2. process instructions backward
      (let ((*emitted* nil) (vec (coerce (blk-ins b) 'vector)) (lvarg (make-array 2)))
        (let ((k (length vec)))
          (loop while (> k 0) do
            (decf k)
            (let ((i (aref vec k)))
              (cond
                ((sp-regcpy i) (setf k (sp-dopm vec k v)))
                (t
                 (bs-zero w)
                 (let ((to (ins-to i)))
                   (when to
                     (let ((tid (ref-tid to)))
                       (if (bs-has v tid)
                           (bs-clr v tid)
                           (progn (assert (>= tid +tmp0+))
                                  (bs-set v tid) (bs-set w tid))))))
                 (let ((j (tg-memargs (ins-op i))))
                   (dolist (a (list (ins-arg0 i) (ins-arg1 i)))
                     (when (mem-ref-p a) (decf j)))
                   (loop for slot-k from 0 below 2
                         for a = (if (= slot-k 0) (ins-arg0 i) (ins-arg1 i)) do
                     (cond
                       ((mem-ref-p a)
                        (when (tmp-p (mem-ref-base a))
                          (bs-set v (tmp-id (mem-ref-base a))) (bs-set w (tmp-id (mem-ref-base a))))
                        (when (tmp-p (mem-ref-index a))
                          (bs-set v (tmp-id (mem-ref-index a))) (bs-set w (tmp-id (mem-ref-index a)))))
                       ((or (tmp-p a) (reg-p a))
                        (let ((tid (ref-tid a)))
                          (setf (aref lvarg slot-k) (bs-has v tid))
                          (bs-set v tid)
                          (when (<= (prog1 j (decf j)) 0) (bs-set w tid)))))))
                 ;; not upstream (qbcl #27 option (c)): a list op's values
                 ;; past two are read where they are at the op, so each must
                 ;; be in a register there, as an operand that takes no
                 ;; memory form
                 (dolist (a (ins-xargs i))
                   (when (or (tmp-p a) (reg-p a))
                     (bs-set v (ref-tid a)) (bs-set w (ref-tid a))))
                 ;; not upstream (qbcl #41, P7): the objects a live address
                 ;; points into stay in registers, first of all
                 (when (tg-banks)
                   (do-bset (tid v +tmp0+)
                     (dolist (base (tmp-bases (sp-tmp tid)))
                       (when (bs-has v (tmp-id base)) (bs-set w (tmp-id base))))))
                 (bs-copy u v)
                 (sp-limit2 v 0 0 w)
                 (dolist (a (ins-xargs i))
                   (when (or (tmp-p a) (reg-p a))
                     (assert (bs-has v (ref-tid a)))))
                 (loop for slot-k from 0 below 2
                       for a = (if (= slot-k 0) (ins-arg0 i) (ins-arg1 i)) do
                   (when (or (tmp-p a) (reg-p a))
                     (let ((tid (ref-tid a)))
                       (unless (bs-has v tid)
                         (unless (aref lvarg slot-k) (bs-clr u tid))
                         (let ((sl (sp-slot tid)))
                           (if (= slot-k 0) (setf (ins-arg0 i) sl) (setf (ins-arg1 i) sl)))))))
                 (sp-reloads u v)
                 (let ((to (ins-to i)))
                   (when to
                     (let ((tid (ref-tid to)))
                       (sp-store to (tmp-slot (sp-tmp tid)))
                       (when (>= tid +tmp0+) (bs-clr v tid)))))
                 (emiti i)
                 (let ((r (bs-regmask v))) (unless (zerop r) (sp-sethint v r))))))))
        ;; invariant: only rglob (+ params at start) remain in registers;
        ;; not upstream (qbcl #11, backend.lisp argholds-plan): also a held
        ;; home's register, live through the entry's range
        (if (eq b (fn-start fn))
            (assert (= (bs-regmask v) (logior (tg-rglob) (fn-reg fn))))
            (assert (= (logandc2 (bs-regmask v) (argholds-live-regs fn b)) (tg-rglob))))
        ;; phis: store if register-resident, else demote live phi to a slot
        (dolist (p (blk-phis b))
          (let ((tid (tmp-id (phi-to p))))
            (cond ((bs-has v tid) (bs-clr v tid) (sp-store (phi-to p) (tmp-slot (sp-tmp tid))))
                  ((bs-has (blk-in b) tid) (setf (phi-to p) (sp-slot tid))))))
        (bs-copy (blk-in b) v)
        (setf (blk-ins b) *emitted*)))
    ;; align locals to 16 bytes (NAlign==3)
    (incf *sp-slot8* (logand *sp-slot8* 3))
    (setf (fn-oslot fn) *sp-oslot*)     ; not upstream (target-banks)
    (incf (fn-slot fn) *sp-slot8*)))

;;; ------------------------------------------------------------ sink reloads
;;; Not upstream (qbcl #41, worklog 294).  A call clobbers every register in
;;; amd64_sbcl's Lisp convention, so the spiller evicts every temp live across
;;; it and reloads them all right after it -- also the ones used much later,
;;; or on one path only (OUTPUT-SYMBOL: six reloads after a call).  Run after
;;; spill, before rega: within a block, a reload (`%t = load` of %t's own
;;; spill slot) moves down to just before the first instruction that uses or
;;; defines %t, or to the block's end when none does.  A spill slot is written
;;; only at its temp's definitions, so nothing in between changes it; a
;;; shorter live range only frees registers.
(defun reload-p (i)
  (and (eq (ins-op i) :load) (slot-ref-p (ins-arg0 i)) (tmp-p (ins-to i))
       (eql (slot-ref-n (ins-arg0 i)) (tmp-slot (ins-to i)))))

(defun ins-touches-tmp-p (i tm)
  (flet ((in (a) (or (eq a tm)
                     (and (mem-ref-p a) (or (eq (mem-ref-base a) tm) (eq (mem-ref-index a) tm))))))
    (or (eq (ins-to i) tm) (in (ins-arg0 i)) (in (ins-arg1 i))
        (some (lambda (x) (eq x tm)) (ins-xargs i)))))

(defun sink-reloads (fn)
  (let ((moved 0))
    (dolist (b (fn-blocks fn) moved)
      (let ((ins (blk-ins b)))
        (when (some #'reload-p ins)
          ;; walk the reloads last to first, each sunk past what follows it
          (let ((vec (coerce ins 'list)))
            (loop for k from (1- (length vec)) downto 0
                  for i = (nth k vec)
                  when (reload-p i)
                    do (let* ((tm (ins-to i))
                              (rest (nthcdr (1+ k) vec))
                              (j (position-if (lambda (x) (ins-touches-tmp-p x tm)) rest))
                              (dest (or j (length rest))))
                         (when (plusp dest)
                           (setf vec (append (subseq vec 0 k)
                                             (subseq rest 0 dest)
                                             (list i)
                                             (nthcdr dest rest)))
                           (incf moved))))
            (setf (blk-ins b) vec)))))))
