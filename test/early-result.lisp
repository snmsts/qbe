;;;; early-result.lisp --- a target op's result shares no register with an operand kept alive (qbcl #41, P7f)
;;;;
;;;; usage:  ros -Q run -- --script test/early-result.lisp
;;;;
;;;; Not upstream QBE.  An op of several instructions may write its result before
;;;; it reads its last operand (arm64's ldxr / stlxr); its isel keeps the operands
;;;; alive after it (`keepalive`), so the allocator gives the result a register of
;;;; its own.  rega's last step, which moves a hinted temp into the register the
;;;; result leaves free above the op, made the op read the moved temp there.
;;;; Random functions with such an op, for both machines: the registers of the
;;;; allocated op must differ.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defun keep-isel (i fn)
  (let ((ic (copy-ins i)))
    (dolist (v (ins-list-values ic)) (emit :keepalive :w nil v nil))
    (emiti ic))
  fn)
(define-target-op :early :il-name "early" :targets ("amd64_sysv") :result :l :args (:l :l :l) :list-args t :effect :barrier
  :isel (lambda (i fn) (keep-isel i fn)) :emit "early %=, %0, %1" :encode (lambda (e i) (declare (ignore e i))))
(define-target-impl :early :arm64 :targets ("arm64") :isel (lambda (i fn) (keep-isel i fn))
  :emit "early %=, %0, %1" :encode (lambda (e i) (declare (ignore e i))))

(defun program (rs)
  (let ((vars (list "a" "b" "c" "d")) (n 0))
    (flet ((pick () (nth (random (length vars) rs) vars)))
      (with-output-to-string (s)
        (format s "export function l $f(l %a, l %b, l %c, l %d) {~%@s~%")
        (dotimes (k (+ 4 (random 14 rs)))
          (let ((v (format nil "v~d" (incf n))))
            (case (random 6 rs)
              ((0 1) (format s "  %~a =l early (%~a, %~a, %~a)~%" v (pick) (pick) (pick)))
              (2 (format s "  %~a =l call $g(l %~a, l %~a)~%" v (pick) (pick)))
              (t (format s "  %~a =l ~a %~a, %~a~%" v (nth (random 3 rs) '("add" "xor" "mul")) (pick) (pick))))
            (push v vars)))
        (format s "  %r =l add %~a, %~a~%  %r2 =l xor %r, %~a~%  ret %r2~%}~%" (pick) (pick) (pick))))))

(let ((rs (sb-ext:seed-random-state 41)) (checks 0) (fails 0))
  (loop for (target pipeline) in (list (list *amd64-sysv-target* #'be-backend-pipeline) (list *arm64-elf-target* #'a64-backend-pipeline))
        do (let ((*target* target))
             (dotimes (k 3000)
               (let ((il (program rs)))
                 (reset-stash)
                 (let ((fn (first (module-funcs (parse-string il)))))
                   (funcall pipeline fn)
                   (dolist (b (fn-blocks fn))
                     (dolist (i (blk-ins b))
                       (when (eq (ins-op i) :early)
                         (incf checks)
                         (when (some (lambda (v) (ref= v (ins-to i))) (ins-list-values i))
                           (when (< (incf fails) 3) (format t "~a: ~s~%~a" (target-name target) i il)))))))))))
  (format t "early result: ~d checks, ~d failed~%" checks fails)
  (uiop:quit (if (zerop fails) 0 1)))
