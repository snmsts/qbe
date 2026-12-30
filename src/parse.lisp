;;;; parse.lisp --- QBE IL text -> module  (mirrors parse.c)
;;;;
;;;; Reproduces the parser's *internal-form* transformations so that
;;;; print-fn output matches `qbe -dP` byte-for-byte:
;;;;   - params      become  par/parsb/.../parc/pare  ins at head of block 1
;;;;   - call args   become  arg/argsb/.../argc/arge/argv  ins before the call
;;;;   - `ret`       becomes a ret<class> / ret0 / retc terminator
;;;;   - `blit`      becomes blit0 + blit1
;;;;   - loadw->loadsw, load{l,s,d}->load

(in-package #:qbe)

;;; ---------------------------------------------------------------- lexer

(defstruct (lx (:constructor %make-lx))
  (str (make-string 0) :type (simple-array character (*)))
  (pos 0 :type (and fixnum unsigned-byte)) (len 0 :type (and fixnum unsigned-byte)) (ahead nil))

(defun make-lexer (str) (%make-lx :str (coerce str '(simple-array character (*))) :len (length str)))

(declaim (inline word-char-p))
(defun word-char-p (c)
  (or (char<= #\a c #\z) (char<= #\0 c #\9)
      (alpha-char-p c) (digit-char-p c)
      (char= c #\.) (char= c #\_) (char= c #\$)))

(defun parse-c-float (s)
  "Parse a C float/double literal into a double-float."
  (let ((*read-default-float-format* 'double-float))
    (coerce (read-from-string s) 'double-float)))

(defun lx-scan (l)
  "Produce the next raw token as (TYPE . VALUE)."
  (let ((s (lx-str l)) (n (lx-len l)))
    (macrolet ((c () `(char s (lx-pos l)))
               (adv () `(incf (lx-pos l))))
      ;; skip blanks (not newlines)
      (loop while (and (< (lx-pos l) n)
                       (or (char= (c) #\Space) (char= (c) (tab-char))))
            do (adv))
      (when (>= (lx-pos l) n) (return-from lx-scan '(:eof)))
      (let ((ch (c)))
        (cond
          ((char= ch #\Newline) (adv) '(:nl))
          ((char= ch #\#)                 ; comment to end of line
           (loop while (and (< (lx-pos l) n) (char/= (c) #\Newline)) do (adv))
           (when (< (lx-pos l) n) (adv))  ; consume the newline
           '(:nl))
          ((char= ch #\,) (adv) '(:comma))
          ((char= ch #\() (adv) '(:lparen))
          ((char= ch #\)) (adv) '(:rparen))
          ((char= ch #\{) (adv) '(:lbrace))
          ((char= ch #\}) (adv) '(:rbrace))
          ((char= ch #\=) (adv) '(:eq))
          ((char= ch #\+) (adv) '(:plus))
          ((char= ch #\") (lx-scan-string l))
          ((member ch '(#\% #\@ #\$ #\:)) (lx-scan-sigil l ch))
          ;; float literal:  s_...  or  d_...
          ((and (member ch '(#\s #\d))
                (< (1+ (lx-pos l)) n)
                (char= (char s (1+ (lx-pos l))) #\_))
           (let ((sd ch))
             (adv) (adv)                  ; skip letter and underscore
             (let ((start (lx-pos l)))
               (loop while (and (< (lx-pos l) n)
                                (find (c) "+-0123456789.eE"))
                     do (adv))
               (let ((v (parse-c-float (subseq s start (lx-pos l)))))
                 (if (char= sd #\s)
                     (cons :flts (coerce v 'single-float))
                     (cons :fltd v))))))
          ;; not upstream (qbcl #41, decision 246): a 128-bit constant of class
          ;; v, v_LO_HI, each half an integer (decimal or 0x hex) of 64 bits
          ((and (char= ch #\v)
                (< (1+ (lx-pos l)) n)
                (char= (char s (1+ (lx-pos l))) #\_))
           (adv) (adv)
           (flet ((half ()
                    (let ((start (lx-pos l)))
                      (loop while (and (< (lx-pos l) n) (or (alphanumericp (c)))) do (adv))
                      (let* ((txt (subseq s start (lx-pos l)))
                             (v (if (and (> (length txt) 2) (string-equal "0x" txt :end2 2))
                                    (parse-integer txt :start 2 :radix 16 :junk-allowed t)
                                    (parse-integer txt :junk-allowed t))))
                        (unless (and v (<= 0 v #xffffffffffffffff)
                                     (every (if (and (> (length txt) 2) (string-equal "0x" txt :end2 2))
                                                (lambda (ch) (digit-char-p ch 16))
                                                #'digit-char-p)
                                            (if (and (> (length txt) 2) (string-equal "0x" txt :end2 2))
                                                (subseq txt 2) txt)))
                          (error "qbe: bad class v constant half ~s (an integer of 64 bits)" txt))
                        v))))
             (let ((lo (half)))
               (unless (and (< (lx-pos l) n) (char= (c) #\_))
                 (error "qbe: a class v constant is v_LO_HI"))
               (adv)
               (cons :vbits (logior lo (ash (half) 64))))))
          ;; integer
          ((or (digit-char-p ch)
               (and (char= ch #\-) (< (1+ (lx-pos l)) n)
                    (digit-char-p (char s (1+ (lx-pos l))))))
           (let ((start (lx-pos l)))
             (adv)
             (loop while (and (< (lx-pos l) n) (digit-char-p (c))) do (adv))
             (cons :int (parse-integer s :start start :end (lx-pos l)))))
          ;; word / keyword
          ((word-char-p ch)
           (let ((start (lx-pos l)))
             (loop while (and (< (lx-pos l) n) (word-char-p (c))) do (adv))
             (cons :word (subseq s start (lx-pos l)))))
          (t (error "qbe: invalid character ~s at ~d" ch (lx-pos l))))))))

(defun lx-scan-sigil (l ch)
  (let ((s (lx-str l)) (n (lx-len l))
        (type (ecase ch (#\% :tmp) (#\@ :lbl) (#\$ :glo) (#\: :typ))))
    (incf (lx-pos l))                     ; consume sigil
    ;; $"quoted name"
    (when (and (char= ch #\$) (< (lx-pos l) n) (char= (char s (lx-pos l)) #\"))
      (let ((start (lx-pos l)))
        (incf (lx-pos l))
        (loop while (and (< (lx-pos l) n) (char/= (char s (lx-pos l)) #\"))
              do (incf (lx-pos l)))
        (when (< (lx-pos l) n) (incf (lx-pos l)))
        (return-from lx-scan-sigil (cons :glo (subseq s start (lx-pos l))))))
    (let ((start (lx-pos l)))
      (loop while (and (< (lx-pos l) n) (word-char-p (char s (lx-pos l))))
            do (incf (lx-pos l)))
      (cons type (subseq s start (lx-pos l))))))

(defun lx-scan-string (l)
  (let ((s (lx-str l)) (n (lx-len l)) (start (lx-pos l)) (esc nil))
    (incf (lx-pos l))                     ; opening quote
    (loop for c = (and (< (lx-pos l) n) (char s (lx-pos l)))
          while c do
            (incf (lx-pos l))
            (cond (esc (setf esc nil))
                  ((char= c #\\) (setf esc t))
                  ((char= c #\") (loop-finish))))
    (cons :str (subseq s start (lx-pos l)))))

(defun lx-peek (l) (or (lx-ahead l) (setf (lx-ahead l) (lx-scan l))))
(defun lx-pop (l) (prog1 (lx-peek l) (setf (lx-ahead l) nil)))
(defun lx-pop-nn (l)                      ; pop, skipping newlines
  (loop while (eq (car (lx-peek l)) :nl) do (lx-pop l))
  (lx-pop l))
(defun lx-peek-nn (l)
  (loop while (eq (car (lx-peek l)) :nl) do (lx-pop l))
  (lx-peek l))

(defun expect (l type)
  (let ((tok (lx-pop l)))
    (unless (eq (car tok) type)
      (error "qbe: expected ~s, got ~s" type tok))
    tok))

;;; ------------------------------------------------- constant interning
;;;
;;; QBE's newcon() dedups constants by (type, sym, bits.i) and IGNORES the
;;; `flt` display flag; con[1] is pre-seeded as the integer 0.  Consequently
;;; d_0 / s_0 collapse onto that integer 0 and print as "0".  We replicate
;;; the dedup so print output is byte-identical.

(defun norm-i64 (x)
  (let ((m (logand x #xFFFFFFFFFFFFFFFF)))
    (if (>= m #x8000000000000000) (- m #x10000000000000000) m)))

(defun double-bits (d)
  (logior (ash (ldb (byte 32 0) (sb-kernel:double-float-high-bits d)) 32)
          (sb-kernel:double-float-low-bits d)))

(defun con-rawbits (c)
  "The 64-bit union payload QBE compares on (bits.i)."
  (case (con-flt c)
    (1 (ldb (byte 32 0) (sb-kernel:single-float-bits (con-value c))))
    (2 (norm-i64 (double-bits (con-value c))))
    (3 (con-value c))                     ; not upstream (qbcl #41): 128 bits
    (t (norm-i64 (con-value c)))))

(defun con-key (c)
  (ecase (con-kind c)
    ;; a class v constant (qbcl #41) is not the integer of its low half
    (:bits (if (eql (con-flt c) 3)
               (list :vbits (con-value c))
               (list :bits (con-rawbits c))))
    ;; QBE's newcon() dedups CAddr by (sym, bits.i); bits.i is the offset, so
    ;; two references to the same symbol with different offsets are distinct.
    (:addr (list :addr (con-symname c) (con-symtype c) (con-off c)))))

;;; ---------------------------------------------------------------- module

(defun intern-type (mod name)
  (or (gethash name (module-types mod))
      (setf (gethash name (module-types mod)) (make-typ :name name))))

(defun parse-string (text)
  (let ((l (make-lexer text))
        (mod (make-module)))
    (loop
      (let ((export nil) (thread nil) (lisp nil) (framearea nil) (holdargs nil) (unboxed nil) (fixed nil) tok)
        ;; leading linkage
        (loop
          (setf tok (lx-pop-nn l))
          (cond
            ((eq (car tok) :eof) (return-from parse-string
                                   (progn (setf (module-funcs mod)
                                                (nreverse (module-funcs mod))
                                                (module-data mod)
                                                (nreverse (module-data mod)))
                                          mod)))
            ((word= tok "export") (setf export t))
            ((word= tok "thread") (setf thread t))
            ;; not upstream QBE: SBCL's Lisp calling convention (amd64_sbcl)
            ((word= tok "lisp") (setf lisp t))
            ;; not upstream (qbcl #33): `lisp framearea K N function ...`, a
            ;; frame area at a fixed offset from rbp (ir.lisp fn-lispframek)
            ((word= tok "framearea")
             (unless lisp (error "qbe: framearea without lisp"))
             (let ((k (cdr (expect l :int))) (n (cdr (expect l :int))))
               (unless (and (<= 0 k 100000) (<= 0 n 100000))
                 (error "qbe: framearea ~d ~d out of range" k n))
               (setf framearea (cons k n))))
            ;; not upstream (qbcl #11, SBCL-EXTENSIONS.md A12): `lisp holdargs
            ;; N [count] function ...`, the first N parameters (and the
            ;; argument count) keep one home through the entry's range
            ;; (ir.lisp fn-argholds, backend.lisp argholds-plan)
            ((word= tok "holdargs")
             (unless lisp (error "qbe: holdargs without lisp"))
             (when holdargs (error "qbe: two holdargs"))
             (let ((n (cdr (expect l :int))))
               (unless (<= 0 n 100000) (error "qbe: holdargs ~d out of range" n))
               (setf holdargs (cons n (when (word= (lx-peek l) "count") (lx-pop l) t)))))
            ;; not upstream (qbcl #41): `lisp unboxed function ...` returns raw
            ;; values in the fixed-call registers (ir.lisp fn-lispunboxed)
            ((word= tok "unboxed")
             (unless lisp (error "qbe: unboxed without lisp"))
             (setf unboxed t))
            ;; not upstream (qbcl #41): `lisp fixed function ...` takes its
            ;; parameters in the fixed-call registers (ir.lisp fn-lispfixed)
            ((word= tok "fixed")
             (unless lisp (error "qbe: fixed without lisp"))
             (setf fixed t))
            ((word= tok "common"))
            ((word= tok "section")        ; section "name" ["flags"]
             (expect l :str)
             (when (eq (car (lx-peek l)) :str) (lx-pop l)))
            (t (return))))
        ;; top-level definition
        (cond
          ((word= tok "function")
           (let ((f (parse-fn l mod export)))
             (when lisp (setf (fn-conv f) :lisp))
             (when framearea
               (setf (fn-lispframek f) (car framearea) (fn-lispframen f) (cdr framearea)))
             (when holdargs (setf (fn-argholds f) holdargs))
             (when unboxed (setf (fn-lispunboxed f) t))
             (when fixed (setf (fn-lispfixed f) t))
             (push f (module-funcs mod))))
          (framearea (error "qbe: framearea before ~s, not function" tok))
          (holdargs (error "qbe: holdargs before ~s, not function" tok))
          ((word= tok "type")  (parse-type l mod))
          ((word= tok "data")  (parse-data l mod export thread))
          ((word= tok "dbgfile") (expect l :str))
          (t (error "qbe: top-level definition expected, got ~s" tok)))))))

(defun word= (tok str) (and (eq (car tok) :word) (string= (cdr tok) str)))

;;; not upstream (qbcl #31): the instructions a `ctx N` mark may go on (ir.lisp
;;; ins-ctx).  Each is one SSE instruction after amd64 isel: float arithmetic,
;;; a float compare (its ucomis), and the single-instruction conversions.  An
;;; op that isel expands (stoui, ultof, ...) or that has no SSE instruction
;;; would leave the mark nowhere definite, so it is refused.
(defparameter *ctx-float-compares*
  '(:ceqs :cges :cgts :cles :clts :cnes :cos :cuos
    :ceqd :cged :cgtd :cled :cltd :cned :cod :cuod
    :sclts :scles :scgts :scges :scltd :scled :scgtd :scged))
(defun ctx-op-p (op cls)
  (or (and (member op '(:add :sub :mul :div)) (member cls '(:s :d)))
      (member op *ctx-float-compares*)
      (member op '(:exts :truncd :stosi :dtosi :swtof :sltof))
      ;; not upstream (qbcl #11 S3): a target op declared with :ctx (a debug
      ;; point, dbglive.lisp)
      (let ((d (target-op op))) (and d (target-op-ctx d) t))))

(defun align-log2 (n)
  "parsetyp: an alignment N (power of two) as its log2 (parse.c `/=2` loop)."
  (integer-length (1- n)))

(defun member-spec (tok mod)
  "Map a field-member token to (values ftype size align typ-or-nil)."
  (cond
    ((eq (car tok) :typ)
     (let ((ty (intern-type mod (cdr tok))))
       (values :typ (typ-size ty) (typ-align ty) ty)))
    ((word= tok "d") (values :d 8 3 nil))
    ((word= tok "l") (values :l 8 3 nil))
    ((word= tok "s") (values :s 4 2 nil))
    ((word= tok "w") (values :w 4 2 nil))
    ((word= tok "h") (values :h 2 1 nil))
    ((word= tok "b") (values :b 1 0 nil))
    (t (error "qbe: invalid type member specifier ~s" tok))))

(defun parse-fields (l mod ty)
  "parse.c parsefields: one union variant's field list; updates TY size/align.
   Returns the variant as a vector of (ftype . len)."
  (let ((flds '()) (sz 0) (al (typ-align ty)))
    (loop
      (when (eq (car (lx-peek-nn l)) :rbrace) (lx-pop-nn l) (return))
      (multiple-value-bind (ftype s a ty1) (member-spec (lx-pop-nn l) mod)
        (when (> a al) (setf al a))
        ;; padding to the member's alignment
        (let* ((am (1- (ash 1 a))) (pad (- (logand (+ sz am) (lognot am)) sz)))
          (when (> pad 0) (push (cons :pad pad) flds))
          (let ((c 1))
            (when (eq (car (lx-peek-nn l)) :int) (setf c (cdr (lx-pop-nn l))))
            (incf sz (+ pad (* c s)))
            (dotimes (j c) (push (cons ftype (if (eq ftype :typ) ty1 s)) flds)))))
      (let ((nxt (lx-peek-nn l)))
        (cond ((eq (car nxt) :comma) (lx-pop-nn l))
              ((eq (car nxt) :rbrace) (lx-pop-nn l) (return))
              (t (error "qbe: , or } expected in type, got ~s" nxt)))))
    (let ((a (ash 1 al)))
      (when (< sz (typ-size ty)) (setf sz (typ-size ty)))
      (setf (typ-size ty) (logand (+ sz a -1) (- a)) (typ-align ty) al))
    (coerce (nreverse flds) 'vector)))

(defun parse-type (l mod)
  "type :NAME = [align N] { ... }  (parse.c parsetyp)."
  (let* ((nm (expect l :typ)) (ty (intern-type mod (cdr nm))))
    (setf (typ-align ty) -1 (typ-size ty) 0 (typ-isdark ty) nil (typ-isunion ty) nil)
    (expect l :eq)
    (let ((tok (lx-pop-nn l)))
      (when (word= tok "align")
        (let ((n (expect l :int))) (setf (typ-align ty) (align-log2 (cdr n))))
        (setf tok (lx-pop-nn l)))
      (unless (eq (car tok) :lbrace) (error "qbe: type body must start with {")))
    (let ((nxt (lx-peek-nn l)))
      (cond
        ((eq (car nxt) :int)                     ; dark (opaque) type: { SIZE }
         (setf (typ-isdark ty) t (typ-size ty) (cdr (lx-pop-nn l)))
         (when (= (typ-align ty) -1) (error "qbe: dark types need alignment"))
         (unless (eq (car (lx-pop-nn l)) :rbrace) (error "qbe: } expected")))
        ((eq (car nxt) :lbrace)                  ; union of variants
         (setf (typ-isunion ty) t)
         (let ((variants '()))
           (loop
             (unless (eq (car (lx-peek-nn l)) :lbrace) (return))
             (lx-pop-nn l)
             (push (parse-fields l mod ty) variants)
             (when (eq (car (lx-peek-nn l)) :rbrace) (lx-pop-nn l) (return)))
           (setf (typ-fields ty) (coerce (nreverse variants) 'vector)
                 (typ-nunion ty) (length variants))))
        (t                                       ; single struct variant
         (setf (typ-fields ty) (vector (parse-fields l mod ty))
               (typ-nunion ty) 1))))
    ty))

(defun single->bits (f) (ldb (byte 32 0) (sb-kernel:single-float-bits f)))

(defun parse-data (l mod export thread)
  "data $NAME = [align N] { items }  (parse.c parsedat)."
  (let ((name (cdr (expect l :glo))) (align 8) (items '()))
    (expect l :eq)
    (let ((tok (lx-pop-nn l)))
      (when (word= tok "align") (setf align (cdr (expect l :int)) tok (lx-pop-nn l)))
      (unless (eq (car tok) :lbrace) (error "qbe: data { expected, got ~s" tok)))
    (block done
      (loop
        (let ((sz-tok (lx-pop-nn l)))
          (when (eq (car sz-tok) :rbrace) (return-from done))
          (let ((size (cond ((or (word= sz-tok "l") (word= sz-tok "d")) 8)
                            ((or (word= sz-tok "w") (word= sz-tok "s")) 4)
                            ((word= sz-tok "h") 2) ((word= sz-tok "b") 1)
                            ((word= sz-tok "z") :z)
                            (t (error "qbe: data size spec expected, got ~s" sz-tok))))
                (t2 (lx-pop-nn l)))
            (loop
              (case (car t2)
                (:int (push (if (eq size :z) (list :zero (cdr t2)) (list :int size (cdr t2))) items))
                (:flts (push (list :int size (single->bits (cdr t2))) items))
                (:fltd (push (list :int size (double-bits (cdr t2))) items))
                (:str  (push (list :str (cdr t2)) items))
                (:glo  (let ((rn (cdr t2)) (off 0))
                         (when (eq (car (lx-peek l)) :plus)
                           (lx-pop l) (setf off (cdr (expect l :int))))
                         (push (list :ref size rn off) items)))
                (t (return)))
              (setf t2 (lx-pop-nn l)))
            (cond ((eq (car t2) :rbrace) (return-from done))
                  ((eq (car t2) :comma))
                  (t (error "qbe: , or } expected in data, got ~s" t2)))))))
    (push (make-dat :name name :export export :thread thread :align align
                    :items (nreverse items))
          (module-data mod))))

(defun skip-braced (l)
  "Consume tokens up to and including the matching closing brace of the
next `{ ... }` group (handles nested braces, e.g. unions)."
  (loop for tok = (lx-pop l)
        until (eq (car tok) :lbrace)
        when (eq (car tok) :eof) do (error "qbe: unexpected eof, { expected"))
  (let ((depth 1))
    (loop until (zerop depth)
          for tok = (lx-pop l) do
            (case (car tok)
              (:lbrace (incf depth))
              (:rbrace (decf depth))
              (:eof (error "qbe: unexpected eof in braced group"))))))

;;; ---------------------------------------------------------------- classes

(defun parse-class (l mod)
  "Consume a class specifier token; return (values class-keyword typ)."
  (let ((tok (lx-pop l)))
    (case (car tok)
      (:typ (values :c (intern-type mod (cdr tok))))
      (:word
       (values
        ;; :o and :i are not upstream (class o, gcroots.lisp): a Lisp object, a tagged
        ;; immediate (gcroots.lisp)
        (cond ((and (= (length (cdr tok)) 1)
                    (case (char (cdr tok) 0) (#\w :w) (#\l :l) (#\o :o) (#\i :i) (#\s :s) (#\d :d))))
              ;; not upstream (qbcl #41): a whole 128-bit vector register,
              ;; for instruction results and phis only (no-class-v)
              ((string= (cdr tok) "v") :v)
              ((string= (cdr tok) "sb") :sb) ((string= (cdr tok) "ub") :ub)
              ((string= (cdr tok) "sh") :sh) ((string= (cdr tok) "uh") :uh)
              (t (error "qbe: invalid class specifier ~s" tok)))
        nil))
      (t (error "qbe: invalid class specifier ~s" tok)))))

(defun no-class-v (k what)
  "Not upstream (qbcl #41): class v is not passed, received or returned (no
ABI says how yet); refuse it as WHAT."
  (when (eq k :v) (error "qbe: class v cannot be ~a" what))
  k)

(defparameter *subword-par* '((:sb . :parsb) (:ub . :parub) (:sh . :parsh) (:uh . :paruh)))
(defparameter *subword-arg* '((:sb . :argsb) (:ub . :argub) (:sh . :argsh) (:uh . :arguh)))

(defun retclass->rettype (rc)
  (ecase rc
    (:w :retw) (:l :retl) (:s :rets) (:d :retd) ((:o :i) :retl)
    (:sb :retsb) (:ub :retub) (:sh :retsh) (:uh :retuh)
    (:c :retc) (:0 :ret0)))

;;; ---------------------------------------------------------------- function

(defun parse-fn (l mod export)
  (let ((fn (make-fn :name nil :export export))
        (tmps (make-hash-table :test 'equal))
        (blks (make-hash-table :test 'equal))
        (cons (make-hash-table :test 'equal))
        (ordered '())
        (cur nil) (cur-ins '()) (cur-phis '())
        (param-ins '()) (nlx-count 0))
    ;; con[0]=UNDEF, con[1]= the pre-seeded integer 0 (QBE parsefn seeds these);
    ;; con idx tracks interning order for rcmp.  Next new con gets idx 2.
    (setf (gethash '(:bits 0) cons) (make-con :kind :bits :value 0 :idx 1))
    (let ((ncon 2))
     (labels
        ((tmp-for (name)
           (or (gethash name tmps)
               (setf (gethash name tmps) (make-tmp name (hash-table-count tmps)))))
         (intern-con (c)
           (let ((k (con-key c)))
             (or (gethash k cons)
                 (progn (setf (con-idx c) ncon) (incf ncon)
                        (setf (gethash k cons) c)))))
         (blk-for (name)
           (or (gethash name blks)
               (setf (gethash name blks)
                     (make-blk :name name))))
         (parse-ref ()
           (let ((tok (lx-pop l)))
             (case (car tok)
               (:tmp  (tmp-for (cdr tok)))
               ;; getint() reads uint64 then reinterprets as int64; wrap to match.
               (:int  (intern-con (make-con :kind :bits :value (norm-i64 (cdr tok)))))
               (:flts (intern-con (make-con :kind :bits :value (cdr tok) :flt 1)))
               (:fltd (intern-con (make-con :kind :bits :value (cdr tok) :flt 2)))
               ;; not upstream (qbcl #41): flt 3, 128 bits (the value unsigned)
               (:vbits (intern-con (make-con :kind :bits :value (cdr tok) :flt 3)))
               (:glo  (intern-con (make-con :kind :addr :symname (cdr tok))))
               (:word (cond ((string= (cdr tok) "extern") (parse-glo '(:ext)))
                            ((string= (cdr tok) "thread") (parse-glo '(:thr)))
                            ;; not upstream (qbcl fasl step 3): `abs $name`, a
                            ;; 32-bit integer fixed at load time (ir.lisp con)
                            ((string= (cdr tok) "abs") (parse-abs))
                            (t nil)))
               (t nil))))
         (parse-glo (types)
           (let ((tok (lx-pop l)))
             (cond ((word= tok "extern") (parse-glo (cons :ext types)))
                   ((word= tok "thread") (parse-glo (cons :thr types)))
                   ((eq (car tok) :glo)
                    (intern-con (make-con :kind :addr :symname (cdr tok) :symtype types)))
                   ((word= tok "abs")
                    (error "qbe: abs does not combine with extern or thread"))
                   (t (error "qbe: global symbol expected, got ~s" tok)))))
         (parse-abs ()
           (let ((tok (lx-pop l)))
             (unless (eq (car tok) :glo)
               (error "qbe: abs: global symbol expected, got ~s" tok))
             (intern-con (make-con :kind :addr :symname (cdr tok) :symtype (list :abs)))))
         (emit (i) (push i cur-ins))
         (begin-block (name)
           (let ((b (blk-for name)))
             (when cur (finish-block b))
             (setf cur b)
             (setf cur-ins (if (null (fn-start fn)) (reverse param-ins) '()))
             (setf cur-phis '())
             (unless (fn-start fn) (setf (fn-start fn) b))
             (push b ordered)))
         (finish-block (next)
           (setf (blk-phis cur) (nreverse cur-phis))
           (setf (blk-ins cur) (nreverse cur-ins))
           (when (null (blk-jmp-type cur))     ; implicit fall-through
             (setf (blk-jmp-type cur) :jmp (blk-s1 cur) next))
           (setf (blk-link cur) next))
         (parse-arglist ()
           (expect l :lparen)
           (loop
             (when (eq (car (lx-peek l)) :rparen) (return))
             (let ((p (lx-peek l)))
               (cond
                 ((word= p "...") (lx-pop l)
                  (emit (make-ins :op :argv :cls :w)))
                 ((word= p "env") (lx-pop l)
                  (emit (make-ins :op :arge :cls :l :arg0 (parse-ref))))
                 (t (multiple-value-bind (k ty) (parse-class l mod)
                      (no-class-v k "a call argument")
                      (let ((r (parse-ref)))
                        (cond
                          ((eq k :c)
                           (emit (make-ins :op :argc :cls :l :arg0 ty :arg1 r)))
                          ((assoc k *subword-arg*)
                           (emit (make-ins :op (cdr (assoc k *subword-arg*))
                                                     :cls :w :arg0 r)))
                          (t (emit (make-ins :op :arg :cls k :arg0 r)))))))))
             (if (eq (car (lx-peek l)) :rparen) (return) (expect l :comma)))
           (expect l :rparen))
         (parse-list-args (opk)             ; not upstream: `name (a, b)` (target-ops.lisp)
           (expect l :lparen)
           (let ((acc '()))
             (loop
               (when (eq (car (lx-peek l)) :rparen) (return))
               (push (parse-ref) acc)
               (if (eq (car (lx-peek l)) :rparen) (return) (expect l :comma)))
             (expect l :rparen)
             (setf acc (nreverse acc))
             ;; qbcl #27 option (c): an op declared with more than two
             ;; values takes exactly that many; the values past two become
             ;; `xarg` instructions right before it (ir.lisp ins-xargs).  An
             ;; op declared with two or fewer takes at most two, as before.
             (let ((nx (target-op-nxargs opk)))
               (cond
                 ((plusp nx)
                  (unless (= (length acc) (+ 2 nx))
                    (error "qbe: ~a takes ~d values (~d given)" (op-name opk) (+ 2 nx) (length acc)))
                  (dolist (v (nthcdr 2 acc))
                    (emit (make-ins :op :xarg :cls :l :arg0 v))))
                 ((> (length acc) 2)
                  (error "qbe: ~a takes at most 2 values (~d given)" (op-name opk) (length acc)))))
             (values (first acc) (second acc))))
         (op-args (opk)                     ; the arguments of a plain op
           (if (target-op-list-args-p opk) (parse-list-args opk) (parse-args)))
         (parse-args ()                    ; generic comma-separated refs -> 2
           (let ((acc '()))
             (loop
               (let ((tp (car (lx-peek l))))
                 (when (member tp '(:nl :eof :rbrace)) (return)))
               ;; not upstream (qbcl #11): an op without arguments marked
               ;; `ctx N` (a :ctx :start target op, dbglive.lisp)
               (when (and (null acc) (word= (lx-peek l) "ctx")) (return))
               (push (parse-ref) acc)
               (if (eq (car (lx-peek l)) :comma) (lx-pop l) (return)))
             (setf acc (nreverse acc))
             (values (first acc) (second acc))))
         (con-int (r)                      ; RInt payload from a constant ref
           (if (and (con-p r) (eq (con-kind r) :bits)) (con-value r)
               (error "qbe: constant expected, got ~s" r)))
         (lisp-call-p ()
           ;; not upstream QBE: `call lisp $f(...)` uses SBCL's Lisp convention,
           ;; `call lisp tail $f(...)` (followed by `ret` of its result) is a tail
           ;; call.  `call lisp pushed F(env E, l START)` passes the values
           ;; already pushed below START as the arguments (qbcl #31,
           ;; SBCL's CALL-VARIABLE; amd64-sbcl.lisp).  The mark (:lisp /
           ;; :lisp-tail / :lisp-push) rides in the call's arg1 (a Lisp call
           ;; never returns a struct) until abi1 lowers the call.
           ;; `call lisp unboxed F(...)` (qbcl #41, SBCL's UNBOXED-CALL-NAMED):
           ;; the standard arguments, no argument count, and the results raw
           ;; where the target's fixed-call table puts them (amd64-sbcl.lisp
           ;; *lisp-fixed-gprs*): the call's own value is the first of its
           ;; class, `lispval %c, N` reads the N-th of its own class.
           (when (word= (lx-peek l) "lisp")
             (lx-pop l)
             (cond ((word= (lx-peek l) "tail") (lx-pop l) :lisp-tail)
                   ((word= (lx-peek l) "pushed") (lx-pop l) :lisp-push)
                   ((word= (lx-peek l) "unboxed") (lx-pop l) :lisp-unboxed)
                   ;; `call lisp counted F(..., l N)` (qbcl #25): the last value
                   ;; is the count register's content, known only at run time
                   ((word= (lx-peek l) "counted") (lx-pop l) :lisp-counted)
                   ;; `call lisp fixed [tail | unboxed] F(...)` (qbcl #41, SBCL's
                   ;; FIXED-CALL-NAMED and friends): the arguments by class in the
                   ;; fixed-call registers, no count
                   ((word= (lx-peek l) "fixed")
                    (lx-pop l)
                    (cond ((word= (lx-peek l) "tail") (lx-pop l) :lisp-fixed-tail)
                          ((word= (lx-peek l) "unboxed") (lx-pop l) :lisp-fixed-unboxed)
                          (t :lisp-fixed)))
                   (t :lisp))))
         (call-ctx (lispp)
           ;; not upstream (qbcl #11 S2): `call lisp F(...) ctx N` marks a
           ;; Lisp call with context N (ir.lisp ins-ctx); the encoder reports
           ;; where its call (or jump) instruction starts as a :call-site
           ;; pseudo-fixup, and its return address as a :call-return one.  A
           ;; tail call never returns here, so it has the first only; other
           ;; calls have no Lisp frame to report for.
           (when (word= (lx-peek l) "ctx")
             (lx-pop l)
             (unless (member lispp '(:lisp :lisp-push :lisp-counted :lisp-unboxed :lisp-fixed :lisp-fixed-unboxed
                                    :lisp-tail :lisp-fixed-tail))
               (error "qbe: ctx on a call that is not a Lisp call"))
             (cdr (expect l :int))))
         (do-call (to k ty)
           (let* ((lispp (lisp-call-p)) (callee (parse-ref)))
             (parse-arglist)               ; emits arg* ins
             (let ((cls (cond ((eq k :c) :l) ((assoc k *subword-par*) :w) (t (no-class-v k "a call result"))))
                   (arg1 (cond (lispp lispp) ((eq k :c) ty))))
               (emit (make-ins :op :call :cls cls :to to
                                         :arg0 callee :arg1 arg1
                                         :ctx (call-ctx lispp))))))
         (result-line (to)
           (expect l :eq)
           (multiple-value-bind (k ty) (parse-class l mod)
             (let ((op (lx-pop l)))
               (cond
                 ((word= op "phi")
                  (let ((args '()))
                    (loop
                      (let ((lbl (expect l :lbl)))
                        (push (cons (blk-for (cdr lbl)) (parse-ref)) args))
                      (if (eq (car (lx-peek l)) :comma) (lx-pop l) (return)))
                    (push (make-phi :to to :cls k :args (nreverse args))
                          cur-phis)))
                 ((word= op "call") (do-call to k ty))
                 ;; not upstream QBE (qbcl #18): `%pc =l blkaddr @L` closes
                 ;; the block.  Its terminator :nlx goes on to a fresh block
                 ;; (s1) and has an invisible second edge to L (s2), so every
                 ;; pass sees what is live into L.  See amd64-sbcl.lisp.
                 ((word= op "blkaddr")
                  (let ((target (blk-for (cdr (expect l :lbl))))
                        (next (blk-for (format nil "~a.nlx~d" (blk-name cur) (incf nlx-count)))))
                    (emit (make-ins :op :blkaddr :cls k :to to))
                    (setf (blk-jmp-type cur) :nlx (blk-s1 cur) next (blk-s2 cur) target)
                    (begin-block (blk-name next))))
                 ((eq (car op) :word)
                  (let ((opk (writable-op (cdr op))))
                    (unless opk (error "qbe: unknown instruction ~s" op))
                    (multiple-value-bind (a0 a1) (op-args opk)
                      (emit (make-ins :op opk :cls k :to to
                                                :arg0 a0 :arg1 a1
                                                :ctx (parse-ctx opk k))))))
                 (t (error "qbe: instruction expected, got ~s" op))))))
         (parse-ctx (opk k)
           ;; not upstream (qbcl #31): `%q =d div %a, %b ctx N` marks the
           ;; instruction with context N (ir.lisp ins-ctx).  Only the float
           ;; instructions that are one machine instruction after isel take it.
           (when (word= (lx-peek l) "ctx")
             (lx-pop l)
             (unless (ctx-op-p opk k)
               (error "qbe: ctx on ~a (class ~a) is not supported" (op-name opk) k))
             (cdr (expect l :int))))
         (resultless-line (op)
           (let ((name (cdr op)))
             (cond
               ((string= name "call")
                (let* ((lispp (lisp-call-p)) (callee (parse-ref)))
                  (parse-arglist)
                  (emit (make-ins :op :call :cls :w :arg0 callee
                                            :arg1 lispp :ctx (call-ctx lispp)))))
               ((string= name "blit")
                (let ((src (parse-ref)))
                  (expect l :comma)
                  (let ((dst (parse-ref)))
                    (expect l :comma)
                    (let ((sz (con-int (parse-ref))))
                      (emit (make-ins :op :blit0 :arg0 src :arg1 dst))
                      (emit (make-ins :op :blit1 :arg0 sz))))))
               ((string= name "vastart")
                (emit (make-ins :op :vastart :arg0 (parse-ref))))
               ((string= name "dbgloc")
                (let ((line (cdr (expect l :int))) (col 0))
                  (when (eq (car (lx-peek l)) :comma)
                    (lx-pop l) (setf col (cdr (expect l :int))))
                  (emit (make-ins :op :dbgloc :arg0 line :arg1 col))))
               (t
                (let ((opk (writable-op name)))
                  (unless opk (error "qbe: unknown instruction ~s" op))
                  (multiple-value-bind (a0 a1) (op-args opk)
                    (emit (make-ins :op opk :cls :w :arg0 a0 :arg1 a1
                                              :ctx (parse-ctx opk :w)))))))))
         (terminator (op)
           (let ((name (cdr op)))
             (cond
               ((string= name "ret")
                (setf (blk-jmp-type cur) (retclass->rettype (fn-retclass fn)))
                (cond
                  ((eq (car (lx-peek l)) :nl) (setf (blk-jmp-type cur) :ret0))
                  ((not (eq (fn-retclass fn) :0))
                   (setf (blk-jmp-arg cur) (parse-ref)))))
               ((string= name "jmp")
                (setf (blk-jmp-type cur) :jmp
                      (blk-s1 cur) (blk-for (cdr (expect l :lbl)))))
               ((string= name "jnz")
                (setf (blk-jmp-type cur) :jnz (blk-jmp-arg cur) (parse-ref))
                (expect l :comma)
                (setf (blk-s1 cur) (blk-for (cdr (expect l :lbl))))
                (expect l :comma)
                (setf (blk-s2 cur) (blk-for (cdr (expect l :lbl)))))
               ((string= name "hlt") (setf (blk-jmp-type cur) :hlt))
               ;; not upstream (qbcl #11, docs/debug-info-study.md 17.6 option 1):
               ;; `argcheck MIN, MAX, @bad, @ok` (or `argcheck MIN, @bad, @ok`,
               ;; no upper bound) ends the start block.  On entry, before the
               ;; frame is set up and before anything else of the function
               ;; runs, an argument count outside MIN..MAX goes to @bad (s2)
               ;; with the entry state the caller left; otherwise control goes
               ;; on to @ok (s1).  See SBCL-EXTENSIONS.md A11.
               ((string= name "argcheck")
                (when (fn-argcheck fn) (error "qbe: two argchecks in one function"))
                (unless (eq cur (fn-start fn))
                  (error "qbe: argcheck must end the start block, not @~a" (blk-name cur)))
                (let ((lo (cdr (expect l :int))) (hi nil))
                  (expect l :comma)
                  (when (eq (car (lx-peek l)) :int)
                    (setf hi (cdr (lx-pop l)))
                    (expect l :comma))
                  (unless (and (<= 0 lo 1000000) (or (null hi) (<= lo hi 1000000)))
                    (error "qbe: argcheck ~d, ~d out of range" lo hi))
                  (setf (fn-argcheck fn) (cons lo hi)
                        (blk-jmp-type cur) :argcheck
                        (blk-s2 cur) (blk-for (cdr (expect l :lbl))))
                  (expect l :comma)
                  (setf (blk-s1 cur) (blk-for (cdr (expect l :lbl))))))
               ;; not upstream QBE: declared target terminators (target-ops.lisp),
               ;; e.g. amd64_sbcl's nlxreturn
               ((target-jump-named name)
                (setf (blk-jmp-type cur) (target-jump-jt (target-jump-named name))))
               (t (error "qbe: unknown terminator ~s" op))))))
      ;; ---- header ----
      (unless (eq (car (lx-peek l)) :glo)
        (multiple-value-bind (rc ty) (parse-class l mod)
          (setf (fn-retclass fn) (no-class-v rc "a return class") (fn-rettyp fn) ty)))
      (setf (fn-name fn) (cdr (expect l :glo)))
      ;; params -> par ins (collected into param-ins, prepended to block 1)
      (expect l :lparen)
      (loop
        (when (eq (car (lx-peek l)) :rparen) (return))
        (let ((p (lx-peek l)))
          (cond
            ((word= p "...") (lx-pop l) (setf (fn-vararg fn) t))
            ((word= p "env") (lx-pop l)
             (push (make-ins :op :pare :cls :l :to (parse-ref)) param-ins))
            (t (multiple-value-bind (k ty) (parse-class l mod)
                 (no-class-v k "a parameter")
                 (let ((r (parse-ref)))
                   (cond
                     ((eq k :c)
                      (push (make-ins :op :parc :cls :l :to r :arg0 ty) param-ins))
                     ((assoc k *subword-par*)
                      (push (make-ins :op (cdr (assoc k *subword-par*))
                                                :cls :w :to r) param-ins))
                     (t (push (make-ins :op :par :cls k :to r) param-ins))))))))
        (if (eq (car (lx-peek l)) :rparen) (return) (expect l :comma)))
      (expect l :rparen)
      (setf param-ins (nreverse param-ins))
      (unless (eq (car (lx-pop-nn l)) :lbrace)
        (error "qbe: function body must start with {"))
      ;; ---- body ----
      (loop
        (let ((tok (lx-pop-nn l)))
          (case (car tok)
            (:rbrace (when cur (finish-block nil)) (return))
            (:lbl (begin-block (cdr tok)))
            (:tmp (result-line (tmp-for (cdr tok))))
            (:word
             (let ((name (cdr tok)))
               (cond
                 ;; `argcheck`: not upstream (qbcl #11, see terminator)
                 ((or (member name '("ret" "jmp" "jnz" "hlt" "argcheck") :test #'string=)
                      (target-jump-named name))
                  (terminator tok))
                 (t (resultless-line tok)))))
            (t (error "qbe: label, instruction or jump expected, got ~s" tok)))))
      (setf (fn-blocks fn) (nreverse ordered))
      ;; Materialize the temp registry: id -> tmp, as an extensible vector
      ;; (newtmp appends versioned temps during SSA construction).
      (let* ((n (hash-table-count tmps))
             (vec (make-array n :adjustable t :fill-pointer n)))
        (maphash (lambda (name tm) (declare (ignore name)) (setf (aref vec (tmp-id tm)) tm))
                 tmps)
        (setf (fn-tmp fn) vec))
      (setf (fn-cons fn) cons (fn-ncon fn) ncon)
      fn))))

(defun parse-file (path)
  (with-open-file (in path :direction :input)
    (let* ((buf (make-string (file-length in)))
           (n (read-sequence buf in)))
      (parse-string (subseq buf 0 n)))))
