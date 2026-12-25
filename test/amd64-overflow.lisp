;;;; amd64-overflow.lisp --- the overflow test of an add / sub / mul recognized as `jo` (`jb` unsigned) (qbcl #41 P6b)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-overflow.lisp
;;;;
;;;; qbcl writes the overflow check of SBCL's OVERFLOW+ / OVERFLOW- VOPs as
;;;; plain IL (the sign test ((x^r) & (y^r)) < 0, or ((x^y) & (x^r)) < 0 for
;;;; a sub) and a jnz; amd64 isel turns it into the add's own `jo`
;;;; (OVERFLOW-JUMP-TESTS).  Checked natively against the C compiler's
;;;; __builtin_add_overflow / _sub_ / _mul_ (a mul's test: smulh != sar r, 63), the assembly checked for
;;;; the jump (and for no left-over test where the shape matches; a shape that
;;;; does not match keeps its test and stays right), and encoded and compared
;;;; byte for byte with `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function l $add_ov(l %x, l %y) {
@s
  %r =l add %x, %y
  %a =l xor %x, %r
  %b =l xor %y, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
export function l $sub_ov(l %x, l %y) {
@s
  %r =l sub %x, %y
  %a =l xor %x, %y
  %b =l xor %x, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
export function l $add_ov_k(l %x) {
@s
  %r =l add %x, 10
  %a =l xor %x, %r
  %b =l xor 10, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# not an overflow test: the jump is the compare's (`jb` as well), the sub
# before it may give its result y's register with a constant minuend
export function l $neg_then_ult(l %x) {
@s
  %y =l or %x, 1
  %r =l sub 0, %y
  %o =w cultl %r, 5
  jnz %o, @a, @b
@a
  ret %r
@b
  ret 5
}
# a constant minus a register.  Where register allocation gives the result
# y's register, the sub is emitted neg + add, whose OF is not the sub's: qbcl
# run177, (- 1 b) with b most-negative-fixnum, missed the overflow.  The
# sub is written xchg / sub / lea there instead (FLAG-EXACT-SUBS, after
# register allocation).  SysV's allocation here does not pick y's register,
# so this checks the values only; qbcl's spike cases q_ovf_ksub and
# q_ovf_usub_range are the reproductions.
export function l $ksub_ov(l %y) {
@s
  %r =l sub 2, %y
  %a =l xor 2, %y
  %b =l xor 2, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  %z =l call $ident(l %r)
  ret %z
@ov
  %w =l call $ident(l %r)
  %v =l xor %w, 7777
  ret %v
}
# a sub of a constant that is no immediate (qbcl run178, (- a most-positive-
# fixnum)): sel would put it in a temp, whose register the result could take
export function l $bigsub_ov(l %x) {
@s
  %r =l sub %x, 9223372036854775806
  %a =l xor %x, 9223372036854775806
  %b =l xor %x, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# the add's operands the other way round from the xors' (an earlier pass may
# commute them)
export function l $add_ov_sw(l %x, l %y) {
@s
  %r =l add %y, %x
  %a =l xor %x, %r
  %b =l xor %y, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# a doubling (a fixnum's tagging, shl 1): the shorter test (x^r) < 0
export function l $dbl_ov(l %x) {
@s
  %r =l add %x, %x
  %a =l xor %x, %r
  %o =w csltl %a, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# a product: its high word (smulh) is not the low word's sign: imul + jo
export function l $mul_ov(l %x, l %y) {
@s
  %r =l mul %x, %y
  %h =l smulh %x, %y
  %s =l sar %r, 63
  %o =w cnel %h, %s
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
export function l $mul_ov_k(l %x) {
@s
  %h =l smulh %x, 1000
  %r =l mul %x, 1000
  %s =l sar %r, 63
  %o =w cnel %s, %h
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# a negation: only the most negative x has x and -x both negative (neg + jo)
export function l $neg_ov(l %x) {
@s
  %r =l neg %x
  %a =l and %x, %r
  %o =w csltl %a, 0
  jnz %o, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# unsigned: the carry of an add (the sum below x), the borrow of a sub (x
# below y, i.e. the difference above x): add / sub + jb (SBCL's handlers read CF)
export function l $uadd_ov(l %x, l %y) {
@s
  %r =l add %x, %y
  %c =w cultl %r, %x
  jnz %c, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
export function l $uadd_ov_k(l %x) {
@s
  %r =l add %x, 8
  %c =w cugtl 8, %r
  jnz %c, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
export function l $usub_ov(l %x, l %y) {
@s
  %r =l sub %x, %y
  %c =w cultl %x, %r
  jnz %c, @ov, @ok
@ok
  ret %r
@ov
  ret 7777
}
# a constant minus a register (no neg + add: its CF is not the sub's)
export function l $uksub_ov(l %y) {
@s
  %r =l sub 5, %y
  %c =w cugtl %r, 5
  jnz %c, @ov, @ok
@ok
  %z =l call $ident(l %r)
  ret %z
@ov
  %w =l call $ident(l %r)
  %v =l xor %w, 7777
  ret %v
}
# not the shape (the test's value is used again): no jo, still right
export function l $add_ov_used(l %x, l %y) {
@s
  %r =l add %x, %y
  %a =l xor %x, %r
  %b =l xor %y, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  %z =l add %r, %c
  %z2 =l sub %z, %c
  ret %z2
@ov
  ret 7777
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
extern int64_t add_ov(int64_t, int64_t), sub_ov(int64_t, int64_t), add_ov_k(int64_t), add_ov_used(int64_t, int64_t), ksub_ov(int64_t), bigsub_ov(int64_t), add_ov_sw(int64_t, int64_t), dbl_ov(int64_t), mul_ov(int64_t, int64_t), mul_ov_k(int64_t), neg_ov(int64_t);
extern uint64_t uadd_ov(uint64_t, uint64_t), uadd_ov_k(uint64_t), usub_ov(uint64_t, uint64_t), uksub_ov(uint64_t), neg_then_ult(uint64_t);
int64_t ident(int64_t x) { return x; }
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) \\
  printf(\"FAIL %s(%ld, %ld): got %ld want %ld\\n\", name, (long)a, (long)b, (long)(got), (long)(want)); } } while (0)
static int64_t want_add(int64_t a, int64_t b) { int64_t r; return __builtin_add_overflow(a, b, &r) ? 7777 : r; }
static int64_t want_mul(int64_t a, int64_t b) { int64_t r; return __builtin_mul_overflow(a, b, &r) ? 7777 : r; }
static uint64_t want_uadd(uint64_t a, uint64_t b) { uint64_t r; return __builtin_add_overflow(a, b, &r) ? 7777 : r; }
static uint64_t want_usub(uint64_t a, uint64_t b) { uint64_t r; return __builtin_sub_overflow(a, b, &r) ? 7777 : r; }
static uint64_t want_uksub(uint64_t a) { uint64_t r; return __builtin_sub_overflow((uint64_t)5, a, &r) ? (r ^ 7777) : r; }
static int64_t want_sub(int64_t a, int64_t b) { int64_t r; return __builtin_sub_overflow(a, b, &r) ? 7777 : r; }
/* the wrapped difference, xor 7777 where it overflows */
static int64_t want_ksub(int64_t a) { int64_t r; return __builtin_sub_overflow((int64_t)2, a, &r) ? (r ^ 7777) : r; }
int main(void) {
  int64_t vals[64]; int n = 0;
  int64_t edge[] = {0, 1, -1, 2, -2, 10, -10, INT64_MAX, INT64_MIN, INT64_MAX - 1, INT64_MIN + 1,
                    INT64_MAX - 10, INT64_MAX - 9, INT64_MIN + 10, 0x4000000000000000, -0x4000000000000000};
  for (unsigned i = 0; i < sizeof edge / sizeof *edge; i++) vals[n++] = edge[i];
  srand(4242);
  while (n < 64) vals[n++] = ((int64_t)rand() << 42) ^ ((int64_t)rand() << 21) ^ rand();
  for (int i = 0; i < n; i++)
    for (int j = 0; j < n; j++) {
      int64_t a = vals[i], b = vals[j];
      CHECK(\"add_ov\", add_ov(a, b), want_add(a, b));
      CHECK(\"sub_ov\", sub_ov(a, b), want_sub(a, b));
      CHECK(\"add_ov_used\", add_ov_used(a, b), want_add(a, b));
      CHECK(\"add_ov_sw\", add_ov_sw(a, b), want_add(a, b));
      CHECK(\"mul_ov\", mul_ov(a, b), want_mul(a, b));
      CHECK(\"uadd_ov\", uadd_ov(a, b), want_uadd(a, b));
      CHECK(\"usub_ov\", usub_ov(a, b), want_usub(a, b));
    }
  for (int i = 0; i < n; i++) { int64_t a = vals[i], b = 10; CHECK(\"add_ov_k\", add_ov_k(a), want_add(a, 10));
                               CHECK(\"ksub_ov\", ksub_ov(a), want_ksub(a));
                               CHECK(\"bigsub_ov\", bigsub_ov(a), want_sub(a, 9223372036854775806));
                               CHECK(\"dbl_ov\", dbl_ov(a), want_add(a, a));
                               CHECK(\"mul_ov_k\", mul_ov_k(a), want_mul(a, 1000));
                               CHECK(\"neg_ov\", neg_ov(a), want_sub(0, a));
                               CHECK(\"uadd_ov_k\", uadd_ov_k(a), want_uadd(a, 8));
                               CHECK(\"uksub_ov\", uksub_ov(a), want_uksub(a));
                               { uint64_t nr = -((uint64_t)a | 1); CHECK(\"neg_then_ult\", neg_then_ult(a), nr < 5 ? nr : 5); } }
  printf(\"%ld checks, %ld failed\\n\", checks, fails);
  return fails != 0;
}
")

(defun read-octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8))))
      (read-sequence v s) v)))

(defun as-bytes (fn)
  (reset-stash)
  (let ((asm (with-output-to-string (s) (be-emit-fn fn s 0)
               (format s ".section .note.GNU-stack,\"\",@progbits~%"))))
    (uiop:with-temporary-file (:pathname sf :type "s" :keep t)
      (with-open-file (o sf :direction :output :if-exists :supersede) (write-string asm o))
      (let ((of (concatenate 'string (namestring sf) ".o"))
            (bf (concatenate 'string (namestring sf) ".bin")))
        (uiop:run-program (list "as" (namestring sf) "-o" of))
        (uiop:run-program (list "objcopy" "--only-section=.text" "-O" "binary" of bf))
        (read-octets bf)))))

(let ((ok t))
  ;; 1. natively, against the C compiler
  (let* ((asm (be-emit-module (parse-string *module*)))
         (dir (merge-pathnames (format nil "qbe-overflow-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
         (s (merge-pathnames "m.s" dir)) (c (merge-pathnames "d.c" dir)) (exe (merge-pathnames "t" dir)))
    (ensure-directories-exist dir)
    (with-open-file (o s :direction :output :if-exists :supersede) (write-string asm o))
    (with-open-file (o c :direction :output :if-exists :supersede) (write-string *driver* o))
    (uiop:run-program (list "cc" "-O1" (namestring s) (namestring c) "-o" (namestring exe))
                      :output t :error-output t)
    (multiple-value-bind (out err code)
        (uiop:run-program (list (namestring exe)) :output :string :error-output :string
                                                  :ignore-error-status t)
      (declare (ignore err))
      (format t "~&native: ~a" out)
      (unless (zerop code) (setf ok nil))))
  ;; 2. the encoder against `as`
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
    ;; 3. the jump: `jo` / `jno` where the shape matches, no test left there
  (let ((asm (be-emit-module (parse-string *module*))))
    (flet ((body (name)
             (let* ((a (search (format nil "~a:" name) asm))
                    (z (search ".text" asm :start2 (1+ a))))
               (subseq asm a z))))
      (dolist (name '("add_ov" "sub_ov" "add_ov_k" "ksub_ov" "bigsub_ov" "add_ov_sw" "dbl_ov" "mul_ov" "mul_ov_k" "neg_ov"
                      "uadd_ov" "uadd_ov_k" "usub_ov" "uksub_ov"))
        (let ((b (let* ((all (body name))
                         (j (or (search "	jo " all) (search "	jno " all) (search "	jb " all) (search "	jae " all))))
                   (if j (subseq all 0 (+ j 4)) all))))
          (unless (and (or (search "	jo " b) (search "	jno " b) (search "	jb " b) (search "	jae " b)) (not (search "xor" b)) (or (string= name "neg_ov") (not (search "neg" b)))
                       (not (search "sar" b)) (not (search "cmp" b)))
            (format t "~&no jo (or a test left) in ~a:~%~a" name b)
            (setf ok nil))))
      (when (or (search "	jo " (body "add_ov_used")) (search "	jno " (body "add_ov_used")))
        (format t "~&a jo in add_ov_used, whose test has another use~%")
        (setf ok nil))))
  (format t "~&overflow: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
