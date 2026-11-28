;;;; amd64-divrem.lisp --- a div and a rem of the same operands share one idiv / div (qbcl #41 P6b)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-divrem.lisp
;;;;
;;;; SBCL's TRUNCATE VOPs take the quotient (RAX) and the remainder (RDX) of
;;;; one division; qbcl writes them as `div` and `rem` (or `udiv` / `urem`)
;;;; of the same operands, one right after the other, and amd64 isel selects
;;;; the pair as one division (DIVREM-PAIR-P).  Checked natively against the
;;;; C compiler's / and %, the assembly checked for one division where the
;;;; pair is adjacent (two where it is not), and encoded and compared byte
;;;; for byte with `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

;;; each returns q * 1000003 + r (both results used)
(defparameter *module* "
export function l $sdr(l %x, l %y) {
@s
  %q =l div %x, %y
  %r =l rem %x, %y
  %m =l mul %q, 1000003
  %v =l add %m, %r
  ret %v
}
export function l $srd(l %x, l %y) {
@s
  %r =l rem %x, %y
  %q =l div %x, %y
  %m =l mul %q, 1000003
  %v =l add %m, %r
  ret %v
}
export function l $udr(l %x, l %y) {
@s
  %q =l udiv %x, %y
  %r =l urem %x, %y
  %m =l mul %q, 1000003
  %v =l add %m, %r
  ret %v
}
export function l $sdr_k(l %x) {
@s
  %q =l div %x, 7
  %r =l rem %x, 7
  %m =l mul %q, 1000003
  %v =l add %m, %r
  ret %v
}
export function l $udr_k(l %x) {
@s
  %q =l udiv %x, 10
  %r =l urem %x, 10
  %m =l mul %q, 1000003
  %v =l add %m, %r
  ret %v
}
export function w $sdr_w(w %x, w %y) {
@s
  %q =w div %x, %y
  %r =w rem %x, %y
  %m =w mul %q, 1009
  %v =w add %m, %r
  ret %v
}
export function l $sdr_live(l %x, l %y) {
@s
  %q =l div %x, %y
  %r =l rem %x, %y
  %a =l add %q, %x
  %b =l xor %r, %y
  %m =l mul %a, 1000003
  %v =l add %m, %b
  ret %v
}
export function l $sdr_apart(l %x, l %y) {
@s
  %q =l div %x, %y
  %z =l add %x, 1
  %r =l rem %x, %y
  %m =l mul %q, 1000003
  %v =l add %m, %r
  %w =l add %v, %z
  ret %w
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
extern int64_t sdr(int64_t, int64_t), srd(int64_t, int64_t), sdr_k(int64_t), sdr_live(int64_t, int64_t), sdr_apart(int64_t, int64_t);
extern uint64_t udr(uint64_t, uint64_t), udr_k(uint64_t);
extern int32_t sdr_w(int32_t, int32_t);
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) \\
  printf(\"FAIL %s(%ld, %ld): got %ld want %ld\\n\", name, (long)a, (long)b, (long)(got), (long)(want)); } } while (0)
static int64_t ws(int64_t a, int64_t b) { return (int64_t)((uint64_t)(a / b) * 1000003u + (uint64_t)(a % b)); }
static uint64_t wu(uint64_t a, uint64_t b) { return (a / b) * 1000003u + a % b; }
static int32_t ww(int32_t a, int32_t b) { return (int32_t)((uint32_t)(a / b) * 1009u + (uint32_t)(a % b)); }
static int64_t wlive(int64_t a, int64_t b) {
  return (int64_t)(((uint64_t)(a / b) + (uint64_t)a) * 1000003u + (uint64_t)((a % b) ^ b)); }
int main(void) {
  int64_t vals[64]; int n = 0;
  int64_t edge[] = {0, 1, -1, 2, -2, 7, -7, 10, -10, INT64_MAX, INT64_MIN, INT64_MAX - 1, INT64_MIN + 1,
                    0x4000000000000000, -0x4000000000000000, 1000003};
  for (unsigned i = 0; i < sizeof edge / sizeof *edge; i++) vals[n++] = edge[i];
  srand(4242);
  while (n < 64) vals[n++] = (n & 1 ? ((int64_t)rand() << 42) ^ ((int64_t)rand() << 21) ^ rand() : rand() % 2000 - 1000);
  for (int i = 0; i < n; i++)
    for (int j = 0; j < n; j++) {
      int64_t a = vals[i], b = vals[j];
      if (b == 0) continue;
      if (!(a == INT64_MIN && b == -1)) {
        CHECK(\"sdr\", sdr(a, b), ws(a, b));
        CHECK(\"srd\", srd(a, b), ws(a, b));
        CHECK(\"sdr_live\", sdr_live(a, b), wlive(a, b));
        CHECK(\"sdr_apart\", sdr_apart(a, b), (int64_t)((uint64_t)ws(a, b) + (uint64_t)a + 1u));
      }
      CHECK(\"udr\", udr((uint64_t)a, (uint64_t)b), wu((uint64_t)a, (uint64_t)b));
      int32_t a32 = (int32_t)a, b32 = (int32_t)b;
      if (b32 != 0 && !(a32 == INT32_MIN && b32 == -1)) CHECK(\"sdr_w\", sdr_w(a32, b32), ww(a32, b32));
    }
  for (int i = 0; i < n; i++) { int64_t a = vals[i], b = 7;
    CHECK(\"sdr_k\", sdr_k(a), ws(a, 7));
    CHECK(\"udr_k\", udr_k((uint64_t)a), wu((uint64_t)a, 10)); }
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
(let ((ok t))
  ;; 1. natively, against the C compiler
  (let* ((asm (be-emit-module (parse-string *module*)))
         (dir (merge-pathnames (format nil "qbe-divrem-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
  ;; 3. one division where the pair is adjacent, two in sdr_apart
  (let ((asm (be-emit-module (parse-string *module*))))
    (flet ((body (name)
             (let* ((a (search (format nil "~a:" name) asm))
                    (z (or (search ".text" asm :start2 (1+ a)) (length asm))))
               (subseq asm a z))))
      (dolist (name '("sdr" "srd" "udr" "sdr_k" "udr_k" "sdr_w" "sdr_live" "sdr_apart"))
        (let* ((b (body name))
               (n (+ (count-of "	idiv" b) (count-of "	div" b)))
               (want (if (string= name "sdr_apart") 2 1)))
          (unless (= n want)
            (format t "~&~a: ~d divisions, want ~d:~%~a" name n want b)
            (setf ok nil))))))
  (format t "~&divrem: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
