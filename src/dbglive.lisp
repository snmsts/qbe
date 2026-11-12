;;;; dbglive.lisp --- where the live values are at marked points (not upstream)
;;;;
;;;; qbcl #11 S3 (option (A) of qbcl docs/debug-info-study.md, the user's
;;;; decision of 2026-11-13).  SBCL's debugger shows a frame's variables from
;;;; a table the compiler writes: at each code location (a call's return, a
;;;; trap) which variables are live and where each is (a register or a stack
;;;; slot).  qbcl's translator knows which variables SBCL would show at a
;;;; point; only the register allocator knows where their values are.  So an
;;;; instruction marked `ctx N` is a debug point, and qbe-cl reports, for each
;;;; temp live there, the temp's name and its location.
;;;;
;;;; Which instructions are points (the mark's namespace in parentheses):
;;;;   - a `call lisp` with `ctx N` (:loc): the state right after the call, at
;;;;     its return address (:after);
;;;;   - a target op declared with :ctx (target-ops.lisp) and marked (:loc):
;;;;     :before -- the state as the op starts (a trap: the registers the
;;;;     signal context holds) -- or :after -- right after the call the op's
;;;;     isel lowers it to (an assembly-routine call; the isel function moves
;;;;     the mark onto that `call`, which then is the point);
;;;;   - a float instruction with `ctx N` (:float), :before (where the SIMD
;;;;     exception faults).
;;;;
;;;; Which temps, in three steps:
;;;;   1. DBG-SNAPSHOT, right after SSA construction: the temps live at the
;;;;      point.  Right after renaming, at most one version of an IL temp is
;;;;      live at a point (a later read of the name reads the version that
;;;;      reaches it, which is the one current at the point), so each temp
;;;;      recorded is the value its IL name has there.
;;;;   2. Later passes may replace a temp by an equal value (gvn's
;;;;      replaceuses, recorded in fn-dbg-repl by the temp) or move or delete
;;;;      instructions.  DBG-FINAL-LIVE, on the final instructions before
;;;;      spilling, keeps the recorded temps whose value -- the temp itself or
;;;;      what replaced it -- is still live at the point.  A value that is live
;;;;      there was computed on every path to it (strict SSA), so its location
;;;;      holds it.
;;;;   3. rega (DBG-REGA-NOTE, rega.lisp) gives each kept value its location
;;;;      there: its spill slot if it has one (spill writes a temp's slot right
;;;;      after its one definition and nothing else writes it, so the slot holds
;;;;      the value wherever the value is live), else its register at that
;;;;      point.  Across a call every live temp has a slot (spill.lisp: all
;;;;      allocatable registers are caller-save on amd64_sbcl).
;;;; The encoder reports each point once (amd64-encode.lisp enc-note-dbg).  A
;;;; point whose mark ended up on more than one machine instruction is not
;;;; reported: its locations could differ.
;;;;
;;;; Nothing here changes the code: the passes only read.  Functions without a
;;;; marked instruction do none of it (fn-dbg stays NIL).

(in-package #:qbe)

(defstruct (dbg-point (:constructor make-dbg-point (kind)))
  kind            ; :before or :after
  (temps '())     ; step 1: the temps live at the point
  (pairs '())     ; step 2: (temp . value-temp) per recorded temp still live
  (locs '())      ; step 3: (temp value-temp ref) per pair, ref a reg or slot-ref
  (nsnap 0)       ; instructions that carried the mark at each step: a mark
  (nfinal 0)      ; seen twice (an instruction duplicated) is not reported
  (nrega 0))

(defun dbg-kind (i)
  "The debug point kind of I, an instruction with a ctx mark (see the file header)."
  (let* ((op (ins-op i)) (d (target-op op)))
    (cond ((eq op :call) :after)
          (d (target-op-ctx d))
          (t :before))))

(defun dbg-key (i)
  "The key of I's debug point in fn-dbg: (namespace . mark).  A call or a
declared target op marks a :loc point, any other instruction (a float one) a
:float point -- before and after isel alike."
  (let ((op (ins-op i)))
    (cons (if (or (eq op :call) (target-op op)) :loc :float) (ins-ctx i))))

(defun dbg-fn-marked-p (fn)
  (dolist (b (fn-blocks fn) nil)
    (when (some #'ins-ctx (blk-ins b)) (return t))))

(defun dbg-live-out (fn)
  "Pre-isel liveness (as ssa.lisp fill-live) without touching the blocks:
a vector, by block id, of the temps live at each block's end."
  (let* ((n (fn-ntmp fn)) (nb (fn-nblk fn))
         (in (make-array nb)) (out (make-array nb)) (chg t))
    (dotimes (k nb) (setf (aref in k) (bs-make n) (aref out k) (bs-make n)))
    (flet ((live-on* (v b s)
             (bs-copy v (aref in (blk-id s)))
             (dolist (p (blk-phis s))
               (when (tmp-p (phi-to p)) (bs-clr v (tmp-id (phi-to p)))))
             (dolist (p (blk-phis s))
               (dolist (pa (phi-args p))
                 (when (and (eq (car pa) b) (tmp-p (cdr pa)))
                   (bs-set v (tmp-id (cdr pa))))))))
      (let ((v (bs-make n)))
        (loop while chg do
          (setf chg nil)
          (loop for k from (1- nb) downto 0
                for b = (aref (fn-rpo fn) k) do
            (let* ((o (aref out (blk-id b))) (u (bs-copy-new o)) (i* (aref in (blk-id b))))
              (when (blk-s1 b) (live-on* v b (blk-s1 b)) (bs-union o v))
              (when (blk-s2 b) (live-on* v b (blk-s2 b)) (bs-union o v))
              (unless (bs-equal o u) (setf chg t))
              (bs-copy i* o)
              (when (tmp-p (blk-jmp-arg b)) (bs-set i* (tmp-id (blk-jmp-arg b))))
              (dolist (i (reverse (blk-ins b)))
                (when (tmp-p (ins-to i)) (bs-clr i* (tmp-id (ins-to i))))
                (dolist (tid (dbg-ins-uses i)) (bs-set i* tid))))))))
    out))

(defun dbg-ins-uses (i)
  "Temp ids I reads: its operands (and the base and index of a memory
operand) and its xargs."
  (let ((r '()))
    (flet ((ref (a)
             (cond ((tmp-p a) (push (tmp-id a) r))
                   ((mem-p a)
                    (when (tmp-p (mem-base a)) (push (tmp-id (mem-base a)) r))
                    (when (tmp-p (mem-index a)) (push (tmp-id (mem-index a)) r))))))
      (ref (ins-arg0 i)) (ref (ins-arg1 i))
      (dolist (x (ins-xargs i)) (ref x)))
    r))

(defun dbg-walk (fn outs fun)
  "Walk FN's blocks backward from OUTS (block id -> live-out bitset), calling
FUN with each marked instruction, its kind and the temps live at its point
(after it for :after, before it for :before; a bitset FUN must not keep)."
  (loop for k below (fn-nblk fn)
        for b = (aref (fn-rpo fn) k) do
    (let ((v (bs-copy-new (aref outs (blk-id b)))))
      (when (tmp-p (blk-jmp-arg b)) (bs-set v (tmp-id (blk-jmp-arg b))))
      (dolist (i (reverse (blk-ins b)))
        (let ((kind (and (ins-ctx i) (dbg-kind i))))
          (when (eq kind :after)
            ;; what the instruction defines is not a value at its return
            (let ((to (and (tmp-p (ins-to i)) (tmp-id (ins-to i)))))
              (if (and to (bs-has v to))
                  (progn (bs-clr v to) (funcall fun i kind v) (bs-set v to))
                  (funcall fun i kind v))))
          (when (tmp-p (ins-to i)) (bs-clr v (tmp-id (ins-to i))))
          (dolist (tid (dbg-ins-uses i)) (bs-set v tid))
          (when (eq kind :before) (funcall fun i kind v)))))))

(defun dbg-snapshot (fn)
  "Step 1 (file header): right after SSA construction (needs rpo), record the
temps live at each marked instruction in a fresh fn-dbg; NIL there when FN
has none."
  (setf (fn-dbg fn) nil (fn-dbg-repl fn) nil)
  (when (dbg-fn-marked-p fn)
    (let ((tbl (make-hash-table :test 'equal)) (n (fn-ntmp fn)))
      (dbg-walk fn (dbg-live-out fn)
                (lambda (i kind v)
                  (let ((p (or (gethash (dbg-key i) tbl)
                               (setf (gethash (dbg-key i) tbl) (make-dbg-point kind)))))
                    (incf (dbg-point-nsnap p))
                    ;; before isel the id space has no registers yet
                    ;; (materialize-regs): every id is a temp
                    (setf (dbg-point-temps p)
                          (loop for tid from 0 below n
                                when (bs-has v tid) collect (aref (fn-tmp fn) tid))))))
      ;; keyed by the temp itself: materialize-regs renumbers the ids
      (setf (fn-dbg fn) tbl
            (fn-dbg-repl fn) (make-hash-table :test 'eq)))))

(defun dbg-resolve (fn tm)
  "The value TM's uses read now: TM, or what gvn replaced it with (a temp or a
constant), following replacements."
  (let ((r tm) (repl (fn-dbg-repl fn)))
    (loop repeat 1000
          while (and (tmp-p r) repl (nth-value 1 (gethash r repl)))
          do (setf r (gethash r repl)))
    r))

(defun dbg-final-live (fn)
  "Step 2 (file header): after the backend liveness (be-fill-live), before
spill: keep each point's recorded temps whose value is a temp live there."
  (when (fn-dbg fn)
    (dbg-walk fn (let ((v (make-array (fn-nblk fn))))
                   (dotimes (k (fn-nblk fn) v)
                     (let ((b (aref (fn-rpo fn) k))) (setf (aref v (blk-id b)) (blk-out b)))))
              (lambda (i kind v)
                (declare (ignore kind))
                (let ((p (gethash (dbg-key i) (fn-dbg fn))))
                  (when p
                    (incf (dbg-point-nfinal p))
                    (setf (dbg-point-pairs p)
                          (loop for tm in (dbg-point-temps p)
                                for r = (dbg-resolve fn tm)
                                when (and (tmp-p r) (< (tmp-id r) (length v)) (bs-has v (tmp-id r)))
                                  collect (cons tm r)))))))))

(defun dbg-point-reportable-p (p)
  "Was P's mark on exactly one instruction at every step?"
  (and p (= 1 (dbg-point-nsnap p) (dbg-point-nfinal p) (dbg-point-nrega p))))
