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
;;;;      holds it.  When neither is live there, another temp may still hold
;;;;      the same value (qbcl #11, docs/debug-info-study.md 26.4 option 2):
;;;;      the value's own `copy` source, that one's source and so on, or a
;;;;      temp defined as a `copy` of one of those.  By then isel has made
;;;;      `dbgkeep` and gcroots `objbits` plain copies.  Each such temp is
;;;;      defined once, so wherever it is live it holds the value; the first
;;;;      one live at the point is kept instead (DBG-SAME-VALUE-LIVE).
;;;;      Two recorded temps may then share one location (as with gvn's
;;;;      replacement): a client that writes a value there changes both.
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
;;;; Start points (qbcl #11, docs/debug-info-study.md 12.6 option (ii), the
;;;; user's decision of 2026-11-13): SBCL also has variables valid at every pc
;;;; past a debug fun's start, without code locations or live sets (its
;;;; environment-live ones, whose TN keeps one location for the whole
;;;; function).  A target op declared :ctx :start and marked is the function's
;;;; start point (qbcl: the debug fun's start).  There qbe-cl reports, instead
;;;; of every live value, the IL temps whose value is in one stack slot at
;;;; every pc from the op on: a temp the IL defines once (so its name has one
;;;; version: SSA does not rename it) whose value -- the temp, what gvn
;;;; replaced it with, or a temp of the same value through copies (step 2) --
;;;; is live at the op in the final code and has a spill slot.  The op must
;;;; be in the start block, which no edge enters: then a value live there
;;;; was defined in that block before the op, spill stored it to its slot
;;;; right after that definition, nothing else writes the slot,
;;;; slots are never shared or reused, and every pc past the op in the
;;;; function's code is reached only through the op -- except the code of an
;;;; `argcheck`'s @bad block (amd64-sbcl.lisp, SBCL-EXTENSIONS.md A11), which
;;;; the prologue enters before the start block runs: there no slot is written
;;;; yet, and a client must not take the report as valid at those pcs.  The temps live there that
;;;; do not qualify are reported with the reason: :versions (the IL defines the
;;;; name more than once), :no-slot (the value stays in registers), :gone (gvn
;;;; made it a constant, or it is not live at the op in the final code),
;;;; :not-start (the op is not in an entry-less start block).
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
  (nrega 0)
  ;; start points (file header): T, :bad (not in an entry-less start block)
  ;; or NIL (not a start point); the recorded temps the IL defines once; and
  ;; (temp reason) per recorded temp not reported
  (start nil)
  (single '())
  (skipped '()))

(defun dbg-kind (i)
  "The debug point kind of I, an instruction with a ctx mark (see the file header)."
  (let* ((op (ins-op i)) (d (target-op op)))
    (cond ((eq op :call) :after)
          ;; a start point is the state as the op starts
          (d (let ((c (target-op-ctx d))) (if (eq c :start) :before c)))
          (t :before))))

(defun dbg-start-op-p (i)
  "Is I a target op declared :ctx :start (a start point, file header)?"
  (let ((d (target-op (ins-op i)))) (and d (eq (target-op-ctx d) :start))))

(defun dbg-in-start-block-p (fn key)
  "Is the instruction marked KEY in FN's start block, which no edge enters?"
  (let ((s (fn-start fn)))
    (and s (null (blk-preds s))
         (some (lambda (j) (and (ins-ctx j) (equal (dbg-key j) key))) (blk-ins s)))))

(defun dbg-key (i)
  "The key of I's debug point in fn-dbg: (namespace . mark).  A :ctx :start
target op marks a :start point, a call or another declared target op a :loc
point, any other instruction (a float one) a :float point -- before and after
isel alike."
  (let ((op (ins-op i)))
    (cons (cond ((dbg-start-op-p i) :start)
                ((or (eq op :call) (target-op op)) :loc)
                (t :float))
          (ins-ctx i))))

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

(defun dbg-snapshot (fn &optional (n0 0))
  "Step 1 (file header): right after SSA construction (needs rpo), record the
temps live at each marked instruction in a fresh fn-dbg; NIL there when FN
has none.  N0: the number of temps before SSA construction (its versions come
after them), for start points: a temp below it with one definition is one the
IL defines once, which SSA did not rename."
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
                                when (bs-has v tid) collect (aref (fn-tmp fn) tid)))
                    (when (dbg-start-op-p i)
                      (setf (dbg-point-start p) (if (dbg-in-start-block-p fn (dbg-key i)) t :bad)
                            (dbg-point-single p)
                            (loop for tm in (dbg-point-temps p)
                                  when (and (< (tmp-id tm) n0) (= (tmp-ndef tm) 1)) collect tm))))))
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

(defun dbg-copy-graph (fn)
  "For DBG-FINAL-LIVE: FN's copies from one temp to another, as two tables:
BACK, a temp -> the temp it is a copy of; FWD, a temp -> the temps that are
copies of it, in instruction order.  Only temps (not registers) that have
exactly one definition, and only copies whose two sides have the same width
(w, l -- `o` is already `l` here --, s, d): such a copy has its source's
value wherever it is live."
  (let ((ndef (make-hash-table :test 'eq)) (cls (make-hash-table :test 'eq))
        (back (make-hash-table :test 'eq)) (fwd (make-hash-table :test 'eq)))
    (flet ((def (x c) (when (tmp-p x) (incf (gethash x ndef 0)) (setf (gethash x cls) c)))
           (width (c) (if (member c '(:l :o :i)) :l c)))
      (dolist (b (fn-blocks fn))
        (dolist (p (blk-phis b)) (def (phi-to p) (phi-cls p)))
        (dolist (i (blk-ins b)) (def (ins-to i) (ins-cls i))))
      (dolist (b (fn-blocks fn))
        (dolist (i (blk-ins b))
          (let ((y (ins-to i)) (x (ins-arg0 i)))
            (when (and (eq (ins-op i) :copy) (tmp-p y) (tmp-p x)
                       (>= (tmp-id y) +tmp0+) (>= (tmp-id x) +tmp0+)
                       (eql (gethash y ndef) 1) (eql (gethash x ndef) 1)
                       (eq (width (gethash y cls)) (width (gethash x cls))))
              (setf (gethash y back) x)
              (push y (gethash x fwd))))))
      (maphash (lambda (x ys) (setf (gethash x fwd) (nreverse ys))) fwd))
    (values back fwd)))

(defun dbg-same-value-live (r v back fwd)
  "A temp live in V (a bitset) that holds R's value: R itself; else the
nearest of R's copy sources (BACK, followed back); else, breadth first from
R and those sources in that order, a temp that is a copy of one of them
(FWD).  NIL if none is live."
  (flet ((live (x) (and (< (tmp-id x) (length v)) (bs-has v (tmp-id x)))))
    (let ((chain (loop with seen = '()
                       for x = r then (gethash x back)
                       while (and x (not (member x seen)))
                       do (push x seen) collect x)))
      (or (find-if #'live chain)
          (let ((seen (make-hash-table :test 'eq)) (queue chain))
            (dolist (x chain) (setf (gethash x seen) t))
            (loop while queue
                  do (let ((x (pop queue)))
                       (dolist (y (gethash x fwd))
                         (unless (gethash y seen)
                           (setf (gethash y seen) t)
                           (when (live y) (return-from dbg-same-value-live y))
                           (setf queue (append queue (list y))))))))))))

(defun dbg-final-live (fn)
  "Step 2 (file header): after the backend liveness (be-fill-live), before
spill: keep each point's recorded temps whose value -- the temp, what gvn
replaced it with, or a temp of the same value through copies -- is a temp
live there."
  (when (fn-dbg fn)
    (multiple-value-bind (back fwd) (dbg-copy-graph fn)
      (dbg-walk fn (let ((v (make-array (fn-nblk fn))))
                     (dotimes (k (fn-nblk fn) v)
                       (let ((b (aref (fn-rpo fn) k))) (setf (aref v (blk-id b)) (blk-out b)))))
                (lambda (i kind v)
                  (declare (ignore kind))
                  (let ((p (gethash (dbg-key i) (fn-dbg fn))))
                    (when p
                      (incf (dbg-point-nfinal p))
                      ;; a start point still in an entry-less start block
                      (when (and (eq (dbg-point-start p) t)
                                 (not (dbg-in-start-block-p fn (dbg-key i))))
                        (setf (dbg-point-start p) :bad))
                      (setf (dbg-point-pairs p)
                            (loop for tm in (dbg-point-temps p)
                                  for r = (dbg-resolve fn tm)
                                  for s = (and (tmp-p r) (dbg-same-value-live r v back fwd))
                                  when s collect (cons tm s))))))))))

(defun dbg-point-reportable-p (p)
  "Was P's mark on exactly one instruction at every step?"
  (and p (= 1 (dbg-point-nsnap p) (dbg-point-nfinal p) (dbg-point-nrega p))))

(defun dbg-report (fn i kind location)
  "What an encoder reports of FN's instruction I as a debug point of KIND
(amd64-encode.lisp enc-note-dbg): (values pseudo-fixup-kind addend), or NIL.
LOCATION writes a location, a function of (ref class)."
  (let ((p (and (fn-dbg fn) (ins-ctx i) (gethash (dbg-key i) (fn-dbg fn)))))
    (when (and p (eq (dbg-point-kind p) kind) (dbg-point-reportable-p p))
      (let ((key (dbg-key i))
            (entries (loop for (tm r loc) in (dbg-point-locs p)
                           collect (list (tmp-name tm) (funcall location loc (tmp-cls r))))))
        (if (dbg-point-start p)
            (values :debug-start
                    (list (cdr key) entries
                          (loop for (tm reason) in (dbg-point-skipped p) collect (list (tmp-name tm) reason))))
            (values :debug-live (list (car key) (cdr key) entries)))))))

;;;; Slot reports (qbcl #11, docs/debug-info-study.md 31: SBCL's closure-save).
;;;; Some debug values do not belong to a temp but to a stack slot the IL
;;;; manages itself: an `alloc` in the start block whose address it stores
;;;; through.  SBCL's closure-save is one (the closure pointer, stored once
;;;; at the entry into a slot nothing else writes, read by the debugger from
;;;; the debug fun's start on); a non-local-exit function's volatile slots
;;;; are another kind.  `dbgslot %s, N` (an op without code) asks for the
;;;; frame location of %s, a fixed-size alloc of the start block, reported
;;;; under the client's key N (an integer).  The location is all qbe-cl
;;;; says: what the slot holds and from which pc on is the IL's business (its
;;;; own stores).  The op reads %s's address as an ordinary argument, so the
;;;; slot escapes: promote does not turn it into a temp, and coalesce
;;;; neither drops its stores nor shares it with another slot.  The fixed
;;;; slots are assigned by isel (amd64: assign-fast-locals); the target's isel
;;;; replaces the operand by the slot (DBG-SLOT-OF) and the encoder reports it
;;;; (amd64-encode.lisp enc-note-dbg-slot).  Nothing else changes: no code for
;;;; the op, the stores are the IL's.

(defun dbg-slot-of (r)
  "The fixed stack slot of R, the operand of a `dbgslot` (file part \"Slot
reports\"): R must be a temp that isel gave a slot of the start block's
constant-size allocs."
  (unless (and (tmp-p r) (/= (tmp-slot r) -1))
    (error "qbe: dbgslot: ~a is not a fixed-size alloc of the start block"
           (if (tmp-p r) (format nil "%~a" (tmp-name r)) r)))
  (tmp-slot r))

(defun dbg-slot-key (k)
  "The key of a `dbgslot`: K must be an integer constant."
  (unless (and (con-p k) (eq (con-kind k) :bits) (integerp (con-value k)))
    (error "qbe: dbgslot: the key must be an integer constant"))
  (con-value k))
