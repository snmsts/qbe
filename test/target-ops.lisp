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

;;; :opaque (amd64_sbcl's dbgkeep, qbcl #11): gvn does not replace the
;;; result by its operand (a copy of the same constant is, the control), gcm
;;; does not move it to the block of its only use, and removes it unused.
(let ((fmt "function l $f(l %x) {
@s
	%k =l ~a 10
	jnz %x, @a, @b
@a
	ret %x
@b
	ret %k
}"))
  (let ((ctl (through-gcm (format nil fmt "copy")))
        (fn (through-gcm (format nil fmt "dbgkeep"))))
    (check "gvn replaces a copy of a constant (control)" (not (member :copy (fn-ops ctl))))
    (check "gvn keeps a dbgkeep of a constant" (member :dbgkeep (fn-ops fn)))
    (check "gcm leaves a dbgkeep in its block"
           (member :dbgkeep (mapcar #'ins-op (blk-ins (fn-start fn)))))))
(check "gcm removes an unused :opaque op (dbgkeep)"
       (not (member :dbgkeep (fn-ops (through-gcm "function $f() {
@s
	%r =l dbgkeep 10
	ret
}")))))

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
	%s =l xor %a, %b
	ret %s
}")))
  (check "rega keeps the op with live values around it" (fn-ins-of fn :test-bump))
  (let ((bump (first (fn-ins-of fn :test-bump)))
        (use (first (fn-ins-of fn :xor))))
    (check "the dead result's register is not one holding a live value"
           (and bump use (reg-p (ins-to bump))
                (not (member (ins-to bump) (list (ins-arg0 use) (ins-arg1 use))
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
                ("udiv2" "export function l $f(l %a, l %b) {~%@s~%	%r =l udiv2 (0, %a, %b)~%	ret %r~%}~%" arm64 sysv)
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
  (check (format nil "three values for an op declared with two are refused: ~a" msg)
         (and msg (search "testlist2 takes at most 2 values (3 given)" msg))))
(let ((msg (handler-case (progn (parse-string (list-module "	testlist2 %x, %y")) nil)
             (error (c) (princ-to-string c)))))
  (check (format nil "a list op without parentheses is refused: ~a" msg) msg))

;;; 5. more than two values (qbcl #27 option (c)): an op declared with N > 2
;;;    :args takes exactly N; values 3..N ride in `xarg`s before it, which
;;;    gcm keeps next to it and isel folds into ins-xargs; liveness, spill
;;;    and rega treat them as uses at the op, each in a register there.
;;;    testtrap4/8 (test/sbcl-trap-op.lisp) write SBCL's trap bytes.
(load (merge-pathnames "sbcl-trap-op.lisp" (directory-namestring *load-truename*)))

(defun trap-module (params body)
  (format nil "export lisp function l $f(~a) {~%@s~%~a~%}~%" params body))

;; parse: two operands and the xargs in order, right before the op
(let* ((fn (first (module-funcs (parse-string (trap-module "l %a, l %b, l %c"
                                                           "	testtrap4 (%a, %b, %c, 7)
	hlt")))))
       (ins (blk-ins (fn-start fn)))
       (k (position :test-trap4 ins :key #'ins-op))
       (op (and k (nth k ins))))
  (check "parse: the op is there" op)
  (when op
    (check "parse: values 1 and 2 are the op's operands"
           (and (tmp-p (ins-arg0 op)) (string= (tmp-name (ins-arg0 op)) "a")
                (tmp-p (ins-arg1 op)) (string= (tmp-name (ins-arg1 op)) "b")))
    (check "parse: values 3 and 4 are xargs right before it, in order"
           (and (>= k 2)
                (eq (ins-op (nth (- k 2) ins)) :xarg) (eq (ins-op (nth (- k 1) ins)) :xarg)
                (tmp-p (ins-arg0 (nth (- k 2) ins)))
                (string= (tmp-name (ins-arg0 (nth (- k 2) ins))) "c")
                (con-p (ins-arg0 (nth (- k 1) ins)))))
    (check "parse: no xargs on the op before isel" (null (ins-xargs op)))))
;; print: the dump shows the list as written and parses back to the same text
(let* ((src (trap-module "l %a, l %b, l %c" "	testtrap4 (%a, %b, %c, 7)
	hlt"))
       (d1 (printed src))
       (d2 (handler-case
               (printed (with-output-to-string (s)
                          ;; the dump's header and `par`s back into a signature
                          (format s "export lisp function l $f(l %a, l %b, l %c) {~%")
                          (with-input-from-string (in d1)
                            (read-line in)
                            (loop for line = (read-line in nil) while line
                                  unless (search "=l par" line) do (write-line line s)))))
             (error (c) (format nil "parse error: ~a" c)))))
  (check (format nil "print: the list as written: ~a" d1)
         (search (format nil "~Ctesttrap4 (%a, %b, %c, 7)~%" #\Tab) d1))
  (check (format nil "print: parses back to the same text~%~a~%--- vs ---~%~a" d1 d2)
         (string= d1 d2)))
;; wrong counts
(dolist (case '(("(%a, %b, %c)" "testtrap4 takes 4 values (3 given)")
                ("(%a, %b, %c, %a, %b)" "testtrap4 takes 4 values (5 given)")
                ("(%a, %b)" "testtrap4 takes 4 values (2 given)")))
  (destructuring-bind (args want) case
    (let ((msg (handler-case (progn (parse-string (trap-module "l %a, l %b, l %c"
                                                               (format nil "	testtrap4 ~a~%	hlt" args)))
                                    nil)
                 (error (c) (princ-to-string c)))))
      (check (format nil "~a refused: ~a" args msg) (and msg (search want msg))))))
;; declarations: more than two values only for a list op, only of class w/l
(dolist (case '(((:args (:l :l :l)) "more than 2 needs :list-args")
                ((:args (:l :l :d) :list-args t) "must be of class :w or :l")))
  (destructuring-bind (opts want) case
    (let ((msg (handler-case (progn (apply #'register-target-op :test-bad3
                                           :il-name "testbad3" :targets '("amd64_sbcl") :result nil
                                           :emit "" :encode (lambda (e i) (declare (ignore e i)))
                                           opts)
                                    nil)
                 (error (c) (princ-to-string c)))))
      (check (format nil "declaration ~s refused: ~a" opts msg) (and msg (search want msg))))))

;; gcm keeps the xargs next to the op even when it schedules their
;; definitions late: %c and %d are computed before the trap in the source, in
;; another block; gcm may sink them, but not between xarg and the op
(let* ((fn (through-gcm (trap-module "l %a, l %b, l %n" "	%c =l add %a, 5
	%d =l mul %b, 3
	jnz %n, @t, @f
@t
	%e =l add %c, %d
	testtrap4 (%a, %e, %c, %d)
	hlt
@f
	ret 0"))))
  (check "gcm: the xargs stay right before the op"
         (every (lambda (b)
                  (let ((ops (mapcar #'ins-op (blk-ins b))))
                    (let ((k (position :test-trap4 ops)))
                      (or (null k)
                          (and (>= k 2) (eq (nth (- k 1) ops) :xarg) (eq (nth (- k 2) ops) :xarg))))))
                (fn-blocks fn))))

;; gcroots: a derived pointer among the values past two keeps its base alive
;; through the op, and the keepalive goes after the op, not between an xarg
;; and it (isel needs them adjacent)
(let* ((src (trap-module "o %v, l %b" "	%a =l add %v, 8
	testtrap4 (%b, %b, %a, %b)
	hlt"))
       (fn (after-passes src (list #'fill-cfg #'fill-use #'promote #'fill-use #'ssa #'fill-use
                                   #'fill-alias #'loadopt #'fill-use #'fill-alias #'coalesce
                                   #'fill-use #'fill-dom #'gvn #'fill-cfg #'simplcfg
                                   #'fill-use #'fill-dom #'gcm #'fill-use
                                   #'ifconvert #'fill-cfg #'fill-use #'fill-dom #'gcroots)))
       (ops (mapcar #'ins-op (blk-ins (fn-start fn))))
       (k (position :test-trap4 ops)))
  (check (format nil "gcroots: keepalive right after the op, xargs still before it: ~s" ops)
         (and k (eq (nth (1+ k) ops) :keepalive)
              (eq (nth (- k 1) ops) :xarg) (eq (nth (- k 2) ops) :xarg)))
  (check "gcroots: the function goes through the backend"
         (handler-case (progn (through-backend src) t) (error () nil))))

;; through the whole backend: the xargs are folded in, every value is in a
;; register, distinct values in distinct registers, the same temp in the same
;; one, and no xarg instruction is left
(defun trap-ins (fn op)
  (loop for b in (fn-blocks fn) append (remove op (blk-ins b) :key #'ins-op :test-not #'eq)))

(let* ((fn (through-backend (trap-module "l %a, l %b, l %n" "	%c =l add %a, 5
	%d =l mul %b, 3
	jnz %n, @t, @f
@t
	testtrap4 (%c, %d, %c, 7)
	hlt
@f
	%r =l add %c, %d
	ret %r")))
       (op (first (trap-ins fn :test-trap4)))
       (vals (and op (ins-list-values op))))
  (check "backend: no xarg left" (null (trap-ins fn :xarg)))
  (check (format nil "backend: four values, all registers: ~s" vals)
         (and (= (length vals) 4) (every #'reg-p vals)))
  (when (and (= (length vals) 4) (every #'reg-p vals))
    (check "backend: the same temp (values 1 and 3) is in the same register"
           (= (rhw (first vals)) (rhw (third vals))))
    (check "backend: different values are in different registers"
           (= 3 (length (remove-duplicates (mapcar #'rhw vals)))))))

;; register pressure: eight values made before a Lisp call (which clobbers
;; every register) and used on both paths after it are spilled across it
;; and reloaded for the trap; the
;; trap still names eight distinct registers, and its values were loaded from
;; the slots they were spilled to
(let* ((fn (through-backend (trap-module "l %a, l %b, l %n" "	%v1 =l add %a, 1
	%v2 =l add %a, 2
	%v3 =l add %b, 3
	%v4 =l add %b, 4
	%v5 =l mul %a, 5
	%v6 =l mul %b, 6
	%v7 =l xor %a, 7
	%v8 =l xor %b, 8
	%r =l call lisp $g(l %n)
	jnz %r, @t, @f
@t
	testtrap8 (%v1, %v2, %v3, %v4, %v5, %v6, %v7, %v8)
	hlt
@f
	%s1 =l add %v1, %v2
	%s2 =l add %v3, %v4
	%s3 =l add %v5, %v6
	%s4 =l add %v7, %v8
	%s5 =l add %s1, %s2
	%s6 =l add %s3, %s4
	%s7 =l add %s5, %s6
	ret %s7")))
       (op (first (trap-ins fn :test-trap8)))
       (vals (and op (ins-list-values op)))
       (reloads (loop for b in (fn-blocks fn)
                      sum (count-if (lambda (i) (and (eq (ins-op i) :load) (slot-ref-p (ins-arg0 i))))
                                      (blk-ins b)))))
  (check (format nil "pressure: eight values in eight registers: ~s" vals)
         (and (= (length vals) 8) (every #'reg-p vals)
              (= 8 (length (remove-duplicates (mapcar #'rhw vals))))))
  (check (format nil "pressure: the values were spilled across the call and reloaded (~d reloads)" reloads)
         (>= reloads 8))
  (check "pressure: the encoder writes each value's register in SBCL's sc+offset bytes"
         (and op (every #'reg-p vals)
              (equal (test-trap-bytes op)
                     (list* #xcc (test-trap-code)
                            (loop for r in vals
                                  append (let ((v (make-array 4 :element-type '(unsigned-byte 8)
                                                                :fill-pointer 0 :adjustable t)))
                                           (sb-c:write-var-integer
                                            (sb-c:make-sc+offset
                                             (sb-c:sc-number (sb-c:sc-or-lose 'sb-vm::descriptor-reg))
                                             (rhw r))
                                            v)
                                           (coerce v 'list))))))))

;;; 6. layout segments (qbcl #11 S5): a :boundary op starts a segment.
;;;    simplcfg does not join the block that holds it to its only
;;;    predecessor, and rega puts an edge-move block at the end of its
;;;    predecessor's segment.  `testseg` is the boundary; `testmark`, the same
;;;    op without :boundary, is the control.  Both encode to nothing.
(define-target-op :test-seg
  :il-name "testseg" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :boundary t
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))
(define-target-op :test-mark
  :il-name "testmark" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))

(defun block-names (fn) (mapcar #'blk-name (fn-blocks fn)))

(let ((fmt "function l $f(l %a) {
@s
	%b =l add %a, 1
	jmp @t
@t
	~a
	%c =l add %b, %a
	ret %c
}"))
  (let ((ctl (through-gcm (format nil fmt "testmark")))
        (seg (through-gcm (format nil fmt "testseg"))))
    (check (format nil "simplcfg joins @t to @s without a boundary (control): ~s" (block-names ctl))
           (equal (block-names ctl) '("s")))
    (check (format nil "simplcfg keeps @t, which starts a segment: ~s" (block-names seg))
           (equal (block-names seg) '("s" "t")))))

;;; A loop that swaps two values needs moves on its back edge: rega makes an
;;; edge block there (named PRED_SUCC).  Upstream puts it at the function's
;;; end; with a segment after the loop it goes at the end of the loop's segment.
(let* ((fmt "function l $f(l %n) {
@s
	jmp @h
@h
	%x =l phi @s 1, @l %y
	%y =l phi @s 2, @l %x
	%i =l phi @s %n, @l %j
	%j =l sub %i, 1
	jnz %j, @l, @e
@l
	%z =l call lisp $g(l %x, l %y)
	jmp @h
@e
	~a
	%r =l add %x, %y
	ret %r
}")
       (ctl (through-backend (format nil fmt "testmark")))
       (seg (through-backend (format nil fmt "testseg")))
       (edge-p (lambda (b) (search "_" (blk-name b)))))
  ;; (simpljmp's shared `ret` block, last, is not an edge block)
  (flet ((layout (fn) (loop for b in (fn-blocks fn) unless (string= (blk-name b) "ret")
                            collect (if (funcall edge-p b) :edge (blk-name b)))))
    (check (format nil "the swap loop gets an edge block (control): ~s" (block-names ctl))
           (some edge-p (fn-blocks ctl)))
    ;; qbcl #41 (worklog 291): place-blocks puts an edge block after its
    ;; predecessor, within the segment, so neither "last" holds any more;
    ;; what matters is that a segment's code stays together
    (check (format nil "without a boundary, the edge blocks are in the layout (control): ~s" (block-names ctl))
           (member :edge (layout ctl)))
    (check (format nil "with a boundary, the loop's edge blocks stay in the loop's segment: ~s" (block-names seg))
           (let* ((l (layout seg)) (e (position "e" l :test #'equal)))
             (and e (member :edge l)
                  (every (lambda (x) (not (eq x :edge))) (nthcdr e l)))))
    (check (format nil "with a boundary, the same blocks as without: ~s / ~s" (block-names seg) (block-names ctl))
           (equal (sort (block-names seg) #'string<) (sort (block-names ctl) #'string<)))
    (format t "~&layout without a boundary: ~s~%layout with one:          ~s~%" (block-names ctl) (block-names seg))))

;;; The block that starts a segment is proved unreachable (its condition is a
;;; constant only gvn sees), a later one of the segment is not: the boundary
;;; moves to that one.  A dead segment's own boundary goes with it.
(flet ((holders (fn) (loop for b in (fn-blocks fn) when (blk-boundary-p b) collect (blk-name b))))
  (let* ((fmt "function l $f(l %a) {
@s
	%x =l sub 5, 5
	jnz %x, @dead, @m
@m
	jnz %a, @live, @r
@r
	ret %a
@dead
	testseg
	%b =l call $g(l %a)
	ret %b
@~a
	~a
	%c =l call $h(l %a)
	ret %c
}")
         (moved (through-gcm (format nil fmt "live" "")))
         (own (through-gcm (format nil fmt "live" "testseg"))))
    (check (format nil "gvn drops the segment's first block: ~s" (block-names moved))
           (not (member "dead" (block-names moved) :test #'string=)))
    (check (format nil "the segment starts at its first live block: ~s" (holders moved))
           (equal (holders moved) '("live")))
    (check (format nil "a dead segment's boundary does not join the next one's: ~s" (holders own))
           (and (equal (holders own) '("live"))
                (= 1 (count :test-seg (blk-ins (find "live" (fn-blocks own) :key #'blk-name :test #'string=))
                            :key #'ins-op))))))

;;; 7. gaps before layout segments (qbcl #11 S5): a :boundary op with a :gap
;;;    makes the encoder leave that many bytes free before its segment.
;;;    `testgap` asks for *TEST-GAP* bytes; `testgapctl` is the same boundary
;;;    without :gap (the control).  Both report their offset as :test-at.
(defvar *test-gap* 0)
(define-target-op :test-gap
  :il-name "testgap" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :boundary t
  :gap (lambda (i) (declare (ignore i)) *test-gap*)
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore i)) (enc-note-fixup e (here e) nil :test-at nil)))
(define-target-op :test-gap-ctl
  :il-name "testgapctl" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :boundary t
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore i)) (enc-note-fixup e (here e) nil :test-at nil)))

(defun encode-text (text)
  "TEXT's one function through the backend and the encoder: (values bytes fixups)."
  (let ((*target* *amd64-sbcl-target*))
    (multiple-value-bind (code syms fixups) (enc-fn (through-backend text))
      (declare (ignore syms))
      (values code fixups))))

(defun fixup-at (kind fixups)
  (let ((f (find kind fixups :key (lambda (f) (getf f :kind))))) (and f (getf f :offset))))

;;; @m falls through into the segment @e, and @s branches there: with a gap,
;;; @m must jump, and the branch spans the gap.
(let* ((fmt "function l $f(l %a) {
@s
	%c =w ceql %a, 0
	jnz %c, @e, @m
@m
	%b =l call $g(l %a)
	jmp @e
@e
	~a
	%r =l add %a, 3
	ret %r
}")
       (ctl (multiple-value-list (encode-text (format nil fmt "testgapctl"))))
       (g0 (let ((*test-gap* 0)) (multiple-value-list (encode-text (format nil fmt "testgap")))))
       (n 200)
       (g (let ((*test-gap* n)) (multiple-value-list (encode-text (format nil fmt "testgap"))))))
  (destructuring-bind (cb cf) ctl
    (destructuring-bind (gb gf) g
      (let ((cm (fixup-at :test-at cf)) (gm (fixup-at :test-at gf)) (gs (fixup-at :segment-gap gf)))
        (check "a gap of 0 encodes as the boundary without :gap (bytes)" (equalp (first g0) cb))
        (check "a gap of 0 encodes as the boundary without :gap (reports)" (equal (second g0) cf))
        (check (format nil "the gap is reported: ~s" gs)
               (and gs (eql n (getf (find :segment-gap gf :key (lambda (f) (getf f :kind))) :addend))))
        (when (and gs cm gm)
          (check (format nil "the segment starts right after the gap (~d, gap at ~d)" gm gs) (= gm (+ gs n)))
          (check "the gap holds one-byte NOPs" (every (lambda (b) (= b #x90)) (subseq gb gs (+ gs n))))
          (check "the segment's code is the control's" (equalp (subseq gb gm) (subseq cb cm)))
          ;; the block before the gap jumps over it (jmp rel32 to the segment)
          (check (format nil "the code before the gap ends in a jmp to the segment: ~s" (coerce (subseq gb (- gs 5) gs) 'list))
                 (and (= (aref gb (- gs 5)) #xe9)
                      (= (logior (aref gb (- gs 4)) (ash (aref gb (- gs 3)) 8) (ash (aref gb (- gs 2)) 16)
                                 (ash (aref gb (- gs 1)) 24))
                         n)))
          ;; the control falls through: no jmp; the branch grew to rel32
          (check (format nil "the code before the segment is the control's plus the jmp and a longer jcc (~d vs ~d)" gs cm)
                 (= gs (+ cm 5 4)))
          (format t "~&gap: control ~d bytes (segment at ~d), gap ~d: ~d bytes (gap at ~d, segment at ~d)~%"
                  (length cb) cm n (length gb) gs gm))))))

(format t "~&target-ops: ~:[~d failed~;all passed~]~%" (zerop *fails*) *fails*)
(uiop:quit (if (zerop *fails*) 0 1))
