;;;; gcm.lisp --- CFG simplification + global code motion (M2/C4).
;;;;
;;;; QBE runs, between GVN and the ABI pass:  gvn -> fillcfg -> simplcfg ->
;;;; filluse -> filldom -> gcm.  This file ports simplcfg (cfg.c) and gcm
;;;; (gcm.c).  Oracles: `qbe -dC` "> After CFG simplification:" for simplcfg,
;;;; `qbe -dG` "> After GCM:" for the whole chain.
;;;;
;;;; STAGE 2 (this slice): simplcfg only.  gcm lands in later stages.

(in-package #:qbe)

;;; ----------------------------------------------------------- simplcfg
;;; cfg.c simplcfg: lower single-pred phis to copies, thread jmp chains through
;;; single-pred targets, and drop a jnz whose two (empty) arms jump identically.

(defstruct (sjmp (:constructor make-sjmp (type arg s1 s2))) type arg s1 s2)

(defun blk-empty-p (b)
  "No phis and only nop/dbgloc instructions (cfg.c simplcfg `empty`)."
  (and (null (blk-phis b))
       (every (lambda (i) (member (ins-op i) '(:nop :dbgloc))) (blk-ins b))))

(defun sjmpeq (a b)
  (and (eq (sjmp-type a) (sjmp-type b)) (eq (sjmp-arg a) (sjmp-arg b))
       (eq (sjmp-s1 a) (sjmp-s1 b)) (eq (sjmp-s2 a) (sjmp-s2 b))))

(defun sjmpnophi (j)
  (and (or (null (sjmp-s1 j)) (null (blk-phis (sjmp-s1 j))))
       (or (null (sjmp-s2 j)) (null (blk-phis (sjmp-s2 j))))))

(defun ins-not-nop (list)
  "Copy LIST dropping nops (mirrors addins skipping Onop)."
  (remove-if (lambda (i) (eq (ins-op i) :nop)) list))

(defun simplcfg (fn)
  ;; 1. blocks with a single predecessor: lower each phi to a copy in the pred
  (dolist (b (fn-blocks fn))
    (when (= 1 (length (blk-preds b)))
      (let ((bb (first (blk-preds b))))
        (dolist (p (blk-phis b))
          (let ((cpy (make-ins :op :copy :cls (phi-cls p)
                                    :to (phi-to p)
                                    :arg0 (cdr (assoc bb (phi-args p) :test #'eq)))))
            (setf (blk-ins bb) (nconc (blk-ins bb) (list cpy)))))
        (setf (blk-phis b) nil))))
  ;; 2. snapshot each block's jump + emptiness, keyed by rpo id
  (let* ((n (fn-nblk fn))
         (jmp (make-array n))
         (empty (make-array n)))
    (dolist (b (fn-blocks fn))
      (setf (aref jmp (blk-id b))
            (make-sjmp (blk-jmp-type b) (blk-jmp-arg b) (blk-s1 b) (blk-s2 b))
            (aref empty (blk-id b)) (blk-empty-p b)))
    ;; 3. iterate to a fixpoint
    (loop with done = nil until done do
      (setf done t)
      (dolist (b (fn-blocks fn))
        (when (/= (blk-id b) -1)
          (let ((j (aref jmp (blk-id b))))
            (cond
              ;; thread a jmp through a single-pred target: inline it into b.
              ;; Not upstream (qbcl #11 S5): never a block that starts a
              ;; layout segment (a :boundary op, target-ops.lisp): its code
              ;; stays at its own place, after the previous segment's
              ((and (eq (sjmp-type j) :jmp) (sjmp-s1 j)
                    (= 1 (length (blk-preds (sjmp-s1 j))))
                    (not (blk-boundary-p (sjmp-s1 j))))
               (let* ((s1 (sjmp-s1 j)) (jj (aref jmp (blk-id s1))))
                 (setf (blk-ins b) (nconc (blk-ins b) (ins-not-nop (blk-ins s1))))
                 (setf (aref empty (blk-id b))
                       (and (aref empty (blk-id b)) (aref empty (blk-id s1))))
                 ;; redirect s1's successors' phi args from s1 to b
                 (dolist (bb (remove nil (list (sjmp-s1 jj) (sjmp-s2 jj))))
                   (dolist (p (blk-phis bb))
                     (let ((pair (assoc s1 (phi-args p) :test #'eq)))
                       (when pair (setf (car pair) b)))))
                 (setf (blk-id s1) -1)
                 (setf (aref jmp (blk-id b)) (copy-sjmp jj))
                 (setf done nil)))
              ;; both jnz arms empty and jump identically with no phis: bypass
              ((and (eq (sjmp-type j) :jnz)
                    (aref empty (blk-id (sjmp-s1 j)))
                    (aref empty (blk-id (sjmp-s2 j)))
                    (sjmpeq (aref jmp (blk-id (sjmp-s1 j)))
                            (aref jmp (blk-id (sjmp-s2 j))))
                    (sjmpnophi (aref jmp (blk-id (sjmp-s1 j)))))
               (setf (aref jmp (blk-id b)) (copy-sjmp (aref jmp (blk-id (sjmp-s1 j)))))
               (setf done nil)))))))
    ;; 4. write jumps back into the surviving blocks
    (dolist (b (fn-blocks fn))
      (when (/= (blk-id b) -1)
        (let ((j (aref jmp (blk-id b))))
          (setf (blk-jmp-type b) (sjmp-type j) (blk-jmp-arg b) (sjmp-arg j)
                (blk-s1 b) (sjmp-s1 j) (blk-s2 b) (sjmp-s2 j)))))
    ;; 5. prune dead blocks + rebuild cfg
    (fill-cfg fn)))

;;; -------------------------------------------------------------- gcm
;;; gcm.c global code motion.  STAGE 3: schedearly/schedlate/gcmmove + schedblk
;;; (intra-block dependency ordering).  `sink` is deferred to stage 4.

(defun isload-op (op)
  (member op '(:loadsb :loadub :loadsh :loaduh :loadsw :loaduw :load)))
(defun isalloc-op (op) (member op '(:alloc4 :alloc8 :alloc16)))
(defun arg-op-p (op) (member op '(:arg :argsb :argub :argsh :arguh :argc :arge :argv)))

(defun canelim (i fn)
  "gcm.c canelim: pinned ins removable when unused (load/alloc/int-div).
Not upstream: also a declared target op whose :effect is :reads-state or
:opaque (target-ops.lisp) -- pinned to keep its place, but harmless to drop; and
(qbcl #37 D22) a float instruction pinned because it can trap, as an int-div."
  (or (isload-op (ins-op i)) (isalloc-op (ins-op i)) (isdivwl i) (moving-bits-p i)
      (and (fptrap-ins-p i) (sbcl-float-env-p fn))
      (let ((d (target-op (ins-op i))))
        (and d (member (target-op-effect d) '(:reads-state :opaque))))))

(defun copy-ins (i)
  (make-ins :op (ins-op i) :cls (ins-cls i) :to (ins-to i)
                 :arg0 (ins-arg0 i) :arg1 (ins-arg1 i) :ctx (ins-ctx i)
                 :xargs (copy-list (ins-xargs i)) :saves (ins-saves i)))

;;; --- schedule early: place each value at its earliest legal (deepest) block

(defun schedearly (fn r)
  (if (not (tmp-p r))
      0                                 ; constants/regs available at start
      (let ((tm r))
        (if (/= (tmp-gcmbid tm) -1)
            (tmp-gcmbid tm)
            (let ((b (aref (fn-rpo fn) (tmp-bid tm))))
              (if (tmp-def tm)
                  (progn (setf (tmp-gcmbid tm) 0) ; mark visiting (break cycles)
                         (setf (tmp-gcmbid tm) (earlyins fn b (tmp-def tm))))
                  (setf (tmp-gcmbid tm) (tmp-bid tm))) ; phis do not move
              (tmp-gcmbid tm))))))

(defun earlyins (fn b i)
  (let ((b0 (schedearly fn (ins-arg0 i)))
        (b1 (schedearly fn (ins-arg1 i))))
    (when (< (blk-depth (aref (fn-rpo fn) b0)) (blk-depth (aref (fn-rpo fn) b1)))
      (setf b0 b1))
    (if (pinned-ins i fn) (blk-id b) b0)))

(defun earlyblk (fn bid)
  (let ((b (aref (fn-rpo fn) bid)))
    (dolist (p (blk-phis b))
      (dolist (pa (phi-args p)) (schedearly fn (cdr pa))))
    (dolist (i (blk-ins b))
      (when (pinned-ins i fn)
        (schedearly fn (ins-arg0 i)) (schedearly fn (ins-arg1 i))))
    (schedearly fn (blk-jmp-arg b))))

;;; --- schedule late: place each value at the LCA of its uses, then hoist out
;;;     of loops toward the earliest block along the way

(defun lcabid (fn b1 b2)
  (cond ((= b1 -1) b2) ((= b2 -1) b1)
        (t (blk-id (lca (aref (fn-rpo fn) b1) (aref (fn-rpo fn) b2))))))

(defun bestbid (fn earlybid latebid)
  (if (= latebid -1)
      -1
      (let* ((earlyb (aref (fn-rpo fn) earlybid))
             (bestb (aref (fn-rpo fn) latebid))
             (curb bestb))
        (loop until (eq curb earlyb) do
          (setf curb (blk-idom curb))
          (when (< (blk-loop curb) (blk-loop bestb)) (setf bestb curb)))
        (blk-id bestb))))

(defun latephi (fn p r)
  (if (null (phi-args p))
      -1
      (let ((latebid -1))
        (dolist (pa (phi-args p))
          (when (eq (cdr pa) r)
            (setf latebid (lcabid fn latebid (blk-id (car pa))))))
        latebid)))

(defun latejmp (b r)
  (declare (ignore r))
  (if (null (blk-jmp-arg b)) -1 (blk-id b)))

(defun lateins (fn b i r)
  (declare (ignore r))
  (let ((latebid (schedlate fn (ins-to i))))
    (cond ((not (pinned-ins i fn)) latebid)
          ((and (= latebid -1) (canelim i fn)) -1)
          (t (blk-id b)))))

(defun schedlate (fn r)
  (if (not (tmp-p r))
      -1
      (let ((tm r))
        (if (tmp-visit tm)
            (tmp-gcmbid tm)
            (progn
              (setf (tmp-visit tm) t)
              (let ((earlybid (tmp-gcmbid tm)))
                (if (= earlybid -1)
                    -1
                    (let ((latebid -1))
                      (setf (tmp-gcmbid tm) (tmp-bid tm))
                      (dolist (u (tmp-use tm))
                        (let* ((b (aref (fn-rpo fn) (use-rec-bid u)))
                               (ulb (ecase (use-rec-type u)
                                      (:phi (latephi fn (use-rec-payload u) r))
                                      (:ins (lateins fn b (use-rec-payload u) r))
                                      (:jmp (latejmp b r)))))
                          (setf latebid (lcabid fn latebid ulb))))
                      (when (and (tmp-def tm) (not (pinned-ins (tmp-def tm) fn)))
                        (setf (tmp-gcmbid tm) (bestbid fn earlybid latebid)))
                      (tmp-gcmbid tm)))))))))

(defun lateblk (fn bid)
  (let ((b (aref (fn-rpo fn) bid)))
    (setf (blk-phis b)
          (remove nil
                  (mapcar (lambda (p)
                            (if (= (schedlate fn (phi-to p)) -1)
                                (progn (setf (phi-args p) nil) nil) ; mark unused + drop
                                p))
                          (blk-phis b))))
    (dolist (i (blk-ins b))
      (when (pinned-ins i fn) (schedlate fn (ins-to i))))))

;;; --- move instructions to their chosen block (appended at the end), then
;;;     reorder each block into dependency (DFS) order.

(defun gcmmove (fn)
  (let ((vins '()))
    (dotimes (tid (fn-ntmp fn))
      (let ((tm (aref (fn-tmp fn) tid)))
        (when (and (tmp-def tm) (/= (tmp-bid tm) (tmp-gcmbid tm)))
          (let ((i (tmp-def tm)))
            (unless (and (pinned-ins i fn) (not (canelim i fn)))
              (when (/= (tmp-gcmbid tm) -1) (push (copy-ins i) vins))
              (setf (ins-op i) :nop (ins-cls i) :w (ins-to i) nil
                    (ins-arg0 i) nil (ins-arg1 i) nil))))))
    ;; addgcmins: append each moved copy to the end of its target block --
    ;; before a final `call lisp tail` (gcm-add-ins), not upstream
    (dolist (i (nreverse vins))
      (gcm-add-ins (aref (fn-rpo fn) (tmp-gcmbid (ins-to i))) i))))

(defun gcm-add-ins (b i)
  "Not upstream (qbcl #41): add I at the end of block B, as qbe's addgcmins
does, but before B's final `call lisp tail` and its arguments (amd64_sbcl):
the call must stay last, before the ret of its result.  gcmmove appended an
instruction moved late into such a block after the call (run230: a sign
digit's sar), so the block no longer ended in the call, sink's own check of
it then missed, and the dead inner sink copies it adds stayed after the call
-- the abi refused the function."
  (let ((pos (lisp-tail-group-start (blk-ins b))))
    (setf (blk-ins b)
          (if pos
              (let ((lst (blk-ins b)))
                (append (subseq lst 0 pos) (list i) (nthcdr pos lst)))
              (nconc (blk-ins b) (list i))))))

(defun igroup (vec idx)
  "Index range [i0,i1) of the instruction group at VEC[idx] (util.c igroup)."
  (let* ((n (length vec)) (op (ins-op (aref vec idx))))
    (cond
      ((eq op :blit0) (values idx (+ idx 2)))
      ((eq op :blit1) (values (1- idx) (1+ idx)))
      ((par-op-p op)
       (let ((lo idx) (hi idx))
         (loop while (and (> lo 0) (par-op-p (ins-op (aref vec (1- lo))))) do (decf lo))
         (loop while (and (< hi n) (par-op-p (ins-op (aref vec hi)))) do (incf hi))
         (values lo hi)))
      ;; not upstream (qbcl #27 option (c)): a run of `xarg`s and the list
      ;; op after it stay together, as args and their call do
      ((or (eq op :xarg) (and (target-op-list-args-p op) (> idx 0)
                              (eq (ins-op (aref vec (1- idx))) :xarg)))
       (let ((lo idx) (hi idx))
         (loop while (and (> lo 0) (eq (ins-op (aref vec (1- lo))) :xarg)) do (decf lo))
         (loop while (and (< hi n) (eq (ins-op (aref vec hi)) :xarg)) do (incf hi))
         (values lo (min n (1+ hi)))))
      ((or (eq op :call) (arg-op-p op))
       (let ((lo idx) (hi idx))
         (loop while (and (> lo 0) (arg-op-p (ins-op (aref vec (1- lo))))) do (decf lo))
         (loop while (and (< hi n) (not (eq (ins-op (aref vec hi)) :call))) do (incf hi))
         (values lo (1+ hi))))
      (t (values idx (1+ idx))))))

(defun schedins (fn b vec idx idxmap emit)
  (multiple-value-bind (i0 i1) (igroup vec idx)
    ;; schedule the in-block defs of this group's args first (DFS)
    (loop for k from i0 below i1 for i = (aref vec k) do
      (dotimes (n 2)
        (let ((a (ins-arg i n)))
          (when (tmp-p a)
            (let ((tm a))
              (when (and (= (tmp-bid tm) (blk-id b)) (tmp-def tm))
                (let ((j (gethash (tmp-def tm) idxmap)))
                  (when j (schedins fn b vec j idxmap emit)))))))))
    ;; emit the group (copy + nop original, so re-visits are skipped)
    (loop for k from i0 below i1 for i = (aref vec k) do
      (unless (eq (ins-op i) :nop)
        (funcall emit (copy-ins i))
        (setf (ins-op i) :nop (ins-to i) nil (ins-arg0 i) nil (ins-arg1 i) nil)))
    i1))

(defun schedblk (fn)
  (dolist (b (fn-blocks fn))
    (let* ((vec (coerce (blk-ins b) 'vector))
           (idxmap (make-hash-table :test 'eq))
           (out '()))
      (dotimes (k (length vec)) (setf (gethash (aref vec k) idxmap) k))
      (loop with idx = 0 while (< idx (length vec)) do
        (setf idx (schedins fn b vec idx idxmap (lambda (i) (push i out)))))
      (setf (blk-ins b) (nreverse out)))))

;;; --- sink: duplicate trivial ops to their point of use to cut register
;;;     pressure (gcm.c cheap/sinkref/sink).  A value kept in an early block by
;;;     another use is copied (as a fresh "snk" temp) into a block that uses it
;;;     via a load/store address or a jump arg.

(defun isstore-op (op)
  (member op '(:storeb :storeh :storew :storel :stores :stored :storev)))   ; :storev: qbcl #41

(defun cheap (i)
  "gcm.c cheap: an integer-result arithmetic op or comparison."
  (and (= 0 (cls-base (ins-cls i)))
       (or (member (ins-op i) '(:neg :add :sub :mul :and :or :xor :sar :shr :shl))
           (int-cmp-p (ins-op i)) (flt-cmp-p (ins-op i)))))

(defvar *sink-emit* nil "Accumulated sunk copies, in qbe emit-buffer order.")

(defun sinkref (fn b r)
  "gcm.c sinkref: if R is a cheap value defined outside B, return a fresh snk
   copy placed in B (emitting it), else R.  The recursive rewrites of the copy's
   own args are DISCARDED (qbe emits by value), so inner sinks become dead
   copies -- replicated faithfully."
  (if (not (tmp-p r))
      r
      (let ((tm r))
        (if (or (null (tmp-def tm)) (= (tmp-bid tm) (blk-id b))
                (pinned-ins (tmp-def tm) fn) (not (cheap (tmp-def tm))))
            r
            (let ((nr (newtmp "snk" (tmp-cls tm) fn))
                  (copy (copy-ins (tmp-def tm))))
              (setf (tmp-gcmbid nr) (blk-id b) (ins-to copy) nr)
              (push copy *sink-emit*)
              (sinkref fn b (ins-arg0 copy))   ; rewrite discarded, emits inner
              (sinkref fn b (ins-arg1 copy))
              nr)))))

(defun sink (fn)
  (let ((*sink-emit* '()))
    (dolist (b (fn-blocks fn))
      (dolist (i (blk-ins b))
        (cond ((isload-op (ins-op i)) (setf (ins-arg0 i) (sinkref fn b (ins-arg0 i))))
              ((isstore-op (ins-op i)) (setf (ins-arg1 i) (sinkref fn b (ins-arg1 i))))))
      (setf (blk-jmp-arg b) (sinkref fn b (blk-jmp-arg b))))
    ;; addgcmins: distribute the emitted copies to their target blocks, in the
    ;; same order qbe's addgcmins walks its emit buffer (= push order here)
    ;; not after a `call lisp tail`: it must stay last, before the ret of its
    ;; result (amd64_sbcl abi).  A dead inner sink copy landed there and the
    ;; abi refused the function (qbcl P3, one fell-back component)
    (dolist (i *sink-emit*)
      (gcm-add-ins (aref (fn-rpo fn) (tmp-gcmbid (ins-to i))) i))))

(defun lisp-tail-group-start (ins)
  "If the instruction list INS ends in `call ... lisp tail` (amd64_sbcl), the
index where its argument instructions start, else NIL."
  (let ((last (car (last ins))))
    (when (and last (eq (ins-op last) :call) (member (ins-arg1 last) '(:lisp-tail :lisp-fixed-tail)))
      (let ((k (1- (length ins))))
        (loop while (and (> k 0) (arg-op-p (ins-op (nth (1- k) ins)))) do (decf k))
        k))))

(defun gcm (fn)
  "Global code motion (gcm.c).  Requires fill-cfg, fill-use, fill-dom."
  (fill-depth fn)
  (fill-loop fn)
  (dotimes (tid (fn-ntmp fn))
    (let ((tm (aref (fn-tmp fn) tid)))
      (setf (tmp-visit tm) nil (tmp-gcmbid tm) -1)))
  (dotimes (bid (fn-nblk fn)) (earlyblk fn bid))
  (dotimes (bid (fn-nblk fn)) (lateblk fn bid))
  (gcmmove fn)
  (fill-use fn)
  (sink fn)
  (fill-use fn)
  (schedblk fn))

;;; ------------------------------------------------------- phi-const threading
;;; Not upstream (qbcl #41, worklog 285).  A block whose whole body is one phi
;;; of constants and a `jnz` on it -- what a type test yielding 0/1 into a
;;; conditional branch becomes (`@y: %c = 1; @n: %c = 0; @j: jnz %c, @T, @F`)
;;; -- is threaded: a predecessor that jumps in with a constant jumps straight
;;; to @T or @F.  Left alone, ifconvert made the diamond a sel, and the code
;;; was cmp; mov 0; mov 1; cmovne; cmp; je.  Needs fill-cfg and fill-use; the
;;; caller runs fill-cfg after (the block may become unreachable).
(defun thread-phi-const-jnz (fn)
  (let ((changed nil))
    (dolist (b (fn-blocks fn) changed)
      (let ((p (first (blk-phis b))))
        (when (and p (null (rest (blk-phis b)))
                   (eq (blk-jmp-type b) :jnz)
                   (eq (blk-jmp-arg b) (phi-to p))
                   (tmp-p (phi-to p)) (= 1 (tmp-nuse (phi-to p)))
                   (blk-s1 b) (blk-s2 b) (not (eq (blk-s1 b) (blk-s2 b)))
                   (not (eq (blk-s1 b) b)) (not (eq (blk-s2 b) b))
                   (every (lambda (i) (member (ins-op i) '(:nop :dbgloc))) (blk-ins b)))
          (dolist (pr (copy-list (blk-preds b)))
            (let ((v (cdr (assoc pr (phi-args p) :test #'eq))))
              (when (and v (con-p v) (eq (con-kind v) :bits) (null (con-flt v))
                         ;; an unconditional jump in (a jnz pred would need
                         ;; both its edges looked at; not worth it here)
                         (eq (blk-jmp-type pr) :jmp) (eq (blk-s1 pr) b))
                (let ((tgt (if (zerop (con-value v)) (blk-s2 b) (blk-s1 b))))
                  ;; the target's phis take for PR what they took for B
                  (dolist (q (blk-phis tgt))
                    (let ((from-b (assoc b (phi-args q) :test #'eq)))
                      (setf (phi-args q) (append (phi-args q) (list (cons pr (cdr from-b)))))))
                  (setf (blk-s1 pr) tgt)
                  (setf (phi-args p) (remove pr (phi-args p) :key #'car))
                  (setf (blk-preds b) (remove pr (blk-preds b)))
                  (push pr (blk-preds tgt))
                  (setf changed t)))))
          ;; every way in threaded: B is dead; its successors' phis forget it
          (when (null (blk-preds b))
            (dolist (sx (list (blk-s1 b) (blk-s2 b)))
              (dolist (q (blk-phis sx))
                (setf (phi-args q) (remove b (phi-args q) :key #'car))))
            (setf (blk-s1 b) nil (blk-s2 b) nil (blk-jmp-type b) :hlt (blk-jmp-arg b) nil)))))))

;;; ------------------------------------------------- redundant frame stores
;;; Not upstream (qbcl #41, worklog 285).  qbcl's translator writes an
;;; argument to its frame slot up to three times on entry (the stack TN's
;;; home, the debug home, the debug home again at the next block), the same
;;; value each time.  Within a block, a `storel V, A` where A is a frame
;;; address (an add of a constant to a frame-pointer read, *FRAME-POINTER-OPS*)
;;; that already holds V is dropped.  What a slot holds is forgotten at a
;;; call, at any instruction with a context mark (a trap or a debug point:
;;; the debugger may change a frame there), at any other store, and at any
;;; declared target op that writes state.  Run after simplcfg (it merges a
;;; block into its single-predecessor jmp source) and fill-use.
(defvar *frame-pointer-ops* '(:rgetfp)
  "Ops whose result is this function's frame pointer (per target).")
(defvar *frame-transparent-ops* '()
  "Declared target ops that change no frame slot though they write state or
carry a context mark (a client's markers, e.g. qbcl's dbgready): what a slot
holds is kept across them.")

(defun drop-redundant-frame-stores (fn)
  (labels ((root (r)
             ;; follow copies to the value's first name
             (loop while (and (tmp-p r) (tmp-def r) (eq (ins-op (tmp-def r)) :copy))
                   do (setf r (ins-arg0 (tmp-def r))))
             r)
           (slot (a)
             ;; A = add FP, c  =>  c ; else NIL
             (let ((d (and (tmp-p a) (tmp-def a))))
               (when (and d (eq (ins-op d) :add) (eq (ins-cls d) :l))
                 (let ((x (ins-arg0 d)) (c (ins-arg1 d)))
                   (when (and (con-p x) (tmp-p c)) (rotatef x c))
                   (when (and (tmp-p x) (tmp-def x)
                              (member (ins-op (tmp-def x)) *frame-pointer-ops*)
                              (con-p c) (eq (con-kind c) :bits) (null (con-flt c)))
                     (con-value c)))))))
    (let ((dropped 0))
      (dolist (b (fn-blocks fn) dropped)
        (let ((known '()))              ; alist offset -> value root
          (setf (blk-ins b)
                (delete-if
                 (lambda (i)
                   (let ((op (ins-op i)))
                     (cond
                       ((eq op :storel)
                        (let ((off (slot (ins-arg1 i))) (v (root (ins-arg0 i))))
                          (cond ((null off) (setf known '()) nil)
                                ((and (assoc off known) (eq (cdr (assoc off known)) v)
                                      (null (ins-ctx i)))
                                 (incf dropped) t)
                                (t (setf known (acons off v (remove off known :key #'car)))
                                   nil))))
                       ((member op *frame-transparent-ops*) nil)
                       ((or (isstore-op op) (eq op :call) (ins-ctx i)
                            (let ((d (target-op op)))
                              (and d (not (member (target-op-effect d) '(:pure :reads-state))))))
                        (setf known '()) nil)
                       (t nil))))
                 (blk-ins b))))))))

;;; ------------------------------------------------- repeated-condition threading
;;; Not upstream (qbcl #41, worklog 285).  After thread-phi-const-jnz (or
;;; gvn, which may turn a phi of 1/0 over a diamond into the condition
;;; itself) a block J made only of `jnz %c` is often reached from an earlier
;;; `jnz %c` through empty blocks: on that path %c is known, so the block
;;; that jumps into J jumps straight to J's target.  Left alone, %c was set
;;; into a register (setcc; movzx) in the first block and tested again in J.
(defun thread-repeated-jnz (fn)
  (let ((changed nil))
    (labels ((known (p c)
               ;; walk back from P through empty single-predecessor jmp blocks;
               ;; :true / :false when the edge out of a `jnz C` decides C
               (loop repeat 16
                     for prev = (first (blk-preds p))
                     do (cond ((or (null prev) (/= 1 (length (blk-preds p)))) (return nil))
                              ((and (eq (blk-jmp-type prev) :jnz) (eq (blk-jmp-arg prev) c)
                                    (not (eq (blk-s1 prev) (blk-s2 prev))))
                               (return (if (eq (blk-s1 prev) p) :true :false)))
                              ((and (= 1 (length (blk-preds p))) (blk-empty-p p)
                                    (eq (blk-jmp-type prev) :jmp))
                               (setf p prev))
                              (t (return nil)))
                     finally (return nil))))
      (dolist (j (fn-blocks fn) changed)
        (when (and (eq (blk-jmp-type j) :jnz) (tmp-p (blk-jmp-arg j))
                   (null (blk-phis j))
                   (every (lambda (i) (member (ins-op i) '(:nop :dbgloc))) (blk-ins j))
                   (blk-s1 j) (blk-s2 j) (not (eq (blk-s1 j) (blk-s2 j)))
                   (not (eq (blk-s1 j) j)) (not (eq (blk-s2 j) j)))
          (dolist (pr (copy-list (blk-preds j)))
            (when (and (eq (blk-jmp-type pr) :jmp) (eq (blk-s1 pr) j)
                       (or (= 1 (length (blk-preds pr))) (blk-empty-p pr)))
              (let ((k (if (and (blk-empty-p pr) (= 1 (length (blk-preds pr))))
                           (known pr (blk-jmp-arg j))
                           nil)))
                (when k
                  (let ((tgt (if (eq k :true) (blk-s1 j) (blk-s2 j))))
                    (dolist (q (blk-phis tgt))
                      (let ((from-j (assoc j (phi-args q) :test #'eq)))
                        (setf (phi-args q) (append (phi-args q) (list (cons pr (cdr from-j)))))))
                    (setf (blk-s1 pr) tgt)
                    (setf (blk-preds j) (remove pr (blk-preds j)))
                    (push pr (blk-preds tgt))
                    (setf changed t))))))
          (when (null (blk-preds j))
            (dolist (sx (list (blk-s1 j) (blk-s2 j)))
              (dolist (q (blk-phis sx))
                (setf (phi-args q) (remove j (phi-args q) :key #'car))))
            (setf (blk-s1 j) nil (blk-s2 j) nil (blk-jmp-type j) :hlt (blk-jmp-arg j) nil)))))))
