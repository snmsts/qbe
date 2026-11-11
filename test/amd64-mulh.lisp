;;;; amd64-mulh.lisp --- umulh/smulh; overflow and carry chains in plain IL (#20 #21)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-mulh.lisp
;;;;
;;;; umulh/smulh are the one addition: the high half of a full product, which
;;;; plain IL cannot get cheaply.  Overflow and carry need no new ops: they are
;;;; written here in ordinary IL, so they work on every target, and checked
;;;; against the C compiler's __builtin_*_overflow and 128-bit products over
;;;; edge values and random ones.  The same functions are also encoded and
;;;; compared byte for byte with `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function l $umulh_l(l %a, l %b) {
@s
  %h =l umulh %a, %b
  ret %h
}
export function l $smulh_l(l %a, l %b) {
@s
  %h =l smulh %a, %b
  ret %h
}
export function w $umulh_w(w %a, w %b) {
@s
  %h =w umulh %a, %b
  ret %h
}
export function w $smulh_w(w %a, w %b) {
@s
  %h =w smulh %a, %b
  ret %h
}
# a constant multiplier goes to a register first
export function l $umulh_k(l %a) {
@s
  %h =l umulh %a, 1000000007
  ret %h
}

# signed add overflows iff a and b agree in sign and the sum does not
export function w $addov(l %a, l %b) {
@s
  %s =l add %a, %b
  %x =l xor %a, %s
  %y =l xor %b, %s
  %z =l and %x, %y
  %r =w csltl %z, 0
  ret %r
}
# signed sub overflows iff a and b differ in sign and the result's sign is b's
export function w $subov(l %a, l %b) {
@s
  %s =l sub %a, %b
  %x =l xor %a, %b
  %y =l xor %a, %s
  %z =l and %x, %y
  %r =w csltl %z, 0
  ret %r
}
export function w $addcy(l %a, l %b) {
@s
  %s =l add %a, %b
  %r =w cultl %s, %a
  ret %r
}
export function w $subcy(l %a, l %b) {
@s
  %r =w cultl %a, %b
  ret %r
}
# signed mul overflows iff the high half is not the low half's sign extension
export function w $mulov(l %a, l %b) {
@s
  %lo =l mul %a, %b
  %hi =l smulh %a, %b
  %sg =l sar %lo, 63
  %r =w cnel %hi, %sg
  ret %r
}
# add with carry in and out (qbcl #21): carry chains for bignums, plain IL.
# CIN is 0 or 1; the result is the sum, the carry out goes to *COUT
export function l $adc(l %a, l %b, l %cin, l %cout) {
@s
  %s1 =l add %a, %b
  %c1 =w cultl %s1, %a
  %s =l add %s1, %cin
  %c2 =w cultl %s, %s1
  %c =w or %c1, %c2
  %cl =l extuw %c
  storel %cl, %cout
  ret %s
}
# subtract with borrow in and out
export function l $sbb(l %a, l %b, l %bin, l %bout) {
@s
  %d1 =l sub %a, %b
  %b1 =w cultl %a, %b
  %d =l sub %d1, %bin
  %b2 =w cultl %d1, %bin
  %bo =w or %b1, %b2
  %bl =l extuw %bo
  storel %bl, %bout
  ret %d
}
export function w $umulov(l %a, l %b) {
@s
  %hi =l umulh %a, %b
  %r =w cnel %hi, 0
  ret %r
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
extern int64_t umulh_l(int64_t, int64_t), smulh_l(int64_t, int64_t), umulh_k(int64_t);
extern int32_t umulh_w(int32_t, int32_t), smulh_w(int32_t, int32_t);
extern int addov(int64_t, int64_t), subov(int64_t, int64_t), addcy(int64_t, int64_t),
  subcy(int64_t, int64_t), mulov(int64_t, int64_t), umulov(int64_t, int64_t);
extern uint64_t adc(uint64_t, uint64_t, uint64_t, uint64_t *), sbb(uint64_t, uint64_t, uint64_t, uint64_t *);
static int64_t vals[64]; static int nvals;
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) \\
  printf(\"FAIL %s(%#lx, %#lx): got %#lx want %#lx\\n\", name, (long)a, (long)b, (long)(got), (long)(want)); } } while (0)
int main(void) {
  int64_t edge[] = {0, 1, -1, 2, -2, 3, 7, INT64_MAX, INT64_MIN, INT64_MAX - 1, INT64_MIN + 1,
                    (int64_t)1 << 32, ((int64_t)1 << 32) - 1, -((int64_t)1 << 32),
                    (int64_t)1 << 31, ((int64_t)1 << 31) - 1, -((int64_t)1 << 31),
                    0x5555555555555555, (int64_t)0xaaaaaaaaaaaaaaaa, 1000000007, -1000000007};
  for (unsigned i = 0; i < sizeof edge / sizeof *edge; i++) vals[nvals++] = edge[i];
  srand(12345);
  while (nvals < 64) vals[nvals++] = ((int64_t)rand() << 42) ^ ((int64_t)rand() << 21) ^ rand();
  for (int i = 0; i < nvals; i++) for (int j = 0; j < nvals; j++) {
    int64_t a = vals[i], b = vals[j], r;
    uint64_t ur;
    CHECK(\"umulh_l\", umulh_l(a, b), (int64_t)(((unsigned __int128)(uint64_t)a * (uint64_t)b) >> 64));
    CHECK(\"smulh_l\", smulh_l(a, b), (int64_t)(((__int128)a * b) >> 64));
    CHECK(\"umulh_w\", umulh_w((int32_t)a, (int32_t)b),
          (int32_t)(((uint64_t)(uint32_t)a * (uint32_t)b) >> 32));
    CHECK(\"smulh_w\", smulh_w((int32_t)a, (int32_t)b), (int32_t)(((int64_t)(int32_t)a * (int32_t)b) >> 32));
    CHECK(\"umulh_k\", umulh_k(a), (int64_t)(((unsigned __int128)(uint64_t)a * 1000000007u) >> 64));
    CHECK(\"addov\", addov(a, b), __builtin_add_overflow(a, b, &r));
    CHECK(\"subov\", subov(a, b), __builtin_sub_overflow(a, b, &r));
    CHECK(\"addcy\", addcy(a, b), __builtin_add_overflow((uint64_t)a, (uint64_t)b, &ur));
    CHECK(\"subcy\", subcy(a, b), __builtin_sub_overflow((uint64_t)a, (uint64_t)b, &ur));
    CHECK(\"mulov\", mulov(a, b), __builtin_mul_overflow(a, b, &r));
    CHECK(\"umulov\", umulov(a, b), __builtin_mul_overflow((uint64_t)a, (uint64_t)b, &ur));
    for (uint64_t cin = 0; cin <= 1; cin++) {
      uint64_t co, sum = adc(a, b, cin, &co);
      unsigned __int128 w = (unsigned __int128)(uint64_t)a + (uint64_t)b + cin;
      CHECK(\"adc sum\", sum, (uint64_t)w);
      CHECK(\"adc carry\", co, (uint64_t)(w >> 64));
      uint64_t bo, dif = sbb(a, b, cin, &bo);
      unsigned __int128 v = (unsigned __int128)(uint64_t)a - (uint64_t)b - cin;
      CHECK(\"sbb difference\", dif, (uint64_t)v);
      CHECK(\"sbb borrow\", bo, (uint64_t)((uint64_t)a < (uint64_t)b + cin || ((uint64_t)b == UINT64_MAX && cin)));
    }
  }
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
         (dir (merge-pathnames (format nil "qbe-mulh-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
  (format t "~&mulh: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
