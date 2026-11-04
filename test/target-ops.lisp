;;;; target-ops.lisp --- declared target ops (src/target-ops.lisp)
;;;;
;;;; usage:  ros -Q run -- --script test/target-ops.lisp
;;;;
;;;; 1. print names: every amd64_sbcl op prints the mnemonic the parser
;;;;    accepts, so a printed function body parses back to the same text.
;;;;    (The printer used to write `rthread`, `rgetsp`, ... -- not IL.)
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defvar *fails* 0)
(defun check (what ok)
  (unless ok (incf *fails*) (format t "~&FAIL ~a~%" what)))

(defparameter *names-module* "function $f(l %x) {
@s
	%a =l thread
	%b =l nil
	%c =l getsp
	%d =l getfp
	setthread %x
	setnil %x
	setsp %c
	storel %a, %x
	storel %b, %x
	storel %d, %x
	ret
}")

(defun printed (text)
  (let ((*target* *amd64-sbcl-target*))
    (print-fn-to-string (first (module-funcs (parse-string text))))))

(defun as-source (dump)
  "A -d style dump back into parseable IL: the printer writes the internal
form (`function $f() {`, the parameter as `par`, `ret0`)."
  (with-output-to-string (s)
    (with-input-from-string (in dump)
      (loop for line = (read-line in nil) while line
            do (cond ((string= line "function $f() {") (write-line "function $f(l %x) {" s))
                     ((search "=l par" line))
                     ((string= line (format nil "~Cret0" #\Tab)) (format s "~Cret~%" #\Tab))
                     (t (write-line line s)))))))

(let* ((d1 (printed *names-module*))
       (d2 (handler-case (printed (as-source d1))
             (error (c) (format nil "parse error: ~a" c)))))
  (dolist (name '("thread" "nil" "getsp" "getfp" "setthread" "setnil" "setsp"))
    (check (format nil "~a printed as itself" name)
           (or (search (format nil " ~a~%" name) d1)        ; %a =l thread
               (search (format nil "~C~a " #\Tab name) d1)))) ; setthread %x
  (check (format nil "dump parses back to the same text~%~a~%--- vs ---~%~a" d1 d2)
         (string= d1 d2)))

(format t "~&target-ops: ~:[~d failed~;all passed~]~%" (zerop *fails*) *fails*)
(uiop:quit (if (zerop *fails*) 0 1))
