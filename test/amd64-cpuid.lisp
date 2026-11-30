;;;; amd64-cpuid.lisp --- cpuid, rdtsc (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-cpuid.lisp
;;;;
;;;; Not upstream QBE.  `cpuid (%f, %s)` with its three more results by
;;;; asmval 1 2 3 (EBX ECX EDX), `rdtsc` (after a leaf-0 cpuid, as SBCL's
;;;; %READ-CYCLE-COUNTER) with the high half by asmval 1; both write
;;;; registers besides their result (xregdef).  On amd64_sbcl, ordinary C
;;;; functions: cpuid against C's __cpuid_count, rdtsc's halves and order,
;;;; values live across each kept; one cpuid each, the encoder against as.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
export function $cid(l %f, l %s, l %out) {
@s
  %a =l cpuid (%f, %s)
  %b =l asmval %a, 1
  %c =l asmval %a, 2
  %d =l asmval %a, 3
  storel %a, %out
  %o1 =l add %out, 8
  storel %b, %o1
  %o2 =l add %out, 16
  storel %c, %o2
  %o3 =l add %out, 24
  storel %d, %o3
  ret
}
# values live across cpuid (in registers it writes, before it)
export function l $cidlive(l %f, l %k, l %m) {
@s
  %x =l add %k, 1
  %y =l add %m, 2
  %a =l cpuid (%f, 0)
  %d =l asmval %a, 3
  %t =l and %d, 0
  %u =l add %x, %y
  %w =l add %u, %t
  ret %w
}
export function $tsc(l %out) {
@s
  %lo =l rdtsc
  %hi =l asmval %lo, 1
  storel %lo, %out
  %o1 =l add %out, 8
  storel %hi, %o1
  ret
}
export function l $tsclive(l %a, l %b, l %c) {
@s
  %x =l add %a, %b
  %y =l add %b, %c
  %lo =l rdtsc
  %z =l and %lo, 0
  %s =l add %x, %y
  %w =l add %s, %z
  ret %w
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <cpuid.h>
typedef uint64_t u;
extern void cid(u, u, u *), tsc(u *);
extern u cidlive(u, u, u), tsclive(u, u, u);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s\\n\", name); } } while (0)
int main(void) {
  unsigned leaves[][2] = {{0,0},{1,0},{7,0},{0x80000000u,0}};
  for (int i = 0; i < 4; i++) {
    unsigned a, b, c, d; u o[4];
    __cpuid_count(leaves[i][0], leaves[i][1], a, b, c, d);
    cid(leaves[i][0], leaves[i][1], o);
    /* leaf 1's EBX carries the running CPU's APIC id: compare the rest */
    u bm = leaves[i][0] == 1 ? 0x00ffffffu : 0xffffffffu;
    CHECK(\"cid\", o[0] == a && (o[1] & bm) == (b & bm) && o[2] == c && o[3] == d);
  }
  CHECK(\"cidlive\", cidlive(0, 10, 20) == 33);
  u t0[2], t1[2];
  tsc(t0); tsc(t1);
  u v0 = (t0[1] << 32) | t0[0], v1 = (t1[1] << 32) | t1[0];
  CHECK(\"tsc\", t0[1] < (1ull << 32) && t0[0] < (1ull << 32) && v1 >= v0 && v0 != 0);
  CHECK(\"tsclive\", tsclive(1, 2, 3) == 8);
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
  (let* ((asm (be-emit-module (let ((*target* *amd64-sbcl-target*)) (parse-string *module*)) *amd64-sbcl-target*))
         (dir (merge-pathnames (format nil "qbe-cpuid-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    (dolist (name '("cid" "cidlive" "tsc" "tsclive"))
      (unless (= 1 (count-of "cpuid" (fn-body asm name)))
        (format t "~&~a: ~d cpuid:~%~a" name (count-of "cpuid" (fn-body asm name)) (fn-body asm name))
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
  (format t "~&cpuid: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
