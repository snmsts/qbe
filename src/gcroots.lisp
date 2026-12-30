;;;; gcroots.lisp --- class `o` (Lisp objects): checks, derived pointers, lowering
;;;;
;;;; Not upstream QBE (qbcl docs/portability-option-ro.md):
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
;;;;     `mkobj` of a word.  Arithmetic never yields an `o`.
;;;;   - The two conversions are ops of their own (`cast` keeps its upstream
;;;;     meaning, bits between an integer and a float class):
;;;;       `%o =o mkobj %w`    the word is a Lisp object from here on: a fresh
;;;;                           allocation just tagged, or an immediate.
;;;;       `%w =l objbits %o`  the object's bits as a word that is no pointer
;;;;                           (the object is an immediate: a fixnum, a
;;;;                           character), or that the producer takes as a
;;;;                           number whose object it keeps where the GC
;;;;                           does not move it (SBCL: an object's address,
;;;;                           a vector's SAP, under WITH-PINNED-OBJECTS;
;;;;                           NIL in static space).  Not an alias, not a
;;;;                           derived pointer: nothing keeps the object live.
;;;;                           Where the GC is precise it stays where it is
;;;;                           written, unmerged (gvn.lisp moving-bits-p).
;;;;     gcroots lowers both to `copy`; on amd64 they cost nothing.
;;;;   - `i` is a tagged immediate (SBCL's any-reg: a fixnum, a character): the
;;;;     same bits as an `o`, never a pointer, so an `i` may go wherever an `o`
;;;;     may, and nothing computed from one is a derived pointer.  Unlike `o`
;;;;     it has arithmetic of its own, which keeps the tag: add, sub, or, xor
;;;;     of `i` values and constants, neg, shl of an `i`, and mul and `and` of
;;;;     an `i` with anything (a fixnum's tag is a 0 bit).  Any other word
;;;;     becomes one by `%x =i mkobj %w`, which also says that an object is an
;;;;     immediate (`%x =i mkobj %o`).  That the word is tagged is, as for `o`,
;;;;     the producer's word.
;;;;   - A word that is a copy of an `o` is an alias: the same bits, so the GC
;;;;     sees it as it sees the object (x86-64 scans words conservatively).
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
;;;;     or made an object again with mkobj.  Those are rejected.
;;;;   - Which values get `keepalive` for their bases (qbcl
;;;;     docs/portability-option-ro.md §9, confirmation 3): *GCROOTS-DERIVED*,
;;;;     or the environment variable QBE_GCROOTS_DERIVED when it is nil:
;;;;       :c (default)  every value computed from an object, an alias or such
;;;;                     a value by integer arithmetic (shifts and products
;;;;                     too), through copies, in any number of steps.  Safe
;;;;                     whatever arithmetic the producer uses to reach an
;;;;                     address; costs register pressure.
;;;;       :a ("a")      only the derived pointers above (address arithmetic),
;;;;                     the stage-1 rule, kept for comparison.
;;;;     The rejections are the same in both: they apply to the address
;;;;     arithmetic of :a only.  Neither follows a value through a phi (a phi of
;;;;     a derived pointer is rejected; under :c a phi ends the chain).
;;;;   - The word mkobj tags (a fresh allocation's raw address) must not be
;;;;     used after the mkobj: once the object is visible only as an `o`, the
;;;;     untagged address no longer names it to the GC.  A word from `objbits`
;;;;     is no such address (the producer says the GC need not see it), so
;;;;     a tagged word made from one by adding a constant is not checked.  mkobj is also
;;;;     pinned (ops.lisp optab): producers tag inside pseudo-atomic, and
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

(defun gcr-tmp-o-p (r) (and (tmp-p r) (cls-boxed-p (tmp-cls r))))

(defun gcr-tagged-arith-p (i)
  "Does I, of class `i`, compute a tagged immediate from tagged ones (see the
header)?  Of the IL as written; what the optimizer makes of it stays so."
  (labels ((tag (r) (or (and (tmp-p r) (eq (tmp-cls r) :i))
                        (and (con-p r) (eq (con-kind r) :bits) (/= 3 (logand (con-value r) 3))))))
    (let ((a (ins-arg0 i)) (b (ins-arg1 i)))
      (case (ins-op i)
        ((:add :sub :or :xor) (and (tag a) (tag b)))
        ((:mul :and) (or (tag a) (tag b)))
        ((:neg :shl) (tag a))))))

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

(defparameter *gcr-arith-ops*
  '(:add :sub :neg :mul :div :rem :udiv :urem :and :or :xor :sar :shr :shl
    :extsb :extub :extsh :extuh :extsw :extuw)
  "Integer arithmetic: what variant :c follows from an object.")

(defvar *gcroots-derived* nil
  "Which values keep their bases alive: :c or :a (see the header); nil reads
QBE_GCROOTS_DERIVED (\"a\" or \"c\"), default :c.")

;;; The environment variable NAME, or NIL.  UIOP's getenv when qbe-cl was
;;; built with UIOP (packages.lisp); without it, the implementation's own.
(defun qbe-getenv (name)
  #+qbe-cl-uiop (uiop:getenv name)
  #-qbe-cl-uiop (sb-ext:posix-getenv name))

(defun gcroots-variant ()
  (or *gcroots-derived*
      (let ((e (qbe-getenv "QBE_GCROOTS_DERIVED")))
        (if (equal e "a") :a :c))))

;;; Measurement (qbcl confirmation 3).  When QBE_GCROOTS_STATS names a path,
;;; each function with objects appends one line to PATH.<pid>:
;;;   <fn> <variant> keepalives=<n> misses=<n> spills=<n>
;;; misses: address operands holding a value derived from an object by
;;; arithmetic that variant :a does not count (its base is not kept alive
;;; under :a).  spills: instructions reading or writing a stack slot after
;;; spill/rega (amd64-emit.lisp be-backend-pipeline).
(defvar *gcr-stat-keepalives* 0)
(defvar *gcr-stat-misses* 0)
(defvar *gcr-stat-fn* nil "The function gcroots last saw with objects, for the stats line.")

(defun gcr-o-result-ok-p (i)
  "May I produce an `o`?  (Its arguments are checked separately.)"
  (let ((op (ins-op i)))
    (or (member op '(:copy :load :mkobj :call :par :arg :sel1 :lispval :lispfixval :asmval))
        (let ((d (target-op op)))
          (and d (let ((r (target-op-result d))) (if (listp r) (some #'cls-boxed-p r) (cls-boxed-p r))))))))

(defun gcr-has-o-p (fn)
  (or (cls-boxed-p (fn-retclass fn))
      (some (lambda (b)
              (or (some (lambda (p) (cls-boxed-p (phi-cls p))) (blk-phis b))
                  (some (lambda (i) (cls-boxed-p (ins-cls i))) (blk-ins b))))
            (fn-blocks fn))))

(defun gcr-check-classes (fn &optional written)
  "Reject an `o` that does not come from one of the ways listed above.  The
pipeline runs this on the IL as written (before copies are propagated away)
and again in GCROOTS; WRITTEN is the first time, when class `i` arithmetic is
checked too.  Needs FILL-USE."
  (flet ((ok-arg (r cls) (or (con-p r) (null r)
                             (and (tmp-p r) (or (eq (tmp-cls r) cls) (eq (tmp-cls r) :i))))))
    (dolist (b (fn-blocks fn))
      (dolist (p (blk-phis b))
        (when (cls-boxed-p (phi-cls p))
          (dolist (pa (phi-args p))
            (unless (ok-arg (cdr pa) (phi-cls p))
              (gcr-fail fn "phi ~a of class ~(~a~) takes the ~:[word~;object~] ~a" (tmp-name (phi-to p)) (phi-cls p)
                        (gcr-tmp-o-p (cdr pa)) (tmp-name (cdr pa)))))))
      (dolist (i (blk-ins b))
        (when (cls-boxed-p (ins-cls i))
          (let ((op (ins-op i)) (cls (ins-cls i)))
            (cond ((gcr-o-result-ok-p i))
                  ((eq cls :o)
                   (gcr-fail fn "~a of class o: arithmetic never yields an object (mkobj a tagged word)"
                             (op-name op)))
                  ((not (member op '(:add :sub :or :xor :mul :and :neg :shl)))
                   (gcr-fail fn "~a of class i: it yields no tagged immediate (mkobj a tagged word)" (op-name op)))
                  ((and written (not (gcr-tagged-arith-p i)))
                   (gcr-fail fn "~a of class i reads a word: the result need not be tagged" (op-name op))))
            (when (and (member op '(:copy :sel1 :arg))
                       (not (and (ok-arg (ins-arg0 i) cls) (ok-arg (ins-arg1 i) cls))))
              (gcr-fail fn "~a of class ~(~a~) reads ~:[a word~;an object~]; make it ~:*~:[an object~;an immediate~] with mkobj"
                        (op-name op) cls (and (eq cls :i) (or (gcr-tmp-o-p (ins-arg0 i)) (gcr-tmp-o-p (ins-arg1 i))))))))
        (when (and (eq (ins-op i) :mkobj) (not (cls-boxed-p (ins-cls i))))
          (gcr-fail fn "mkobj of class ~a (it makes an object: =o)" (ins-cls i)))
        (when (and (eq (ins-op i) :objbits) (cls-boxed-p (ins-cls i)))
          (gcr-fail fn "objbits of class ~(~a~) (it yields a word: =l)" (ins-cls i))))))
  fn)

(defun gcr-address-use-p (i n)
  "May argument N (0/1) of I be an address?  A load's address, a store's
address, any argument of a call (its target, or an argument the callee may
use as one) or of a declared target op."
  (let ((op (ins-op i)))
    (cond ((isload-op op) (= n 0))
          ((isstore-op op) (= n 1))
          ((member op '(:call :arg :blit0 :blit1 :salloc :xarg)) t)
          ((target-op op) t))))

(defun join-bases (a b)
  "The union of the temps in A and B, in an order of its own: the bases' order is
that of the keepalives, which register allocation sees, and CL:UNION's is the
host's (it changed in SBCL 2.7.0: two hosts made two different functions)."
  (let ((r (if (<= (length a) (length b)) a b)))
    (dolist (x (if (eq r a) b a) r)
      (unless (member x r) (setf r (cons x r))))))

(defun tag-con-p (c)
  "May adding the constant C tag an object?  Its tag is odd, a fixnum step even."
  (or (not (integerp (con-value c))) (oddp (con-value c))))

(defun gcroots (fn)
  "Check FN's objects and derived pointers, keep bases alive, lower `o` to `l`."
  (unless (gcr-has-o-p fn) (return-from gcroots fn))
  (fill-use fn)
  (let ((variant (gcroots-variant))
        (taint (make-hash-table :test 'eq))    ; derived tmp (address arithmetic) -> bases
        (deriv (make-hash-table :test 'eq))    ; any arithmetic from an object (:c) -> bases
        (alias (make-hash-table :test 'eq))    ; word tmp holding an object's bits
        (banks (tg-banks)))                    ; objects in places of their own (target.lisp)
    (setf *gcr-stat-keepalives* 0 *gcr-stat-misses* 0 *gcr-stat-fn* (fn-name fn))
    (labels ((obj-p (r) (and (tmp-p r) (or (eq (tmp-cls r) :o)
                                           ;; a GC that goes by place does not see a
                                           ;; word that has an object's bits (P7)
                                           (and (not banks) (gethash r alias)))))
             (exact (r) (and banks (tmp-p r) (gethash r alias)))
             (bases (r)
               ;; the temps that keep R's object visible: an object or an alias
               ;; is its own base (a word with the full tagged bits pins the
               ;; object on x86-64); a derived pointer has its bases
               (cond ((not (tmp-p r)) nil)
                     ((obj-p r) (list r))
                     (t (gethash r taint))))
             (dbases (r)
               (cond ((not (tmp-p r)) nil)
                     ((obj-p r) (list r))
                     (t (gethash r deriv))))
             (tainted (r) (and (tmp-p r) (not (obj-p r)) (gethash r taint)))
             (derived (r) (and (tmp-p r) (not (obj-p r)) (gethash r deriv))))
      ;; 1. classes; aliases and derived pointers (to a fixpoint: phis)
      (gcr-check-classes fn)
      (loop with changed = t while changed
            do (setf changed nil)
               (dolist (b (fn-blocks fn))
                 (dolist (p (blk-phis b))
                   (let ((to (phi-to p)))
                     (when (and (not (eq (phi-cls p) :o)) (not (gethash to alias))
                                (some (lambda (pa) (obj-p (cdr pa))) (phi-args p)))
                       (when banks
                         (gcr-fail fn "the word phi ~a takes an object" (tmp-name to)))
                       (setf (gethash to alias) t changed t))))
                 (dolist (i (blk-ins b))
                   (let ((to (ins-to i)))
                     (when (and (tmp-p to) (member (ins-cls i) '(:l :w)))
                       (flet ((add (table bs)
                                (when (and bs (set-difference bs (gethash to table)))
                                  (setf (gethash to table) (join-bases bs (gethash to table)) changed t))))
                         (cond
                           ((and (eq (ins-op i) :copy) (eq (ins-cls i) :l) (obj-p (ins-arg0 i)))
                            (when banks    ; as a derived pointer, but it may be stored
                              (add deriv (list (ins-arg0 i))) (add taint (list (ins-arg0 i))))
                            (unless (gethash to alias) (setf (gethash to alias) t changed t)))
                           ((eq (ins-op i) :copy)
                            (add deriv (dbases (ins-arg0 i))))
                           ((member (ins-op i) *gcr-arith-ops*)
                            (add deriv (join-bases (dbases (ins-arg0 i)) (dbases (ins-arg1 i))))
                            (when (and (eq (ins-cls i) :l) (gcr-address-op-p i))
                              (add taint (join-bases (bases (ins-arg0 i)) (bases (ins-arg1 i)))))))))))))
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
              (when (and banks (eq op :call) (loop for a in prev while (arg-op-p (ins-op a))
                                                   thereis (tainted (ins-arg0 a))))
                (gcr-fail fn "a call takes the address of an object: nothing keeps it there"))
              (when (and (isstore-op op) (tainted (ins-arg0 i)) (not (exact (ins-arg0 i))))
                (gcr-fail fn "the derived pointer ~a is stored" (tmp-name (ins-arg0 i))))
              (when (and (eq op :mkobj) (tainted (ins-arg0 i)))
                (gcr-fail fn "the derived pointer ~a is made an object" (tmp-name (ins-arg0 i))))
              (when (and (member op '(:lispsetval :lispsetreg)) (tainted (ins-arg1 i)))   ; lispsetval N, %v
                (gcr-fail fn "the derived pointer ~a is returned" (tmp-name (ins-arg1 i))))
              (when (and (eq op :call) (member (ins-arg1 i) '(:lisp-tail :lisp-fixed-tail))
                         (loop for a in prev while (arg-op-p (ins-op a))
                               thereis (tainted (ins-arg0 a))))
                (gcr-fail fn "a derived pointer is passed in a tail call"))
              (if (arg-op-p op) (push i prev) (setf prev nil)))))
        (when (and (member (blk-jmp-type b) '(:retl :retw)) (tainted (blk-jmp-arg b)))
          (gcr-fail fn "the derived pointer ~a is returned" (tmp-name (blk-jmp-arg b)))))
      ;; 3. the word mkobj tags is dead after the mkobj: once the object is
      ;; visible only as an `o`, its untagged address names nothing to the GC
      (fill-live fn)
      (dolist (b (fn-blocks fn))
        (loop for (i . rest) on (blk-ins b)
              when (and (eq (ins-op i) :mkobj) (eq (ins-cls i) :o) (tmp-p (ins-arg0 i)))
                do (let ((raw (loop with r = (ins-arg0 i) with acc = '() with tag = nil
                                    ;; the words the tagged word was made from by
                                    ;; adding a tag (or/add/xor with a constant),
                                    ;; through copies; not the tagged word itself,
                                    ;; which has the object's bits (an alias)
                                    repeat 6 while (tmp-p r)
                                    do (let ((d (tmp-def r)))
                                         (setf r (cond ((null d) nil)
                                                       ((eq (ins-op d) :copy) (ins-arg0 d))
                                                       ((not (member (ins-op d) '(:or :add :xor))) nil)
                                                       ((con-p (ins-arg1 d)) (when (tag-con-p (ins-arg1 d)) (setf tag t)) (ins-arg0 d))
                                                       ((con-p (ins-arg0 d)) (when (tag-con-p (ins-arg0 d)) (setf tag t)) (ins-arg1 d))))
                                         (when (and (tmp-p r) (member (ins-op d) '(:or :add :xor)))
                                           (push r acc)))
                                    ;; an object's tag is odd: no odd constant on
                                    ;; the way, and it is a fixnum step (add 2)
                                    finally (return (and tag acc)))))
                     (dolist (r raw)
                       ;; a word from `objbits` (through copies) is no address
                       ;; (an immediate, NIL's static bits): a fixnum step
                       ;; (objbits, add 2, mkobj) or a static symbol at NIL + disp
                       ;; is no fresh allocation's untagged address (qbcl #37).
                       ;; Nor is a word a foreign (non-Lisp) call returned: the
                       ;; memory is the callee's, not an allocation this
                       ;; function made inside pseudo-atomic (qbcl #37 D9 (b):
                       ;; ALLOCATE-STATIC-VECTOR tags the static-space address
                       ;; a C function returns and stores through it after)
                       (when (and (eq (tmp-cls r) :l)
                                  (not (loop with x = r repeat 8
                                             for d = (and (tmp-p x) (tmp-def x))
                                             while d
                                             do (case (ins-op d)
                                                  (:objbits (return t))
                                                  ;; a Lisp call's mark (:lisp, :lisp-tail,
                                                  ;; :lisp-push) rides in arg1 until abi1
                                                  (:call (return (not (keywordp (ins-arg1 d)))))
                                                  (:copy (setf x (ins-arg0 d)))
                                                  (t (return nil)))))
                                  (or (bs-has (blk-out b) (tmp-id r))
                                      (eq (blk-jmp-arg b) r)
                                      (some (lambda (j) (or (eq (ins-arg0 j) r) (eq (ins-arg1 j) r))) rest)))
                         (gcr-fail fn "the tagged word ~a is used after its mkobj" (tmp-name r)))))))
      ;; not upstream (qbcl #41, P7): with banks, an address into an object
      ;; lasts from just before its use to the use (gcr-remat)
      (when banks (gcr-remat fn taint))
      ;; 4. which values keep their bases alive (the switch), and the misses
      ;; of :a: address operands holding a value derived by arithmetic that
      ;; :a does not count
      (let ((keep (if banks taint (ecase variant (:a taint) (:c deriv)))))
        (dolist (b (fn-blocks fn))
          (dolist (i (blk-ins b))
            (loop for n from 0 for r in (list (ins-arg0 i) (ins-arg1 i))
                  when (and (derived r) (not (tainted r)) (gcr-address-use-p i n))
                    do (incf *gcr-stat-misses*))))
        ;; 5. keep the bases of every such value alive through its uses
        (flet ((kept (r) (and (tmp-p r) (not (obj-p r)) (gethash r keep))))
          (when (plusp (hash-table-count keep))
            (dolist (b (fn-blocks fn))
              (let ((last (make-hash-table :test 'eq)) (ins (coerce (blk-ins b) 'vector)))
                ;; LAST: base -> index of the instruction after which it must still be live
                (flet ((need (r k) (dolist (base (kept r))
                                     (setf (gethash base last) (max k (gethash base last -1))))))
                  (loop for k from 0 below (length ins)
                        for i = (aref ins k)
                        do (let ((at k))
                             ;; a call argument lives through the call; a call's
                             ;; companions (lispval, lispcount; asmval after a
                             ;; target op, qbcl #37 D1) stay next to it
                             (when (arg-op-p (ins-op i))
                               (setf at (or (position :call ins :key #'ins-op :start k) k)))
                             (when (eq (ins-op i) :call) (setf at k))
                             ;; a list op's extra value (qbcl #27 option
                             ;; (c)) is used at the op after its xarg run
                             (when (eq (ins-op i) :xarg)
                               (setf at (or (position :xarg ins :key #'ins-op :start k :test-not #'eq) k)))
                             (loop while (and (< (1+ at) (length ins))
                                              (member (ins-op (aref ins (1+ at))) '(:lispval :lispcount :lispmvstart :blit1 :asmval)))
                                   do (incf at))
                             (need (ins-arg0 i) at) (need (ins-arg1 i) at)))
                  (when (kept (blk-jmp-arg b)) (need (blk-jmp-arg b) (1- (length ins)))))
                (when (plusp (hash-table-count last))
                  (let ((out '()))
                    (loop for k from -1 below (length ins)
                          do (when (>= k 0) (push (aref ins k) out))
                             (maphash (lambda (base at)
                                        (when (= at k)
                                          (incf *gcr-stat-keepalives*)
                                          (push (make-ins :op :keepalive :cls :w :arg0 base) out)))
                                      last))
                    (setf (blk-ins b) (nreverse out))))))))))
    ;; 6. lower: from here on an object is a word
    (dolist (b (fn-blocks fn))
      ;; (with banks `o` stays, for liveness, spill and rega: gcr-lower-banks)
      (dolist (p (blk-phis b))
        (when (and (cls-boxed-p (phi-cls p)) (not (tg-banks)))
          (setf (tmp-boxed (phi-to p)) t (phi-cls p) :l)))
      (dolist (i (blk-ins b))
        (when (and (cls-boxed-p (ins-cls i)) (not (tg-banks)))
          (when (tmp-p (ins-to i)) (setf (tmp-boxed (ins-to i)) t))
          (setf (ins-cls i) :l))
        (when (member (ins-op i) '(:mkobj :objbits))
          (setf (ins-op i) :copy))))
    (when (and (cls-boxed-p (fn-retclass fn)) (not (tg-banks))) (setf (fn-retclass fn) :l))
    (fill-use fn)
    fn))

(defun gcr-count-slots (fn)
  "Instructions that read or write a stack slot (after spill and rega)."
  (let ((n 0))
    (dolist (b (fn-blocks fn) n)
      (dolist (i (blk-ins b))
        (when (or (slot-ref-p (ins-to i)) (slot-ref-p (ins-arg0 i)) (slot-ref-p (ins-arg1 i)))
          (incf n))))))

(defun gcr-write-stats (fn)
  "Append FN's stats line to QBE_GCROOTS_STATS (see above), when it is set and
gcroots saw objects in FN."
  (let ((path (qbe-getenv "QBE_GCROOTS_STATS")))
    (when (and path (plusp (length path)) (equal *gcr-stat-fn* (fn-name fn)))
      ;; one file per process (PATH.<pid>): the suite runs many at once
      (with-open-file (s (format nil "~a.~d" path (sb-unix:unix-getpid))
                         :direction :output :if-exists :append :if-does-not-exist :create)
        (format s "~a ~(~a~) keepalives=~d misses=~d spills=~d~%"
                (fn-name fn) (gcroots-variant) *gcr-stat-keepalives* *gcr-stat-misses*
                (gcr-count-slots fn)))
      (setf *gcr-stat-fn* nil))))

;;; ---------------------------------------------------- register banks (P7)
;;; Not upstream (qbcl #41, P7).  SBCL's precise collectors (arm64, riscv, ...)
;;; know a value's kind by its place: what is in a boxed register or on the
;;; control stack is an object, which the GC may move, rewriting a stack slot
;;; but never a register (an object in a register of an interrupted context is
;;; pinned); what is elsewhere it does not look at.  So on a target with banks
;;; (target.lisp) an object stays class `o` to the end of rega, and an address
;;; into an object is good only while the object is in a register.

(defun gcr-remat (fn taint)
  "Compute each derived pointer (a key of TAINT) again right before every
instruction or jump that uses it, from the objects and words it was computed
from, and drop the original: it then lives from there to its use, across no
call and in one block.  Each copy gets its objects as TMP-BASES."
  (flet ((tainted (r) (and (tmp-p r) (gethash r taint))))
    (let ((defs (make-hash-table :test 'eq)))
      (dolist (b (fn-blocks fn))
        (dolist (i (blk-ins b))
          (when (tainted (ins-to i)) (setf (gethash (ins-to i) defs) i))))
      (dolist (b (fn-blocks fn))
        (let ((out '()) (pending '()) (made (make-hash-table :test 'eq)))
          ;; PENDING: a call's arguments, which stay right before it
          (labels ((again (r)
                     (if (not (tainted r))
                         r
                         (or (gethash r made)
                             (let* ((d (or (gethash r defs) (gcr-fail fn "~a has no definition" (tmp-name r))))
                                    (a0 (again (ins-arg0 d))) (a1 (again (ins-arg1 d)))
                                    (to (newtmp "gcr" (ins-cls d) fn)))
                               (setf (gethash to taint) (gethash r taint)
                                     (tmp-bases to) (gethash r taint)
                                     (gethash r made) to)
                               (push (make-ins :op (ins-op d) :cls (ins-cls d) :to to :arg0 a0 :arg1 a1) out)
                               to))))
                   (use (i)
                     (setf (ins-arg0 i) (again (ins-arg0 i))
                           (ins-arg1 i) (again (ins-arg1 i)))))
            (dolist (i (blk-ins b))
              (cond ((tainted (ins-to i)))     ; the original goes
                    ((or (arg-op-p (ins-op i)) (eq (ins-op i) :xarg))
                     (use i) (push i pending))
                    (t (use i)
                       (setf out (append pending out) pending '())
                       (clrhash made)
                       (push i out))))
            (setf out (append pending out))
            (clrhash made)
            (when (tmp-p (blk-jmp-arg b)) (setf (blk-jmp-arg b) (again (blk-jmp-arg b))))
            (setf (blk-ins b) (nreverse out)))))
      (fill-use fn))))

(defun gcr-check-spill (fn)
  "After spill, before rega, on a target with banks: an object is loaded from
and stored to an object slot and any other word an ordinary one; and between
the computation of an address into an object and its last use no call comes
and the object is not loaded again (the GC may have moved it meanwhile)."
  (flet ((oslot-p (r) (or (>= (slot-ref-n r) +oslot0+)
                          ;; a Lisp function's incoming stack arguments
                          (and (lisp-fn-p fn) (minusp (slot-ref-n r))))))
    (dolist (b (fn-blocks fn))
      (let ((live '()))                 ; the addresses computed and still used
        (loop for (i . rest) on (blk-ins b)
              do (when (and (eq (ins-op i) :load) (slot-ref-p (ins-arg0 i))
                            (not (eq (oslot-p (ins-arg0 i)) (cls-boxed-p (ins-cls i)))))
                   (gcr-fail fn "a slot of the wrong kind is loaded"))
                 (when (and (isstore-op (ins-op i)) (slot-ref-p (ins-arg1 i)) (tmp-p (ins-arg0 i))
                            (not (eq (oslot-p (ins-arg1 i)) (cls-boxed-p (tmp-cls (ins-arg0 i))))))
                   (gcr-fail fn "~a is stored in a slot of the wrong kind" (tmp-name (ins-arg0 i))))
                 (setf live (remove-if-not
                             (lambda (d) (or (eq d (blk-jmp-arg b))
                                             (some (lambda (j) (ins-reads-p j d)) (cons i rest))))
                             live))
                 (dolist (d live)
                   (when (or (eq (ins-op i) :call)
                             (and (tmp-p (ins-to i)) (member (ins-to i) (tmp-bases d))))
                     (when (or (eq d (blk-jmp-arg b)) (some (lambda (j) (ins-reads-p j d)) rest))
                       (gcr-fail fn "~a, an address into an object, is used after the object may have moved"
                                 (tmp-name d)))))
                 (when (and (tmp-p (ins-to i)) (tmp-bases (ins-to i))) (push (ins-to i) live)))))))

(defun ins-reads-p (i tm)
  (flet ((in (r) (or (eq r tm) (and (mem-p r) (or (eq (mem-base r) tm) (eq (mem-index r) tm))))))
    (or (in (ins-arg0 i)) (in (ins-arg1 i)) (member tm (ins-xargs i)))))

(defun gcr-check-rega (fn)
  "After rega, on a target with banks: every instruction of class `o` or `i` writes a
BOXED register or an object slot."
  (dolist (b (fn-blocks fn))
    (dolist (i (blk-ins b))
      (when (and (cls-boxed-p (ins-cls i)) (ins-to i))
        (unless (if (slot-ref-p (ins-to i))
                    (>= (slot-ref-n (ins-to i)) +oslot0+)
                    (= 2 (reg-bank (reg-id (ins-to i)))))
          (gcr-fail fn "an object in ~a" (ins-to i)))))))

(defun gcr-lower-banks (fn)
  "The end of class `o` on a target with banks: after rega an object's place
says what it is, and the emitters see words."
  (gcr-check-rega fn)
  (dolist (b (fn-blocks fn))
    (dolist (i (blk-ins b)) (when (cls-boxed-p (ins-cls i)) (setf (ins-cls i) :l)))))
