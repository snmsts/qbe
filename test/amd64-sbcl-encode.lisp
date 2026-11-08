;;;; amd64-sbcl-encode.lisp --- the encoder on the Lisp convention, vs `as`
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-sbcl-encode.lisp
;;;;
;;;; Every function of test/amd64-sbcl-e2e.lisp's module (Lisp frames, Lisp
;;;; calls, multiple values, thread/nil and their setters, the IL entry from C)
;;;; is encoded to bytes by amd64-encode and assembled from the text emitter by
;;;; `as`; the two .text images must be byte-identical (as test/encode-corpus
;;;; does for the upstream corpus).  The e2e test proves the code runs; this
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

(defun as-text-bytes (fn)
  "FN (already pipelined) through the text emitter and `as`: its .text bytes."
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
        (read-octets bf)))))

(defun first-diff (a b)
  (loop for k below (min (length a) (length b))
        when (/= (aref a k) (aref b k)) do (return k)
        finally (return (if (= (length a) (length b)) nil (list (length a) (length b))))))

(let ((*target* *amd64-sbcl-target*) (pass 0) (fails '()))
  (dolist (fn (module-funcs (parse-string (sbcl-e2e-module-text))))
    (handler-case
        (progn
          (be-backend-pipeline fn)
          (let ((eb (nth-value 0 (enc-fn fn))) (tb (as-text-bytes fn)))
            (if (equalp eb tb)
                (progn (incf pass) (format t "~&  ok   ~a (~d bytes)~%" (fn-name fn) (length eb)))
                (push (format nil "~a diff@~s" (fn-name fn) (first-diff eb tb)) fails))))
      (error (c) (push (format nil "~a ERR ~a" (fn-name fn) c) fails))))
  (format t "~&~a  (~d pass, ~d fail)~%"
          (if (null fails) "=== amd64_sbcl: ALL BYTE-EXACT vs as ===" "=== SOME DIFFER ===")
          pass (length fails))
  (dolist (x (reverse fails)) (format t "  FAIL ~a~%" x))
  (uiop:quit (if (null fails) 0 1)))
