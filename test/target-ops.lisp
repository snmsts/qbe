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

;;; 2. the passes read a declaration's :effect.  Two ops declared here, from
;;;    outside qbe-cl, exist only to drive the passes (never emitted):
;;;    testclr8 %p writes 8 bytes at %p; %r =l testbump changes machine state
;;;    and also returns a value.
(define-target-op :test-clr8
  :il-name "testclr8" :targets ("amd64_sbcl") :result nil :args (:l) :effect :mem-write
  :emit (lambda (i e) (declare (ignore i e)) (error "test op"))
  :encode (lambda (e i) (declare (ignore e i)) (error "test op")))
(define-target-op :test-bump
  :il-name "testbump" :targets ("amd64_sbcl") :result :l :args () :effect :writes-state
  :emit (lambda (i e) (declare (ignore i e)) (error "test op"))
  :encode (lambda (e i) (declare (ignore e i)) (error "test op")))

(defun fn-ops (fn)
  (loop for b in (fn-blocks fn) append (mapcar #'ins-op (blk-ins b))))

(defun after-passes (text passes)
  "Parse TEXT (one function) for amd64_sbcl and run PASSES (functions of fn)."
  (let ((*target* *amd64-sbcl-target*))
    (let ((fn (first (module-funcs (parse-string text)))))
      (dolist (p passes fn) (funcall p fn)))))

(defun through-loadopt (text)
  (after-passes text (list #'fill-cfg #'fill-use #'promote #'fill-use #'ssa #'fill-use
                           #'fill-alias #'loadopt)))

;;; loadopt must not forward a store across an op that writes memory.
(dolist (case '(("heap pointer" "function l $f(l %p) {
@s
	storel 1, %p
	~a
	%v =l loadl %p
	ret %v
}")
                ("stack slot" "function l $f() {
@s
	%p =l alloc8 8
	storel 1, %p
	~a
	%v =l loadl %p
	ret %v
}")))
  (destructuring-bind (what fmt) case
    ;; control: without the op, the load is forwarded away (so the test can
    ;; see forwarding at all)
    (check (format nil "loadopt forwards the store (~a, control)" what)
           (not (member :load (fn-ops (through-loadopt (format nil fmt ""))))))
    (check (format nil "loadopt keeps the load after a :mem-write op (~a)" what)
           (member :load (fn-ops (through-loadopt (format nil fmt "testclr8 %p")))))))

;;; isel drops an unused result only when the op may be dropped: a state
;;; read (thread) goes, a state write that also returns a value (testbump)
;;; stays.  Checked right after isel.
(defun through-isel (text)
  (after-passes text (list #'fill-cfg #'fill-use #'promote #'fill-use #'ssa #'fill-use
                           #'fill-alias #'loadopt #'fill-use #'fill-alias #'coalesce
                           #'fill-use #'fill-dom #'gvn #'fill-cfg #'simplcfg
                           #'fill-use #'fill-dom #'gcm #'fill-use
                           #'ifconvert #'fill-cfg #'fill-use #'fill-dom
                           (lambda (fn) (funcall (target-abi1 *target*) fn))
                           #'simpl #'fill-cfg #'fill-use
                           (lambda (fn) (funcall (target-isel *target*) fn)))))

(check "isel drops an unused thread read (control)"
       (not (member :rthread (fn-ops (through-isel "function $f() {
@s
	%r =l thread
	ret
}")))))
(check "isel keeps an unused result of a :writes-state op"
       (member :test-bump (fn-ops (through-isel "function $f() {
@s
	%r =l testbump
	ret
}"))))

;;; gcm removes an unused pinned op only if it may be dropped (canelim):
;;; the state read goes, the state write stays.
(defun through-gcm (text)
  (after-passes text (list #'fill-cfg #'fill-use #'promote #'fill-use #'ssa #'fill-use
                           #'fill-alias #'loadopt #'fill-use #'fill-alias #'coalesce
                           #'fill-use #'fill-dom #'gvn #'fill-cfg #'simplcfg
                           #'fill-use #'fill-dom #'gcm)))

(check "gcm removes an unused :reads-state op (thread)"
       (not (member :rthread (fn-ops (through-gcm "function $f() {
@s
	%r =l thread
	ret
}")))))
(check "gcm keeps an unused :writes-state op (testbump)"
       (member :test-bump (fn-ops (through-gcm "function $f() {
@s
	%r =l testbump
	ret
}"))))

;;; rega drops an instruction whose result is dead (rega.c, upstream).  A
;;; declared op whose :effect forbids dropping must survive the whole backend
;;; pipeline with its (unused) result given some register; a dropped state read
;;; stays the control.
(defun through-backend (text)
  (let ((*target* *amd64-sbcl-target*))
    (setf *tmp-counter* 0)
    (let ((fn (first (module-funcs (parse-string text)))))
      (be-backend-pipeline fn)
      fn)))

(defun fn-ins-of (fn op)
  (loop for b in (fn-blocks fn) append (remove op (blk-ins b) :key #'ins-op :test-not #'eq)))

(let ((fn (through-backend "function $f() {
@s
	%r =l testbump
	ret
}")))
  (check "rega keeps an unused result of a :writes-state op"
         (fn-ins-of fn :test-bump))
  (check "rega gives the kept op's dead result a register"
         (every (lambda (i) (reg-p (ins-to i))) (fn-ins-of fn :test-bump))))
;;; with values live across it, the register given to the dead result must not
;;; be one holding a live value
(let ((fn (through-backend "function l $f(l %a, l %b) {
@s
	%r =l testbump
	%s =l add %a, %b
	ret %s
}")))
  (check "rega keeps the op with live values around it" (fn-ins-of fn :test-bump))
  (let ((bump (first (fn-ins-of fn :test-bump)))
        (add (first (fn-ins-of fn :add))))
    (check "the dead result's register is not one holding a live value"
           (and bump add (reg-p (ins-to bump))
                (not (member (ins-to bump) (list (ins-arg0 add) (ins-arg1 add))
                             :test #'ref=))))))

;;; 3. a declared op or terminator on a target that does not accept it is
;;;    refused in abi1 with an error naming it (it used to say "`lisp` calling
;;;    convention needs the amd64_sbcl target", which is about something else).
(defun emit-error (text emitter)
  "The error message EMITTER signals for TEXT, or NIL if it compiles."
  (handler-case (progn (funcall emitter (parse-string text)) nil)
    (error (c) (princ-to-string c))))

(defun sysv (m) (be-emit-module m *amd64-sysv-target*))
(defun sbcl (m) (be-emit-module m *amd64-sbcl-target*))
(defun arm64 (m) (a64-be-emit-module m *arm64-elf-target*))
(defun rv64 (m) (rv64-emit-module m *rv64-target*))

(dolist (case `(("thread" "export function l $f() {~%@s~%	%r =l thread~%	ret %r~%}~%" sysv sbcl)
                ("getfp" "export function l $f() {~%@s~%	%r =l getfp~%	ret %r~%}~%" sysv sbcl)
                ("setsp" "export function $f(l %x) {~%@s~%	setsp %x~%	ret~%}~%" arm64 sbcl)
                ("nlxreturn" "export lisp function $f() {~%@s~%	nlxreturn~%}~%" sysv sbcl)
                ("umulh" "export function l $f(l %a, l %b) {~%@s~%	%r =l umulh %a, %b~%	ret %r~%}~%" arm64 sysv)
                ("smulh" "export function l $f(l %a, l %b) {~%@s~%	%r =l smulh %a, %b~%	ret %r~%}~%" rv64 sbcl)))
  (destructuring-bind (name fmt refused accepted) case
    (let ((text (format nil fmt)))
      (let ((msg (emit-error text (symbol-function refused))))
        (check (format nil "~a refused on ~(~a~), naming it: ~a" name refused msg)
               (and msg (search (format nil "`~a` is not available on target" name) msg))))
      (let ((msg (emit-error text (symbol-function accepted))))
        (check (format nil "~a accepted on ~(~a~) (control): ~a" name accepted msg)
               (null msg))))))

;;; 4. :list-args: the IL writes `name (a, b)` (qbcl #27's error traps write
;;;    their values as a list, so a longer list later needs no producer change).
(define-target-op :test-list2
  :il-name "testlist2" :targets ("amd64_sbcl") :result nil :args (:l :l) :list-args t
  :effect :writes-state
  :emit (lambda (i e) (declare (ignore i e)) (error "test op"))
  :encode (lambda (e i) (declare (ignore e i)) (error "test op")))
(define-target-op :test-list0
  :il-name "testlist0" :targets ("amd64_sbcl") :result nil :args () :list-args t
  :effect :writes-state
  :emit (lambda (i e) (declare (ignore i e)) (error "test op"))
  :encode (lambda (e i) (declare (ignore e i)) (error "test op")))

(defun list-module (body)
  (format nil "export lisp function $f(l %x, l %y) {~%@s~%~a~%	hlt~%}~%" body))

(let* ((d1 (handler-case (printed (list-module "	testlist2 (%x, %y)
	testlist0 ()"))
             (error (c) (format nil "parse error: ~a" c)))))
  (check (format nil "a list op prints as a list: ~a" d1)
         (and (search (format nil "~Ctestlist2 (%x, %y)~%" #\Tab) d1)
              (search (format nil "~Ctestlist0 ()~%" #\Tab) d1)))
  (let ((fn (first (module-funcs (parse-string (list-module "	testlist2 (%x, %y)"))))))
    (check "a list op's values land in its two operands"
           (some (lambda (i) (and (eq (ins-op i) :test-list2)
                                  (tmp-p (ins-arg0 i)) (tmp-p (ins-arg1 i))))
                 (blk-ins (fn-start fn))))))
(let ((msg (handler-case (progn (parse-string (list-module "	testlist2 (%x, %y, %x)")) nil)
             (error (c) (princ-to-string c)))))
  (check (format nil "three values are refused with a clear error: ~a" msg)
         (and msg (search "testlist2 takes at most 2 values (3 given)" msg))))
(let ((msg (handler-case (progn (parse-string (list-module "	testlist2 %x, %y")) nil)
             (error (c) (princ-to-string c)))))
  (check (format nil "a list op without parentheses is refused: ~a" msg) msg))

(format t "~&target-ops: ~:[~d failed~;all passed~]~%" (zerop *fails*) *fails*)
(uiop:quit (if (zerop *fails*) 0 1))
