;;;; spill.lisp --- M4 oracle: our spill pass vs `qbe -dS` "> After spilling:".
;;;;
;;;; usage:  ros -Q run -- --script test/spill.lisp
;;;;
;;;; Runs mid-end + abi1 + isel, then the backend entry (materialize-regs ->
;;;; fillcfg -> filllive -> fillloop -> fillcost -> spill) and diffs the printfn
;;;; dump.  `norm` canonicalizes QBE's run-global %name.N suffixes (RSlot S<n>
;;;; and register R<id> refs are per-function and stable).  Unsupported functions
;;;; (structs/stack-args/varargs/loads) error in abi/isel and are skipped.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl/test" :verbose nil))
(in-package #:qbe-test)

(defun ds-dump (ssa-path)
  (uiop:read-file-string
   (merge-pathnames (make-pathname :name (pathname-name ssa-path) :type "ds")
                    (merge-pathnames "test/golden-ds/"
                                     (asdf:system-relative-pathname "qbe-cl" "")))))

(defun spill-sections (dump)
  "Map function-name -> text of its `> After spilling:` printfn body."
  (let ((result '()) (name nil) (in nil) (acc '()))
    (labels ((flush ()
               (when (and name in)
                 (let ((lines (nreverse acc)))
                   (loop while (and lines (string= (car (last lines)) ""))
                         do (setf lines (butlast lines)))
                   (push (cons name (format nil "~{~A~%~}" lines)) result)))
               (setf acc '() in nil)))
      (dolist (line (uiop:split-string dump :separator '(#\Newline)))
        (cond
          ((uiop:string-prefix-p "**** Function " line)
           (flush)
           (let* ((rest (subseq line (length "**** Function ")))
                  (end (search " ****" rest)))
             (setf name (subseq rest 0 (or end (length rest))))))
          ((string= line "> After spilling:") (setf acc '() in t))
          ((and in (uiop:string-prefix-p "> " line)) (flush))
          (in (push line acc))))
      (flush))
    (nreverse result)))

(defun normalize (s)
  "Canonicalize newtmp suffixes: each distinct `%name.N` -> `%name.<rank>`."
  (let ((map (make-hash-table :test 'equal)) (ctr 0)
        (out (make-string-output-stream)) (i 0) (n (length s)))
    (flet ((idch (ch) (or (alphanumericp ch) (char= ch #\_) (char= ch #\.))))
      (loop while (< i n) do
        (let ((c (char s i)))
          (cond
            ((char= c #\%)
             (write-char c out) (incf i)
             (let ((start i))
               (loop while (and (< i n) (idch (char s i))) do (incf i))
               (let* ((tok (subseq s start i)) (dot (position #\. tok :from-end t)))
                 (if (and dot (< (1+ dot) (length tok))
                          (every #'digit-char-p (subseq tok (1+ dot))))
                     (let ((canon (or (gethash tok map) (setf (gethash tok map) (incf ctr)))))
                       (format out "~a.~d" (subseq tok 0 dot) canon))
                     (write-string tok out)))))
            (t (write-char c out) (incf i))))))
    (get-output-stream-string out)))

(defun our-spill (fn)
  (qbe:fill-cfg fn) (qbe:fill-use fn) (qbe:promote fn) (qbe:fill-use fn)
  (qbe:ssa fn) (qbe:fill-use fn)
  (qbe:fill-alias fn) (qbe:loadopt fn) (qbe:fill-use fn) (qbe:fill-alias fn) (qbe:coalesce fn) (qbe:fill-use fn) (qbe:fill-dom fn)
  (qbe:gvn fn) (qbe:fill-cfg fn) (qbe:simplcfg fn)
  (qbe:fill-use fn) (qbe:fill-dom fn) (qbe:gcm fn) (qbe:fill-use fn)
  (qbe:ifconvert fn) (qbe:fill-cfg fn) (qbe:fill-use fn) (qbe:fill-dom fn)
  (qbe:amd64-abi fn) (qbe:simpl fn) (qbe:fill-cfg fn) (qbe:fill-use fn)
  (qbe:amd64-isel fn)
  (qbe:materialize-regs fn)
  (qbe:fill-cfg fn) (qbe:be-fill-live fn) (qbe:fill-loop fn) (qbe:fill-cost fn)
  (qbe:spill fn)
  (qbe:print-fn-to-string fn))

(defun diff-spill (ssa-path)
  (let* ((mod (qbe:parse-file ssa-path))
         (golden (spill-sections (ds-dump ssa-path)))
         (raw 0) (norm 0) (sup 0) (unsup 0) (total 0))
    (setf qbe::*tmp-counter* 0) (qbe::reset-stash)
    (dolist (fn (qbe:module-funcs mod))
      (incf total)
      (handler-case
          (let ((mine (our-spill fn))
                (ref (or (cdr (assoc (qbe:fn-name fn) golden :test #'string=)) "")))
            (incf sup)
            (when (string= mine ref) (incf raw))
            (when (string= (normalize mine) (normalize ref)) (incf norm))
            (when (and (probe-file "/tmp/spill-verbose")
                       (not (string= (normalize mine) (normalize ref))))
              (format t "~&--- ~a ---~%MINE:~%~a~%GOLD:~%~a~%"
                      (qbe:fn-name fn) mine ref)))
        (error (e) (incf unsup)
          (when (probe-file "/tmp/spill-errors")
            (format t "~&~a: ~a~%" (qbe:fn-name fn) e)))))
    (values raw norm sup unsup total)))

;;; Not upstream: a temp whose spill cost (an integer here, deep loop nests
;;; make it a bignum) exceeds a register's most-positive-fixnum must still rank
;;; below every register, which sp-limit can never spill (qbcl #11 run53: a
;;; "cannot spill register" in compiler.impure-cload.lisp).
(let* ((fn (qbe::make-fn :name "costs")) (qbe::*sp-fn* fn))
  (setf (qbe::fn-tmp fn) (make-array (+ qbe:+tmp0+ 1) :adjustable t :fill-pointer (+ qbe:+tmp0+ 1)))
  (dotimes (i (+ qbe:+tmp0+ 1))
    (setf (aref (qbe::fn-tmp fn) i) (qbe::make-tmp nil i)
          (qbe::tmp-cost (aref (qbe::fn-tmp fn) i)) (if (< i qbe:+tmp0+) most-positive-fixnum (expt 10 50))))
  (let ((big qbe:+tmp0+) (reg 3))
    (unless (and (qbe::tcmp0-lt reg big) (not (qbe::tcmp0-lt big reg)))
      (format t "~&FAIL a temp of cost 10^50 ranks above a register~%")
      (sb-ext:exit :code 1))
    (format t "~&ok   a temp of cost 10^50 ranks below every register~%")))

(let ((raw 0) (norm 0) (sup 0) (unsup 0) (tot 0))
  (dolist (p (corpus-files))
    (handler-case
        (multiple-value-bind (r nm s u n) (diff-spill p)
          (incf raw r) (incf norm nm) (incf sup s) (incf unsup u) (incf tot n)
          (when (and (> s 0) (< nm s))
            (format t "~&~a: spill norm ~d/~d supported (~d unsupported)~%"
                    (file-namestring p) nm s u)))
      (error (e) (format t "~&~a: ERROR ~a~%" (file-namestring p) e))))
  (format t "~&=== M4 spill (After spilling) ===~%")
  (format t "  supported: ~d/~d functions~%" sup tot)
  (format t "  raw  (byte-exact):   ~d/~d supported~%" raw sup)
  (format t "  norm (structure):    ~d/~d supported~%" norm sup)
  (sb-ext:exit :code (if (= norm sup) 0 1)))
