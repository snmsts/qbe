;;;; driver.lisp --- M1 end-to-end: module -> amd64 asm -> cc -> run.

(in-package #:qbe)

(defun emit-module (module &optional (stream *standard-output*))
  "Emit amd64 assembly for every function in MODULE."
  (format stream "~a.text~%" #\Tab)
  (loop for fn in (module-funcs module) for id from 0
        do (emit-fn fn stream id))
  (values))

(defun module-asm-string (module)
  (with-output-to-string (s) (emit-module module s)))

;;; build-exe, compile-and-run and a64-compile-and-run run cc and the built
;;; program through UIOP.  Without UIOP (packages.lisp, :qbe-cl-uiop) they are
;;; still defined, so the export list holds either way, but they only signal
;;; an error.  Only qbe-cl's own tests (m1, arm64-m1) call them.
#-qbe-cl-uiop
(defun driver-needs-uiop (name)
  (error "qbe-cl: ~s runs cc and the built program through UIOP, but UIOP was ~
not loaded when qbe-cl was compiled" name))

#-qbe-cl-uiop
(defun build-exe (module exe-path &key cc)
  "Needs UIOP (see above)."
  (declare (ignore module exe-path cc))
  (driver-needs-uiop 'build-exe))

#-qbe-cl-uiop
(defun compile-and-run (source &key cc)
  "Needs UIOP (see above)."
  (declare (ignore source cc))
  (driver-needs-uiop 'compile-and-run))

#+qbe-cl-uiop
(defun build-exe (module exe-path &key (cc "cc"))
  "Assemble+link MODULE into EXE-PATH via the C compiler driver."
  (uiop:with-temporary-file (:pathname asm :type "s" :keep nil)
    (with-open-file (s asm :direction :output :if-exists :supersede)
      (emit-module module s))
    (uiop:run-program (list cc (namestring asm) "-o" (namestring exe-path))
                      :error-output :string)
    exe-path))

#+qbe-cl-uiop
(defun compile-and-run (source &key (cc "cc"))
  "Parse SOURCE (a pathname or an IL string), build an executable, run it, and
return (values exit-code stdout asm-string)."
  (let* ((module (if (stringp source) (parse-string source) (parse-file source)))
         (asm (module-asm-string module)))
    (uiop:with-temporary-file (:pathname exe :type "out" :keep nil)
      (uiop:with-temporary-file (:pathname asmf :type "s" :keep nil)
        (with-open-file (s asmf :direction :output :if-exists :supersede)
          (write-string asm s))
        (uiop:run-program (list cc (namestring asmf) "-o" (namestring exe))
                          :error-output :string))
      (multiple-value-bind (out err code)
          (uiop:run-program (list (namestring exe))
                            :output :string :ignore-error-status t)
        (declare (ignore err))
        (values code out asm)))))

;;; ------------------------------------------------- arm64 naive (G1) driver
;;; Same shape as the amd64 naive path above, but each a64-emit-fn emits its own
;;; .text/.balign header, so the module driver just loops.

(defun a64-emit-module (module &optional (stream *standard-output*))
  "Emit naive arm64 (Apple) assembly for every function in MODULE."
  (loop for fn in (module-funcs module) for id from 0
        do (a64-emit-fn fn stream id))
  (values))

(defun a64-module-asm-string (module)
  (with-output-to-string (s) (a64-emit-module module s)))

#-qbe-cl-uiop
(defun a64-compile-and-run (source &key cc)
  "Needs UIOP (see build-exe)."
  (declare (ignore source cc))
  (driver-needs-uiop 'a64-compile-and-run))

#+qbe-cl-uiop
(defun a64-compile-and-run (source &key (cc "cc"))
  "Like compile-and-run but via the naive arm64 (Apple) code generator.
Returns (values exit-code stdout asm-string)."
  (let* ((module (if (stringp source) (parse-string source) (parse-file source)))
         (asm (a64-module-asm-string module)))
    (uiop:with-temporary-file (:pathname exe :type "out" :keep nil)
      (uiop:with-temporary-file (:pathname asmf :type "s" :keep nil)
        (with-open-file (s asmf :direction :output :if-exists :supersede)
          (write-string asm s))
        (uiop:run-program (list cc (namestring asmf) "-o" (namestring exe))
                          :error-output :string))
      (multiple-value-bind (out err code)
          (uiop:run-program (list (namestring exe))
                            :output :string :ignore-error-status t)
        (declare (ignore err))
        (values code out asm)))))
