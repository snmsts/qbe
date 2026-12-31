;;;; source-strings.lisp --- every string and character in src/ is of standard characters (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/source-strings.lisp
;;;;
;;;; Not upstream QBE.  qbcl compiles src/ with SBCL's cross-compiler, which
;;;; refuses any other character in a literal, a docstring included (comments
;;;; may hold what they like).  Seen in seconds here, else late in its build.
;;;; The files qbcl has no use for are left out: other machines, the driver.
;;;;
;;;; Also: no file but ops.lisp names a package of SBCL's (sb-ext:, sb-kernel:,
;;;; ...), so that the other Lisps qbe-cl runs on (dotcl) can read them all.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))

(defvar *literals* 0)
(defvar *bad* 0)
(defun ok-char-p (c) (or (standard-char-p c) (char= c #\Newline)))
(defun walk (x file)
  (typecase x
    (cons (loop while (consp x) do (walk (pop x) file)) (when x (walk x file)))
    (string (incf *literals*)
     (let ((c (find-if-not #'ok-char-p x)))
       (when c (incf *bad*) (format t "FAIL ~a: ~s in ~s~%" file c (subseq x 0 (min 60 (length x)))))))
    (character (incf *literals*)
     (unless (ok-char-p x) (incf *bad*) (format t "FAIL ~a: ~s~%" file x)))
    (simple-vector (map nil (lambda (y) (walk y file)) x))))

(let ((files (directory (merge-pathnames "../src/*.lisp" *load-pathname*))) (*package* *package*))
  (setf files (remove-if (lambda (f) (member (pathname-name f) '("driver" "wasm") :test #'string=)) files)
        files (remove-if (lambda (f) (eql 0 (search "rv64" (pathname-name f)))) files))
  (assert (> (length files) 30))
  (dolist (f files)
    (with-open-file (in f :external-format :utf-8)
      (setf *package* (find-package "QBE"))
      (loop for form = (read in nil in)
            until (eq form in)
            do (when (and (consp form) (eq (first form) 'cl:in-package)) (eval form))
               (walk form (file-namestring f)))))
  (format t "~d files, ~d literals, ~d with other characters~%" (length files) *literals* *bad*))
;;; SB-something: outside a comment
(defun sbcl-name-p (line)
  (let ((line (subseq line 0 (position #\; line))))
    (loop for i = (search "sb-" line :test #'char-equal) then (search "sb-" line :start2 (1+ i) :test #'char-equal)
          while i
          thereis (and (or (= i 0) (find (char line (1- i)) " ('`,@"))
                       (let ((e (position-if-not (lambda (c) (or (alpha-char-p c) (char= c #\-))) line :start i)))
                         (and e (char= (char line e) #\:)))))))
(assert (sbcl-name-p "  (sb-ext:posix-getenv x)"))
(assert (not (sbcl-name-p "  (foo) ; sb-ext:x")))
(dolist (f (directory (merge-pathnames "../src/*.lisp" *load-pathname*)))
  (unless (string= (pathname-name f) "ops")
    (with-open-file (in f :external-format :utf-8)
      (loop for line = (read-line in nil) for n from 1 while line
            do (when (sbcl-name-p line) (incf *bad*) (format t "FAIL ~a:~d: a name of SBCL's: ~a~%" (file-namestring f) n line))))))
(sb-ext:exit :code (if (zerop *bad*) 0 1) :abort nil)
