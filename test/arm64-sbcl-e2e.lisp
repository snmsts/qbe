;;;; arm64-sbcl-e2e.lisp --- the arm64_sbcl target's Lisp calling convention, run
;;;; under qemu-aarch64 (not upstream QBE; see src/arm64-sbcl.lisp).
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-sbcl-e2e.lisp
;;;;
;;;; `lisp` functions are entered from C through call_lisp, a stub that sets up a
;;;; control stack and the global registers.  Assembly functions play SBCL's part:
;;;; one returns a single value and garbage in the other value registers, one
;;;; returns several, and `scan`, which every kind of spill is live across, looks
;;;; at the control stack as the collector would (a raw word there is an error:
;;;; the raw words here carry a mark in their top bits) and ruins every register.
;;;; Also: the encoder's bytes against `as`, and what is refused.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export lisp function o $id(o %a) {
@s
  ret %a
}
export lisp function o $add3(o %a, o %b, o %c) {
@s
  %x =l objbits %a
  %y =l objbits %b
  %z =l objbits %c
  %y2 =l mul %y, 10
  %z2 =l mul %z, 100
  %s =l add %x, %y2
  %t =l add %s, %z2
  %r =o mkobj %t
  ret %r
}
# stack arguments, 0-based 4 and 5
export lisp function o $six(o %a, o %b, o %c, o %d, o %e, o %f) {
@s
  %x =l objbits %a
  %y =l objbits %e
  %z =l objbits %f
  %y2 =l mul %y, 10
  %z2 =l mul %z, 100
  %s =l add %x, %y2
  %t =l add %s, %z2
  %r =o mkobj %t
  ret %r
}
export lisp function o $via6(o %x) {
@s
  %r =o call lisp $six(o 2, o 4, o 6, o 8, o %x, o 12)
  %q =o call lisp $six(o %x, o 4, o 6, o 8, o %x, o %r)
  ret %q
}
# through a function object's word (x22), and tail calls: symbol, object, stack arguments
export lisp function o $viaobj(o %f, o %x) {
@s
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp %e(env %f, o %x, o 20, o 40)
  %n =o call lisp %e(env %f, o %r, o 0, o 0)
  ret %n
}
export lisp function o $tailobj(o %f, o %x) {
@s
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp tail %e(env %f, o %x, o 20, o 40)
  ret %r
}
export lisp function o $tail6(o %x) {
@s
  %r =o call lisp tail $six(o %x, o 4, o 6, o 8, o 10, o 12)
  ret %r
}
export lisp function o $env(env %f, o %x) {
@s
  %p =l add %f, 5
  %v =o load %p
  ret %v
}
export lisp function o $count(o %x) {
@s
  %n =l lispargc
  %r =o mkobj %n
  ret %r
}
# values
export lisp function o $ret0() {
@s
  lispsetcount 0
  ret
}
export lisp function o $ret3(o %a, o %b) {
@s
  lispsetval 1, %b
  lispsetval 2, %a
  lispsetcount 6
  ret %a
}
export lisp function o $three(o %a) {
@s
  lispsetval 1, 4
  lispsetval 2, 6
  lispsetcount 6
  ret %a
}
export lisp function o $recv1() {
@s
  %r =o call lisp $one(o 2)
  %v =o lispval %r, 1
  %n =l lispcount %r
  %nil =o nil
  %b1 =l objbits %v
  %b2 =l objbits %nil
  %eq =l ceql %b1, %b2
  %e8 =l mul %eq, 1000
  %b0 =l objbits %r
  %s =l add %e8, %n
  %t =l add %s, %b0
  %q =o mkobj %t
  ret %q
}
export lisp function o $recv5(o %x) {
@s
  %r =o call lisp $five(o %x)
  %v =o lispval %r, 3
  %n =l lispcount %r
  %b =l objbits %v
  %m =l mul %n, 1000
  %s =l add %b, %m
  %q0 =o mkobj %s
  %q =o call lisp $scan(o %q0)
  ret %q
}
# an unknown number of values: their count and the last one
export lisp function o $mvlast(o %f, o %x) {
@s
  %sp =l getsp
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp %e(env %f, o %x)
  %st =l lispmvstart %r
  %n =l lispcount %r
  %n4 =l mul %n, 4
  %q =l add %st, %n4
  %q1 =l sub %q, 8
  %o =o load %q1
  %g =o call lisp $scan(o %x)
  %b =l objbits %o
  %m =l mul %n, 1000
  %s =l add %m, %b
  setsp %sp
  %z =o mkobj %s
  ret %z
}
# ... and passed on to another function, with something of ours live across
export lisp function o $mvcall(o %f, o %x) {
@s
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp %e(env %f, o %x)
  %st =l lispmvstart %r
  %v =o call lisp pushed $sumall(l %st)
  %a =l objbits %v
  %b =l objbits %x
  %s =l add %a, %b
  %z =o mkobj %s
  ret %z
}
export lisp function o $recv0() {
@s
  %r =o call lisp $ret0()
  ret %r
}
")
(defparameter *spill*                   ; objects, words and doubles live across `scan`
  (with-output-to-string (s)
    (format s "export lisp function o $spill(o %a, o %b, o %c, o %d, o %last) {~%@s~%")
    (dotimes (i 20)
      (format s "  %b~d =l objbits %a~%  %w~d =l add %b~d, ~d~%  %m~d =l or %w~d, 6510615555426877440~%  %o~d =o mkobj %w~d~%  %f~d =d sltof %w~d~%"
              i i i (* 2 i) i i i i i i))
    (format s "  %g =o call lisp $scan(o %a)~%  %t0 =l objbits %g~%")
    (dotimes (i 20)
      (format s "  %n~d =l and %m~d, 65535~%  %k~d =l objbits %o~d~%  %e~d =l dtosi %f~d~%  %x~d =l add %n~d, %k~d~%  %y~d =l add %x~d, %e~d~%  %t~d =l add %t~d, %y~d~%"
              i i i i i i i i i i i i (1+ i) i i))
    (format s "  %l =l objbits %last~%  %z =l add %t20, %l~%  %r =o mkobj %z~%  ret %r~%}~%")))

(defparameter *asm* "
.text
/* u call_lisp(void *entry, u env, u *args, u n, u *cstack, u *out) */
.globl call_lisp
call_lisp:
  stp x29,x30,[sp,#-112]!
  stp x19,x20,[sp,#16]
  stp x21,x22,[sp,#32]
  stp x23,x24,[sp,#48]
  stp x25,x26,[sp,#64]
  stp x27,x28,[sp,#80]
  str x5,[sp,#96]
  mov x9,x0
  mov x22,x1
  lsl x23,x3,#1
  mov x27,x4
  str xzr,[x27]
  str xzr,[x27,#8]
  mov x29,x27            /* a frame of our own at the bottom */
  add x27,x27,#32
  mov x6,x27
  str x29,[x6]
  mov x0,#0
1: cmp x0,x3
  b.hs 2f
  ldr x1,[x2,x0,lsl #3]
  str x1,[x6,x0,lsl #3]
  add x0,x0,#1
  b 1b
2: ldp x10,x11,[x6]
  ldp x12,x13,[x6,#16]
  str x29,[x6]
  cmp x3,#4
  b.ls 3f
  add x27,x6,x3,lsl #3
3: adr x26,nilobj
  add x26,x26,#7
  mov x21,#0x2100
  mov x28,#0x2800
  mov x25,x6
  mov x4,sp
  mov x29,x6
  str x4,[x4,#104]
  blr x9
  cset x1,eq
  csel x27,x25,x27,eq
  ldr x5,[sp,#96]
  ldr x4,[sp,#104]
  mov x9,sp
  cmp x4,x9
  cset x4,ne
  stp x10,x11,[x5]
  stp x12,x13,[x5,#16]
  stp x23,x1,[x5,#32]
  stp x27,x29,[x5,#48]
  adr x2,nilobj
  add x2,x2,#7
  sub x2,x26,x2
  orr x4,x4,x2
  str x4,[x5,#64]
  ldp x19,x20,[sp,#16]
  ldp x21,x22,[sp,#32]
  ldp x23,x24,[sp,#48]
  ldp x25,x26,[sp,#64]
  ldp x27,x28,[sp,#80]
  ldp x29,x30,[sp],#112
  mov x0,x1
  ret
.balign 16
nilobj: .quad 0,0
/* one value, garbage elsewhere */
.globl one
one: str x30,[x29,#8]
  mov x11,#0x77
  mov x12,#0x77
  mov x13,#0x77
  mov x23,#0x77
  mov x25,#0x77
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
/* five values: x, 4, 6, 8, 10 */
.globl five
five: str x30,[x29,#8]
  ldr x9,[x29]
  mov x11,#4
  mov x12,#6
  mov x13,#8
  mov x23,#10
  mov x25,x29
  add x27,x29,#40
  str x23,[x29,#32]
  cmp xzr,xzr
  mov x29,x9
  ret
/* the collector's look at the control stack; then every register is ruined */
/* count * 1000 + the sum of the arguments, from the registers and the frame */
.globl sumall
sumall: str x30,[x29,#8]
  mov x1,#1000
  mul x0,x23,x1
  cmp x23,#2
  b.lo 9f
  add x0,x0,x10
  cmp x23,#4
  b.lo 9f
  add x0,x0,x11
  cmp x23,#6
  b.lo 9f
  add x0,x0,x12
  cmp x23,#8
  b.lo 9f
  add x0,x0,x13
  cmp x23,#10
  b.lo 9f
  ldr x1,[x29,#32]
  add x0,x0,x1
9: mov x10,x0
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
.globl scan
scan: str x30,[x29,#8]
  ldr x0,=cstack
  ldr x0,[x0]
  mov x3,#0x5a5a
1: cmp x0,x29
  b.hs 2f
  ldr x1,[x0],#8
  lsr x2,x1,#48
  cmp x2,x3
  b.ne 1b
  ldr x4,=rawseen
  str x1,[x4]
  b 1b
2: mov x0,#0x5a5a000000000000
  .irp r,1,2,3,4,5,6,7,8,9,14,15,16,17,18,19,20,22,23,25,30,11,12,13
  mov x\\r,x0
  .endr
  .irp r,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
  fmov d\\r,x0
  .endr
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
")
(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
typedef uint64_t u;
u stack[4096] __attribute__((aligned(16))); u *cstack = stack; u rawseen;
extern u call_lisp(void*, u, u*, u, u*, u*);
extern char id[], add3[], via6[], viaobj[], tailobj[], tail6[], env[], count[], ret0[], ret3[], recv1[], recv5[], recv0[], spill[], mvlast[], mvcall[], three[], one[], five[];
static int fails, checks; static u o[9];
#define CHECK(n, g, w) do { checks++; if ((u)(g) != (u)(w)) { fails++; printf(\"FAIL %s: %lx, not %lx\\n\", n, (u)(g), (u)(w)); } } while (0)
static u run(const char *n, void *f, u e, u nargs, u a, u b, u c, u d, u x) {
  u args[8] = {a, b, c, d, x};
  u multi = call_lisp(f, e, args, nargs, stack, o);
  CHECK(n, o[6], (u)(stack + 4)); CHECK(n, o[7], (u)stack); CHECK(n, o[8], 0); CHECK(n, rawseen, 0);
  return multi;
}
int main(void) {
  static u fobj[2] __attribute__((aligned(16)));       /* word 0 is read at bits - 3, word 1 at bits + 5 */
  fobj[0] = (u)add3; fobj[1] = 4242;
  u F = (u)fobj + 3;
  CHECK(\"id\", run(\"id\", id, 0, 1, 14, 0, 0, 0, 0), 0); CHECK(\"id\", o[0], 14);
  run(\"add3\", add3, 0, 3, 2, 4, 6, 0, 0); CHECK(\"add3\", o[0], 642);
  run(\"via6\", via6, 0, 1, 10, 0, 0, 0, 0); CHECK(\"via6\", o[0], 10 + 100 + 100 * (2 + 100 + 1200));
  run(\"viaobj\", viaobj, 0, 2, F, 2, 0, 0, 0); CHECK(\"viaobj\", o[0], 4202);
  run(\"tailobj\", tailobj, 0, 2, F, 2, 0, 0, 0); CHECK(\"tailobj\", o[0], 4202);
  run(\"tail6\", tail6, 0, 1, 2, 0, 0, 0, 0); CHECK(\"tail6\", o[0], 1302);
  run(\"env\", env, F, 1, 2, 0, 0, 0, 0); CHECK(\"env\", o[0], 4242);
  run(\"count\", count, 0, 1, 2, 0, 0, 0, 0); CHECK(\"count\", o[0], 2);
  CHECK(\"ret0\", run(\"ret0\", ret0, 0, 0, 0, 0, 0, 0, 0), 1); CHECK(\"ret0\", o[4], 0); CHECK(\"ret0\", o[0], o[3]); CHECK(\"ret0\", o[0] & 15, 7);
  CHECK(\"ret3\", run(\"ret3\", ret3, 0, 2, 2, 4, 0, 0, 0), 1);
  CHECK(\"ret3\", o[0], 2); CHECK(\"ret3\", o[1], 4); CHECK(\"ret3\", o[2], 2); CHECK(\"ret3\", o[4], 6); CHECK(\"ret3\", o[3] & 15, 7);
  run(\"recv1\", recv1, 0, 0, 0, 0, 0, 0, 0); CHECK(\"recv1\", o[0], 1004);
  run(\"recv5\", recv5, 0, 1, 2, 0, 0, 0, 0); CHECK(\"recv5\", o[0], 10008);
  run(\"recv0\", recv0, 0, 0, 0, 0, 0, 0, 0); CHECK(\"recv0\", o[0] & 15, 7);
  { static u g[2] __attribute__((aligned(16))); u G = (u)g + 3;
    g[0] = (u)five;
    run(\"mvlast5\", mvlast, 0, 2, G, 2, 0, 0, 0); CHECK(\"mvlast5\", o[0], 10010);
    run(\"mvcall5\", mvcall, 0, 2, G, 2, 0, 0, 0); CHECK(\"mvcall5\", o[0], 10000 + 30 + 2);
    g[0] = (u)one;
    run(\"mvlast1\", mvlast, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvlast1\", o[0], 2020);
    run(\"mvcall1\", mvcall, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvcall1\", o[0], 2040);
    g[0] = (u)ret0;
    run(\"mvcall0\", mvcall, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvcall0\", o[0], 20);
    g[0] = (u)three;
    run(\"mvcall3\", mvcall, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvcall3\", o[0], 6000 + 20 + 4 + 6 + 20); }
  run(\"spill\", spill, 0, 5, 2, 0, 0, 0, 6); CHECK(\"spill\", o[0], 2 + 6 + 3 * (20 * 2 + 380));
  printf(\"%d checks, %d failed\\n\", checks, fails);
  return fails != 0;
}
")

(defparameter *cc* "aarch64-linux-gnu-gcc")
(defun have (prog) (zerop (nth-value 2 (uiop:run-program (list "sh" "-c" (format nil "command -v ~a" prog)) :ignore-error-status t))))
(defun put (path text)
  (with-open-file (o path :direction :output :if-exists :supersede) (write-string text o)))
(defun read-octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v)))
(defun error-of (thunk) (handler-case (progn (funcall thunk) nil) (error (c) (princ-to-string c))))
(defun compile-text (text) (a64-be-emit-module (parse-string text) *arm64-sbcl-target*))

(let* ((ok t) (*target* *arm64-sbcl-target*) (il (concatenate 'string *module* *spill*))
       (asm (compile-text il))
       (dir (merge-pathnames (format nil "qbe-a64sbcl-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory))))
  (flet ((file (n) (namestring (merge-pathnames n dir)))
         (check (what good) (unless good (format t "~&FAIL ~a~%" what) (setf ok nil))))
    (ensure-directories-exist dir)
    (if (not (and (have *cc*) (have "qemu-aarch64")))
        (format t "~&native: skipped (no ~a or qemu-aarch64)~%" *cc*)
        (progn
          (put (file "m.s") asm) (put (file "a.s") *asm*) (put (file "d.c") *driver*)
          (uiop:run-program (list *cc* "-O1" "-static" (file "m.s") (file "a.s") (file "d.c") "-o" (file "t")) :output t :error-output t)
          (multiple-value-bind (out err code)
              (uiop:run-program (list "qemu-aarch64" (file "t")) :output :string :error-output :string :ignore-error-status t)
            (format t "~&native: ~a~a" out err)
            (check "native" (zerop code)))
          (let ((pass 0) (bad '()) mine)
            (dolist (fn (module-funcs (parse-string il)))
              (handler-case
                  (progn
                    (a64-backend-pipeline fn)
                    (setf mine (aenc-fn fn)) ; first: the text emitter turns jumps around in place
                    (put (file "f.s") (with-output-to-string (s) (a64-be-emit-fn fn s)))
                    (uiop:run-program (list "aarch64-linux-gnu-as" (file "f.s") "-o" (file "f.o")) :error-output t)
                    (uiop:run-program (list "aarch64-linux-gnu-objcopy" "--only-section=.text" "-O" "binary" (file "f.o") (file "f.bin")))
                    (let ((as (read-octets (file "f.bin"))))
                      (if (and (>= (length as) (length mine)) (equalp mine (subseq as 0 (length mine))))
                          (incf pass) (push (fn-name fn) bad))))
                (error (c) (push (format nil "~a: ~a" (fn-name fn) c) bad))))
            (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
            (check "encoder" (null bad)))))
    (loop for (what text) in
          '(("a Lisp argument of class l" "export lisp function o $f(o %a) {
@s
  %x =l objbits %a
  %r =o call lisp $g(l %x)
  ret %r
}")
            ("a returned value of class l" "export lisp function l $f(o %a) {
@s
  %x =l objbits %a
  ret %x
}")
            ("a callee that is neither" "export lisp function o $f(o %a, o %b) {
@s
  %p =l add %a, 5
  %e =l load %p
  %r =o call lisp %e(env %b, o %a)
  ret %r
}")
            ("function of the C convention" "export function l $f(l %a) {
@s
  ret %a
}"))
          do (let ((e (error-of (lambda () (compile-text text)))))
               (check (format nil "refused (~a): ~a" what e) (and e (search what e)))))
    (format t "~&arm64_sbcl: ~:[FAIL~;all passed~]~%" ok)
    (uiop:quit (if ok 0 1))))
