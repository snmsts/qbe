;;;; cfg.lisp --- control-flow analysis (mirrors cfg.c)
;;;;
;;;; fill-rpo   : DFS post-order -> reverse-postorder ids; prunes unreachable
;;;; fill-preds : predecessor lists
;;;; fill-dom   : immediate dominators (Cooper-Harvey-Kennedy) + dom-tree kids
;;;; fill-fron  : dominance frontier
;;;;
;;;; These are pure data->data annotations on the IR.  The dominator tree is
;;;; oracle-checked against `qbe -dN`'s "> Dominators:" dump (test/dom.lisp).

(in-package #:qbe)

(defun keep-boundaries (fn live)
  "Not upstream (qbcl #41, P6e): FN's layout is about to lose the blocks not in
LIVE.  A :boundary op (target-ops.lisp) in one of them starts a layout segment
that may have live blocks left: it moves to the head of the segment's first
live block (an error trap proved unreachable took the start of the elsewhere
code with it).  A segment with no live block has no start."
  (let ((moved '()))
    (dolist (b (fn-blocks fn))
      (let ((own (remove-if-not (lambda (i) (let ((d (target-op (ins-op i)))) (and d (target-op-boundary d))))
                                (blk-ins b))))
        (when own (setf moved '()))     ; a new segment
        (cond ((not (gethash b live)) (when own (setf moved own)))
              (moved (setf (blk-ins b) (append moved (blk-ins b)) moved '())))))))

(defun fill-rpo (fn)
  "Number reachable blocks in reverse-postorder, build FN's rpo vector, and
drop unreachable blocks from the layout list."
  (let ((visited (make-hash-table :test 'eq)) (po 0))
    (labels ((rec (b)
               (when (and b (not (gethash b visited)))
                 (setf (gethash b visited) t)
                 ;; s1 before s2 (loop-ordering swap only matters post-fillloop,
                 ;; which does not run before ssa; loop=0 here => no swap).
                 (rec (blk-s1 b))
                 (rec (blk-s2 b))
                 (setf (blk-id b) po)          ; postorder number, fixed up below
                 (incf po))))
      (rec (fn-start fn)))
    (let ((rpo (make-array po)))
      (keep-boundaries fn visited)
      ;; cfg.c fillrpo's edgedel: a phi of a live block loses the arguments
      ;; that came from the blocks dropped here
      (dolist (b (fn-blocks fn))
        (unless (gethash b visited)
          (dolist (s (list (blk-s1 b) (blk-s2 b)))
            (when (and s (gethash s visited))
              (dolist (p (blk-phis s))
                (setf (phi-args p) (remove b (phi-args p) :key #'car :test #'eq)))))))
      (setf (fn-blocks fn) (remove-if-not (lambda (b) (gethash b visited)) (fn-blocks fn)))
      (dolist (b (fn-blocks fn))
        (setf (blk-id b) (- po (blk-id b) 1))
        (setf (aref rpo (blk-id b)) b))
      (setf (fn-rpo fn) rpo (fn-nblk fn) po)
      ;; relink the layout chain to the surviving blocks (QBE's fillrpo rebuilds
      ;; ->link); the printer reads blk-link for jmp fall-through elision.
      (loop for (b . rest) on (fn-blocks fn) do (setf (blk-link b) (car rest))))))

(defun fill-preds (fn)
  (dolist (b (fn-blocks fn)) (setf (blk-preds b) nil))
  (dolist (b (fn-blocks fn))
    (when (blk-s1 b) (push b (blk-preds (blk-s1 b))))
    (when (and (blk-s2 b) (not (eq (blk-s2 b) (blk-s1 b))))
      (push b (blk-preds (blk-s2 b)))))
  ;; QBE appends preds in block-link order; undo the push reversal.
  (dolist (b (fn-blocks fn)) (setf (blk-preds b) (nreverse (blk-preds b)))))

(defun fill-cfg (fn)
  (fill-rpo fn)
  (fill-preds fn))

;;; ---------------------------------------------------------- dominators

(defun cfg-inter (b1 b2)
  "Nearest common dominator of B1,B2 walking up by rpo id (Cooper et al.)."
  (cond
    ((null b1) b2)
    (t (loop until (eq b1 b2) do
         (when (< (blk-id b1) (blk-id b2)) (rotatef b1 b2))
         (loop while (> (blk-id b1) (blk-id b2)) do (setf b1 (blk-idom b1))))
       b1)))

(defun fill-dom (fn)
  (let ((start (fn-start fn)) (rpo (fn-rpo fn)))
    (dolist (b (fn-blocks fn))
      (setf (blk-idom b) nil (blk-doms b) nil))
    (loop with changed = t while changed do
      (setf changed nil)
      (loop for n from 1 below (fn-nblk fn)
            for b = (aref rpo n) do
        (let ((d nil))
          (dolist (p (blk-preds b))
            (when (or (blk-idom p) (eq p start))
              (setf d (cfg-inter d p))))
          (unless (eq d (blk-idom b))
            (setf changed t (blk-idom b) d)))))
    ;; dom-tree children, in reverse link order (matches QBE's dlink prepend)
    (dolist (b (fn-blocks fn))
      (let ((d (blk-idom b)))
        (when d (push b (blk-doms d)))))))

(defun sdom (b1 b2)
  "Does B1 strictly dominate B2?"
  (and (not (eq b1 b2))
       (progn (loop while (> (blk-id b2) (blk-id b1)) do (setf b2 (blk-idom b2)))
              (eq b1 b2))))

(defun dom (b1 b2)
  (or (eq b1 b2) (sdom b1 b2)))

;;; ---------------------------------------------------------- frontier

(defun add-fron (a b)
  (unless (member b (blk-fron a) :test #'eq)
    (setf (blk-fron a) (nconc (blk-fron a) (list b)))))

(defun fill-fron (fn)
  (dolist (b (fn-blocks fn)) (setf (blk-fron b) nil))
  (dolist (b (fn-blocks fn))
    (when (blk-s1 b)
      (loop for a = b then (blk-idom a) until (sdom a (blk-s1 b))
            do (add-fron a (blk-s1 b))))
    (when (blk-s2 b)
      (loop for a = b then (blk-idom a) until (sdom a (blk-s2 b))
            do (add-fron a (blk-s2 b))))))

;;; -------------------------------------------------- GCM: depth, loop, lca
;;; cfg.c filldepth / lca / loopiter+loopmark+multloop / fillloop.  filldepth
;;; requires fill-dom; fillloop requires rpo + preds.

(defun fill-depth (fn)
  "Dominator-tree depth of every block (cfg.c filldepth)."
  (dolist (b (fn-blocks fn)) (setf (blk-depth b) -1))
  (setf (blk-depth (fn-start fn)) 0)
  (dolist (b (fn-blocks fn))
    (when (= (blk-depth b) -1)
      (let ((depth 1) (d (blk-idom b)))
        (loop while (= (blk-depth d) -1) do (incf depth) (setf d (blk-idom d)))
        (incf depth (blk-depth d))
        (setf (blk-depth b) depth)
        ;; back-fill the chain of ancestors we just walked over
        (loop for a = (blk-idom b) then (blk-idom a)
              while (= (blk-depth a) -1)
              do (setf (blk-depth a) (decf depth)))))))

(defun lca (b1 b2)
  "Least common ancestor of B1,B2 in the dominator tree (cfg.c lca)."
  (cond
    ((null b1) b2)
    ((null b2) b1)
    (t (loop while (> (blk-depth b1) (blk-depth b2)) do (setf b1 (blk-idom b1)))
       (loop while (> (blk-depth b2) (blk-depth b1)) do (setf b2 (blk-idom b2)))
       (loop until (eq b1 b2) do (setf b1 (blk-idom b1) b2 (blk-idom b2)))
       b1)))

(defun loopmark (hd b f)
  "cfg.c loopmark: mark B (and its preds) as belonging to loop header HD."
  (when (and (>= (blk-id b) (blk-id hd)) (/= (blk-visit b) (blk-id hd)))
    (setf (blk-visit b) (blk-id hd))
    (funcall f hd b)
    (dolist (p (blk-preds b)) (loopmark hd p f))))

(defun loopiter (fn f)
  "cfg.c loopiter: find natural loops via back edges, apply F to loop members."
  (dolist (b (fn-blocks fn)) (setf (blk-visit b) -1))
  (loop for n below (fn-nblk fn)
        for b = (aref (fn-rpo fn) n) do
    (dolist (p (blk-preds b))
      (when (>= (blk-id p) n) (loopmark b p f)))))

(defun fill-loop (fn)
  "cfg.c fillloop: loop weight = 10^(loop nesting depth) per block."
  (dolist (b (fn-blocks fn)) (setf (blk-loop b) 1))
  (loopiter fn (lambda (hd b) (declare (ignore hd))
                 (setf (blk-loop b) (* (blk-loop b) 10)))))

;;; --------------------------------------------------------------- simpljmp
;;; cfg.c simpljmp (post-rega): merge all returns into one shared block and
;;; thread empty jmp blocks (union-find), collapsing jnz with equal targets.

(defun uf-find (b uf)
  "Union-find representative of B following the UF array (keyed by blk-id)."
  (let ((p (aref uf (blk-id b))))
    (if p (uf-find p uf) b)))

(defun simpljmp (fn)
  (let* ((nblk (fn-nblk fn))
         (ret (make-blk :name "ret"))
         (uf (make-array (1+ nblk) :initial-element nil))
         ;; Not in cfg.c: a Lisp function (amd64-sbcl.lisp) keeps each return,
         ;; whose RCall mask says how its epilogue sets CF (single/multiple
         ;; values); merging them into one shared block would lose that.
         (merge-rets (not (lisp-fn-p fn))))
    (setf (blk-id ret) nblk (fn-nblk fn) (1+ nblk) (blk-jmp-type ret) :ret0)
    (dolist (b (fn-blocks fn))
      (when (and merge-rets (eq (blk-jmp-type b) :ret0))
        (setf (blk-jmp-type b) :jmp (blk-s1 b) ret))
      (when (and (null (blk-ins b)) (eq (blk-jmp-type b) :jmp))
        (let ((rep (uf-find (blk-s1 b) uf)))
          (setf (blk-s1 b) rep)
          (unless (eq rep b) (setf (aref uf (blk-id b)) rep)))))
    (dolist (b (fn-blocks fn))
      (when (blk-s1 b) (setf (blk-s1 b) (uf-find (blk-s1 b) uf)))
      (when (blk-s2 b) (setf (blk-s2 b) (uf-find (blk-s2 b) uf)))
      (when (and (blk-s1 b) (eq (blk-s1 b) (blk-s2 b)))
        (setf (blk-jmp-type b) :jmp (blk-s2 b) nil)))
    (when merge-rets (setf (fn-blocks fn) (append (fn-blocks fn) (list ret))))
    (loop for (b . rest) on (fn-blocks fn) do (setf (blk-link b) (car rest)))))

;;; ---------------------------------------------------------- block placement
;;; Not upstream (qbcl #41, worklog 291).  QBE emits blocks in the IL's order,
;;; which the passes keep after they thread jumps and drop empty blocks, so a
;;; jnz often has neither successor after it (jcc; jmp) and a jmp jumps over
;;; the block that follows (MAKE-LEXENV: 98 jmps, stock 13).  Run last (after
;;; register allocation; the order changes no allocation): within each layout
;;; segment (blk-boundary-p starts one; its first block stays first), after a
;;; block comes, if not placed yet and in the segment, its jmp target, or for
;;; a conditional jump (a flag jump by now) the successor that came next in
;;; the old order, else the second, else the first;
;;; otherwise the next unplaced block of the old order.
(defun place-blocks (fn)
  (let* ((old (fn-blocks fn))
         (segs '()) (cur '()))
    (dolist (b old)
      (when (and cur (blk-boundary-p b)) (push (nreverse cur) segs) (setf cur '()))
      (push b cur))
    (when cur (push (nreverse cur) segs))
    (setf segs (nreverse segs))
    (let ((out '()))
      (dolist (seg segs)
        (let ((in (make-hash-table :test 'eq)) (placed (make-hash-table :test 'eq))
              (pos (make-hash-table :test 'eq)))
          (loop for b in seg for k from 0 do (setf (gethash b in) t (gethash b pos) k))
          (let ((rest seg) (b (first seg)))
            (flet ((ok (s) (and s (gethash s in) (not (gethash s placed)) (not (eq s (first seg))))))
              (loop while b do
                (setf (gethash b placed) t)
                (push b out)
                (let* ((nxt (loop for x in rest unless (gethash x placed) return x))
                       (cand
                         ;; after isel a conditional jump is a flag jump
                         ;; (:jfieq ...): any block with two successors
                         (cond ((blk-s2 b)
                                (let ((s1 (blk-s1 b)) (s2 (blk-s2 b)))
                                  (cond ((and (ok s1) (eq s1 nxt)) s1)
                                        ((and (ok s2) (eq s2 nxt)) s2)
                                        ((ok s2) s2)
                                        ((ok s1) s1))))
                               ((eq (blk-jmp-type b) :jmp) (and (ok (blk-s1 b)) (blk-s1 b)))
                               (t nil))))
                  (setf rest (member-if-not (lambda (x) (gethash x placed)) rest))
                  (setf b (or cand (first rest)))))))))
      (setf (fn-blocks fn) (nreverse out))
      (loop for (b . rest) on (fn-blocks fn) do (setf (blk-link b) (car rest))))))
