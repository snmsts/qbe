;;;; amd64-udiv2.lisp --- udiv2: a 128-bit unsigned dividend by a word, one div (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-udiv2.lisp
;;;;
;;;; Not upstream QBE.  On amd64_sbcl (asmval, the second result, is an
;;;; amd64_sbcl op), ordinary C functions.  SBCL's BIGNUM-FLOOR: mov rdx, hi;
;;;; mov rax, lo; div d; the quotient from RAX, the remainder from RDX.  ronly
;;;; is the shape that once came out wrong (the divisor arriving in RDX, the
;;;; remainder read by asmval's copy and a use of RDX of udiv2's own: two
;;;; copies out of RDX in one run, rega's dopm moved the remainder off RDX).
;;;; Checked natively against C's 128-bit division, the shape (one div), the
;;;; encoder against `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function $qr(l %hi, l %lo, l %d, l %out) {
@s
  %q =l udiv2 (%hi, %lo, %d)
  %r =l asmval %q, 1
  storel %q, %out
  %o8 =l add %out, 8
  storel %r, %o8
  ret
}
# the quotient alone; the remainder alone (the divisor arrives in RDX); a
# constant divisor
export function l $qonly(l %hi, l %lo, l %d) {
@s
  %q =l udiv2 (%hi, %lo, %d)
  ret %q
}
export function l $ronly(l %hi, l %lo, l %d) {
@s
  %q =l udiv2 (%hi, %lo, %d)
  %r =l asmval %q, 1
  ret %r
}
export function l $qk(l %hi, l %lo) {
@s
  %q =l udiv2 (%hi, %lo, 1000000007)
  %r =l asmval %q, 1
  %s =l add %q, %r
  ret %s
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
typedef unsigned __int128 u128;
extern void qr(uint64_t, uint64_t, uint64_t, uint64_t *);
extern uint64_t qonly(uint64_t, uint64_t, uint64_t), ronly(uint64_t, uint64_t, uint64_t), qk(uint64_t, uint64_t);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s %lx %lx %lx\\n\", name, hi, lo, d); } } while (0)
int main(void) {
  uint64_t ds[] = {1, 2, 3, 7, 1000000007, 0x8000000000000000ull, 0xffffffffffffffffull, 0x123456789abcdefull};
  uint64_t los[] = {0, 1, 0xffffffffffffffffull, 0xdeadbeefcafebabeull};
  for (int i = 0; i < 8; i++) for (int j = 0; j < 4; j++) for (int h = 0; h < 3; h++) {
    uint64_t d = ds[i], lo = los[j], hi = h == 0 ? 0 : h == 1 ? d - 1 : d / 2, o[2];
    u128 n = ((u128)hi << 64) | lo; uint64_t q = (uint64_t)(n / d), r = (uint64_t)(n % d);
    qr(hi, lo, d, o); CHECK(\"qr\", o[0] == q && o[1] == r);
    CHECK(\"qonly\", qonly(hi, lo, d) == q);
    CHECK(\"ronly\", ronly(hi, lo, d) == r);
    if (hi < 1000000007) {
      uint64_t qk1 = (uint64_t)(n / 1000000007), rk = (uint64_t)(n % 1000000007);
      CHECK(\"qk\", qk(hi, lo) == qk1 + rk);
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
  (let* ((asm (be-emit-module (parse-string *module*) *amd64-sbcl-target*))
         (dir (merge-pathnames (format nil "qbe-udiv2-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    (dolist (name '("qr" "qonly" "ronly" "qk"))
      (unless (= 1 (count-of "divq" (fn-body asm name)))
        (format t "~&~a: ~d div:~%~a" name (count-of "divq" (fn-body asm name)) (fn-body asm name))
        (setf ok nil))))
  (let ((pass 0) (bad '()))
    (dolist (fn (let ((*target* *amd64-sbcl-target*)) (module-funcs (parse-string *module*))))
      (handler-case
          (let ((*target* *amd64-sbcl-target*))
            (be-backend-pipeline fn)
            (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  (format t "~&udiv2: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
