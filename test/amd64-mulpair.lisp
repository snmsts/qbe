;;;; amd64-mulpair.lisp --- a mul and an smulh / umulh of the same operands: one multiply (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-mulpair.lisp
;;;;
;;;; Not upstream QBE.  SBCL's SIGNED-MULTIPLY-LOW-HIGH is one one-operand
;;;; imul (mov rax, x; imul y), the low word from RAX, the high from RDX.  isel
;;;; selects such a mul and smulh (or umulh) pair as one multiply (MULH-PAIR-P),
;;;; as a div and a rem (DIVREM-PAIR-P).  Checked natively against C's 128-bit
;;;; product, the shapes (one multiply a pair, two for operands that differ),
;;;; the encoder against `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
# SBCL's SIGNED-MULTIPLY-LOW-HIGH: one imul, the low word from RAX, the high
# from RDX
export function $smlh(l %x, l %y, l %out) {
@s
  %lo =l mul %x, %y
  %hi =l smulh %x, %y
  storel %lo, %out
  %o8 =l add %out, 8
  storel %hi, %o8
  ret
}
# the unsigned one, the high first and the operands swapped
export function $umlh(l %x, l %y, l %out) {
@s
  %hi =l umulh %y, %x
  %lo =l mul %x, %y
  storel %lo, %out
  %o8 =l add %out, 8
  storel %hi, %o8
  ret
}
# a constant operand
export function $smlhk(l %x, l %out) {
@s
  %lo =l mul %x, 1000000007
  %hi =l smulh %x, 1000000007
  storel %lo, %out
  %o8 =l add %out, 8
  storel %hi, %o8
  ret
}
# not a pair: other operands (two multiplies)
export function $apart(l %x, l %y, l %z, l %out) {
@s
  %lo =l mul %x, %y
  %hi =l smulh %x, %z
  storel %lo, %out
  %o8 =l add %out, 8
  storel %hi, %o8
  ret
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
extern void smlh(long, long, long *), umlh(long, long, long *), smlhk(long, long *), apart(long, long, long, long *);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s %ld %ld\\n\", name, (long)x, (long)y); } } while (0)
int main(void) {
  long vs[] = {0, 1, -1, 7, -7, INT64_MAX, INT64_MIN, 1L << 40, -(1L << 33) - 5, 123456789012345L};
  int n = sizeof vs / sizeof vs[0];
  for (int i = 0; i < n; i++) for (int j = 0; j < n; j++) {
    long x = vs[i], y = vs[j], o[2];
    __int128 p = (__int128)x * y;
    unsigned __int128 u = (unsigned __int128)(uint64_t)x * (uint64_t)y;
    smlh(x, y, o); CHECK(\"smlh\", o[0] == (long)p && o[1] == (long)(p >> 64));
    umlh(x, y, o); CHECK(\"umlh\", (uint64_t)o[0] == (uint64_t)u && (uint64_t)o[1] == (uint64_t)(u >> 64));
    __int128 pk = (__int128)x * 1000000007;
    smlhk(x, o); CHECK(\"smlhk\", o[0] == (long)pk && o[1] == (long)(pk >> 64));
    __int128 pz = (__int128)x * (y ^ 3);
    apart(x, y, y ^ 3, o); CHECK(\"apart\", o[0] == (long)p && o[1] == (long)(pz >> 64));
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
         (dir (merge-pathnames (format nil "qbe-mulpair-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    (flet ((want (name what n)
             (let ((got (count-of what (fn-body asm name))))
               (unless (= got n)
                 (format t "~&~a: ~d of ~s, want ~d:~%~a" name got what n (fn-body asm name))
                 (setf ok nil)))))
      (want "smlh" "imulq" 1)
      (want "umlh" "mulq" 1)
      (want "umlh" "imulq" 0)
      (want "smlhk" "imulq" 1)
      (want "apart" "imulq" 2)))
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  (format t "~&mulpair: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
