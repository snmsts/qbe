;;;; amd64-ctz.lisp --- ctz, the trailing zero count (64 for 0) (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-ctz.lisp
;;;;
;;;; Not upstream QBE.  SBCL's COUNT-TRAILING-ZEROS: mov res, 64; tzcnt res,
;;;; arg -- right with TZCNT (64 for 0) and, on a CPU without BMI1, with the
;;;; BSF the same bytes decode as (the destination kept for 0), provided the
;;;; destination is not arg's register.  isel pins it to RDX (64 first, then
;;;; tzcnt, then the copy out).  Checked natively against C, the shape (the
;;;; 64 into RDX before each tzcnt, whose source is never RDX: the BSF case
;;;; this machine cannot run), the encoder against `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function l $f(l %x) {
@s
  %n =l ctz %x
  ret %n
}
# the operand live after the ctz, and a value in RDX's way
export function l $g(l %x, l %z) {
@s
  %y =l add %x, %z
  %n =l ctz %y
  %r =l add %n, %y
  ret %r
}
# a constant operand: a temp first
export function l $h() {
@s
  %n =l ctz 40
  ret %n
}
# many live values across: RDX still free for the 64
export function l $many(l %p) {
@s
  %a =l loadl %p
  %p1 =l add %p, 8
  %b =l loadl %p1
  %p2 =l add %p, 16
  %c =l loadl %p2
  %n =l ctz %b
  %s1 =l add %a, %c
  %s2 =l add %s1, %n
  %s3 =l add %s2, %b
  ret %s3
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
extern long f(long), g(long, long), h(void), many(long *);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s %ld\\n\", name, (long)x); } } while (0)
static long ctz(long x) { return x ? __builtin_ctzl(x) : 64; }
int main(void) {
  long xs[] = {0, 1, 2, 40, -1, 1L << 63, 1L << 40, 0x7ff0, -4096, 12345678L << 20};
  for (int i = 0; i < (int)(sizeof xs / sizeof xs[0]); i++) {
    long x = xs[i];
    CHECK(\"f\", f(x) == ctz(x));
    CHECK(\"g\", g(x, 0) == ctz(x) + x);
    long v[3] = {7, x, 100};
    CHECK(\"many\", many(v) == 7 + 100 + ctz(x) + x);
  }
  { long x = 40; CHECK(\"h\", h() == 3); }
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

(defun count-of (sub s)
  (loop with n = 0 with start = 0
        for p = (search sub s :start2 start)
        while p do (incf n) (setf start (1+ p))
        finally (return n)))

(defun fn-body (asm name)
  (let* ((a (search (format nil "~a:" name) asm))
         (z (or (search ".text" asm :start2 (1+ a)) (length asm))))
    (subseq asm a z)))

(defun error-of (thunk)
  (handler-case (progn (funcall thunk) nil)
    (error (c) (princ-to-string c))))

(let ((ok t))
  (let* ((asm (be-emit-module (parse-string *module*)))
         (dir (merge-pathnames (format nil "qbe-ctz-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
      (unless (zerop code) (setf ok nil)))
    ;; the shape: each tzcnt right after `movl $64, %edx` (nothing between
    ;; may write RDX), its source another register
    (dolist (name '("f" "g" "h" "many"))
      (let* ((body (fn-body asm name))
             (lines (remove "" (uiop:split-string body :separator '(#\Newline)) :test #'string=)))
        (loop for (a b) on lines
              when (and b (search "tzcntq" b))
                do (unless (and (search "movl $64, %edx" a) (search ", %rdx" b) (not (search "%rdx," b)))
                     (format t "~&~a: ~a / ~a~%" name a b)
                     (setf ok nil)))
        (unless (= 1 (count-of "tzcntq" body))
          (format t "~&~a: ~d tzcnt~%" name (count-of "tzcntq" body)) (setf ok nil)))))
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  (format t "~&ctz: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
