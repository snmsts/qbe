;;;; gcroots.lisp --- class `o` (Lisp objects): checks, derived pointers, lowering
;;;;
;;;; Not upstream QBE.  qbcl option (ロ), stage 1 (qbcl docs/portability-option-ro.md):
;;;; qbe-cl tells Lisp objects (class `o`) from raw words (class `l`), so that
;;;; the code it emits keeps SBCL's GC contract instead of the GC being changed
;;;; to fit the code.
;;;;
;;;;   - `o` is a 64-bit class like `l`, but its value is always a valid Lisp
;;;;     object (a tagged pointer or an immediate).  The GC may move the object
;;;;     a tagged pointer names whenever the pointer is not visible to it.
;;;;   - An `o` value may be read wherever an `l` is accepted (its bits).
;;;;   - An `o` value comes only from: a copy of an `o` or a constant, a 64-bit
;;;;     load, a call (or a Lisp call's extra results), a parameter, a select
;;;;     between `o` values, a declared target op whose result may be `o`, or
;;;;     an explicit `cast` of a word (tagging a fresh allocation).  Arithmetic
;;;;     never yields an `o`.
;;;;   - A word that is a copy of an `o` is an alias: the same bits, so the GC
;;;;     sees it as it sees the object (x86-64 scans words conservatively).
;;;;     `cast` of an `o` to `l` says the object is an immediate (a fixnum, a
;;;;     character): its bits are no pointer at all.
;;;;   - A word computed from an `o` or an alias by address arithmetic (add,
;;;;     sub, or, xor, an untagging and) may point inside the object or at it
;;;;     untagged: a derived pointer of that object, its base.  While
;;;;     a derived pointer is live, its bases must be live too, where the GC
;;;;     sees them: SBCL's own VOPs keep the object in a register for as long as
;;;;     they use an address inside it.  This pass adds `keepalive %base` after
;;;;     the last use of each derived pointer in a block, so liveness, spill and
;;;;     rega keep the base until then.  On x86-64 every register and stack
;;;;     slot is scanned conservatively, so a live base pins the object and the
;;;;     derived pointer stays valid without gc_interior_roots (qbcl #1).
;;;;   - A derived pointer must not outlive its bases or leave the function:
;;;;     it may not be stored, returned, passed in a tail call, merged by a phi,
;;;;     or cast back to `o`.  Those are rejected.
;;;;   - The word a `cast` tags (a fresh allocation's raw address) must not be
;;;;     used after the cast: once the object is visible only as an `o`, the
;;;;     untagged address no longer names it to the GC.  A cast to `o` is also
;;;;     pinned (gvn.lisp pinned-ins): producers tag inside pseudo-atomic, and
;;;;     GCM had sunk the tagging past pa_end and past a second allocation,
;;;;     leaving the first object reachable only through its untagged address.
;;;;   - Stage 1 is x86-64 only: aliases and keepalive bases may be words, which
;;;;     a precise GC would not see.  The register-bank split (stage 3) has to
;;;;     make every object an `o` and the bases objects.
;;;;
;;;; The pass runs after the target-independent optimizations (gvn, gcm,
;;;; ifconvert), right before abi1, and lowers every `o` to `l`: from abi1 on
;;;; the machine passes see words only.  TMP-BOXED remembers which temps were
;;;; objects (for the register-bank split of stage 3).  A function without `o`
;;;; is not touched, so its code is byte for byte what it was.

(in-package #:qbe)

(defun gcr-fail (fn fmt &rest args)
  (error "qbe: gcroots: ~a: ~?" (fn-name fn) fmt args))

(defun gcr-tmp-o-p (r) (and (tmp-p r) (eq (tmp-cls r) :o)))

(defun gcr-small-mask-p (r)
  "Is R a constant in [0, 4095]?  An AND with it cannot yield a heap address."
  (and (con-p r) (eq (con-kind r) :bits) (null (con-flt r))
       (<= 0 (con-value r) 4095)))

(defun gcr-address-op-p (i)
  "Can I's word result point into an object one of its arguments names?  Only
address arithmetic can: add, sub, or, xor, and an AND that keeps high bits
(untagging).  A shift, product or quotient of a pointer points nowhere, and a
load, compare or call yields a new value."
  (let ((op (ins-op i)))
    (or (member op '(:add :sub :or :xor))
        (and (eq op :and) (not (gcr-small-mask-p (ins-arg0 i))) (not (gcr-small-mask-p (ins-arg1 i)))))))

(defun gcr-o-result-ok-p (i)
  "May I produce an `o`?  (Its arguments are checked separately.)"
  (let ((op (ins-op i)))
    (or (member op '(:copy :load :cast :call :par :arg :sel1 :lispval))
        (let ((d (target-op op)))
          (and d (let ((r (target-op-result d))) (if (listp r) (member :o r) (eq r :o))))))))

(defun gcr-has-o-p (fn)
  (or (eq (fn-retclass fn) :o)
      (some (lambda (b)
              (or (some (lambda (p) (eq (phi-cls p) :o)) (blk-phis b))
                  (some (lambda (i) (eq (ins-cls i) :o)) (blk-ins b))))
            (fn-blocks fn))))

(defun gcr-check-classes (fn)
  "Reject an `o` that does not come from one of the ways listed above.  The
pipeline runs this on the IL as written (before copies are propagated away)
and again in GCROOTS (passes may add casts).  Needs FILL-USE."
  (flet ((ok-o-arg (r) (or (con-p r) (gcr-tmp-o-p r) (null r))))
    (dolist (b (fn-blocks fn))
      (dolist (p (blk-phis b))
        (when (eq (phi-cls p) :o)
          (dolist (pa (phi-args p))
            (unless (ok-o-arg (cdr pa))
              (gcr-fail fn "phi ~a of class o takes the word ~a" (tmp-name (phi-to p)) (tmp-name (cdr pa)))))))
      (dolist (i (blk-ins b))
        (when (eq (ins-cls i) :o)
          (let ((op (ins-op i)))
            (unless (gcr-o-result-ok-p i)
              (gcr-fail fn "~a of class o: arithmetic never yields an object (cast a tagged word)"
                        (op-name op)))
            (when (and (member op '(:copy :sel1 :arg))
                       (not (and (ok-o-arg (ins-arg0 i)) (ok-o-arg (ins-arg1 i)))))
              (gcr-fail fn "~a of class o reads a word; tag it with cast" (op-name op))))))))
  fn)

(defun gcroots (fn)
  "Check FN's objects and derived pointers, keep bases alive, lower `o` to `l`."
  (unless (gcr-has-o-p fn) (return-from gcroots fn))
  (fill-use fn)
  (let ((taint (make-hash-table :test 'eq))    ; derived tmp -> list of base tmps
        (alias (make-hash-table :test 'eq)))   ; word tmp holding an object's bits
    (labels ((obj-p (r) (and (tmp-p r) (or (eq (tmp-cls r) :o) (gethash r alias))))
             (bases (r)
               ;; the temps that keep R's object visible: an object or an alias
               ;; is its own base (a word with the full tagged bits pins the
               ;; object on x86-64); a derived pointer has its bases
               (cond ((not (tmp-p r)) nil)
                     ((obj-p r) (list r))
                     (t (gethash r taint))))
             (tainted (r) (and (tmp-p r) (not (obj-p r)) (gethash r taint))))
      ;; 1. classes; aliases and derived pointers (to a fixpoint: phis)
      (gcr-check-classes fn)
      (loop with changed = t while changed
            do (setf changed nil)
               (dolist (b (fn-blocks fn))
                 (dolist (p (blk-phis b))
                   (let ((to (phi-to p)))
                     (when (and (not (eq (phi-cls p) :o)) (not (gethash to alias))
                                (some (lambda (pa) (obj-p (cdr pa))) (phi-args p)))
                       (setf (gethash to alias) t changed t))))
                 (dolist (i (blk-ins b))
                   (let ((to (ins-to i)))
                     (when (and (tmp-p to) (eq (ins-cls i) :l))
                       (cond
                         ((and (eq (ins-op i) :copy) (obj-p (ins-arg0 i)))
                          (unless (gethash to alias) (setf (gethash to alias) t changed t)))
                         ((gcr-address-op-p i)
                          (let ((bs (union (bases (ins-arg0 i)) (bases (ins-arg1 i)))))
                            (when (and bs (set-difference bs (gethash to taint)))
                              (setf (gethash to taint) (union bs (gethash to taint)) changed t))))))))))
      ;; 2. where a derived pointer may not go
      (dolist (b (fn-blocks fn))
        ;; a phi may not merge derived pointers: their bases need not reach it
        (dolist (p (blk-phis b))
          (dolist (pa (phi-args p))
            (when (tainted (cdr pa))
              (gcr-fail fn "the derived pointer ~a reaches a phi" (tmp-name (cdr pa))))))
        (let ((prev nil))
          (dolist (i (blk-ins b))
            (let ((op (ins-op i)))
              (when (and (isstore-op op) (tainted (ins-arg0 i)))
                (gcr-fail fn "the derived pointer ~a is stored" (tmp-name (ins-arg0 i))))
              (when (and (eq op :cast) (eq (ins-cls i) :o) (tainted (ins-arg0 i)))
                (gcr-fail fn "the derived pointer ~a is cast to an object" (tmp-name (ins-arg0 i))))
              (when (and (eq op :lispsetval) (tainted (ins-arg1 i)))   ; lispsetval N, %v
                (gcr-fail fn "the derived pointer ~a is returned" (tmp-name (ins-arg1 i))))
              (when (and (eq op :call) (eq (ins-arg1 i) :lisp-tail)
                         (loop for a in prev while (arg-op-p (ins-op a))
                               thereis (tainted (ins-arg0 a))))
                (gcr-fail fn "a derived pointer is passed in a tail call"))
              (if (arg-op-p op) (push i prev) (setf prev nil)))))
        (when (and (member (blk-jmp-type b) '(:retl :retw)) (tainted (blk-jmp-arg b)))
          (gcr-fail fn "the derived pointer ~a is returned" (tmp-name (blk-jmp-arg b)))))
      ;; 3. the word a cast tags is dead after the cast: once the object is
      ;; visible only as an `o`, its untagged address names nothing to the GC
      (fill-live fn)
      (dolist (b (fn-blocks fn))
        (loop for (i . rest) on (blk-ins b)
              when (and (eq (ins-op i) :cast) (eq (ins-cls i) :o) (tmp-p (ins-arg0 i)))
                do (let ((raw (loop with r = (ins-arg0 i) with acc = '()
                                    ;; the words the tagged word was made from by
                                    ;; adding a tag (or/add/xor with a constant),
                                    ;; through copies; not the tagged word itself,
                                    ;; which has the object's bits (an alias)
                                    repeat 6 while (tmp-p r)
                                    do (let ((d (tmp-def r)))
                                         (setf r (cond ((null d) nil)
                                                       ((eq (ins-op d) :copy) (ins-arg0 d))
                                                       ((not (member (ins-op d) '(:or :add :xor))) nil)
                                                       ((con-p (ins-arg1 d)) (ins-arg0 d))
                                                       ((con-p (ins-arg0 d)) (ins-arg1 d))))
                                         (when (and (tmp-p r) (member (ins-op d) '(:or :add :xor)))
                                           (push r acc)))
                                    finally (return acc))))
                     (dolist (r raw)
                       (when (and (eq (tmp-cls r) :l)
                                  (or (bs-has (blk-out b) (tmp-id r))
                                      (eq (blk-jmp-arg b) r)
                                      (some (lambda (j) (or (eq (ins-arg0 j) r) (eq (ins-arg1 j) r))) rest)))
                         (gcr-fail fn "the tagged word ~a is used after its cast" (tmp-name r)))))))
      ;; 4. keep the bases of every derived pointer alive through its uses
      (when (plusp (hash-table-count taint))
        (dolist (b (fn-blocks fn))
          (let ((last (make-hash-table :test 'eq)) (ins (coerce (blk-ins b) 'vector)))
            ;; LAST: base -> index of the instruction after which it must still be live
            (flet ((need (r k) (dolist (base (tainted r))
                                 (setf (gethash base last) (max k (gethash base last -1))))))
              (loop for k from 0 below (length ins)
                    for i = (aref ins k)
                    do (let ((at k))
                         ;; a call argument lives through the call; a call's
                         ;; companions (lispval, lispcount) stay next to it
                         (when (arg-op-p (ins-op i))
                           (setf at (or (position :call ins :key #'ins-op :start k) k)))
                         (when (eq (ins-op i) :call) (setf at k))
                         (loop while (and (< (1+ at) (length ins))
                                          (member (ins-op (aref ins (1+ at))) '(:lispval :lispcount :blit1)))
                               do (incf at))
                         (need (ins-arg0 i) at) (need (ins-arg1 i) at)))
              (when (tainted (blk-jmp-arg b)) (need (blk-jmp-arg b) (1- (length ins)))))
            (when (plusp (hash-table-count last))
              (let ((out '()))
                (loop for k from -1 below (length ins)
                      do (when (>= k 0) (push (aref ins k) out))
                         (maphash (lambda (base at)
                                    (when (= at k)
                                      (push (make-instance 'ins :op :keepalive :cls :w :arg0 base) out)))
                                  last))
                (setf (blk-ins b) (nreverse out))))))))
    ;; 5. lower: from here on an object is a word
    (dolist (b (fn-blocks fn))
      (dolist (p (blk-phis b))
        (when (eq (phi-cls p) :o)
          (setf (tmp-boxed (phi-to p)) t (phi-cls p) :l)))
      (dolist (i (blk-ins b))
        (when (eq (ins-cls i) :o)
          (when (tmp-p (ins-to i)) (setf (tmp-boxed (ins-to i)) t))
          (setf (ins-cls i) :l)
          (when (eq (ins-op i) :cast) (setf (ins-op i) :copy)))
        ;; an object read as a word through cast
        (when (and (eq (ins-op i) :cast) (eq (ins-cls i) :l) (gcr-tmp-o-p (ins-arg0 i)))
          (setf (ins-op i) :copy))))
    (when (eq (fn-retclass fn) :o) (setf (fn-retclass fn) :l))
    (fill-use fn)
    fn))
