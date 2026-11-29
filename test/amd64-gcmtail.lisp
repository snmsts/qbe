;;;; amd64-gcmtail.lisp --- gcm keeps a `call lisp tail` last (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-gcmtail.lisp
;;;;
;;;; Not upstream.  On amd64_sbcl a block ending in `call lisp tail` must end
;;;; in the call, before the ret of its result (the abi lowers the pair to a
;;;; jump).  gcm adds instructions at the end of blocks: gcmmove a value it
;;;; moved late (here one defined before a loop and used only after it, in the
;;;; tail call's block), sink its copies of address arithmetic.  Both now go
;;;; before the call's arguments (gcm-add-ins); gcmmove's went after the call,
;;;; and the abi refused the function ("call lisp tail not in tail position",
;;;; qbcl run230, SBCL's bignum add loops).  Checked: each function compiles,
;;;; with the jump to $g.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *cases*
  '(("moved late past a loop" "export lisp function l $f(l %a, l %n) {
@s
  %d =l loadl %a
  %x =l sar %d, 63
  %i =l copy 0
  jmp @h
@h
  %c =w csltl %i, %n
  jnz %c, @b, @x
@b
  %i =l add %i, 1
  jmp @h
@x
  %y =l add %x, %i
  %r =l call lisp tail $g(l %y)
  ret %r
}
")
    ("moved late and sunk address arithmetic" "export lisp function l $f(l %a, l %p, l %n) {
@s
  %d =l loadl %a
  %x =l sar %d, 63
  %i =l copy 0
  jmp @h
@h
  %c =w csltl %i, %n
  jnz %c, @b, @x
@b
  %o =l mul %i, 8
  %q =l add %p, %o
  storel %x, %q
  %i =l add %i, 1
  jmp @h
@x
  %o2 =l mul %i, 8
  %q2 =l add %p, %o2
  %q3 =l add %q2, -7
  storel %x, %q3
  %r =l call lisp tail $g(l %a)
  ret %r
}
")
    ;; run230's shape: a value from before the loop used only after it, then
    ;; a store whose address the exit block computes from the loop counter
    ("the bignum add loop's exit" "export lisp function l $f(l %a, l %p, l %n) {
@s
  %d =l loadl %a
  %x =l sar %d, 63
  %i =l copy 1
  jmp @h
@h
  %c =w cultl %i, %n
  jnz %c, @b, @x
@b
  %o =l mul %i, 8
  %q =l add %p, %o
  %q1 =l add %q, -7
  %v =l loadl %q1
  storel %v, %q1
  %i =l add %i, 1
  jmp @h
@x
  %f =l add %x, %i
  %o2 =l mul %i, 8
  %q2 =l add %p, %o2
  %q3 =l add %q2, -7
  storel %f, %q3
  %r =l call lisp tail $g(l %p)
  ret %r
}
")))

(let ((ok t))
  (dolist (c *cases*)
    (destructuring-bind (label il) c
      (handler-case
          (let ((asm (be-emit-module (let ((*target* *amd64-sbcl-target*)) (parse-string il)) *amd64-sbcl-target*)))
            ;; the tail call stays one: a jump to $g (the block need not be
            ;; laid out last)
            (if (search "leaq g(%rip), %r11" asm)
                (format t "~&ok   ~a~%" label)
                (progn (setf ok nil) (format t "~&FAIL ~a: no tail jump to g~%~a" label asm))))
        (error (e) (setf ok nil) (format t "~&FAIL ~a: ~a~%" label e)))))
  (format t "~&gcmtail: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
