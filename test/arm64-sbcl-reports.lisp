;;;; arm64-sbcl-reports.lisp --- what arm64_sbcl's encoder tells a debugger (qbcl #41, P7e)
;;;;
;;;; One function: the reports' kinds, places and locations, and that the text
;;;; loads dbgkeep's constant before the copy that keeps it.  That the values
;;;; are at the locations is checked in SBCL itself (qbcl p7/ops-run.lisp).
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *il* "export lisp holdargs 3 count function o $r(o %x, o %y, o %fn) {
@s
  argcheck 3, 3, @bad, @ok
@ok
  %b =l objbits %y
  %raw =l add %b, 77
  %keep =l dbgkeep 10
  %l =l lispentry %fn, -3
  %r =o call lisp %l(env %fn, o %x) ctx 7
  %b3 =l add %raw, %keep
  %b5 =l shl %b3, 1
  %z =o mkobj %b5
  ret %z
@bad
  hlt
}
")
(defun backend () (let ((fn (first (module-funcs (parse-string *il*))))) (a64-backend-pipeline fn) fn))
(let* ((*target* *arm64-sbcl-target*) (fails 0) (fn (backend)) (reports (nth-value 2 (aenc-fn fn))))
  (flet ((ok (what good) (unless good (incf fails)) (format t "~:[FAIL~;ok  ~] ~a~%" good what))
         (report (kind) (let ((l (remove kind reports :key (lambda (f) (getf f :kind)) :test-not #'eq)))
                          (and (= (length l) 1) (list (getf (first l) :offset) (getf (first l) :addend)))))
         (frame-p (loc base) (and (eq (first loc) :frame) (= (fourth loc) base))))
    (ok "frame-ready after the return address is stored" (equal (report :frame-ready) '(4 nil)))
    (ok "arg-check at the compare" (equal (report :arg-check) '(4 (3 . 3))))
    (let ((ret (report :call-return)) (live (report :debug-live)) (site (report :call-site)))
      (ok "call-return" (eql (second ret) 7))
      (ok "call-site at the call instruction before it" (equal site (list (- (first ret) 4) 7)))
      (ok "debug-live at the same place" (and (eql (first ret) (first live)) (equal (subseq (second live) 0 2) '(:loc 7))))
      (ok "the words live there are on the number stack"
          (let ((e (third (second live)))) (and (equal (sort (mapcar #'first e) #'string<) '("keep" "raw")) (every (lambda (x) (frame-p (second x) 31)) e)))))
    (let ((homes (second (report :arg-homes))))
      (ok "the arguments' homes, moved: objects, and the count, a fixnum, in the control frame"
          (and (equal (mapcar #'first homes) '(0 1 2 :count)) (every #'third homes)
               (loop for (nil loc) in homes always (frame-p loc 29))
               (= 4 (length (remove-duplicates (mapcar (lambda (h) (cddr (second h))) homes) :test #'equal)))))))
  (let* ((text (with-output-to-string (s) (a64-be-emit-fn fn s))) (con (search "#10" text)))
    (format t "~:[FAIL~;ok  ~] dbgkeep's constant is loaded~%" con)
    (unless con (incf fails)))
  (format t "~:[~d failed~;all passed~]~%" (zerop fails) fails)
  (sb-ext:exit :code (if (zerop fails) 0 1)))
