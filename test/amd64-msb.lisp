;;;; amd64-msb.lisp --- msb, the index of the highest set bit (BSR; qbcl #37)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-msb.lisp
;;;;
;;;; `msb` is BSR: SBCL's integer-length VOPs (FIXNUM-LEN, POSITIVE-FIXNUM-LEN)
;;;; are one.  Its argument must not be 0, so the IL here tests for 0 first, as
;;;; qbcl's translator does.  Checked natively against the C compiler's
;;;; __builtin_clzll over edge values and random ones, with the argument in a
;;;; register, a constant (copied to a temp first) and a value live across a
;;;; call (spilled: a memory operand where the allocator gives one); and
;;;; encoded and compared byte for byte with `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function l $msb_l(l %x) {
@s
  %i =l msb %x
  ret %i
}
export function l $msb_k() {
@s
  %i =l msb 1234567
  ret %i
}
# integer-length of a word: 0 for 0, else msb + 1
export function l $ilen(l %x) {
@s
  %z =w ceql %x, 0
  jnz %z, @zero, @nz
@nz
  %i =l msb %x
  %r =l add %i, 1
  ret %r
@zero
  ret 0
}
# the argument live across a call
export function l $msb_spill(l %x) {
@s
  %y =l call $ident(l 0)
  %i =l msb %x
  %r =l add %i, %y
  ret %r
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
extern int64_t msb_l(int64_t), msb_k(void), ilen(int64_t), msb_spill(int64_t);
int64_t ident(int64_t x) { return x; }
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) \\
  printf(\"FAIL %s(%#lx): got %ld want %ld\\n\", name, (long)a, (long)(got), (long)(want)); } } while (0)
int main(void) {
  int64_t vals[200]; int nvals = 0;
  for (int k = 0; k < 64; k++) { vals[nvals++] = (int64_t)1 << k; vals[nvals++] = (int64_t)(((uint64_t)1 << k) | 1); }
  int64_t edge[] = {0, 1, -1, 2, 3, INT64_MAX, INT64_MIN, 0x5555555555555555, (int64_t)0xaaaaaaaaaaaaaaaa};
  for (unsigned i = 0; i < sizeof edge / sizeof *edge; i++) vals[nvals++] = edge[i];
  srand(12345);
  while (nvals < 200) vals[nvals++] = ((int64_t)rand() << 42) ^ ((int64_t)rand() << 21) ^ rand();
  { int64_t a = 1234567; CHECK(\"msb_k\", msb_k(), 63 - __builtin_clzll(1234567)); }
  for (int i = 0; i < nvals; i++) {
    int64_t a = vals[i];
    CHECK(\"ilen\", ilen(a), a == 0 ? 0 : 64 - __builtin_clzll((uint64_t)a));
    if (a != 0) {
      CHECK(\"msb_l\", msb_l(a), 63 - __builtin_clzll((uint64_t)a));
      CHECK(\"msb_spill\", msb_spill(a), 63 - __builtin_clzll((uint64_t)a));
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
         (dir (merge-pathnames (format nil "qbe-msb-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
  (format t "~&msb: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
