;;;; load.lisp --- alias analysis (alias.c) + load elimination (load.c).
;;;;
;;;; C1 of the mid-end.  QBE runs these between ssa and gvn:
;;;;   fillalias -> loadopt -> fillalias -> coalesce -> gvn
;;;; loadopt forwards dominating stores/loads into a load (store-to-load and
;;;; load-to-load forwarding), synthesizing shift/mask/or chains for partial
;;;; overlaps and phis across predecessors.
;;;;
;;;; Oracle: `qbe -dM`'s "> After load elimination:" dump (test/golden-dm/).

(in-package #:qbe)

(defvar *loadopt-debug* nil)

(defconstant +nbit+ 64)

;;; ------------------------------------------------------------------- Alias
;;; alias.c Alias.  type: :bot :loc :con :esc :sym :unk.  base = temp id,
;;; offset an integer, slot points to the owning stack slot's alias (or NIL).
;;; For a stack local, loc-sz/loc-m hold the tracked size + written-byte mask;
;;; for a symbol, sym-name/sym-type hold the constant's symbol.

(defstruct (alias (:constructor make-alias))
  (type :bot)
  (base -1)
  (offset 0)
  (loc-sz 0)
  (loc-m 0)
  sym-name
  sym-type
  (slot nil))

(defun astack (type) (or (eq type :loc) (eq type :esc)))

(defun con-int-payload (c)
  "The 64-bit union payload (bits.i) of con C: offset for addr, bits for int."
  (ecase (con-kind c) (:bits (con-rawbits c)) (:addr (con-off c)) (:undef 0)))

(defun alias-copy-into (dst src)
  (setf (alias-type dst)     (alias-type src)
        (alias-base dst)     (alias-base src)
        (alias-offset dst)   (alias-offset src)
        (alias-loc-sz dst)   (alias-loc-sz src)
        (alias-loc-m dst)    (alias-loc-m src)
        (alias-sym-name dst) (alias-sym-name src)
        (alias-sym-type dst) (alias-sym-type src)
        (alias-slot dst)     (alias-slot src)))

(defun loadsz (i)
  (ecase (ins-op i)
    ((:loadsb :loadub) 1) ((:loadsh :loaduh) 2) ((:loadsw :loaduw) 4)
    ;; not upstream (qbcl #41): class v reads 16 bytes
    (:load (cond ((eq (ins-cls i) :v) 16) ((kwide (ins-cls i)) 8) (t 4)))))

(defun storesz (i)
  (ecase (ins-op i)
    (:storeb 1) (:storeh 2) ((:storew :stores) 4) ((:storel :stored) 8) (:storev 16)))   ; :storev: qbcl #41

;;; ------------------------------------------------------------------ getalias

(defun getalias (r fn)
  "alias.c getalias: the (resolved) Alias of operand R, as a fresh struct."
  (declare (ignore fn))
  (let ((a (make-alias)))
    (cond
      ((tmp-p r)
       (alias-copy-into a (tmp-alias r))
       (when (astack (alias-type a))
         (setf (alias-type a) (alias-type (alias-slot a)))))
      ((con-p r)
       (if (eq (con-kind r) :addr)
           (setf (alias-type a) :sym
                 (alias-sym-name a) (con-symname r)
                 (alias-sym-type a) (con-symtype r))
           (setf (alias-type a) :con))
       (setf (alias-offset a) (con-int-payload r) (alias-slot a) nil))
      (t (error "getalias: unreachable ~s" r)))
    a))

(defun sym-eq (an at bn bt)
  (and (equal an bn) (equal at bt)))

(defun aliasing (p op sp q sq fn)
  "alias.c alias: relationship of [P+op, +sp) vs [Q, +sq).
   Returns (values relation delta) with relation :must/:may/:no."
  (let ((ap (getalias p fn)) (aq (getalias q fn)))
    (incf (alias-offset ap) op)
    (let* ((delta (- (alias-offset ap) (alias-offset aq)))
           (ovlap (and (< (alias-offset ap) (+ (alias-offset aq) sq))
                       (< (alias-offset aq) (+ (alias-offset ap) sp)))))
      (values
       (cond
         ((and (astack (alias-type ap)) (astack (alias-type aq)))
          (if (and (= (alias-base ap) (alias-base aq)) ovlap) :must :no))
         ((and (eq (alias-type ap) :sym) (eq (alias-type aq) :sym))
          (cond ((not (sym-eq (alias-sym-name ap) (alias-sym-type ap)
                              (alias-sym-name aq) (alias-sym-type aq))) :may)
                (ovlap :must)
                (t :no)))
         ((or (and (eq (alias-type ap) :con) (eq (alias-type aq) :con))
              (and (eq (alias-type ap) (alias-type aq))
                   (= (alias-base ap) (alias-base aq))))
          (if ovlap :must :no))
         ((and (eq (alias-type ap) :unk) (not (eq (alias-type aq) :loc))) :may)
         ((and (eq (alias-type aq) :unk) (not (eq (alias-type ap) :loc))) :may)
         (t :no))
       delta))))

(defun escapes (r fn)
  (declare (ignore fn))
  (if (not (tmp-p r)) t
      (let ((a (tmp-alias r)))
        (or (not (astack (alias-type a))) (eq (alias-type (alias-slot a)) :esc)))))

(defun alias-esc (r fn)
  (declare (ignore fn))
  (when (tmp-p r)
    (let ((a (tmp-alias r)))
      (when (astack (alias-type a)) (setf (alias-type (alias-slot a)) :esc)))))

(defun alias-store (r sz fn)
  "alias.c store: record that SZ bytes at R's offset are written in its slot."
  (declare (ignore fn))
  (when (tmp-p r)
    (let ((a (tmp-alias r)))
      (when (alias-slot a)
        (let* ((off (alias-offset a))
               (m (if (or (>= sz +nbit+) (< off 0) (>= off +nbit+))
                      -1
                      (ash (1- (ash 1 sz)) off))))
          (setf (alias-loc-m (alias-slot a))
                (logior (alias-loc-m (alias-slot a)) (u64* m))))))))

;;; ------------------------------------------------------------------ fillalias

(defun fill-alias (fn)
  "alias.c fillalias: classify every temp's pointer alias."
  (dotimes (tid (fn-ntmp fn))
    (setf (tmp-alias (aref (fn-tmp fn) tid)) (make-alias :type :bot)))
  (dotimes (n (fn-nblk fn))
    (let ((b (aref (fn-rpo fn) n)))
      (dolist (p (blk-phis b))
        (let ((a (tmp-alias (phi-to p))))
          (setf (alias-type a) :unk (alias-base a) (tmp-id (phi-to p))
                (alias-offset a) 0 (alias-slot a) nil)))
      (let ((ins (coerce (blk-ins b) 'vector)) (k 0))
        (loop while (< k (length ins)) do
          (let* ((i (aref ins k)) (a nil))
            (when (ins-to i)
              (setf a (tmp-alias (ins-to i)))
              (cond
                ((isalloc-op (ins-op i))
                 (setf (alias-type a) :loc (alias-slot a) a (alias-loc-sz a) -1)
                 (when (con-p (ins-arg0 i))
                   (let ((c (ins-arg0 i)))
                     (when (eq (con-kind c) :bits)
                       (let ((x (con-rawbits c)))
                         (when (<= 0 x +nbit+) (setf (alias-loc-sz a) x)))))))
                (t (setf (alias-type a) :unk (alias-slot a) nil)))
              (setf (alias-base a) (tmp-id (ins-to i)) (alias-offset a) 0))
            (when (eq (ins-op i) :copy)
              (alias-copy-into a (getalias (ins-arg0 i) fn)))
            (when (eq (ins-op i) :add)
              (let ((a0 (getalias (ins-arg0 i) fn)) (a1 (getalias (ins-arg1 i) fn)))
                (cond ((eq (alias-type a0) :con)
                       (alias-copy-into a a1) (incf (alias-offset a) (alias-offset a0)))
                      ((eq (alias-type a1) :con)
                       (alias-copy-into a a0) (incf (alias-offset a) (alias-offset a1))))))
            (when (and (or (null (ins-to i)) (eq (alias-type a) :unk))
                       (not (eq (ins-op i) :blit0)))
              (unless (isload-op (ins-op i)) (alias-esc (ins-arg0 i) fn))
              (unless (or (isstore-op (ins-op i)) (eq (ins-op i) :argc))
                (alias-esc (ins-arg1 i) fn)))
            (cond
              ((eq (ins-op i) :blit0)
               (incf k)
               (let ((b1 (aref ins k)))
                 (alias-store (ins-arg1 i) (abs (ins-arg0 b1)) fn)))
              ((isstore-op (ins-op i))
               (alias-store (ins-arg1 i) (storesz i) fn)))
            (incf k))))
      (unless (eq (blk-jmp-type b) :retc)
        (alias-esc (blk-jmp-arg b) fn))))
  (do ((b (fn-start fn) (blk-link b))) ((null b))
    (dolist (p (blk-phis b))
      (dolist (pa (phi-args p)) (alias-esc (cdr pa) fn)))))

;;; ------------------------------------------------------------------ loadopt
;;; load.c: forward dominating stores/loads into loads (def), synthesizing
;;; shift/mask/or chains and phis, logged in *ilog* and spliced back in.

(defstruct (slice (:constructor make-slice (ref off sz cls))) ref off sz cls)
(defstruct (loc (:constructor make-loc (type off blk))) type off blk)  ; :root/:load/:noload
(defstruct (insert (:constructor make-insert))
  (isphi nil) num bid off ins phi-slice phi)

(defvar *curf* nil) (defvar *ilog* nil) (defvar *inum* 0)

(defun ld-maskv (w) (1- (* (ash 1 (1- (* 8 w))) 2)))   ; MASK(w)

(defun iins (cls op a0 a1 l)
  "load.c iins: log a fresh scalar instruction at location L, return its temp."
  (let* ((to (newtmp "ld" cls *curf*))
         (i (make-ins :op op :cls cls :to to :arg0 a0 :arg1 a1)))
    (vector-push-extend
     (make-insert :isphi nil :num *inum* :bid (blk-id (loc-blk l)) :off (loc-off l) :ins i)
     *ilog*)
    (incf *inum*)
    to))

(defun ld-cast (r cls l)
  "load.c cast: coerce R to class CLS via cast/extuw, returns the new ref."
  (if (con-p r) r
      (let ((cls0 (tmp-cls r)))
        (cond
          ((or (eq cls0 cls) (and (eq cls :w) (eq cls0 :l))) r)
          ;; not upstream (qbcl #41): an object forwarded to a word load is
          ;; the word's bits, as the load's result was: arithmetic on it is
          ;; no address into the object (a fixnum slot, compared as an object
          ;; and then decremented, was refused as a stored derived pointer)
          ((and (eq cls :l) (eq cls0 :o)) (iins :l :objbits r nil l))
          ;; not upstream (class o, gcroots.lisp): an object may be read as a word
          ((and (member cls '(:w :l)) (member cls0 '(:o :i))) r)
          ((and (eq cls :o) (eq cls0 :i)) r) ; an immediate is an object
          ((< (if (kwide cls0) 1 0) (if (kwide cls) 1 0))
           (when (eq cls0 :s) (setf r (iins :w :cast r nil l)))
           (setf r (iins :l :extuw r nil l))
           (when (eq cls :d) (setf r (iins :d :cast r nil l)))
           ;; not upstream (class o, gcroots.lisp): a word forwarded to a load of an object
           (when (member cls '(:o :i)) (setf r (iins cls :mkobj r nil l)))
           r)
          (t
           (when (and (eq cls0 :d) (not (eq cls :l))) (setf r (iins :l :cast r nil l)))
           ;; not upstream (class o, gcroots.lisp): a word stored and loaded back as an
           ;; object becomes one through mkobj (cast keeps its upstream
           ;; meaning; gcroots.lisp)
           (when (or (not (eq cls0 :d)) (not (eq cls :w)))
             (setf r (iins cls (if (member cls '(:o :i)) :mkobj :cast) r nil l)))
           r)))))

(defun ld-mask (cls r msk l)
  (setf r (ld-cast r cls l))
  (iins cls :and r (getcon msk *curf*) l))

(defun ld-load (sl msk l)
  "load.c load: emit a real load of slice SL, masked by MSK."
  (let* ((ld (ecase (slice-sz sl) (1 :loadub) (2 :loaduh) (4 :loaduw) (8 :load)))
         (all (= msk (ld-maskv (slice-sz sl))))
         (cls (if all (slice-cls sl) (if (> (slice-sz sl) 4) :l :w)))
         (r (slice-ref sl)))
    (when (tmp-p r)
      (let ((a (tmp-alias r)))
        (ecase (alias-type a)
          ((:loc :esc :unk)
           (setf r (tid-ref* (alias-base a)))
           (unless (zerop (alias-offset a))
             (setf r (iins :l :add r (getcon (alias-offset a) *curf*) l))))
          ((:con :sym)
           (setf r (newcon (if (alias-sym-name a)
                               (make-con :kind :addr :symname (alias-sym-name a)
                                         :symtype (alias-sym-type a) :off (alias-offset a))
                               (make-con :kind :bits :value (alias-offset a)))
                           *curf*))))))
    (setf r (iins cls ld r nil l))
    (unless all (setf r (ld-mask cls r msk l)))
    r))

(defun tid-ref* (tid) (aref (fn-tmp *curf*) tid))   ; TMP(base): user-temp id -> tmp

(defun ld-rebase (sl)
  (when (tmp-p (slice-ref sl))
    (let ((a (tmp-alias (slice-ref sl))))
      (when (and (= (alias-offset a) (s16* (alias-offset a)))
                 (member (alias-type a) '(:loc :esc :unk)))
        (setf (slice-ref sl) (tid-ref* (alias-base a)) (slice-off sl) (alias-offset a))))))

(defun s16* (x) (let ((v (logand x #xffff))) (if (>= v #x8000) (- v #x10000) v)))

(defun killsl (r sl)
  "load.c killsl: does defining R clobber the base of slice SL?"
  (if (not (tmp-p (slice-ref sl))) nil
      (let ((a (tmp-alias (slice-ref sl))))
        (ecase (alias-type a)
          ((:loc :esc :unk) (eq (tid-ref* (alias-base a)) r))
          ((:con :sym) nil)))))

(defun ld-def (sl msk b i il)
  "load.c def: value of slice SL (bits in MSK) as seen at location IL,
   searching block B backward from instruction index I (NIL = block end).
   Returns a ref, or NIL when it fails (and IL is not a load site)."
  (let* ((fn *curf*) (oldl (fill-pointer *ilog*)) (oldt (fn-ntmp fn))
         (bins (coerce (blk-ins b) 'vector))
         (cls (if (> (slice-sz sl) 4) :l :w))
         (msks (ld-maskv (slice-sz sl))))
    (labels ((go-load ()
               (setf (fill-pointer *ilog*) oldl (fill-pointer (fn-tmp fn)) oldt)
               (if (not (eq (loc-type il) :load)) nil (ld-load sl msk il))))
      (block def
        (unless i (setf i (length bins)))
        (loop while (> i 0) do
          (decf i)
          (block iter
            (let* ((ins (aref bins i)) (op (ins-op ins)) sz r1 r (ld nil))
              ;; a declared target op that writes memory is a call here:
              ;; memory the function let escape is unknown after it
              ;; (target-ops.lisp; finer :mem-write aliasing can come later)
              (when (or (killsl (ins-to ins) sl)
                        (and (or (eq op :call) (target-op-writes-memory-p op))
                             (escapes (slice-ref sl) fn)))
                (return-from def (go-load)))
              (cond
                ((setf ld (isload-op op)) (setf sz (loadsz ins) r1 (ins-arg0 ins) r (ins-to ins)))
                ((isstore-op op) (setf sz (storesz ins) r1 (ins-arg1 ins) r (ins-arg0 ins)))
                ((eq op :blit1)          ; step back over the pair; op/ins become blit0
                 (setf sz (abs (ins-arg0 ins))) (decf i)
                 (setf ins (aref bins i) op :blit0 r1 (ins-arg1 ins)))
                (t (return-from iter)))
              (multiple-value-bind (rel off)
                  (aliasing (slice-ref sl) (slice-off sl) (slice-sz sl) r1 sz fn)
                ;; not upstream (qbcl #41): a 16-byte access (class v) is not
                ;; cut into or pieced from word slices here: what it overlaps
                ;; is loaded as it is.  Not a blit of more than 8 bytes: that
                ;; one is cut, as upstream
                (when (and (eq rel :must) (> sz 8) (not (eq op :blit0)))
                  (return-from def (go-load)))
                (ecase rel
                  (:must
                   (let ((sl1 nil))
                     (when (eq op :blit0)
                       (setf sl1 (make-slice (ins-arg0 ins) (slice-off sl) (slice-sz sl) (slice-cls sl)))
                       (if (>= off 0)
                           (progn (setf (slice-off sl1) off) (decf sz off) (setf off 0))
                           (progn (setf (slice-off sl1) 0) (incf (slice-sz sl1) off)))
                       (when (> sz (slice-sz sl1)) (setf sz (slice-sz sl1)))
                       (setf (slice-sz sl1) sz))
                     (let (msk1 shop)
                       (if (< off 0)
                           (setf off (- off) msk1 (logand (u64* (ash (ld-maskv sz) (* 8 off))) msks) shop :shl)
                           (setf msk1 (logand (ash (ld-maskv sz) (* -8 off)) msks) shop :shr))
                       (when (zerop (logand msk1 msk)) (return-from iter))
                       (when (eq op :blit0)
                         (setf r (ld-def sl1 (ld-maskv sz) b i il))
                         (when (null r) (return-from def (go-load))))
                       (when (/= off 0)
                         (let ((cls1 cls))
                           (when (and (eq shop :shr) (> (+ off (slice-sz sl)) 4)) (setf cls1 :l))
                           (setf r (ld-cast r cls1 il))
                           (setf r (iins cls1 shop r (getcon (* 8 off) *curf*) il))))
                       (when (or (/= (logand msk1 msk) msk1) (< (+ off sz) (slice-sz sl)))
                         (setf r (ld-mask cls r (logand msk1 msk) il)))
                       (when (/= (logand msk (lognot msk1)) 0)
                         (let ((r2 (ld-def sl (logand msk (u64* (lognot msk1))) b i il)))
                           (when (null r2) (return-from def (go-load)))
                           (setf r (iins cls :or r r2 il))))
                       (when (= msk msks) (setf r (ld-cast r (slice-cls sl) il)))
                       (return-from def r))))
                  (:may (if ld (return-from iter) (return-from def (go-load))))
                  (:no (return-from iter)))))))

        ;; already-synthesized phi for this slice in b?
        (loop for j from 0 below (fill-pointer *ilog*)
              for ist = (aref *ilog* j) do
          (when (and (insert-isphi ist) (= (insert-bid ist) (blk-id b))
                     (let ((m (insert-phi-slice ist)))
                       (and (eq (slice-ref m) (slice-ref sl))
                            (= (slice-off m) (slice-off sl))
                            (= (slice-sz m) (slice-sz sl)))))
            (let ((r (phi-to (insert-phi ist))))
              (if (/= msk msks) (setf r (ld-mask cls r msk il)) (setf r (ld-cast r (slice-cls sl) il)))
              (return-from def r))))

        (dolist (p (blk-phis b))
          (when (killsl (phi-to p) sl) (return-from def (go-load))))

        (let ((preds (blk-preds b)))
          (when (null preds) (return-from def (go-load)))
          (when (= (length preds) 1)
            (let* ((bp (car preds)) (l (make-loc (loc-type il) (loc-off il) (loc-blk il))))
              (when (blk-s2 bp) (setf (loc-type l) :noload))
              (let ((r1 (ld-def sl msk bp nil l)))
                (when (null r1) (return-from def (go-load)))
                (return-from def r1))))

          ;; multiple predecessors: synthesize a phi
          (let* ((r (newtmp "ld" (slice-cls sl) fn))
                 (p (make-phi :to r :cls (slice-cls sl) :args nil))
                 (ist (make-insert :isphi t :num *inum* :bid (blk-id b)
                                   :phi-slice sl :phi p)))
            (vector-push-extend ist *ilog*)
            (let ((args nil))
              (dolist (bp preds)
                (let ((l (make-loc (if (and (not (blk-s2 bp))
                                            (not (eq (loc-type il) :noload))
                                            (< (blk-loop bp) (blk-loop (loc-blk il))))
                                       :load :noload)
                                   (length (blk-ins bp)) bp)))
                  (let ((r1 (ld-def sl msks bp nil l)))
                    (when (null r1) (return-from def (go-load)))
                    (push (cons bp r1) args))))
              (setf (phi-args p) (nreverse args)))
            (when (/= msk msks) (setf r (ld-mask cls r msk il)))
            (return-from def r)))))))

(defun insert-less-p (a b)
  (cond ((/= (insert-bid a) (insert-bid b)) (< (insert-bid a) (insert-bid b)))
        ((and (insert-isphi a) (insert-isphi b)) nil)
        ((insert-isphi a) t)
        ((insert-isphi b) nil)
        ((/= (insert-off a) (insert-off b)) (< (insert-off a) (insert-off b)))
        (t (< (insert-num a) (insert-num b)))))

(defun loadopt (fn)
  "load.c loadopt: eliminate loads that a dominating store/load makes redundant."
  (let ((*curf* fn) (*ilog* (make-array 0 :adjustable t :fill-pointer 0)) (*inum* 0))
    (do ((b (fn-start fn) (blk-link b))) ((null b))
      (let ((bins (coerce (blk-ins b) 'vector)))
        (dotimes (k (length bins))
          (let ((i (aref bins k)))
            (when (and (isload-op (ins-op i))
                       (not (eq (ins-cls i) :v)))   ; not upstream (qbcl #41): see ld-def
              (let* ((sz (loadsz i))
                     (sl (make-slice (ins-arg0 i) 0 sz (ins-cls i)))
                     (l (make-loc :root k b)))
                (ld-rebase sl)
                (setf (ins-arg1 i) (ld-def sl (ld-maskv sz) b k l))))))))
    (let ((log (stable-sort (coerce *ilog* 'list) #'insert-less-p)))
      (ld-splice fn log))
    (when *loadopt-debug* (format *error-output* "~&> After load elimination:~%~a" (print-fn-to-string fn)))))


(defun ld-splice (fn log)
  "Interleave the sorted insertion LOG back into each block (load.c loadopt
   tail): prepend synthesized phis, splice new instructions at their offsets,
   and rewrite forwarded loads (arg1 set) into copy/ext."
  (let ((log (coerce log 'vector)) (ist 0) (nlog 0))
    (setf nlog (length log))
    (dotimes (n (fn-nblk fn))
      (let* ((b (aref (fn-rpo fn) n)) (bins (coerce (blk-ins b) 'vector)))
        (loop while (and (< ist nlog)
                         (= (insert-bid (aref log ist)) n) (insert-isphi (aref log ist)))
              do (push (insert-phi (aref log ist)) (blk-phis b)) (incf ist))
        (let ((out nil) (ni 0))
          (loop
            (cond
              ((and (< ist nlog) (= (insert-bid (aref log ist)) n) (= (insert-off (aref log ist)) ni))
               (push (insert-ins (aref log ist)) out) (incf ist))
              (t
               (when (= ni (length bins)) (return))
               (let ((i (aref bins ni)))
                 (incf ni)
                 (when (and (isload-op (ins-op i)) (ins-arg1 i))
                   (let ((ext (ld-ext-op (ins-op i))))
                     (case (ins-op i)
                       ((:loadsb :loadub :loadsh :loaduh) (setf (ins-op i) ext))
                       ((:loadsw :loaduw)
                        (if (eq (ins-cls i) :l) (setf (ins-op i) ext)
                            (setf (ins-op i) :copy)))
                       (:load (setf (ins-op i) :copy)))
                     (setf (ins-arg0 i) (ins-arg1 i) (ins-arg1 i) nil)))
                 (push i out)))))
          (setf (blk-ins b) (nreverse out)))))))

(defun ld-ext-op (op)
  (ecase op
    (:loadsb :extsb) (:loadub :extub) (:loadsh :extsh) (:loaduh :extuh)
    (:loadsw :extsw) (:loaduw :extuw) (:load :copy)))

;;; ============================================================ coalesce (mem.c)
;;; Slot coalescing: shrink stack usage by killing dead stores, dropping slots
;;; that are never live, and fusing slots whose live ranges don't overlap.
;;; A one-pass linearized liveness assigns each slot a Range over a global
;;; decreasing instruction pointer.  Oracle: `qbe -dM` "> Slot coalescing:".

(defstruct (crange (:constructor make-crange)) (a 0) (b 0))
(defun rin (r n) (and (<= (crange-a r) n) (< n (crange-b r))))
(defun rovlap (r0 r1)
  (and (/= (crange-b r0) 0) (/= (crange-b r1) 0)
       (< (crange-a r0) (crange-b r1)) (< (crange-a r1) (crange-b r0))))
(defun radd (r n)
  (cond ((zerop (crange-b r)) (setf (crange-a r) n (crange-b r) (1+ n)))
        ((< n (crange-a r)) (setf (crange-a r) n))
        ((>= n (crange-b r)) (setf (crange-b r) (1+ n)))))

(defstruct (cslot (:constructor make-cslot)) tid sz (m 0) (l 0) r (s nil) (st nil))

(defun co-slot (r fn sl)
  "mem.c slot: (values cslot offset) if R aliases a tracked slot, else NIL."
  (let ((a (getalias r fn)))
    (when (eq (alias-type a) :loc)
      (let ((tv (tmp-visit (aref (fn-tmp fn) (alias-base a)))))
        (when (and tv (>= tv 0))
          (values (aref sl tv) (alias-offset a)))))))

(defun co-load (r x ip fn sl)
  (multiple-value-bind (s off) (co-slot r fn sl)
    (when s
      (setf (cslot-l s) (logand (logior (cslot-l s) (u64* (ash (u64* x) off))) (cslot-m s)))
      (unless (zerop (cslot-l s)) (radd (cslot-r s) ip)))))

(defun co-store (r x ip i fn sl)
  (multiple-value-bind (s off) (co-slot r fn sl)
    (when s
      (if (/= 0 (cslot-l s))
          (progn (radd (cslot-r s) ip)
                 (setf (cslot-l s) (logand (cslot-l s) (u64* (lognot (u64* (ash (u64* x) off)))))))
          (push (cons ip i) (cslot-st s))))))

(defun isret-jmp (jt)
  (member jt '(:retw :retl :rets :retd :retsb :retub :retsh :retuh :retc :ret0)))

(defun coalesce (fn)
  (let ((tmps (fn-tmp fn)) (sl (make-array 0 :adjustable t :fill-pointer 0))
        (start-id (blk-id (fn-start fn))) (bl '()))
    ;; collect coalesceable slots (original allocs in the start block)
    (dotimes (n (fn-ntmp fn))
      (let ((tp (aref tmps n)) (a (tmp-alias (aref tmps n))))
        (setf (tmp-visit tp) -1)
        (when (and (eq (alias-type a) :loc) (eq (alias-slot a) a)
                   (= (tmp-bid tp) start-id) (/= (alias-loc-sz a) -1))
          (setf (tmp-visit tp) (fill-pointer sl))
          (vector-push-extend
           (make-cslot :tid n :sz (alias-loc-sz a) :m (alias-loc-m a) :r (make-crange))
           sl))))
    (let ((nsl (fill-pointer sl)))
      (when (zerop nsl) (return-from coalesce (co-debug fn sl 0 0 0 nil)))
      ;; one-pass liveness over a global decreasing instruction pointer
      (dolist (b (fn-blocks fn)) (setf (blk-loop b) -1))
      (loopiter fn (lambda (hd b) (when (< (blk-loop hd) (blk-id b))
                                    (setf (blk-loop hd) (blk-id b)))))
      (let ((bra (make-array (fn-nblk fn))) (brb (make-array (fn-nblk fn)))
            (ip (- 2147483647 1)))
        (loop for n from (1- (fn-nblk fn)) downto 0
              for b = (aref (fn-rpo fn) n) do
          (let ((succ (remove nil (list (blk-s1 b) (blk-s2 b)))))
            (setf (aref brb n) ip) (decf ip)
            (dotimes (k nsl)
              (let ((s (aref sl k)))
                (setf (cslot-l s) 0)
                (dolist (ps succ)
                  (let ((m (blk-id ps)))
                    (when (and (> m n) (rin (cslot-r s) (aref bra m)))
                      (setf (cslot-l s) (cslot-m s)) (radd (cslot-r s) ip))))))
            (when (eq (blk-jmp-type b) :retc)
              (decf ip) (co-load (blk-jmp-arg b) -1 ip fn sl))
            (let ((bins (coerce (blk-ins b) 'vector)))
              (loop for idx from (1- (length bins)) downto 0
                    for i = (aref bins idx) do
                (let ((op (ins-op i)))
                  (cond
                    ((eq op :argc) (decf ip) (co-load (ins-arg1 i) -1 ip fn sl))
                    ((isload-op op) (decf ip) (co-load (ins-arg0 i) (1- (ash 1 (loadsz i))) ip fn sl))
                    ((isstore-op op) (co-store (ins-arg1 i) (1- (ash 1 (storesz i))) ip i fn sl) (decf ip))
                    ((eq op :blit0)
                     (let* ((b1 (aref bins (1+ idx))) (sz (abs (ins-arg0 b1)))
                            (x (if (>= sz +nbit+) -1 (1- (ash 1 sz)))))
                       (co-store (ins-arg1 i) x ip i fn sl) (decf ip)
                       (co-load (ins-arg0 i) x ip fn sl)
                       (push i bl)))))))
            (dotimes (k nsl)
              (let ((s (aref sl k)))
                (unless (zerop (cslot-l s))
                  (radd (cslot-r s) ip)
                  (when (/= (blk-loop b) -1)
                    (radd (cslot-r s) (1- (aref brb (blk-loop b))))))))
            (setf (aref bra n) ip)))

        ;; kill dead stores (recorded stores that fall outside the live range)
        (dotimes (k nsl)
          (let ((s (aref sl k)))
            (dolist (pr (cslot-st s))
              (unless (rin (cslot-r s) (car pr))
                (let ((i (cdr pr)))
                  (when (eq (ins-op i) :blit0)
                    (co-nop (nth-ins-after fn i)))
                  (co-nop i))))))

        ;; kill slots that are never live; cascade through their uses
        (let ((total 0) (freed 0) (stk '()) (kill-names '()) (kept '()))
          (dotimes (k nsl)
            (let ((s (aref sl k)))
              (incf total (cslot-sz s))
              (if (zerop (crange-b (cslot-r s)))
                  (progn (push (cslot-tid s) stk) (incf freed (cslot-sz s))
                         (push (tmp-name (aref tmps (cslot-tid s))) kill-names))
                  (push s kept))))
          (setf kill-names (nreverse kill-names))
          (loop while stk do
            (let* ((tid (pop stk)) (tp (aref tmps tid)) (i (tmp-def tp)))
              (if (isload-op (ins-op i))
                  (setf (ins-op i) :copy (ins-arg0 i) *undef* (ins-arg1 i) nil)
                  (progn
                    (co-nop i)
                    (dolist (u (tmp-use tp))
                      (case (use-rec-type u)
                        (:jmp (let ((b (aref (fn-rpo fn) (use-rec-bid u))))
                                (setf (blk-jmp-type b) :ret0 (blk-jmp-arg b) nil)))
                        (:ins (let ((iu (use-rec-payload u)))
                                (cond
                                  ((ins-to iu) (push (tmp-id (ins-to iu)) stk))
                                  ((arg-op-p (ins-op iu)) (setf (ins-arg1 iu) (getcon 0 fn)))
                                  (t (when (eq (ins-op iu) :blit0) (co-nop (nth-ins-after fn iu)))
                                     (co-nop iu)))))))))))
          ;; fuse surviving slots by decreasing size, then increasing range start
          (let* ((surv (stable-sort (nreverse kept)
                                    (lambda (a b) (if (/= (cslot-sz a) (cslot-sz b))
                                                      (> (cslot-sz a) (cslot-sz b))
                                                      (< (crange-a (cslot-r a)) (crange-a (cslot-r b)))))))
                 (sv (coerce surv 'vector)) (m (length sv)) (fused 0))
            (dotimes (n m)
              (let ((s0 (aref sv n)))
                (unless (cslot-s s0)
                  (setf (cslot-s s0) s0)
                  (let ((r (make-crange :a (crange-a (cslot-r s0)) :b (crange-b (cslot-r s0)))))
                    (loop for j from (1+ n) below m
                          for s = (aref sv j) do
                      (block skip
                        (when (or (cslot-s s) (zerop (crange-b (cslot-r s)))) (return-from skip))
                        (when (rovlap r (cslot-r s))
                          (loop for mm from n below j
                                for sm = (aref sv mm) do
                            (when (and (eq (cslot-s sm) s0) (rovlap (cslot-r sm) (cslot-r s)))
                              (return-from skip))))
                        (radd r (crange-a (cslot-r s)))
                        (radd r (1- (crange-b (cslot-r s))))
                        (setf (cslot-s s) s0)
                        (incf fused (cslot-sz s))))))))
            ;; substitute fused slots
            (co-substitute fn sv)
            ;; fix newly overlapping blits
            (co-fix-blits fn (nreverse bl) sv)
            (co-debug fn sv freed fused total kill-names)))))))

(defun co-nop (i)
  (setf (ins-op i) :nop (ins-to i) nil (ins-arg0 i) nil (ins-arg1 i) nil))

(defun nth-ins-after (fn i)
  "The instruction immediately following I in its block (the Oblit1 of a blit)."
  (dolist (b (fn-blocks fn))
    (let ((tail (member i (blk-ins b) :test #'eq)))
      (when tail (return (cadr tail))))))

(defun co-substitute (fn sv)
  "mem.c substitute-fused-slots: redirect each fused slot's uses to its rep,
   moving the surviving def to the earliest position."
  (let ((tmps (fn-tmp fn)) (pos (make-hash-table :test 'eq)))
    (loop for i in (blk-ins (fn-start fn)) for k from 0 do (setf (gethash i pos) k))
    (loop for k from 0 below (length sv)
          for s = (aref sv k) do
      (setf (tmp-visit (aref tmps (cslot-tid s))) k))
    (loop for k from 0 below (length sv)
          for s = (aref sv k) do
      (let ((tp (aref tmps (cslot-tid s))))
        (unless (eq (cslot-s s) s)
          (co-nop (tmp-def tp))
          (let* ((rep (aref tmps (cslot-tid (cslot-s s)))) (td (tmp-def tp)) (rd (tmp-def rep)))
            (when (< (or (gethash td pos) 0) (or (gethash rd pos) 0))
              (setf (ins-op td) (ins-op rd) (ins-cls td) (ins-cls rd) (ins-to td) (ins-to rd)
                    (ins-arg0 td) (ins-arg0 rd) (ins-arg1 td) (ins-arg1 rd))
              (co-nop rd)
              (setf (tmp-def rep) td))
            (dolist (u (tmp-use tp))
              (case (use-rec-type u)
                (:jmp (setf (blk-jmp-arg (aref (fn-rpo fn) (use-rec-bid u))) rep))
                (:ins (let ((iu (use-rec-payload u)))
                        (when (eq (ins-arg0 iu) tp) (setf (ins-arg0 iu) rep))
                        (when (eq (ins-arg1 iu) tp) (setf (ins-arg1 iu) rep))))))))))))

(defun co-fix-blits (fn bl sl)
  (dolist (i bl)
    (when (eq (ins-op i) :blit0)
      (multiple-value-bind (s off0) (co-slot (ins-arg0 i) fn sl)
        (multiple-value-bind (s0 off1) (co-slot (ins-arg1 i) fn sl)
          (when (and s s0 (eq (cslot-s s) (cslot-s s0)))
            (let ((b1 (nth-ins-after fn i)))
              (cond ((< off0 off1) (setf (ins-arg0 b1) (- (ins-arg0 b1))))
                    ((= off0 off1) (co-nop i) (co-nop b1))))))))))

(defvar *coalesce-debug* nil)
(defun co-debug (fn sv freed fused total kill-names)
  (declare (ignorable sv kill-names))
  (when *coalesce-debug*
    (format *error-output* "~&> Slot coalescing:~%")
    (when kill-names
      (format *error-output* "~ckill [~{ %~a~} ]~%" (tab-char) kill-names))
    (format *error-output* "~csums ~d/~d/~d (killed/fused/total)~%~%~a"
            (tab-char) freed fused total (print-fn-to-string fn)))
  fn)
