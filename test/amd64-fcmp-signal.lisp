;;;; amd64-fcmp-signal.lisp --- signaling float compares (qbcl #41): sclt / scle / scgt / scge
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-fcmp-signal.lisp
;;;;
;;;; SBCL's < > <= >= on floats are comiss / comisd: a NaN operand raises
;;;; invalid (a trap when it is enabled).  qbe-cl's own clt etc. stay ucomis,
;;;; as upstream.  Checked natively against C (the value, as a jump and as a
;;;; value; FE_INVALID raised by the signaling ones on a quiet NaN and not by
;;;; cltd), the assembly for comis, and the encoder against `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function w $sltd(d %a, d %b) {
@s
  %c =w scltd %a, %b
  ret %c
}
export function w $sled(d %a, d %b) {
@s
  %c =w scled %a, %b
  ret %c
}
export function w $sgtd(d %a, d %b) {
@s
  %c =w scgtd %a, %b
  jnz %c, @y, @n
@y
  ret 1
@n
  ret 0
}
export function w $sged(d %a, d %b) {
@s
  %c =w scged %a, %b
  jnz %c, @y, @n
@y
  ret 1
@n
  ret 0
}
export function w $slts(s %a, s %b) {
@s
  %c =w sclts %a, %b
  jnz %c, @y, @n
@y
  ret 1
@n
  ret 0
}
export function w $sges(s %a, s %b) {
@s
  %c =w scges %a, %b
  ret %c
}
# a word chosen by a float compare: ifconvert makes it a cmov, whose
# constant operands are words (qbcl run204: they were read as 4-byte float
# slots by an 8-byte cmov)
export function l $selq(d %a, d %b) {
@s
  %c =w scltd %a, %b
  jnz %c, @y, @n
@y
  jmp @j
@n
  jmp @j
@j
  %r =l phi @y 2, @n 4
  ret %r
}
export function l $selqq(d %a, d %b) {
@s
  %c =w cltd %a, %b
  jnz %c, @y, @n
@y
  jmp @j
@n
  jmp @j
@j
  %r =l phi @y 8589934592, @n 4
  ret %r
}
export function w $qltd(d %a, d %b) {
@s
  %c =w cltd %a, %b
  ret %c
}
")

(defparameter *driver* "
#include <stdio.h>
#include <math.h>
#include <fenv.h>
extern int sltd(double, double), sled(double, double), sgtd(double, double), sged(double, double), qltd(double, double);
extern int slts(float, float), sges(float, float);
extern long selq(double, double), selqq(double, double);
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) \\
  printf(\"FAIL %s(%g, %g): got %ld want %ld\\n\", name, (double)a, (double)b, (long)(got), (long)(want)); } } while (0)
#define INV(name, expr, want) do { feclearexcept(FE_ALL_EXCEPT); volatile int r = (expr); (void)r; checks++; \\
  if ((fetestexcept(FE_INVALID) != 0) != (want)) { fails++; printf(\"FAIL invalid %s: want %d\\n\", name, want); } } while (0)
int main(void) {
  double v[] = {0.0, -0.0, 1.0, -1.0, 2.5, 1e300, -1e300, INFINITY, -INFINITY, NAN};
  int n = sizeof v / sizeof *v;
  for (int i = 0; i < n; i++) for (int j = 0; j < n; j++) {
    double a = v[i], b = v[j];
    CHECK(\"sltd\", sltd(a, b), a < b); CHECK(\"sled\", sled(a, b), a <= b);
    CHECK(\"sgtd\", sgtd(a, b), a > b); CHECK(\"sged\", sged(a, b), a >= b);
    CHECK(\"qltd\", qltd(a, b), a < b);
    CHECK(\"selq\", selq(a, b), a < b ? 2 : 4);
    CHECK(\"selqq\", selqq(a, b), a < b ? 8589934592L : 4);
    CHECK(\"slts\", slts((float)a, (float)b), (float)a < (float)b);
    CHECK(\"sges\", sges((float)a, (float)b), (float)a >= (float)b);
  }
  { double a = NAN, b = 1.0;
    INV(\"sltd\", sltd(a, b), 1); INV(\"sled\", sled(b, a), 1); INV(\"sgtd\", sgtd(a, b), 1);
    INV(\"sged\", sged(a, b), 1); INV(\"slts\", slts(a, b), 1); INV(\"sges\", sges(a, b), 1);
    INV(\"qltd (quiet)\", qltd(a, b), 0);
    INV(\"sltd no NaN\", sltd(b, 2.0), 0); }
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
         (dir (merge-pathnames (format nil "qbe-fcmpsig-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
         (s (merge-pathnames "m.s" dir)) (c (merge-pathnames "d.c" dir)) (exe (merge-pathnames "t" dir)))
    (ensure-directories-exist dir)
    (with-open-file (o s :direction :output :if-exists :supersede) (write-string asm o))
    (with-open-file (o c :direction :output :if-exists :supersede) (write-string *driver* o))
    (uiop:run-program (list "cc" "-O1" (namestring s) (namestring c) "-o" (namestring exe) "-lm")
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
    ;; 3. comis in the signaling ones, ucomis in the quiet one
  (let ((asm (be-emit-module (parse-string *module*))))
    (flet ((body (name)
             (let* ((a (search (format nil "~a:" name) asm))
                    (z (search ".text" asm :start2 (1+ a))))
               (subseq asm a z))))
      (dolist (name '("sltd" "sled" "sgtd" "sged" "slts" "sges"))
        (unless (and (search "	comis" (body name)) (not (search "ucomis" (body name))))
          (format t "~&no comis in ~a:~%~a" name (body name)) (setf ok nil)))
      (unless (search "ucomis" (body "qltd"))
        (format t "~&no ucomis in qltd~%") (setf ok nil))))
  (format t "~&fcmp-signal: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
