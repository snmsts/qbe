;;;; amd64-test-zero.lisp --- an `and` compared with 0 before a jump, as `test` (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-test-zero.lisp
;;;;
;;;; t = and x, y; c = ceq/cne t, 0; jnz c: when t and c have no other use and
;;;; the and is the flag setter before the compare, amd64 isel writes test x, y
;;;; and je / jne (SBCL's fixnum and lowtag tests are test + jcc).  Checked
;;;; natively against C, the assembly checked for the test (and no and / cmp
;;;; before the jump), and encoded and compared byte for byte with `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function l $even(l %x) {
@s
  %t =l and %x, 1
  %c =w ceql %t, 0
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $low4(l %x) {
@s
  %t =l and %x, 15
  %c =w cnel %t, 0
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $both(l %x, l %y) {
@s
  %t =l and %x, %y
  %c =w cnel 0, %t
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function w $word(w %x) {
@s
  %t =w and %x, 255
  %c =w ceqw %t, 0
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $tag7(l %x) {
@s
  %t =l and %x, 15
  %c =w ceql %t, 7
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $tag15(l %x) {
@s
  %t =l and %x, 15
  %c =w cnel %t, 15
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function w $tag3(w %x) {
@s
  %t =w and %x, 7
  %c =w ceqw %t, 3
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $tag16(l %x) {
@s
  %t =l and %x, 15
  %c =w ceql %t, 16
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $wide(l %x) {
@s
  %t =l and %x, 4095
  %c =w ceql %t, 7
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $many(l %a, l %b, l %c, l %d, l %e, l %f) {
@s
  %t =l and %f, 127
  %k =w ceql %t, 127
  jnz %k, @a, @b
@a
  %r =l add %a, %b
  %r =l add %r, %c
  %r =l add %r, %d
  %r =l add %r, %e
  %r =l add %r, %f
  ret %r
@b
  %t =l and %e, 65535
  %k =w ceql %t, 0
  jnz %k, @y, @z
@y
  ret 1
@z
  ret 2
}
# not the shape (the and's value is used again in the same block): still right
export function l $used(l %x) {
@s
  %t =l and %x, 15
  %c =w cnel %t, 0
  %z =l add %t, 100
  jnz %c, @a, @b
@a
  ret %z
@b
  ret 2
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
extern int64_t even(int64_t), low4(int64_t), both(int64_t, int64_t), used(int64_t);
extern int32_t word(int32_t), tag3(int32_t);
extern int64_t tag7(int64_t), tag15(int64_t), tag16(int64_t), wide(int64_t), many(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) \\
  printf(\"FAIL %s(%ld, %ld): got %ld want %ld\\n\", name, (long)a, (long)b, (long)(got), (long)(want)); } } while (0)
int main(void) {
  int64_t vals[64]; int n = 0;
  int64_t edge[] = {7, 23, 3, 127, 383, 4103, 65536, 0, 1, -1, 2, 15, 16, 17, 255, 256, INT64_MAX, INT64_MIN, 0x100000000, -16};
  for (unsigned i = 0; i < sizeof edge / sizeof *edge; i++) vals[n++] = edge[i];
  srand(4242);
  while (n < 64) vals[n++] = ((int64_t)rand() << 42) ^ ((int64_t)rand() << 21) ^ rand();
  for (int i = 0; i < n; i++)
    for (int j = 0; j < n; j++) {
      int64_t a = vals[i], b = vals[j];
      CHECK(\"both\", both(a, b), (a & b) != 0 ? 1 : 2);
    }
  for (int i = 0; i < n; i++) { int64_t a = vals[i], b = 0;
    CHECK(\"tag7\", tag7(a), (a & 15) == 7 ? 1 : 2); CHECK(\"tag15\", tag15(a), (a & 15) != 15 ? 1 : 2);
    CHECK(\"tag3\", tag3((int32_t)a), (a & 7) == 3 ? 1 : 2); CHECK(\"tag16\", tag16(a), 2);
    CHECK(\"wide\", wide(a), (a & 4095) == 7 ? 1 : 2);
    CHECK(\"many\", many(1, 2, 3, 4, a, a), (a & 127) == 127 ? 10 + 2 * a : (a & 65535) == 0 ? 1 : 2);
    CHECK(\"even\", even(a), (a & 1) == 0 ? 1 : 2);
    CHECK(\"low4\", low4(a), (a & 15) != 0 ? 1 : 2);
    CHECK(\"word\", word((int32_t)a), ((int32_t)a & 255) == 0 ? 1 : 2);
    CHECK(\"used\", used(a), (a & 15) != 0 ? (a & 15) + 100 : 2); }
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
 (dolist (*target* (list *target* *amd64-sbcl-target*))
  (format t "~&target ~a~%" (target-name *target*))
  ;; 1. natively, against the C compiler
  (let* ((asm (be-emit-module (parse-string *module*) *target*))
         (dir (merge-pathnames (format nil "qbe-testzero-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    ;; 3. the test: `test` and no and / cmp before the jump
  (let ((asm (be-emit-module (parse-string *module*) *target*)))
    (flet ((body (name)
             (let* ((a (search (format nil "~a:" name) asm))
                    (z (search ".text" asm :start2 (1+ a))))
               (subseq asm a z))))
      (dolist (name '("even" "low4" "both" "word"))
        (let ((b (let* ((all (body name)) (j (search "	j" all)))
                   (if j (subseq all 0 j) all))))
          (unless (and (search "	test" b) (not (search "	and" b)) (not (search "	cmp" b)))
            (format t "~&no test (or an and / cmp left) in ~a:~%~a" name b)
            (setf ok nil))))
      (when (string= (target-name *target*) "amd64_sbcl")
        (dolist (name '("tag7" "tag15" "tag3"))
          (let ((b (body name)))
            (unless (and (search "	lea" b) (search "	testb" b) (not (search "	and" b)) (not (search "	cmp" b)))
              (format t "~&not lea, test in ~a:~%~a" name b)
              (setf ok nil))))))))
  (format t "~&test-zero: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
