;;;; rega.lisp --- M4 register allocation (rega.c), post-spill.
;;;;
;;;; Linear-scan-ish allocator over the spilled IR: assigns each temporary a
;;;; machine register (or leaves it in its spill slot), threading hints along
;;;; phi classes, and repairs phi/edge disagreements with parallel-move blocks.
;;;; Registers already live in the id space (materialize-regs); a temp id t with
;;;; t<Tmp0 IS its own register (hint.r=t).
;;;;
;;;; Oracle: `qbe -dR` "> After register allocation:" printfn dump (+ the
;;;; "Register mappings" beg/end dump and move/block stats).

(in-package #:qbe)

;;; RMap (rega.c): t/r parallel arrays (temp<->reg), w wait-list, b membership.
(defstruct (rmap (:constructor %make-rmap))
  (tt (make-array +tmp0+ :initial-element 0) :type simple-vector)
  (rr (make-array +tmp0+ :initial-element 0) :type simple-vector)
  (ww (make-array +tmp0+ :initial-element 0) :type simple-vector)
  (b (bs-make 0) :type simple-bit-vector) (n 0 :type (integer 0 1000)))
(defun make-rmap (nt) (%make-rmap :b (bs-make nt)))

(defun rmap-copy (ma mb)              ; rcopy: ma := mb
  (replace (rmap-tt ma) (rmap-tt mb))
  (replace (rmap-rr ma) (rmap-rr mb))
  (replace (rmap-ww ma) (rmap-ww mb))
  (bs-copy (rmap-b ma) (rmap-b mb))
  (setf (rmap-n ma) (rmap-n mb)))

;;; rega-local statics (rega.c file scope), bound per rega() call.
(defvar *ra-fn*)
(defvar *ra-tmp*)
(defvar *ra-regu*)      ; registers used (bits)
(defvar *ra-loop*)      ; current loop level
(defvar *ra-pm*)        ; parallel-move vector of (src dst cls)
(defvar *ra-npm*)
(defvar *ra-stmov*)
(defvar *ra-stblk*)

(declaim (inline ra-tmp))
(defun ra-tmp (t*) (svref *ra-tmp* t*))

;;; ---------------------------------------------------------------- hints
(defun ra-hint (t*) (tmp-hint-r (ra-tmp (phicls t* *ra-tmp*))))
(defun (setf ra-hint) (v t*) (setf (tmp-hint-r (ra-tmp (phicls t* *ra-tmp*))) v))

(defun ra-sethint (t* r)
  (let ((p (ra-tmp (phicls t* *ra-tmp*))))
    (when (or (= (tmp-hint-r p) -1) (> (tmp-hint-w p) *ra-loop*))
      (setf (tmp-hint-r p) r (tmp-hint-w p) *ra-loop* (tmp-visit (ra-tmp t*)) -1))))

;;; --------------------------------------------------------- RMap operations
(defun ra-rfind (m t*)
  (declare (fixnum t*))
  (let ((tt (rmap-tt m)))
    (dotimes (i (rmap-n m) -1)
      (when (eql (svref tt i) t*) (return (svref (rmap-rr m) i))))))

(defun ra-rref (m t*)
  (let ((r (ra-rfind m t*)))
    (if (= r -1)
        (let ((s (tmp-slot (ra-tmp t*))))
          (assert (/= s -1) () "should have spilled")
          (make-slot-ref s))
        (tid-ref r *ra-fn*))))

(defun ra-radd (m t* r)
  (assert (or (>= t* +tmp0+) (= t* r)))
  (assert (or (and (<= (tg-gpr0) r) (< r (+ (tg-gpr0) (tg-ngpr))))
              (and (<= (tg-fpr0) r) (< r (+ (tg-fpr0) (tg-nfpr))))))
  (assert (not (bs-has (rmap-b m) t*)))
  (assert (not (bs-has (rmap-b m) r)))
  (bs-set (rmap-b m) t*) (bs-set (rmap-b m) r)
  (setf (aref (rmap-tt m) (rmap-n m)) t* (aref (rmap-rr m) (rmap-n m)) r)
  (incf (rmap-n m))
  (setf *ra-regu* (logior *ra-regu* (ash 1 r)))
  (tid-ref r *ra-fn*))

(defun ra-ralloctry (m t* try)
  (cond
    ((< t* +tmp0+) (assert (bs-has (rmap-b m) t*)) (tid-ref t* *ra-fn*))
    ((bs-has (rmap-b m) t*) (tid-ref (ra-rfind m t*) *ra-fn*))
    (t
     (let ((r (tmp-visit (ra-tmp t*))))
       (when (or (= r -1) (bs-has (rmap-b m) r)) (setf r (ra-hint t*)))
       ;; not upstream (qbcl #41, P7): a hint from the other bank is none
       (when (and (/= r -1) (tg-banks) (/= (reg-bank r) (tid-bank t* *ra-fn*))) (setf r -1))
       (when (or (= r -1) (bs-has (rmap-b m) r))
         (when try (return-from ra-ralloctry nil))
         (let* ((regs (logior (tmp-hint-m (ra-tmp (phicls t* *ra-tmp*)))
                              (bs-regmask (rmap-b m))))
                (r0 (if (= (cls-base (tmp-cls (ra-tmp t*))) 0) (tg-gpr0) (tg-fpr0)))
                (r1 (+ r0 (if (= (cls-base (tmp-cls (ra-tmp t*))) 0) (tg-ngpr) (tg-nfpr)))))
           (when (tg-banks)             ; not upstream: only this bank's
             (let ((mask (aref (tg-banks) (tid-bank t* *ra-fn*))))
               (setf r (or (loop for rr from r0 below r1
                                 when (and (logbitp rr mask) (not (logbitp rr regs))) return rr)
                           (loop for rr from r0 below r1
                                 when (and (logbitp rr mask) (not (bs-has (rmap-b m) rr))) return rr)
                           (error "no more regs")))))
           (unless (tg-banks) (setf r
                 (or (loop for rr from r0 below r1
                           when (not (logbitp rr regs)) return rr)
                     (loop for rr from r0 below r1
                           when (not (bs-has (rmap-b m) rr)) return rr)
                     (error "no more regs"))))))
       ;; Found:
       (ra-radd m t* r)
       (ra-sethint t* r)
       (setf (tmp-visit (ra-tmp t*)) r)
       (let ((h (ra-hint t*)))
         (when (and (/= h -1) (/= h r)
                    ;; not upstream (qbcl #41, P7): not one of the other bank
                    (or (not (tg-banks)) (= (reg-bank h) (tid-bank t* *ra-fn*))))
           (setf (aref (rmap-ww m) h) t*)))
       (tid-ref r *ra-fn*)))))

(defun ra-ralloc (m t*) (ra-ralloctry m t* nil))

(defun ra-rfree (m t*)
  "Remove t*'s mapping; return its register (or -1 if unmapped)."
  (assert (or (>= t* +tmp0+) (not (logbitp t* (tg-rglob)))))
  (if (not (bs-has (rmap-b m) t*))
      -1
      (let ((i 0))
        (loop until (= (aref (rmap-tt m) i) t*) do (assert (< (1+ i) (rmap-n m))) (incf i))
        (let ((r (aref (rmap-rr m) i)))
          (bs-clr (rmap-b m) t*) (bs-clr (rmap-b m) r)
          (decf (rmap-n m))
          (loop for j from i below (rmap-n m)
                do (setf (aref (rmap-tt m) j) (aref (rmap-tt m) (1+ j))
                         (aref (rmap-rr m) j) (aref (rmap-rr m) (1+ j))))
          (assert (or (>= t* +tmp0+) (= t* r)))
          r))))

(defun ra-mdump-map (m)
  "One `(name, R<reg>)` line body for user temps mapped in M (mdump)."
  (with-output-to-string (s)
    (dotimes (i (rmap-n m))
      (when (>= (aref (rmap-tt m) i) +tmp0+)
        (format s " (~a, R~d)" (tmp-name (ra-tmp (aref (rmap-tt m) i))) (aref (rmap-rr m) i))))))

;;; ------------------------------------------------------------ parallel moves
(defstruct pmove src dst cls)

(defun ra-pmadd (src dst k)
  (when (>= *ra-npm* (length *ra-pm*))
    (setf *ra-pm* (adjust-array *ra-pm* (* 2 (length *ra-pm*)))))
  (setf (aref *ra-pm* *ra-npm*) (make-pmove :src src :dst dst :cls k))
  (incf *ra-npm*))

(defun ref= (a b)
  "req: value equality of refs (slot-refs compare by slot number, not identity)."
  (cond ((and (null a) (null b)) t)
        ((and (reg-p a) (reg-p b)) (= (reg-id a) (reg-id b)))
        ((and (slot-ref-p a) (slot-ref-p b)) (= (slot-ref-n a) (slot-ref-n b)))
        (t (eq a b))))

(defun ra-pmrec (status i kbox)
  "pmgen recursion (rega.c pmrec): emit copies/swaps to realise the moves."
  (let ((pm (aref *ra-pm* i)))
    (if (ref= (pmove-src pm) (pmove-dst pm))
        (progn (setf (aref status i) :moved) -1)
        (progn
          (setf (aref kbox 0) (clsmerge2 (aref kbox 0) (pmove-cls pm)))
          (let ((j (or (loop for jj below *ra-npm*
                             when (ref= (pmove-dst (aref *ra-pm* jj)) (pmove-src pm)) return jj)
                       *ra-npm*)))
            (let ((st (if (= j *ra-npm*) :moved (aref status j)))
                  (c -1))
              (ecase st
                (:moving
                 (setf c j)
                 (emit :swap (aref kbox 0) nil (pmove-src pm) (pmove-dst pm)))
                (:tomove
                 (setf (aref status i) :moving)
                 (setf c (ra-pmrec status j kbox))
                 (cond
                   ((= c i) (setf c -1))
                   ((/= c -1)
                    (emit :swap (aref kbox 0) nil (pmove-src pm) (pmove-dst pm)))
                   (t (emit :copy (pmove-cls pm) (pmove-dst pm) (pmove-src pm) nil))))
                (:moved
                 (setf c -1)
                 (emit :copy (pmove-cls pm) (pmove-dst pm) (pmove-src pm) nil)))
              (setf (aref status i) :moved)
              c))))))

(defun clsmerge2 (a b)
  "*k |= pm.cls with Kw|Kl==Kl, Ks|Kd==Kd (rega.c pmrec asserts same KBASE)."
  (let ((rank (lambda (k) (ecase k (:w 0) (:l 1) (:i 1.4) (:o 1.5) (:s 2) (:d 3) (:v 4)))))   ; :v: qbcl #41
    (if (> (funcall rank b) (funcall rank a)) b a)))

(defun ra-pmgen ()
  (let ((status (make-array *ra-npm* :initial-element :tomove)))
    (dotimes (i *ra-npm*)
      (when (eq (aref status i) :tomove)
        (ra-pmrec status i (vector (pmove-cls (aref *ra-pm* i))))))))

;;; --------------------------------------------------------------- move / dopm
(defun ra-move (r to m)
  (let ((r1 (if (null to) -1 (ra-rfree m (ref-tid to)))))
    (when (bs-has (rmap-b m) r)
      (assert (/= r1 r))
      (let ((n 0))
        (loop until (= (aref (rmap-rr m) n) r) do (assert (< (1+ n) (rmap-n m))) (incf n))
        (let ((tt (aref (rmap-tt m) n)))
          (ra-rfree m tt) (bs-set (rmap-b m) r) (ra-ralloc m tt) (bs-clr (rmap-b m) r))))
    (let ((tt (if (null to) r (ref-tid to))))
      (ra-radd m tt r))))

(defun ra-regcpy (i) (and (eq (ins-op i) :copy) (reg-p (ins-arg0 i))))

(defun ra-dopm (vec k m)
  "Handle a run of register-copies ending at VEC[K] via parallel moves; returns
the run's first index (rega.c dopm)."
  (let ((m0 (%make-rmap)) (i k))
    (replace (rmap-tt m0) (rmap-tt m))
    (replace (rmap-rr m0) (rmap-rr m))
    (setf (rmap-n m0) (rmap-n m))     ; m0.b unused (rega.c neuters m0.b->t)
    (loop
      (ra-move (ref-tid (ins-arg0 (aref vec i))) (ins-to (aref vec i)) m)
      (if (and (> i 0) (ra-regcpy (aref vec (1- i)))) (decf i) (return)))
    (when (and (> i 0) (eq (ins-op (aref vec (1- i))) :call))
      (let ((def (logior (reduce (lambda (a rid) (logior a (ash 1 rid)))
                                 (tg-retregs (call-ref-val (ins-arg1 (aref vec (1- i)))))
                                 :initial-value 0)
                         (tg-rglob))))
        (loop for rid across (tg-rsave)
              when (not (logbitp rid def)) do (ra-move rid nil m))))
    (setf *ra-npm* 0)
    (dotimes (n (rmap-n m))
      (let* ((tt (aref (rmap-tt m) n)) (s (tmp-slot (ra-tmp tt))) (r1 (aref (rmap-rr m) n))
             (r (ra-rfind m0 tt)))
        (cond ((/= r -1) (ra-pmadd (tid-ref r1 *ra-fn*) (tid-ref r *ra-fn*) (tmp-cls (ra-tmp tt))))
              ((/= s -1) (ra-pmadd (tid-ref r1 *ra-fn*) (make-slot-ref s) (tmp-cls (ra-tmp tt)))))))
    (loop for ip from i to k do
      (let ((ins (aref vec ip)))
        (when (ins-to ins) (ra-rfree m (ref-tid (ins-to ins))))
        (let ((r (ref-tid (ins-arg0 ins))))
          (when (= (ra-rfind m r) -1) (ra-radd m r r)))))
    (ra-pmgen)
    i))


;;; ---------------------------------------------------- operand alloc ordering
(defun ra-prio1 (val) (/= (ra-hint val) -1))   ; prio1: hinted operands first

(defun ra-insert-operand (rs entry)
  "rega.c insert(): append ENTRY, then bubble it left while it is hinted."
  (let ((p (fill-pointer rs)))
    (vector-push-extend entry rs)
    (loop for k downfrom p above 0
          while (ra-prio1 (first entry))
          do (rotatef (aref rs k) (aref rs (1- k))))
    rs))

(defun ra-set-operand (e newref)
  (destructuring-bind (val kind obj) e
    (declare (ignore val))
    (ecase kind
      (:arg0 (setf (ins-arg0 obj) newref))
      (:arg1 (setf (ins-arg1 obj) newref))
      (:base (setf (mem-ref-base obj) newref))
      (:index (setf (mem-ref-index obj) newref))
      ;; qbcl #27 option (c): OBJ is (ins . position in its xargs)
      (:xarg (setf (nth (cdr obj) (ins-xargs (car obj))) newref)))))

(defun dbg-rega-note (orig cur kind)
  "Not upstream (qbcl #11 S3, dbglive.lisp step 3): if ORIG, the instruction
ra-doblk is at, is a debug point of KIND, record where each of its values is
there, CUR being the register map at that point: the value's spill slot if it
has one, else its register; a value in neither is left out.  At a start
point (dbglive.lisp), only the values of temps the IL defines once that have
a slot; the other recorded temps go to its skipped list with the reason."
  (when (and (fn-dbg *ra-fn*) (ins-ctx orig))
    (let ((p (gethash (dbg-key orig) (fn-dbg *ra-fn*))))
      (when (and p (eq (dbg-point-kind p) kind))
        (incf (dbg-point-nrega p))
        (if (dbg-point-start p)
            (let ((locs '()) (skipped '()))
              (dolist (tm (dbg-point-temps p))
                (let ((pair (assoc tm (dbg-point-pairs p))))
                  (cond ((eq (dbg-point-start p) :bad) (push (list tm :not-start) skipped))
                        ((null pair) (push (list tm :gone) skipped))
                        ((not (member tm (dbg-point-single p))) (push (list tm :versions) skipped))
                        ((= (tmp-slot (cdr pair)) -1) (push (list tm :no-slot) skipped))
                        (t (push (list tm (cdr pair) (make-slot-ref (tmp-slot (cdr pair)))) locs)))))
              (setf (dbg-point-locs p) (nreverse locs)
                    (dbg-point-skipped p) (nreverse skipped)))
            (setf (dbg-point-locs p)
                  (loop for (tm . r) in (dbg-point-pairs p)
                        for s = (tmp-slot r)
                        for loc = (if (/= s -1)
                                      (make-slot-ref s)
                                      (let ((reg (ra-rfind cur (tmp-id r))))
                                        (and (/= reg -1) (tid-ref reg *ra-fn*))))
                        when loc collect (list tm r loc))))))))

(defun ra-note-saves (i cur)
  "Not upstream (qbcl #41, decision 280): for a target op declared
:saves-live, record the registers holding values right after it (the map
CUR there), its result's temp aside, in (ins-saves I): its emitter and encoder
save and restore them around the op, which may clobber every register.  The
allocation is unchanged: the op still kills only its result for rega."
  (let ((d (target-op (ins-op i))))
    (when (and d (target-op-saves-live d))
      (let ((to (and (tmp-p (ins-to i)) (tmp-id (ins-to i)))) (regs '()))
        (dotimes (k (rmap-n cur))
          (let ((tt (aref (rmap-tt cur) k)) (r (aref (rmap-rr cur) k)))
            ;; a hard register in the map (tt = r < tmp0) counts too: its
            ;; value is live across the op as well
            (when (and (not (eql tt to)) (not (logbitp r (tg-rglob))))
              (pushnew r regs))))
        ;; test only: QBE_SAVES_DROP empties the set, so QBE_SAVES_TRASH
        ;; (amd64-ops.lisp) can be seen to bite
        (when (sb-ext:posix-getenv "QBE_SAVES_DROP") (setf regs '()))
        (setf (ins-saves i) (sort regs #'<))))))

(defun ra-note-slow-live (i cur)
  "Measurement only (qbcl #41 P6c, decision 3 (iii)'s estimate): with
QBE_SLOWLIVE_LOG set, for each SBCL allocation slow path (a target op whose
name has SLOW, or ALLOCFUNINST), one line: the function, the op, and how many
values other than its result are in registers right after it -- GPRs, XMM --
what a slow path that clobbers every register would have to save and restore
around itself.  Never changes the allocation."
  (let ((log (sb-ext:posix-getenv "QBE_SLOWLIVE_LOG"))
        (name (symbol-name (ins-op i))))
    (when (and log (or (search "SLOW" name) (search "ALLOCFUNINST" name)))
      (let ((to (and (tmp-p (ins-to i)) (tmp-id (ins-to i)))) (g 0) (x 0))
        (dotimes (k (rmap-n cur))
          (let ((tt (aref (rmap-tt cur) k)) (r (aref (rmap-rr cur) k)))
            (when (and (>= tt +tmp0+) (not (eql tt to)))
              (if (>= r +xmm0+) (incf x) (incf g)))))
        (ignore-errors
         (with-open-file (o log :direction :output :if-exists :append :if-does-not-exist :create)
           (format o "~a~c~(~a~)~c~d~c~d~%" (fn-name *ra-fn*) (tab-char) name (tab-char) g (tab-char) x)))))))

(defun ra-doblk (b cur)
  "Allocate registers within block B (rega.c doblk).  Returns the new blk-ins."
  (when (tmp-p (blk-jmp-arg b))
    (setf (blk-jmp-arg b) (ra-ralloc cur (tmp-id (blk-jmp-arg b)))))
  (let ((*emitted* nil) (vec (coerce (blk-ins b) 'vector)) (i1 nil))
    (setf i1 (length vec))
    (loop while (> i1 0) do
      (decf i1)
      (let* ((orig (aref vec i1))
             (i (make-ins :op (ins-op orig) :cls (ins-cls orig)
                               :to (ins-to orig) :arg0 (ins-arg0 orig) :arg1 (ins-arg1 orig)
                               :ctx (ins-ctx orig) :xargs (copy-list (ins-xargs orig))))
             (rf -1) (skip nil))
        ;; qbcl #11 S3: the map here is the one right after ORIG
        (dbg-rega-note orig cur :after)
        (ra-note-slow-live orig cur)
        (ra-note-saves i cur)
        (push i *emitted*)                    ; emiti(*--i1); i = curi
        (block dispatch
          (case (ins-op i)
            (:call
             (let* ((argr (tg-argregs (call-ref-val (ins-arg1 i))))
                    (rs (logior (ra-idmask argr) (tg-rglob))))
               (loop for rid across (tg-rsave)
                     unless (logbitp rid rs) do (ra-rfree cur rid))
               ;; Not in rega.c.  An argument register normally got reserved by
               ;; dopm at the copy after the call, which reserves every caller-
               ;; save register that is NOT a return register.  One that is both
               ;; (the Lisp convention's RDI and RCX, amd64-sbcl.lisp) was not,
               ;; and the argument copies before the call need to find it here.
               (dolist (rid argr)
                 (when (= (ra-rfind cur rid) -1) (ra-move rid nil cur)))))
            ;; not upstream (qbcl #11, backend.lisp argholds-plan): a `hold`
            ;; mark reads the registers it holds, so up from here no temp
            ;; may be in them.  A temp given one of them below the mark is
            ;; moved to another register here: the copy back runs right
            ;; after the mark.
            (:hold
             (pop *emitted*)
             (dolist (a (ins-xargs i))
               (let ((r (reg-id a)))
                 (when (= (ra-rfind cur r) -1)
                   (when (bs-has (rmap-b cur) r)
                     (let* ((n (position r (rmap-rr cur) :end (rmap-n cur)))
                            (tt (aref (rmap-tt cur) n)))
                       (ra-rfree cur tt)
                       (bs-set (rmap-b cur) r)
                       (let ((r2 (ref-tid (ra-ralloc cur tt))))
                         (bs-clr (rmap-b cur) r)
                         (emit :copy (tmp-cls (ra-tmp tt)) (tid-ref r *ra-fn*) (tid-ref r2 *ra-fn*) nil)
                         (incf *ra-stmov*))))
                   (ra-radd cur r r))))
             (push i *emitted*))
            (:copy
             (when (ra-regcpy i)
               (pop *emitted*)                ; curi++
               (let ((before (rmap-n cur)))
                 (declare (ignore before))
                 (setf i1 (ra-dopm vec i1 cur)))
               (return-from dispatch (setf skip :dopm)))
             (when (and (reg-p (ins-to i)) (tmp-p (ins-arg0 i)))
               (ra-sethint (tmp-id (ins-arg0 i)) (reg-id (ins-to i))))
             (setf rf (ra-def i cur))
             (when (eq rf :dropped) (return-from dispatch (setf skip :dropped))))
            (t
             (setf rf (ra-def i cur))
             (when (eq rf :dropped) (return-from dispatch (setf skip :dropped))))))
        (unless skip
          ;; collect + order argument operands (hinted first), then allocate
          (let ((ra (make-array 4 :fill-pointer 0 :adjustable t)))
            (dolist (spec (list (cons :arg0 (ins-arg0 i)) (cons :arg1 (ins-arg1 i))))
              (let ((a (cdr spec)))
                (cond
                  ((mem-ref-p a)
                   (when (tmp-p (mem-ref-base a)) (ra-insert-operand ra (list (tmp-id (mem-ref-base a)) :base a)))
                   (when (tmp-p (mem-ref-index a)) (ra-insert-operand ra (list (tmp-id (mem-ref-index a)) :index a))))
                  ((tmp-p a) (ra-insert-operand ra (list (tmp-id a) (car spec) i))))))
            ;; qbcl #27 option (c): a list op's values past two are uses at
            ;; the op, allocated with its operands (so each holds its own
            ;; register there)
            (loop for a in (ins-xargs i) for n from 0
                  when (tmp-p a)
                    do (ra-insert-operand ra (list (tmp-id a) :xarg (cons i n))))
            (let ((allocd '()))
              (loop for e across ra do
                (let ((nr (ra-ralloc cur (first e))))
                  (ra-set-operand e nr)
                  (push (cons e nr) allocd)))
              ;; qbcl #11 S3: the map as ORIG starts (a hinted copy below
              ;; goes before it)
              (dbg-rega-note orig cur :before)
              ;; drop a no-op copy
              (when (and (eq (ins-op i) :copy) (ref= (ins-to i) (ins-arg0 i)))
                (pop *emitted*))
              ;; hinted-temp register-change (rega.c doblk tail)
              (when (/= rf -1)
                (let ((tt (aref (rmap-ww cur) rf)))
                  (when (and (/= tt 0) (not (bs-has (rmap-b cur) rf)) (= (ra-hint tt) rf))
                    (let ((rt (ra-rfree cur tt)))
                      (when (/= rt -1)
                        (setf (tmp-visit (ra-tmp tt)) -1)
                        (ra-ralloc cur tt)
                        (emit :copy (tmp-cls (ra-tmp tt)) (tid-ref rt *ra-fn*) (tid-ref rf *ra-fn*) nil)
                        (incf *ra-stmov*)
                        (setf (aref (rmap-ww cur) rf) 0)
                        ;; Not in rega.c: a target op of several instructions
                        ;; may write its result before it reads this operand
                        ;; (a load-exclusive, qbcl #41 P7f), so it reads the
                        ;; copy, in RT, and not RF, the result's register.
                        (unless (target-op (ins-op i))
                          (dolist (pair allocd)
                            (when (ref= (cdr pair) (tid-ref rt *ra-fn*))
                              (ra-set-operand (car pair) (tid-ref rf *ra-fn*))))))))))))
          )))
    *emitted*))

(defun ra-idmask (ids)
  (reduce (lambda (a id) (logior a (ash 1 id))) ids :initial-value 0))

(defun ra-def (i cur)
  "Handle i->to (rega.c doblk default/copy case).  Returns the freed register
rf (or -1 if none / kept), or :dropped if the instruction is dead and dropped."
  (let ((to (ins-to i)))
    (if (null to)
        -1
        (let ((r (ref-tid to)))
          (if (and (< r +tmp0+) (logbitp r (tg-rglob)))
              -1                                  ; rglob def: keep
              (let ((rf (ra-rfree cur r)))
                (cond
                  ((/= rf -1) (setf (ins-to i) (tid-ref rf *ra-fn*)) rf)
                  ;; Not in rega.c: the result is dead, but a declared target
                  ;; op whose :effect forbids dropping must stay (qbcl #29).
                  ;; Give its result a register that holds nothing live after
                  ;; the instruction -- allocate as for a live def, then free.
                  ((and (>= r +tmp0+) (not (target-op-removable-p (ins-op i))))
                   (ra-ralloc cur r)
                   (let ((rk (ra-rfree cur r)))
                     (setf (ins-to i) (tid-ref rk *ra-fn*))
                     rk))
                  (t (assert (not (reg-p to))) (pop *emitted*) :dropped))))))))

;;; -------------------------------------------------------------------- rega
(defun ra-prio2> (t1 t2)
  "rega.c prio2 as strict `t1 precedes t2` for the block-end insertion sort."
  (let ((v1 (tmp-visit (ra-tmp t1))) (v2 (tmp-visit (ra-tmp t2))))
    (cond
      ((not (eq (< v1 0) (< v2 0))) (/= v1 -1))
      (t (let ((h1 (ra-hint t1)) (h2 (ra-hint t2)))
           (cond ((not (eq (< h1 0) (< h2 0))) (/= h1 -1))
                 (t (> (tmp-cost (ra-tmp t1)) (tmp-cost (ra-tmp t2))))))))))

(defun ra-insert-prio2 (rs t*)
  "rega.c: rl[j]=t; while(j-->0 && prio2(t,rl[j])>0) shift.  RS is a fill-pointer
vector; bubbles t* left while it should precede its left neighbour."
  (let ((p (fill-pointer rs)))
    (vector-push-extend t* rs)
    (loop for k downfrom p above 0
          while (ra-prio2> t* (aref rs (1- k)))
          do (rotatef (aref rs k) (aref rs (1- k))))
    rs))

(defun rega (fn)
  "Register allocation (requires rpo, phi, cost, spill).  Rewrites FN in place."
  (let* ((*ra-fn* fn) (*ra-tmp* (tmp-vector fn)) (*ra-regu* 0) (*ra-loop* most-positive-fixnum)
         (*ra-pm* (make-array 64)) (*ra-npm* 0) (*ra-stmov* 0) (*ra-stblk* 0)
         (nt (fn-ntmp fn)) (nblk (fn-nblk fn))
         (end (make-array nblk)) (beg (make-array nblk))
         (cur (make-rmap nt)))
    (dotimes (n nblk) (setf (aref end n) (make-rmap nt) (aref beg n) (make-rmap nt)))
    (dotimes (t* nt)
      (setf (tmp-hint-r (aref *ra-tmp* t*)) (if (< t* +tmp0+) t* -1)
            (tmp-hint-w (aref *ra-tmp* t*)) *ra-loop*
            (tmp-visit (aref *ra-tmp* t*)) -1))
    (let ((blk (stable-sort (copy-list (fn-blocks fn))
                            (lambda (a b) (if (= (blk-loop a) (blk-loop b))
                                              (< (blk-id a) (blk-id b))
                                              (> (blk-loop a) (blk-loop b)))))))
      ;; not upstream (qbcl #11): past `holdargs`' stores (backend.lisp),
      ;; and no hint to a held register: the temp cannot have it in the
      ;; entry's range, and having it only past the range costs edge moves
      (loop with held = (getf (fn-argholds-plan fn) :held 0)
            for i in (let ((ins (blk-ins (fn-start fn))))
                       (if (fn-argholds-plan fn) (rest (member :holdready ins :key #'ins-op)) ins))
            while (and (eq (ins-op i) :copy) (reg-p (ins-arg0 i)))
            do (unless (logbitp (reg-id (ins-arg0 i)) held)
                 (ra-sethint (tmp-id (ins-to i)) (reg-id (ins-arg0 i)))))
      (dolist (b blk)
        (let ((n (blk-id b)))
          (setf *ra-loop* (blk-loop b) (rmap-n cur) 0)
          (bs-zero (rmap-b cur)) (fill (rmap-ww cur) 0)
          (let ((rl (make-array 8 :fill-pointer 0 :adjustable t)))
            (do-bset (t* (blk-out b) +tmp0+) (ra-insert-prio2 rl t*))
            (do-bset (r (blk-out b) 0 +tmp0+) (ra-radd cur r r))
            (loop for t* across rl do (ra-ralloctry cur t* t))
            (loop for t* across rl do (ra-ralloc cur t*)))
          (rmap-copy (aref end n) cur)
          (setf (blk-ins b) (ra-doblk b cur))
          (bs-copy (blk-in b) (rmap-b cur))
          (dolist (p (blk-phis b))
            (when (tmp-p (phi-to p)) (bs-clr (blk-in b) (tmp-id (phi-to p)))))
          (rmap-copy (aref beg n) cur))))
    (ra-shared-edges fn beg end)
    (ra-edge-blocks fn beg end)
    (dolist (b (fn-blocks fn)) (setf (blk-phis b) nil))
    (setf (fn-reg fn) *ra-regu*)
    (values beg end *ra-stmov* *ra-stblk*)))

;;; phase 3: emit copies shared by multiple edges into the same block
(defun ra-shared-edges (fn beg end)
  (dolist (s (fn-blocks fn))
    (when (> (length (blk-preds s)) 1)
      (let ((m (aref beg (blk-id s)))
            (rl (make-array +tmp0+ :initial-element 0)))   ; indexed by register
        (dolist (p (blk-phis s))
          (when (tmp-p (phi-to p))
            (let ((r (ra-rfind m (tmp-id (phi-to p)))))
              (when (/= r -1)
                (loop for (pb . src) in (phi-args p) do
                  (when (tmp-p src)
                    (let ((x (ra-rfind (aref end (blk-id pb)) (tmp-id src))))
                      (unless (= x -1)
                        (setf (aref rl r) (if (or (zerop (aref rl r)) (= (aref rl r) x)) x -1))))))
                (when (zerop (aref rl r)) (setf (aref rl r) -1))))))
        (dotimes (j (rmap-n m))
          (let ((tt (aref (rmap-tt m) j)) (r (aref (rmap-rr m) j)))
            (when (and (zerop (aref rl r)) (>= tt +tmp0+))
              (dolist (pb (blk-preds s))
                (let ((x (ra-rfind (aref end (blk-id pb)) tt)))
                  (unless (= x -1)
                    (setf (aref rl r) (if (or (zerop (aref rl r)) (= (aref rl r) x)) x -1)))))
              (when (zerop (aref rl r)) (setf (aref rl r) -1)))))
        (setf *ra-npm* 0)
        (dotimes (j (rmap-n m))
          (let* ((tt (aref (rmap-tt m) j)) (r (aref (rmap-rr m) j)) (x (aref rl r)))
            (assert (or (/= x 0) (< tt +tmp0+)))
            (when (and (> x 0) (not (bs-has (rmap-b m) x)))
              (ra-pmadd (tid-ref x *ra-fn*) (tid-ref r *ra-fn*) (tmp-cls (ra-tmp tt)))
              (setf (aref (rmap-rr m) j) x)
              (bs-set (rmap-b m) x))))
        (let ((*emitted* nil))
          (ra-pmgen)
          (when *emitted*
            (incf *ra-stmov* (length *emitted*))
            (setf (blk-ins s) (append *emitted* (blk-ins s)))))))))

;;; phase 4: emit remaining edge copies in fresh blocks
(defun ra-edge-blocks (fn beg end)
  (let ((blist '()) (preds '()) (blocks (fn-blocks fn)))
    (dolist (b blocks)
      (dolist (slot '(:s1 :s2))
        (let ((s (if (eq slot :s1) (blk-s1 b) (blk-s2 b))))
          (when s
            (setf *ra-npm* 0)
            (dolist (p (blk-phis s))
              (let ((dst (phi-to p)))
                (when (or (not (tmp-p dst))
                          (let ((r (ra-rfind (aref beg (blk-id s)) (tmp-id dst))))
                            (when (/= r -1) (setf dst (tid-ref r *ra-fn*)) t)))
                  (let ((src (cdr (assoc b (phi-args p)))))
                    (when (tmp-p src) (setf src (ra-rref (aref end (blk-id b)) (tmp-id src))))
                    (ra-pmadd src dst (phi-cls p))))))
            (do-bset (t* (blk-in s) +tmp0+)
              (ra-pmadd (ra-rref (aref end (blk-id b)) t*)
                        (ra-rref (aref beg (blk-id s)) t*) (tmp-cls (ra-tmp t*))))
            (let ((*emitted* nil))
              (ra-pmgen)
              (when *emitted*
                (let ((b1 (make-blk :name (format nil "~a_~a" (blk-name b) (blk-name s)))))
                  (setf (blk-loop b1) (floor (+ (blk-loop b) (blk-loop s)) 2))
                  (push b1 blist)
                  (push (cons b1 b) preds)
                  (incf (fn-nblk fn))
                  (incf *ra-stmov* (length *emitted*)) (incf *ra-stblk*)
                  (setf (blk-ins b1) *emitted*
                        (blk-jmp-type b1) :jmp (blk-s1 b1) s)
                  (if (eq slot :s1) (setf (blk-s1 b) b1) (setf (blk-s2 b) b1)))))))))
    ;; append new blocks to the layout (QBE: b_last->link = blist, LIFO order)
    ;; and relink blk-link so the printer's fall-through elision matches.
    ;; Not upstream (qbcl #11 S5): in a function with layout segments
    ;; (blk-boundary-p), each goes at the end of its predecessor's segment,
    ;; in the same order, so a segment's code stays together.
    (setf (fn-blocks fn)
          (if (and blist (some #'blk-boundary-p (fn-blocks fn)))
              (ra-place-in-segments (fn-blocks fn) blist preds)
              (append (fn-blocks fn) blist)))
    (loop for (b . rest) on (fn-blocks fn) do (setf (blk-link b) (car rest)))))

(defun ra-place-in-segments (blocks new preds)
  "BLOCKS, the layout, with each block of NEW (in NEW's order) after the last
block of the segment its predecessor (PREDS, an alist new -> pred) is in: a
segment runs from a block that starts one (blk-boundary-p), or the first
block, up to the next such block."
  (let ((seg-of (make-hash-table :test 'eq)) (k -1))
    (dolist (b blocks)
      (when (or (= k -1) (blk-boundary-p b)) (incf k))
      (setf (gethash b seg-of) k))
    (let ((segs (make-array (1+ k) :initial-element nil)))
      (dolist (b blocks) (push b (aref segs (gethash b seg-of))))
      (dolist (b1 new)
        (let ((i (gethash (cdr (assoc b1 preds :test #'eq)) seg-of)))
          (unless i (error "rega: an edge block's predecessor is not in the layout"))
          (push b1 (aref segs i))))
      (loop for seg across segs append (reverse seg)))))
