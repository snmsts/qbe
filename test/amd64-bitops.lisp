;;;; amd64-bitops.lisp --- shrd, rotr, bswap (qbcl #41, decision 268)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-bitops.lisp
;;;;
;;;; Not upstream QBE.  `shrd (%lo, %hi, N)` (a constant N: shrd, or shld when
;;;; the result lands in %hi's register: shrdk's constant %hi does),
;;;; `popcnt %x` (popcnt; the result register cleared first when it is not
;;;; %x's, as SBCL), `rotr %x, %n` (ror, by an immediate
;;;; or CL), `bswap %x`.  On amd64_sysv, ordinary C functions, checked natively
;;;; against C's shifts and __builtin_bswap64, one instruction each where
;;;; stock has one, the encoder against `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function l $shrd7(l %lo, l %hi) {
@s
  %r =l shrd (%lo, %hi, 7)
  ret %r
}
export function l $shrd63(l %lo, l %hi) {
@s
  %r =l shrd (%lo, %hi, 63)
  ret %r
}
# the result in %hi's register (hi dies here, lo lives on): shld
export function l $shrdhi(l %lo, l %hi) {
@s
  %r =l shrd (%lo, %hi, 13)
  %s =l xor %r, %lo
  ret %s
}
export function l $shrdk(l %lo) {
@s
  %r =l shrd (%lo, 81985529216486895, 20)
  ret %r
}
# a shrd whose result is unused: isel's dead-code removal must leave it (a
# list op: its xargs are instructions before it)
export function l $shrddead(l %lo, l %hi) {
@s
  %r =l shrd (%lo, %hi, 5)
  ret %lo
}
export function l $rotr9(l %x) {
@s
  %r =l rotr %x, 9
  ret %r
}
export function l $rotrv(l %x, l %n) {
@s
  %r =l rotr %x, %n
  ret %r
}
export function l $bswap(l %x) {
@s
  %r =l bswap %x
  ret %r
}
export function l $popc(l %x) {
@s
  %r =l popcnt %x
  ret %r
}
# %x live after: the result in another register (xor first, as SBCL)
export function l $popc2(l %x) {
@s
  %r =l popcnt %x
  %s =l add %r, %x
  ret %s
}
export function l $bswapk() {
@s
  %r =l bswap 81985529216486895
  ret %r
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
typedef uint64_t u;
extern u popc(u), popc2(u), shrddead(u,u), shrd7(u,u), shrd63(u,u), shrdhi(u,u), shrdk(u), rotr9(u), rotrv(u,u), bswap(u), bswapk(void);
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) printf(\"FAIL %s %lx %lx\\n\", name, (u)(got), (u)(want)); } } while (0)
static u sr(u lo, u hi, int n) { return (lo >> n) | (hi << (64 - n)); }
static u ror(u x, int n) { n &= 63; return n ? (x >> n) | (x << (64 - n)) : x; }
int main(void) {
  u vs[] = {0, 1, 0x8000000000000000ull, 0xffffffffffffffffull, 0xdeadbeefcafebabeull, 0x0123456789abcdefull};
  for (int i = 0; i < 6; i++) {
    for (int j = 0; j < 6; j++) {
      u lo = vs[i], hi = vs[j];
      CHECK(\"shrd7\", shrd7(lo, hi), sr(lo, hi, 7));
      CHECK(\"shrd63\", shrd63(lo, hi), sr(lo, hi, 63));
      CHECK(\"shrdhi\", shrdhi(lo, hi), sr(lo, hi, 13) ^ lo);
      for (int n = 0; n < 130; n += 13) CHECK(\"rotrv\", rotrv(lo, n), ror(lo, n));
    }
    CHECK(\"shrddead\", shrddead(vs[i], 3), vs[i]);
    CHECK(\"shrdk\", shrdk(vs[i]), sr(vs[i], 81985529216486895ull, 20));
    CHECK(\"rotr9\", rotr9(vs[i]), ror(vs[i], 9));
    CHECK(\"bswap\", bswap(vs[i]), __builtin_bswap64(vs[i]));
    CHECK(\"popc\", popc(vs[i]), (u)__builtin_popcountll(vs[i]));
    CHECK(\"popc2\", popc2(vs[i]), (u)__builtin_popcountll(vs[i]) + vs[i]);
  }
  CHECK(\"bswapk\", bswapk(), __builtin_bswap64(81985529216486895ull));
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
  (let* ((asm (be-emit-module (parse-string *module*) *amd64-sysv-target*))
         (dir (merge-pathnames (format nil "qbe-bitops-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    ;; one instruction each; shrd's is shrd or (the result in %hi's
    ;; register) shld, and some function here takes the shld form
    (flet ((n (ins name) (count-of ins (fn-body asm name))))
      (loop for (name . ins) in '(("shrd7" "shrdq" "shldq") ("shrd63" "shrdq" "shldq") ("shrdhi" "shrdq" "shldq")
                                  ("shrdk" "shrdq" "shldq") ("rotr9" "rorq") ("rotrv" "rorq")
                                  ("bswap" "bswapq") ("bswapk" "bswapq") ("popc" "popcntq") ("popc2" "popcntq"))
            do (unless (= 1 (loop for x in ins sum (n x name)))
                 (format t "~&~a: not one of ~{~a~^ / ~}:~%~a" name ins (fn-body asm name))
                 (setf ok nil)))
      (unless (some (lambda (name) (= 1 (n "shldq" name))) '("shrd7" "shrd63" "shrdhi" "shrdk"))
        (format t "~&no function took shrd's shld form~%")
        (setf ok nil))))
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  (format t "~&bitops: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
