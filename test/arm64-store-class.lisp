;;;; arm64-store-class.lisp --- a store whose op is of another class than its value (qbcl #41, P7f)
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-store-class.lisp
;;;;
;;;; `storel` of a d temp is no IL (upstream's typecheck refuses it).  amd64's
;;;; encoder happens to store the 64 bits; arm64's took the general register of
;;;; the same number.  It must refuse.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(let ((ok t) (*target* *arm64-elf-target*))
  (loop for (store cls refused) in '(("storel" "l" nil) ("stored" "d" nil) ("stores" "s" nil) ("storew" "w" nil)
                                     ("storel" "d" t) ("storew" "s" t) ("stored" "l" t) ("stores" "w" t))
        for text = (format nil "export function w $f(~a %x, l %p) {~%@s~%  ~a %x, %p~%  ret 0~%}~%" cls store)
        for got = (handler-case (progn (let ((fn (first (module-funcs (parse-string text))))) (a64-backend-pipeline fn) (aenc-fn fn)) nil) (error () t))
        do (unless (eq got refused)
             (setf ok nil)
             (format t "~a of ~a: ~:[encoded~;refused~]~%" store cls got)))
  (format t "arm64-store-class: ~:[FAIL~;ok~]~%" ok)
  (sb-ext:exit :code (if ok 0 1) :abort t))
