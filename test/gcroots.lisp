;;;; gcroots.lisp --- class `o` (Lisp objects) and derived pointers (src/gcroots.lisp)
;;;;
;;;; usage:  ros -Q run -- --script test/gcroots.lisp
;;;;
;;;; Not upstream QBE: class `o` (src/gcroots.lisp).  Checks that
;;;;  - `o` parses and prints, and a function without derived pointers compiles
;;;;    to the same code whether its objects are written `o` or `l`;
;;;;  - every way an `o` may not arise, or a derived pointer may not go, is
;;;;    rejected with a message naming it; a copy of an object (an alias) and
;;;;    an object's bits taken with objbits (an immediate) are not derived
;;;;    pointers; `cast` stays upstream (it cannot make an object);
;;;;  - keepalive lands after the last use of a derived pointer in each block
;;;;    (after the call for a call argument, past the call's companions);
;;;;  - the base then really lives on: across a call it gets a stack slot,
;;;;    which it does not get when written `l`.  (An untagging AND, because isel
;;;;    folds `add %v, 8` into the load's address, which keeps %v anyway.)
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(defpackage #:qbe-gcroots-test (:use #:cl #:qbe)) (in-package #:qbe-gcroots-test)

(defvar *fails* 0)
(defvar *n* 0)
(defun check (name ok &optional detail)
  (incf *n*)
  (unless ok (incf *fails*))
  (format t "~:[FAIL~;ok  ~] ~a~@[  ~a~]~%" ok name (unless ok detail)))

(defun fn-of (src) (first (module-funcs (parse-string src))))

(defun mid (src)
  "Run the mid-end through gcroots; return the function, or the error text."
  (let ((qbe::*target* qbe::*amd64-sbcl-target*) (fn (fn-of src)))
    (handler-case
        (progn
          (qbe::fill-cfg fn) (qbe::fill-use fn)
          (when (qbe::gcr-has-o-p fn) (qbe::gcr-check-classes fn))
          (qbe::promote fn) (qbe::fill-use fn) (qbe::ssa fn) (qbe::fill-use fn)
          (qbe::fill-alias fn) (qbe::loadopt fn) (qbe::fill-use fn) (qbe::fill-alias fn)
          (qbe::coalesce fn) (qbe::fill-use fn) (qbe::fill-dom fn)
          (qbe::gvn fn) (qbe::fill-cfg fn) (qbe::simplcfg fn)
          (qbe::fill-use fn) (qbe::fill-dom fn) (qbe::gcm fn) (qbe::fill-use fn)
          (qbe::ifconvert fn) (qbe::fill-cfg fn) (qbe::fill-use fn) (qbe::fill-dom fn)
          (qbe::gcroots fn)
          fn)
      (error (e) (princ-to-string e)))))

(defun il-text (fn) (with-output-to-string (s) (qbe::print-fn fn s)))

(defun asm (src) (qbe:be-emit-module (parse-string src) qbe::*amd64-sbcl-target*))

(defun ins-lines (text)
  "The instruction lines of an IL dump, trimmed."
  (loop for line in (uiop:split-string text :separator '(#\Newline))
        for l = (string-trim '(#\Space #\Tab) line)
        when (and (plusp (length l)) (not (char= (char l 0) #\@)) (not (search "function" l))
                  (not (string= l "}")))
          collect l))

;;; ------------------------------------------------------------ parse/print
(let* ((src "export lisp function o $f(o %x) {
@s
  %y =o copy %x
  %a =l add %y, -7
  %v =o load %a
  ret %v
}")
       (text (il-text (fn-of src))))
  (check "o parses and prints" (and (search "=o copy" text) (search "=o load" text)) text))

;;; ------------------------------------------------------------ rejections
(dolist (c '(("arithmetic into o" "%y =o add %x, 8
  ret %y" "arithmetic never yields an object")
             ("copy of a word into o" "%w =l add %x, 0
  %y =o copy %w
  ret %y" "make it an object with mkobj")
             ("a derived pointer made an object" "%y =l add %x, 8
  %z =o mkobj %y
  ret %z" "is made an object")
             ("cast into o (cast keeps its upstream meaning)" "%y =l add %x, 8
  %z =o cast %y
  ret %z" "arithmetic never yields an object")
             ("mkobj into a word class" "%y =l loadl %x
  %z =l mkobj %y
  %w =o copy %x
  ret %w" "mkobj of class")
             ("a derived pointer stored" "%y =l add %x, 8
  storel %y, %x
  ret %x" "is stored")
             ("a derived pointer returned" "%y =l add %x, 8
  %r =o load %y
  lispsetval 1, %y
  ret %r" "is returned")
             ("a derived pointer in a tail call" "%y =l add %x, 8
  %r =l call lisp tail $g(l %y)
  ret %r" "tail call")
             ("a narrow load into o" "%y =o loadsw %x
  ret %y" "")))
  (destructuring-bind (name body want) c
    (let ((r (mid (format nil "export lisp function o $f(o %x) {~%@s~%  ~a~%}" body))))
      (check (format nil "rejected: ~a" name)
             (and (stringp r) (search want r) (search "gcroots" r))
             r))))

(let ((r (mid "export lisp function o $f(o %x, l %n) {
@s
  jmp @l
@l
  %p =l phi @s %x, @l %q
  %q =l add %p, 8
  %v =l load %q
  %c =w cnel %v, 0
  jnz %c, @l, @d
@d
  ret %x
}")))
  (check "rejected: a derived pointer through a phi" (and (stringp r) (search "reaches a phi" r)) r))

(let ((r (mid "export lisp function o $f(o %x) {
@s
  %p =l loadl %x
  %t =l or %p, 15
  %o =o mkobj %t
  %w =l add %p, 8
  storel 0, %w
  ret %o
}")))
  (check "rejected: the tagged word used after its mkobj" (and (stringp r) (search "after its mkobj" r)) r))

;;; qbcl #37: a word from objbits is no untagged address: a fixnum step
;;; (objbits, add 2, mkobj) with the old word used after, and NIL's bits plus
;;; a displacement (a static symbol) with NIL's bits used again
(let ((r (mid "export lisp function o $f(o %x) {
@s
  %w =l objbits %x
  %v =l add %w, 2
  %o =o mkobj %v
  %u =l sar %w, 1
  storel %u, %v
  ret %o
}")))
  (check "a fixnum step from objbits: the old word may be used after the mkobj" (not (stringp r)) r))

;;; the same on a word that is no longer objbits' own (a difference of fixnums):
;;; 2 is no object's tag, which is odd
(let ((r (mid "export lisp function o $f(o %x, l %n) {
@s
  %w =l objbits %x
  %d =l sub %w, %n
  %v =l add %d, 2
  %o =o mkobj %v
  %u =l sar %d, 1
  storel %u, %v
  ret %o
}")))
  (check "a fixnum step from a word: the old word may be used after the mkobj" (not (stringp r)) r))

(let ((r (mid "export lisp function o $f(o %n) {
@s
  %b =l objbits %n
  %c =l copy %b
  %w =l add %c, -1045752
  %o =o mkobj %w
  %z =l add %b, 41
  %y =l load %z
  storel %y, %w
  ret %o
}")))
  (check "NIL's bits plus a displacement: NIL's bits may be used after the mkobj" (not (stringp r)) r))

;;; qbcl #37 D9 (b): a word a foreign call returned is the callee's memory, no
;;; allocation of this function (ALLOCATE-STATIC-VECTOR: a static-space
;;; address from C, tagged, then stored through); a Lisp call's is not exempt
(let ((r (mid "export lisp function o $f(o %x) {
@s
  %p =l call $bump(l 32)
  %t =l or %p, 15
  %o =o mkobj %t
  storeb 1, %p
  ret %o
}")))
  (check "a word from a foreign call may be used after the mkobj" (not (stringp r)) r))

(let ((r (mid "export lisp function o $f(o %x) {
@s
  %p =l call lisp $g(o %x)
  %t =l or %p, 15
  %o =o mkobj %t
  storeb 1, %p
  ret %o
}")))
  (check "rejected: a word from a Lisp call used after its mkobj" (and (stringp r) (search "after its mkobj" r)) r))

;;; ------------------------------------------------------------ aliases and immediates
(let ((r (mid "export lisp function o $f(o %x) {
@s
  %a =l copy %x
  %y =o mkobj %a
  ret %y
}")))
  (check "a copy of an object (an alias) may be made an object again" (not (stringp r)) r))

(let ((r (mid "export lisp function o $f(o %x) {
@s
  %f =l objbits %x
  %g =l add %f, 2
  %h =o mkobj %g
  ret %h
}")))
  (check "objbits says an immediate: arithmetic on it is no pointer" (not (stringp r)) r))

(let ((r (mid "export lisp function o $f(o %x) {
@s
  %a =l copy %x
  %g =l add %a, 2
  %h =o mkobj %g
  ret %h
}")))
  (check "arithmetic on an alias is a derived pointer" (and (stringp r) (search "made an object" r)) r))

(let ((r (mid "export lisp function o $f(o %x, l %n) {
@s
  jmp @l
@l
  %i =l phi @s 0, @l %i1
  %o =o mkobj %i
  %r =o call lisp $g(o %o)
  %i1 =l add %i, 2
  %c =w csltl %i1, %n
  jnz %c, @l, @d
@d
  ret %x
}")))
  (check "an immediate made an object may be used after the mkobj (only the untagged address may not)"
         (not (stringp r)) r))

;;; ------------------------------------------------------------ keepalive
(let* ((fn (mid "export lisp function l $f(o %v) {
@s
  %a =l add %v, 8
  %b =l add %a, 8
  %x =l load %b
  %y =l add %x, 1
  ret %y
}"))
       (ls (and (not (stringp fn)) (ins-lines (il-text fn)))))
  (check "keepalive after the last use of a derived pointer"
         (and ls (let ((k (position "keepalive %v" ls :test #'string=))
                       (ld (position-if (lambda (l) (search "load %b" l)) ls)))
                   (and k ld (= k (1+ ld)))))
         ls)
  (check "one keepalive per base and block" (= 1 (count "keepalive %v" ls :test #'string=)) ls))

(let* ((fn (mid "export lisp function l $f(o %v) {
@s
  %a =l add %v, 8
  %r =l call lisp $g(l %a)
  %n =l lispcount %r
  %s =l add %r, %n
  ret %s
}"))
       (ls (and (not (stringp fn)) (ins-lines (il-text fn)))))
  (check "a call argument: keepalive after the call and its companions"
         (and ls (let ((k (position "keepalive %v" ls :test #'string=))
                       (c (position-if (lambda (l) (search "lispcount" l)) ls)))
                   (and k c (= k (1+ c)))))
         ls))

(let* ((fn (mid "export lisp function l $f(o %v) {
@s
  %a =l add %v, 8
  %x =l load %a
  ret %x
}")))
  (check "lowered: no o left, the object's temp is marked boxed"
         (and (not (stringp fn))
              (not (search "=o" (il-text fn)))
              (some (lambda (tm) (and (equal (qbe::tmp-name tm) "v") (qbe::tmp-boxed tm)))
                    (coerce (qbe::fn-tmp fn) 'list)))
         fn))

;;; loadopt forwards a stored word to a load of an object: it must come out as
;;; mkobj (cast keeps its upstream meaning).  Found by the P3 suite.
(let ((r (mid "export lisp function o $f(o %x, l %q, l %p) {
@s
  storel %p, %q
  %v =o load %q
  ret %v
}")))
  (check "a stored word forwarded to an object load becomes mkobj"
         (and (not (stringp r)) (search "=l copy" (il-text r))) r))

;;; ------------------------------------------------------------ the switch (confirmation 3)
;;; A slot read as an object and again as a word (a fixnum): the second load is
;;; the first's value (loadopt), its bits, so arithmetic on it may be stored.
(let ((r (mid "export function l $f(o %x) {
@s
  %a =l add %x, 21
  %v =o load %a
  %c =w ceql %v, 0
  jnz %c, @z, @n
@z
  ret 0
@n
  %b =l add %x, 21
  %n =l load %b
  %m =l sub %n, 2
  %d =l add %x, 21
  storel %m, %d
  ret %m
}
")))
  (check "a word load forwarded from an object load gives its bits"
         (and (not (stringp r)) (= 1 (count-if (lambda (l) (search " load " l)) (ins-lines (il-text r)))))
         (if (stringp r) r (il-text r))))

;;; An address reached through a shift: not a derived pointer under :a (a miss),
;;; kept alive under :c (the default).
(defun mid-variant (v src)
  (let ((qbe::*gcroots-derived* v)) (mid src)))

(let* ((src "export lisp function l $f(o %v) {
@s
  %a =l shr %v, 4
  %b =l shl %a, 4
  %x =l load %b
  %y =l add %x, 1
  ret %y
}")
       (la (let ((f (mid-variant :a src))) (and (not (stringp f)) (ins-lines (il-text f)))))
       (misses qbe::*gcr-stat-misses*)
       (lc (let ((f (mid-variant :c src))) (and (not (stringp f)) (ins-lines (il-text f))))))
  (check ":a keeps no base for an address made by shifts (a miss)"
         (and la (not (member "keepalive %v" la :test #'string=)) (= misses 1)) (list la misses))
  (check ":c keeps the base past the load"
         (and lc (let ((k (position "keepalive %v" lc :test #'string=))
                       (ld (position-if (lambda (l) (search "load %b" l)) lc)))
                   (and k ld (= k (1+ ld)))))
         lc)
  (check "the default is :c" (eq (let ((qbe::*gcroots-derived* nil)) (qbe::gcroots-variant))
                                 (if (equal (uiop:getenv "QBE_GCROOTS_DERIVED") "a") :a :c))))

(let* ((src "export lisp function l $f(o %v) {
@s
  %f =l objbits %v
  %g =l sar %f, 1
  %h =l mul %g, 3
  ret %h
}")
       (lc (let ((f (mid-variant :c src))) (and (not (stringp f)) (ins-lines (il-text f))))))
  (check ":c follows no objbits (an immediate's bits are no pointer)"
         (and lc (not (find-if (lambda (l) (search "keepalive" l)) lc))) lc))

;;; ------------------------------------------------------------ machine level
(let ((o "export lisp function o $id(o %a) {
@s
  %b =o copy %a
  %t =l and %b, 15
  %c =w ceql %t, 7
  jnz %c, @y, @n
@y
  ret %b
@n
  ret %a
}")
      (l "export lisp function l $id(l %a) {
@s
  %b =l copy %a
  %t =l and %b, 15
  %c =w ceql %t, 7
  jnz %c, @y, @n
@y
  ret %b
@n
  ret %a
}"))
  (check "no derived pointer: o and l compile to the same code" (string= (asm o) (asm l))))

(defun slot-of (src name)
  "Run the whole amd64_sbcl backend; the stack slot SPILL gave temp NAME (-1: none)."
  (let ((qbe::*target* qbe::*amd64-sbcl-target*) (fn (fn-of src)))
    (qbe:be-backend-pipeline fn)
    (let ((tm (find name (coerce (qbe::fn-tmp fn) 'list) :key #'qbe::tmp-name :test #'equal)))
      (if tm (qbe::tmp-slot tm) :missing))))

(let ((o "export lisp function l $f(o %v) {
@s
  %a =l and %v, -16
  %r =l call lisp $g()
  %x =l load %a
  ret %x
}")
      (l "export lisp function l $f(l %v) {
@s
  %a =l and %v, -16
  %r =l call lisp $g()
  %x =l load %a
  ret %x
}"))
  (let ((so (slot-of o "v")) (sl (slot-of l "v")))
    (check "the base of a pointer live across a call is kept (stack slot), as o only"
           (and (integerp so) (>= so 0) (integerp sl) (< sl 0))
           (format nil "o: ~s  l: ~s" so sl))))

(format t "~&gcroots: ~d/~d passed~%" (- *n* *fails*) *n*)
(uiop:quit (if (zerop *fails*) 0 1))
