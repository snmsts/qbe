;;;; backend.lisp --- M4 backend infrastructure shared by spill / rega / emit.
;;;;
;;;; QBE keeps machine registers in the SAME temp id space as user temps:
;;;; f->tmp[0 .. Tmp0) are register slots (Tmp0 == NBit == 64), user temps
;;;; start at Tmp0.  live.c / spill.c / rega.c all lean on this (the `t >= Tmp0`
;;;; boundary, `v->t[0] |= rglob`, class masks, hint.r = t<Tmp0?t:-1, ...).
;;;;
;;;; The CL mid-end instead keeps user temps at dense ids from 0 and registers
;;;; as separate `reg` structs, which is what made the byte-exact ssa/gvn/gcm/
;;;; isel pipeline clean.  To port spill/rega faithfully we reconcile the two
;;;; ONLY at backend entry: `materialize-regs` prepends Tmp0 register-slot tmps
;;;; and shifts every user temp id by +Tmp0.  Because instruction operands are
;;;; struct pointers (not ids) and liveness bitsets are rebuilt fresh here, this
;;;; touches nothing upstream: the mid-end oracles stay byte-identical.
;;;;
;;;; After materialization a "temp id" t in [0,Tmp0) denotes a register and
;;;; t >= Tmp0 a user temp; fn-tmp[t] is a tmp struct in both cases (register
;;;; slots carry cls/cost/slot/hint for spill & rega).  Instruction operands to
;;;; registers stay `reg` structs (printer renders them "R<id>"); ref<->id
;;;; conversion bridges the two.
;;;;
;;;; Oracles: filllive vs `qbe -dL` "Liveness analysis" (user-temp in/out/gen +
;;;; nlive counts; dumpts hides register bits); fillcost vs `qbe -dS`
;;;; "Spill costs".

(in-package #:qbe)

;;; ------------------------------------------------------ target register model
;;; The register model (register counts/ids, rglob, rsave/rclob, retregs/
;;; argregs/memargs) now lives in the `target` struct (target.lisp); each
;;; target builds its instance in its targ file (amd64: amd64.lisp).  The
;;; generic passes below read it through the `tg-*` accessors.  +tmp0+, kwide,
;;; and reg-fp-p are target-independent and live in target.lisp.

;;; extra bitset ops used by spill/rega (ssa.lisp has make/copy/zero/union/...).
(defun bs-inter (dst src) (declare (simple-bit-vector dst src)) (bit-and dst src dst))    ; dst &= src
(defun bs-diff (dst src) (declare (simple-bit-vector dst src)) (bit-andc2 dst src dst))   ; dst &= ~src
(defun bs-count (bs) (declare (simple-bit-vector bs)) (count 1 bs))
(defun bs-regmask (bs)
  "Integer of the register bits [0,+tmp0+) of BS (QBE's bs->t[0])."
  (let ((m 0)) (do-bset (i bs 0 +tmp0+) (setf m (logior m (ash 1 i)))) m))
(defun bs-set-regmask (bs mask) (dotimes (i +tmp0+) (when (logbitp i mask) (bs-set bs i))))
(defun bs-clr-regmask (bs mask) (dotimes (i +tmp0+) (when (logbitp i mask) (bs-clr bs i))))

;;; ------------------------------------------------------------ ref <-> temp id
;;; An operand is a user temp (tmp struct), a register (reg struct), or other.

(defun ref-tid (r)
  "Temp id of operand R (register id if a reg, shifted user id if a tmp), or NIL."
  (cond ((tmp-p r) (tmp-id r))
        ((reg-p r) (reg-id r))
        (t nil)))

(defun tid-ref (tid fn)
  "The operand denoting temp id TID: a reg struct for a register, else the tmp."
  (if (< tid +tmp0+) (tg-rg tid) (aref (fn-tmp fn) tid)))

;; RMem addressing mode (isel slice d): an operand may be a `mem` struct whose
;; base and index are the live temps contributing to the address.
(defun mem-ref-p (x) (mem-p x))
(defun mem-ref-base (x) (mem-base x))
(defun mem-ref-index (x) (mem-index x))
(defun (setf mem-ref-base) (v x) (setf (mem-base x) v))
(defun (setf mem-ref-index) (v x) (setf (mem-index x) v))

;;; ----------------------------------------------------------- materialize-regs

(defun materialize-regs (fn)
  "Prepend +tmp0+ register-slot temps and shift user temps to ids >= +tmp0+.
Idempotent guard via fn-regs?.  After this, spill/rega/emit see QBE's layout."
  (unless (fn-regs? fn)
    (let* ((old (fn-tmp fn))
           (nuser (fill-pointer old))
           (n (+ +tmp0+ nuser))
           (new (make-array n :adjustable t :fill-pointer n)))
      (dotimes (i +tmp0+)
        (let ((tm (make-tmp nil i)))
          (setf (tmp-cls tm) (if (reg-fp-p i) :d :l))
          (setf (aref new i) tm)))
      (dotimes (i nuser)
        (let ((tm (aref old i)))
          (setf (tmp-id tm) (+ +tmp0+ i))
          ;; tmp-phi is a union-find PARENT temp id; shift it into the new space
          ;; too (else phicls resolves to register slots — breaks rega hints).
          (when (tmp-phi tm) (incf (tmp-phi tm) +tmp0+))
          (setf (aref new (+ +tmp0+ i)) tm)))
      (setf (fn-tmp fn) new (fn-regs? fn) t))))

;;; ------------------------------------------------------------------ filllive
;;; live.c filllive, post-isel (full): register liveness (rglob / RCall
;;; retregs / argregs / caller-save pressure) plus RMem base/index.

(defun tid-bank (tid fn)
  "The register bank of temp or register TID: by its class, or, for a register
on a target with banks (target.lisp), by its mask."
  (cond ((not (tg-banks)) (cls-base (tmp-cls (aref (fn-tmp fn) tid))))
        ((< tid +tmp0+) (reg-bank tid))
        (t (cls-bank (tmp-cls (aref (fn-tmp fn) tid))))))

(defun cls-bank (k)
  (if (and (cls-boxed-p k) (tg-banks)) 2 (cls-base k)))

(defun cls-boxed-p (k)
  "Not upstream (qbcl #41): does class K hold what the collector may look at, a
Lisp object or a tagged immediate (gcroots.lisp)?"
  (or (eq k :o) (eq k :i)))

(defun be-bset (r b nlv fn)
  "live.c bset: record use of operand R in block B, bumping the nlive[] count
for its class the first time it enters B's live-in."
  (let ((tid (ref-tid r)))
    (when tid
      (bs-set (blk-gen b) tid)
      (unless (bs-has (blk-in b) tid)
        (incf (aref nlv (tid-bank tid fn)))
        (bs-set (blk-in b) tid)))))

(defun be-arg-bset (r b nlv fn)
  "As be-bset, but an RMem operand contributes its base and index temps."
  (if (mem-ref-p r)
      (progn (be-bset (mem-ref-base r) b nlv fn)
             (be-bset (mem-ref-index r) b nlv fn))
      (be-bset r b nlv fn)))

(defun call-ins-p (i)
  (and (eq (ins-op i) :call) (call-ref-p (ins-arg1 i))))

(defun be-fill-live (fn)
  "Backend liveness (requires materialize-regs + rpo).  Fills blk in/out/gen
bitsets (over the register+temp id space) and blk-nlive (gp/fp pressure).
Distinct from ssa.lisp's pre-isel fill-live (which omits registers)."
  (let ((nt (fn-ntmp fn)))
    (dolist (b (fn-blocks fn))
      (setf (blk-in b) (bs-make nt) (blk-out b) (bs-make nt) (blk-gen b) (bs-make nt)))
    (let* ((v (bs-make nt)) (u (bs-make nt)) (chg t) (nk (tg-nbanks)) (nlv (make-array nk)) (m (make-array nk)))
      (loop while chg do
        (setf chg nil)
        (loop for n from (1- (fn-nblk fn)) downto 0
              for b = (aref (fn-rpo fn) n) do
          (bs-copy u (blk-out b))
          (when (blk-s1 b) (live-on v b (blk-s1 b)) (bs-union (blk-out b) v))
          (when (blk-s2 b) (live-on v b (blk-s2 b)) (bs-union (blk-out b) v))
          (unless (bs-equal (blk-out b) u) (setf chg t))
          (fill nlv 0)
          (bs-set-regmask (blk-out b) (tg-rglob))                 ; |= rglob
          (bs-copy (blk-in b) (blk-out b))
          (do-bset (tid (blk-in b))
            (incf (aref nlv (tid-bank tid fn))))
          (let ((ja (blk-jmp-arg b)))
            (if (call-ref-p ja)
                (multiple-value-bind (regs ni nf) (tg-retregs (call-ref-val ja))
                  (dolist (rid regs) (bs-set (blk-in b) rid))
                  (replace nlv (regs-by-bank regs ni nf)))
                (be-bset ja b nlv fn)))
          (setf (blk-nlive b) (coerce nlv 'list))
          (dolist (i (reverse (blk-ins b)))
            ;; caller-save pressure across a call (retregs off, argregs on)
            (when (call-ins-p i)
              (multiple-value-bind (rr ni nf) (tg-retregs (call-ref-val (ins-arg1 i)))
                (dolist (rid rr) (bs-clr (blk-in b) rid))
                (map-into nlv #'- nlv (regs-by-bank rr ni nf)))
              (dotimes (k nk)
                (incf (aref nlv k) (bank-nrsave k))
                (when (> (aref nlv k) (nth k (blk-nlive b)))
                  (setf (nth k (blk-nlive b)) (aref nlv k))))
              (multiple-value-bind (ar ni nf) (tg-argregs (call-ref-val (ins-arg1 i)))
                (replace m (regs-by-bank ar ni nf))
                (dolist (rid ar) (bs-set (blk-in b) rid)))
              (dotimes (k nk)
                (decf (aref nlv k) (bank-nrsave k))
                (incf (aref nlv k) (aref m k))))
            (let ((to (ins-to i)))
              (let ((tid (ref-tid to)))
                (when tid
                  (when (bs-has (blk-in b) tid)
                    (decf (aref nlv (tid-bank tid fn))))
                  (bs-set (blk-gen b) tid)
                  (bs-clr (blk-in b) tid))))
            (be-arg-bset (ins-arg0 i) b nlv fn)
            (be-arg-bset (ins-arg1 i) b nlv fn)
            (dolist (x (ins-xargs i)) (be-arg-bset x b nlv fn))   ; qbcl #27 option (c)
            (dotimes (k nk)
              (when (> (aref nlv k) (nth k (blk-nlive b)))
                (setf (nth k (blk-nlive b)) (aref nlv k))))))))))

;;; ------------------------------------------------------------------- fillcost
;;; spill.c fillcost: aggregate loop info at headers, then spill costs + usage.

(defun be-tmpuse (r use loop fn)
  "spill.c tmpuse: attribute a use/def of operand R (recursing into RMem)."
  (cond
    ((mem-ref-p r)
     (be-tmpuse (mem-ref-base r) 1 loop fn)
     (be-tmpuse (mem-ref-index r) 1 loop fn))
    ((and (tmp-p r) (>= (tmp-id r) +tmp0+))
     (let ((tm (aref (fn-tmp fn) (tmp-id r))))
       (if (= use 1) (incf (tmp-nuse tm)) (incf (tmp-ndef tm)))
       (incf (tmp-cost tm) loop)))))

(defun fill-cost (fn)
  "Spill costs + usage info (requires rpo, preds, loop weights)."
  ;; aggregate looping info at loop headers into hd->gen / hd->nlive
  (loopiter fn
    (lambda (hd b)
      (bs-union (blk-gen hd) (blk-gen b))
      (dotimes (k (tg-nbanks))
        (when (> (nth k (blk-nlive b)) (nth k (blk-nlive hd)))
          (setf (nth k (blk-nlive hd)) (nth k (blk-nlive b)))))))
  (let ((tmps (fn-tmp fn)))
    (dotimes (t* (fn-ntmp fn))
      (let ((tm (aref tmps t*)))
        (setf (tmp-cost tm) (if (< t* +tmp0+) most-positive-fixnum 0)
              (tmp-nuse tm) 0 (tmp-ndef tm) 0)))
    (dolist (b (fn-blocks fn))
      (dolist (p (blk-phis b))
        (let ((tm (aref tmps (tmp-id (phi-to p)))))
          (be-tmpuse (phi-to p) 0 0 fn)
          (dolist (pa (phi-args p))
            (let ((n (blk-loop (car pa))))
              (incf (tmp-cost tm) n)
              (be-tmpuse (cdr pa) 1 n fn)))))
      (let ((n (blk-loop b)))
        (dolist (i (blk-ins b))
          (be-tmpuse (ins-to i) 0 n fn)
          (be-tmpuse (ins-arg0 i) 1 n fn)
          (be-tmpuse (ins-arg1 i) 1 n fn)
          (dolist (x (ins-xargs i)) (be-tmpuse x 1 n fn)))   ; qbcl #27 option (c)
        (be-tmpuse (blk-jmp-arg b) 1 n fn)))))

;;; ------------------------------------------- held argument homes (qbcl #11)
;;; Not upstream (qbcl docs/debug-info-study.md 19.4 option 3 and 20.5 option
;;; 3; SBCL-EXTENSIONS.md A12).  `lisp holdargs N [count] function ...`
;;; (parse.lisp, fn-argholds): each of the function's first N parameters, and
;;; with `count` the incoming argument count, has ONE home from the function's
;;; entry until its entry range ends, the way SBCL keeps an XEP's argument in
;;; one place for the whole XEP.
;;;
;;; The entry range is the start block and every block reachable from it
;;; without entering a block that holds a :range-end target op (qbcl's
;;; `lamstart.K`, where the next lambda starts: target-ops.lisp), leaving out
;;; `argcheck`'s @bad (A11: the prologue enters it with the entry state,
;;; before the start block runs).  The :range-end blocks it reaches are its
;;; exits.  Other layout segments the range reaches (the entry's own
;;; elsewhere code, such as an allocation's slow path that jumps back) are
;;; part of it, as SBCL's XEP covers its elsewhere code.  Nothing outside the range may enter it, nor an exit
;;; (refused: a producer gives such an exit a block of its own).
;;;
;;; A value's home is where the caller passed it (target-arg-holds: its
;;; register, or its incoming stack slot), unless the range's own code writes
;;; that register: an explicit definition, or a call (it clobbers every
;;; caller-save register).  Then the start block stores the register into a
;;; fresh stack slot of the function's own, first thing, and that slot is the
;;; home: as SBCL moves such an argument to another home before using its
;;; register.  `holdready` follows those stores; the encoder reports every
;;; value's home there (:arg-homes).
;;;
;;; A register home is kept by a code-less `hold` mark reading it at each
;;; exit (right after the :range-end op) and at the end of each range block
;;; without a successor (hlt, ret).  Liveness then has it live through the
;;; whole range, spill counts it there, and rega gives that register to no
;;; temp there (and moves a temp it gave the register after the mark out of
;;; it, at the mark).  A stack home is only ever read: qbe-cl stores to an
;;; incoming argument slot only for a tail call, and the moved homes are
;;; slots nothing else is given.  argholds-check, after rega, refuses the
;;; function if anything in the range writes a home anyway.  Stores through a
;;; pointer the IL computes are the IL's own business.

(defun argholds-range (fn)
  "FN's entry range (see above): (values BLOCKS EXITS IN), BLOCKS from the
start block on, EXITS the :range-end blocks it reaches, IN a table of BLOCKS."
  (let* ((start (fn-start fn))
         (bad (and (eq (blk-jmp-type start) :argcheck) (blk-s2 start)))
         (in (make-hash-table :test 'eq)) (exits '()) (order '()) (work (list start)))
    (setf (gethash start in) t)
    (loop while work do
      (let ((b (pop work)))
        (push b order)
        (dolist (s (list (blk-s1 b) (blk-s2 b)))
          (when (and s (not (eq s bad)) (not (gethash s in)) (not (member s exits)))
            (if (blk-range-end-p s)
                (push s exits)
                (progn (setf (gethash s in) t) (push s work)))))))
    (values (nreverse order) (nreverse exits) in)))

(defun ins-reg-writes (i)
  "The registers (ids) instruction I writes, after isel: its result when that
is a register, every caller-save register for a call, both of a swap's."
  (let ((w '()))
    (when (reg-p (ins-to i)) (push (reg-id (ins-to i)) w))
    (when (eq (ins-op i) :call) (loop for r across (tg-rsave) do (pushnew r w)))
    (when (eq (ins-op i) :swap)
      (dolist (a (list (ins-arg0 i) (ins-arg1 i))) (when (reg-p a) (pushnew (reg-id a) w))))
    w))

(defun argholds-new-slot (fn loc &optional count)
  "A fresh 8-byte stack slot (an even slot number, as spill's) of FN's own, for
what is in the register LOC: with banks, an object's register gives an object slot, and so does the
argument COUNT, a fixnum."
  (when (and (tg-banks) (or count (logbitp (reg-id loc) (aref (tg-banks) 2))))
    (incf (fn-oslot fn) 2)
    (return-from argholds-new-slot (+ +oslot0+ (- (fn-oslot fn) 2))))
  (let ((s (fn-slot fn)))
    (when (oddp s) (incf s))
    (setf (fn-slot fn) (+ s 2))
    s))

(defun argholds-mark-p (i) (member (ins-op i) '(:hold :holdready)))

(defun argholds-plan (fn)
  "After isel (registers materialized, CFG filled): FN's held homes (see
above) -- the stores of the moved values and `holdready` first in the start
block, a `hold` mark at each exit and at each range block's end without a
successor -- in fn-argholds-plan.  Nothing for a function without
`holdargs`."
  (let ((h (fn-argholds fn)))
    (when h
      (multiple-value-bind (range exits in) (argholds-range fn)
        (dolist (b (append range exits))
          (dolist (p (blk-preds b))
            (unless (gethash p in)
              (error "qbe: holdargs: @~a (~:[in~;an exit of~] the entry's range) is also reached from @~a, ~
                      outside the range; give it a block of its own (~a)"
                     (blk-name b) (member b exits) (blk-name p) (fn-name fn)))))
        (let ((written '()) (homes '()) (stores '()) (held 0))
          (dolist (b range)
            (dolist (i (blk-ins b)) (dolist (r (ins-reg-writes i)) (pushnew r written))))
          (dolist (k (append (loop for j below (car h) collect j) (and (cdr h) (list :count))))
            (let ((loc (funcall (target-arg-holds *target*) fn k)))
              (cond ((and (reg-p loc) (member (reg-id loc) written))
                     (let ((s (make-slot-ref (argholds-new-slot fn loc (eq k :count)))))
                       (push (make-ins :op :storel :cls :w :arg0 loc :arg1 s) stores)
                       (push (list k s t) homes)))
                    (t (when (reg-p loc) (setf held (logior held (ash 1 (reg-id loc)))))
                       (push (list k loc nil) homes)))))
          (let ((start (fn-start fn))
                (marks (loop for r below +tmp0+ when (logbitp r held) collect (tg-rg r))))
            (setf (blk-ins start)
                  (append (nreverse stores) (list (make-ins :op :holdready :cls :w)) (blk-ins start)))
            (when marks
              (dolist (x exits)
                (let ((at (position-if (lambda (i) (let ((d (target-op (ins-op i)))) (and d (target-op-range-end d))))
                                       (blk-ins x))))
                  (setf (blk-ins x) (append (subseq (blk-ins x) 0 (1+ at))
                                            (list (make-ins :op :hold :cls :w :xargs (copy-list marks)))
                                            (subseq (blk-ins x) (1+ at))))))
              (dolist (b range)
                (unless (or (blk-s1 b) (blk-s2 b))
                  (setf (blk-ins b) (append (blk-ins b) (list (make-ins :op :hold :cls :w :xargs (copy-list marks))))))))
            (setf (fn-argholds-plan fn)
                  (list :homes (nreverse homes) :held held :blocks (append range exits)))))))))

(defun argholds-live-regs (fn b)
  "The held registers that may be live where block B starts (spill's check
of what is in registers at a block's start): FN's held mask in its entry
range and at its exits, else 0."
  (let ((p (fn-argholds-plan fn)))
    (if (and p (member b (getf p :blocks))) (getf p :held) 0)))

(defun argholds-check (fn)
  "After rega: refuse FN if an instruction in its entry range (recomputed:
rega's edge blocks are in it) writes a held home -- a held register, a moved
home's slot (but by its own store, before `holdready`), an incoming stack
slot that is a home."
  (let ((p (fn-argholds-plan fn)))
    (when p
      (let* ((held (getf p :held))
             (slots (loop for (nil home) in (getf p :homes)
                          when (slot-ref-p home) collect (slot-ref-n home))))
        (flet ((no (b i what)
                 (error "qbe: holdargs: ~a in @~a writes ~a, a held home inside the entry's range (~a)"
                        (op-name (ins-op i)) (blk-name b) what (fn-name fn)))
               (store-slot (i)
                 (let ((a (ins-arg1 i)))
                   (and (member (ins-op i) '(:storeb :storeh :storew :storel :stores :stored :storev))
                        (cond ((slot-ref-p a) (slot-ref-n a))
                              ((and (mem-ref-p a) (slot-ref-p (mem-ref-base a))) (slot-ref-n (mem-ref-base a))))))))
          (multiple-value-bind (range exits) (argholds-range fn)
            (dolist (b range)
              (let ((ready (not (eq b (fn-start fn)))))
                (dolist (i (blk-ins b))
                  (when (eq (ins-op i) :holdready) (setf ready t))
                  (dolist (r (ins-reg-writes i))
                    (when (logbitp r held) (no b i (format nil "register ~d" r))))
                  (let ((s (store-slot i)))
                    (when (and s (member s slots) (or ready (minusp s)))
                      (no b i (format nil "slot ~d" s)))))))
            (dolist (x exits)
              (loop for i in (blk-ins x)
                    until (eq (ins-op i) :hold)
                    do (dolist (r (ins-reg-writes i))
                         (when (logbitp r held) (no x i (format nil "register ~d" r))))))))))))
