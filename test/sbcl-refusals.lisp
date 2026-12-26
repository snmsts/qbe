;;;; sbcl-refusals.lisp --- every target but amd64_sbcl refuses SBCL's extensions
;;;;
;;;; usage:  ros -Q run -- --script test/sbcl-refusals.lisp
;;;;
;;;; Not upstream (qbcl #38 P8, SBCL-EXTENSIONS.md "Refusals").  A `lisp
;;;; function`, a `call lisp` (each form), a Lisp-only op (`*lisp-only-ops*`)
;;;; and a target op declared for amd64_sbcl only are meaningful on amd64_sbcl
;;;; alone.  Every other target must refuse each of them with an error that
;;;; names it in IL terms, never compile it as something else:
;;;;   - the Lisp convention and the Lisp-only ops: lisp-conv-check's
;;;;     "`lisp` calling convention needs the amd64_sbcl target (NAME)";
;;;;   - a declared op: target-op-check's "`op` is not available on target T";
;;;;   - a gap before a layout segment (a :boundary op's :gap, qbcl #11 S5),
;;;;     on an op declared for every target: target-op-check's "`op` leaves a
;;;;     gap before its layout segment, which target T does not implement"
;;;;     on every target but amd64's, whose emitter and encoder implement it;
;;;   - the entry's argument-count check (`argcheck`, qbcl #11): target-op-
;;;     check's "`argcheck` checks the argument count before the frame is set
;;;     up, which target T does not implement" on every target but amd64_sbcl;
;;;   - the held argument homes (`holdargs`, qbcl #11): target-op-check's
;;;     "`holdargs` keeps each argument in one home through the entry's range,
;;;     which target T does not implement" on every target but amd64_sbcl.
;;;; The targets: amd64_sysv / apple / win, arm64_apple / elf / win, rv64 (the
;;;; abi1 of each calls lisp-conv-check) and wasm (wa-emit-module calls it).
;;;; Controls: the same Lisp-convention IL and `thread` compile on amd64_sbcl,
;;;; so the refusals are about the target, not the IL.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defvar *pass* 0)
(defvar *fails* '())

(defun emit-error (text emitter)
  "The error message EMITTER signals for TEXT, or NIL if it compiles."
  (handler-case (progn (funcall emitter (parse-string text)) nil)
    (error (c) (princ-to-string c))))

(defparameter *targets*
  (append
   (loop for tg in (list *amd64-sysv-target* *amd64-apple-target* *amd64-win-target*)
         collect (let ((tg tg)) (cons (target-name tg) (lambda (m) (be-emit-module m tg)))))
   (loop for tg in (list *arm64-apple-target* *arm64-elf-target* *arm64-win-target*)
         collect (let ((tg tg)) (cons (target-name tg) (lambda (m) (a64-be-emit-module m tg)))))
   (list (cons (target-name *rv64-target*) (lambda (m) (rv64-emit-module m *rv64-target*)))
         (cons "wasm64" #'wa-emit-module)))
  "Every target that is not amd64_sbcl: (name in its messages . module emitter).")

(defun sbcl-emit (m) (be-emit-module m *amd64-sbcl-target*))

;;; The Lisp convention: (label il control-p).  Each function is named f.
(defparameter *lisp-cases*
  `(("lisp function" "export lisp function l $f(l %x) {~%@s~%	ret %x~%}~%" t)
    ("lisp framearea function" "export lisp framearea 0 1 function l $f(l %x) {~%@s~%	ret %x~%}~%" t)
    ("call lisp" "export lisp function l $f(l %x) {~%@s~%	%r =l call lisp $g(l %x)~%	ret %r~%}~%" t)
    ("call lisp from a plain function" "export function l $f(l %x) {~%@s~%	%r =l call lisp $g(l %x)~%	ret %r~%}~%" nil)
    ("call lisp ... ctx" "export lisp function l $f(l %x) {~%@s~%	%r =l call lisp $g(l %x) ctx 1~%	ret %r~%}~%" t)
    ("call lisp tail" "export lisp function l $f(l %x) {~%@s~%	%r =l call lisp tail $g(l %x)~%	ret %r~%}~%" t)
    ("call lisp pushed" "export lisp function l $f(l %x, l %s) {~%@s~%	%r =l call lisp pushed %x(l %s)~%	ret %r~%}~%" nil)
    ;; the Lisp-only ops (*lisp-only-ops*), each in a plain function: the op
    ;; alone must be what is refused
    ,@(loop for (op line) in '(("lispval" "%v =l lispval %x, 1")
                               ("asmval" "%v =l asmval %x, 1")
                               ("lispcount" "%v =l lispcount %x")
                               ("lispargc" "%v =l lispargc")
                               ("lispsetval" "lispsetval 1, %x")
                               ("lispsetcount" "lispsetcount %x")
                               ("lispmvstart" "%v =l lispmvstart %x")
                               ("lispsetreg" "lispsetreg 0, %x")
                               ("lispretasm" "lispretasm 8")
                               ("nlxstart" "%v =l nlxstart")
                               ("nlxcount" "%v =l nlxcount")
                               ("moreargs" "%v =l moreargs 2"))
            collect (list op (format nil "export function l $f(l %x) {~~%@s~~%	~a~~%	ret %x~~%}~~%" line) nil))
    ("blkaddr" "export function l $f(l %x) {~%@s~%	%v =l blkaddr @e~%	ret %x~%@e~%	ret %x~%}~%" nil)))

;;; Target ops declared for amd64_sbcl only (amd64-sbcl-ops.lisp), and its
;;; target terminator: (il-name il).
(defparameter *op-cases*
  '(("thread" "export function l $f() {~%@s~%	%r =l thread~%	ret %r~%}~%")
    ("nil" "export function l $f() {~%@s~%	%r =l nil~%	ret %r~%}~%")
    ("getfp" "export function l $f() {~%@s~%	%r =l getfp~%	ret %r~%}~%")
    ("getsp" "export function l $f() {~%@s~%	%r =l getsp~%	ret %r~%}~%")
    ("setthread" "export function $f(l %x) {~%@s~%	setthread %x~%	ret~%}~%")
    ("setnil" "export function $f(l %x) {~%@s~%	setnil %x~%	ret~%}~%")
    ("setsp" "export function $f(l %x) {~%@s~%	setsp %x~%	ret~%}~%")
    ("dbgkeep" "export function l $f() {~%@s~%	%r =l dbgkeep 10~%	ret %r~%}~%")
    ("nlxreturn" "export function $f() {~%@s~%	nlxreturn~%}~%")))

(defun note (ok what)
  (if ok
      (incf *pass*)
      (push what *fails*)))

(format t "~&--- the Lisp convention and the Lisp-only ops~%")
(dolist (c *lisp-cases*)
  (destructuring-bind (label fmt control) c
    (let ((text (format nil fmt)))
      (dolist (tg *targets*)
        (let ((msg (emit-error text (cdr tg))))
          (note (and msg (search "`lisp` calling convention needs the amd64_sbcl target (f)" msg))
                (format nil "~a on ~a: ~:[compiled~;~:*refused, but not clearly: ~a~]" label (car tg) msg))))
      (when control
        (let ((msg (emit-error text #'sbcl-emit)))
          (note (null msg) (format nil "~a on amd64_sbcl (control): ~a" label msg))))
      (format t "~&  ~a~%" label))))

(format t "~&--- target ops declared for amd64_sbcl only~%")
(dolist (c *op-cases*)
  (destructuring-bind (name fmt) c
    (let ((text (format nil fmt)))
      (dolist (tg *targets*)
        (let ((msg (emit-error text (cdr tg)))
              (want (format nil "`~a` is not available on target ~a (only amd64_sbcl~:[~;, arm64_sbcl~]) (f)" name (car tg)
                            ;; those arm64_sbcl has too (arm64-sbcl.lisp)
                            (member name '("thread" "nil" "getfp" "getsp" "setsp" "nlxreturn" "dbgkeep" "dbgslot") :test #'string=))))
          (note (and msg (search want msg))
                (format nil "~a on ~a: ~:[compiled~;~:*refused, but not clearly: ~a~]" name (car tg) msg))))
      (format t "~&  ~a~%" name))))

;;; A gap before a layout segment (qbcl #11 S5, a :boundary op's :gap) is
;;; implemented by the amd64 emitter and encoder only.  The op here is declared
;;; for every target, so the refusal is about the gap, not the op.
(format t "~&--- a gap before a layout segment~%")
(register-target-op :test-any-gap
  :il-name "testanygap" :targets (cons "amd64_sbcl" (mapcar #'car *targets*))
  :result nil :args '() :effect :writes-state :boundary t
  :gap (lambda (i) (declare (ignore i)) 8)
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))
(let ((text (format nil "export function l $f(l %x) {~%@s~%	jmp @e~%@e~%	testanygap~%	ret %x~%}~%")))
  (dolist (tg *targets*)
    (unless (member (car tg) '("amd64_sysv" "amd64_apple" "amd64_win") :test #'string=)
      (let ((msg (emit-error text (cdr tg)))
            (want (format nil "`testanygap` leaves a gap before its layout segment, which target ~a does not implement (f)" (car tg))))
        (note (and msg (search want msg))
              (format nil "testanygap on ~a: ~:[compiled~;~:*refused, but not clearly: ~a~]" (car tg) msg)))))
  ;; controls: the amd64 targets implement it
  (dolist (tg (cons (cons "amd64_sbcl" #'sbcl-emit)
                    (remove-if-not (lambda (tg) (member (car tg) '("amd64_sysv" "amd64_apple" "amd64_win") :test #'string=))
                                   *targets*)))
    (let ((msg (emit-error text (cdr tg))))
      (note (null msg) (format nil "testanygap on ~a (control): ~a" (car tg) msg))))
  (format t "~&  testanygap~%"))

;;; The entry's argument-count check (qbcl #11, `argcheck`, SBCL-EXTENSIONS.md
;;; A11): its meaning is target-agnostic, amd64_sbcl implements it
;;; (target-arg-check); every other target refuses it, naming it.
(format t "~&--- argcheck~%")
(let ((text (format nil "export lisp function l $f(l %x) {~%@s~%	argcheck 1, 1, @bad, @ok~%@ok~%	ret %x~%@bad~%	hlt~%}~%")))
  (dolist (tg *targets*)
    (let ((msg (emit-error text (cdr tg)))
          (want (format nil "`argcheck` checks the argument count before the frame is set up, which target ~a does not implement (f)" (car tg))))
      (note (and msg (search want msg))
            (format nil "argcheck on ~a: ~:[compiled~;~:*refused, but not clearly: ~a~]" (car tg) msg))))
  (let ((msg (emit-error text #'sbcl-emit)))
    (note (null msg) (format nil "argcheck on amd64_sbcl (control): ~a" msg)))
  (format t "~&  argcheck~%"))

;;; The held argument homes (qbcl #11, `holdargs`, SBCL-EXTENSIONS.md A12): the
;;; meaning is target-agnostic, amd64_sbcl implements it (target-arg-holds);
;;; every other target refuses it, naming it.
(format t "~&--- holdargs~%")
(let ((text (format nil "export lisp holdargs 1 count function l $f(l %x) {~%@s~%	ret %x~%}~%")))
  (dolist (tg *targets*)
    (let ((msg (emit-error text (cdr tg)))
          (want (format nil "`holdargs` keeps each argument in one home through the entry's range, which target ~a does not implement (f)" (car tg))))
      (note (and msg (search want msg))
            (format nil "holdargs on ~a: ~:[compiled~;~:*refused, but not clearly: ~a~]" (car tg) msg))))
  (let ((msg (emit-error text #'sbcl-emit)))
    (note (null msg) (format nil "holdargs on amd64_sbcl (control): ~a" msg)))
  (format t "~&  holdargs~%"))

;;; control: a declared op on amd64_sbcl
(let ((msg (emit-error (format nil (second (first *op-cases*))) #'sbcl-emit)))
  (note (null msg) (format nil "thread on amd64_sbcl (control): ~a" msg)))

(dolist (f (reverse *fails*)) (format t "~&FAIL ~a~%" f))
(format t "~&sbcl-refusals: ~d passed, ~d failed~%" *pass* (length *fails*))
(if *fails*
    (sb-ext:exit :code 1)
    (format t "=== ALL PASS ===~%"))
