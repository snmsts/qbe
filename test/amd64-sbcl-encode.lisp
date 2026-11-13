;;;; amd64-sbcl-encode.lisp --- the encoder on the Lisp convention, vs `as`
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-sbcl-encode.lisp
;;;;
;;;; Every function of test/amd64-sbcl-e2e.lisp's module (Lisp frames, Lisp
;;;; calls, multiple values, thread/nil and their setters, the IL entry from C)
;;;; is encoded to bytes by amd64-encode and assembled from the text emitter by
;;;; `as`; the two .text images must be byte-identical (as test/encode-corpus
;;;; does for the upstream corpus), and the encoder's fixups must be `as`'s
;;;; relocations (readelf -rW: offset, kind, symbol, addend) -- the bytes alone
;;;; cannot see a dropped symbol, whose field `as` leaves 0 too (qbcl
;;;; docs/fasl-path-design.md 1.5).  The e2e test proves the code runs; this
;;;; proves the assembler is not needed for it.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)
;; testtrap4/8, used by the e2e module (qbcl #27 option (c))
(load (merge-pathnames "sbcl-trap-op.lisp" (directory-namestring *load-truename*)))

(defun sbcl-e2e-module-text ()
  "The IL module of test/amd64-sbcl-e2e.lisp (its *lisp-module* string)."
  (with-open-file (in (merge-pathnames "amd64-sbcl-e2e.lisp" (directory-namestring *load-truename*)))
    (let ((*package* (find-package :qbe)) (*read-eval* nil))
      (loop for form = (read in nil in)
            until (eq form in)
            when (and (consp form) (eq (first form) 'defparameter)
                      (string= (symbol-name (second form)) "*LISP-MODULE*"))
              do (return (third form))))))

(defun read-octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8))))
      (read-sequence v s) v)))

(defun split-ws (line)
  (let ((out '()) (cur '()))
    (loop for ch across line do
      (if (member ch '(#\Space #\Tab))
          (when cur (push (coerce (nreverse cur) 'string) out) (setf cur '()))
          (push ch cur)))
    (when cur (push (coerce (nreverse cur) 'string) out))
    (nreverse out)))

(defun reloc-kind (type)
  (cond ((member type '("R_X86_64_32S" "R_X86_64_32") :test #'string=) :abs32)
        ((string= type "R_X86_64_PC32") :pc32)
        ((string= type "R_X86_64_PLT32") :plt32)
        (t (intern type :keyword))))

(defun unquote (name)
  "The fp-pool labels are quoted in qbe-cl (\".Lfp0\"); readelf shows them bare."
  (string-trim "\"" name))

(defun parse-relocs (text)
  "readelf -rW -> ((offset kind symbol addend) ...), sorted by offset."
  (let ((out '()))
    (with-input-from-string (s text)
      (loop for line = (read-line s nil) while line do
        (let ((f (split-ws line)))
          (when (and (>= (length f) 5) (search "R_X86_64_" (third f)))
            (push (list (parse-integer (first f) :radix 16) (reloc-kind (third f)) (fifth f)
                        (if (>= (length f) 7)
                            (* (if (string= (sixth f) "-") -1 1) (parse-integer (seventh f) :radix 16))
                            0))
                  out)))))
    (sort (nreverse out) #'< :key #'first)))

(defun our-relocs (fixups)
  "The encoder's relocations (pseudo-fixups such as :ins-context dropped)."
  (sort (loop for f in fixups
              when (member (getf f :kind) '(:abs32 :pc32 :plt32))
                collect (list (getf f :offset) (getf f :kind) (unquote (getf f :symbol)) (getf f :addend)))
        #'< :key #'first))

(defun as-text-bytes (fn)
  "FN (already pipelined) through the text emitter and `as`: its .text bytes,
and its relocations as a second value."
  (reset-stash)
  (let ((asm (with-output-to-string (s)
               (be-emit-fn fn s 0)
               (format s ".section .note.GNU-stack,\"\",@progbits~%"))))
    (uiop:with-temporary-file (:pathname sf :type "s" :keep t)
      (with-open-file (o sf :direction :output :if-exists :supersede) (write-string asm o))
      (let ((of (concatenate 'string (namestring sf) ".o"))
            (bf (concatenate 'string (namestring sf) ".bin")))
        (uiop:run-program (list "as" (namestring sf) "-o" of))
        (uiop:run-program (list "objcopy" "--only-section=.text" "-O" "binary" of bf))
        (values (read-octets bf)
                (parse-relocs (uiop:run-program (list "readelf" "-rW" of) :output :string)))))))

(defun first-diff (a b)
  (loop for k below (min (length a) (length b))
        when (/= (aref a k) (aref b k)) do (return k)
        finally (return (if (= (length a) (length b)) nil (list (length a) (length b))))))

;;; Gaps before layout segments (qbcl #11 S5): `testgap` is a :boundary op
;;; asking for *TEST-GAP* bytes (target-ops.lisp :gap).  The encoder's gap and
;;; the text emitter's `.skip` must give the same bytes, with the code before
;;; the gap jumping over it and the branches across it relaxed alike.
(defvar *test-gap* 0)
(define-target-op :test-gap
  :il-name "testgap" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :boundary t
  :gap (lambda (i) (declare (ignore i)) *test-gap*)
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))

(defparameter *gap-module* "export lisp function l $gapf(l %a) {
@s
	%c =w ceql %a, 0
	jnz %c, @e, @m
@m
	%b =l call lisp $g(l %a)
	jmp @e
@e
	testgap
	%r =l add %a, 3
	ret %r
}
export lisp function l $gapl(l %n) {
@s
	jmp @h
@h
	%i =l phi @s %n, @l %j
	%j =l sub %i, 1
	%c =w csltl %j, 0
	jnz %c, @x, @l
@l
	jmp @h
@x
	testgap
	%z =l call lisp $g(l %j)
	jmp @h
}
")

(let ((*target* *amd64-sbcl-target*) (pass 0) (fails '()))
  (dolist (item (append (mapcar #'list (module-funcs (parse-string (sbcl-e2e-module-text))))
                        ;; each gap function with a gap of 0, of 3 and of 300 bytes
                        (loop for gap in '(0 3 300)
                              append (mapcar (lambda (fn) (list fn gap))
                                             (module-funcs (parse-string *gap-module*))))))
    (destructuring-bind (fn &optional (*test-gap* 0)) item
    (handler-case
        (progn
          (be-backend-pipeline fn)
          (multiple-value-bind (eb syms fixups) (enc-fn fn)
            (declare (ignore syms))
            (multiple-value-bind (tb trel) (as-text-bytes fn)
              (cond ((not (equalp eb tb))
                     (push (format nil "~a diff@~s" (fn-name fn) (first-diff eb tb)) fails))
                    ((not (equal (our-relocs fixups) trel))
                     (push (format nil "~a relocations differ: ours ~s, as ~s"
                                   (fn-name fn) (our-relocs fixups) trel)
                           fails))
                    (t (incf pass)
                       (format t "~&  ok   ~a~@[ (gap ~d)~] (~d bytes, ~d relocations)~%"
                               (fn-name fn) (and (cdr item) *test-gap*) (length eb) (length trel)))))))
      (error (c) (push (format nil "~a ERR ~a" (fn-name fn) c) fails)))))
  (format t "~&~a  (~d pass, ~d fail)~%"
          (if (null fails) "=== amd64_sbcl: ALL BYTE-EXACT vs as (and relocations) ===" "=== SOME DIFFER ===")
          pass (length fails))
  (dolist (x (reverse fails)) (format t "  FAIL ~a~%" x))
  (uiop:quit (if (null fails) 0 1)))
