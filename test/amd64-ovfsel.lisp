;;;; amd64-ovfsel.lisp --- a select on a signed overflow: cmovo (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-ovfsel.lisp
;;;;
;;;; Not upstream QBE.  SBCL's MOVE-FROM-FIXNUM+1 tags a word (shl 1) and on
;;;; a signed overflow takes a constant instead, branch-free (cmovo).  In IL:
;;;; the doubling, its overflow test (OVERFLOW-TESTS' shape: xor, csltl),
;;;; and a diamond whose phi if-conversion makes a sel; selsel then selects
;;;; on the add's own flags (xselio: cmovo / cmovno) and the test goes.
;;;; Checked natively against C, the shapes (cmovo, no jo, no xor), a select
;;;; that does not use the add's result (the test kept), the encoder vs `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
# SBCL's MOVE-FROM-FIXNUM+1: x doubled (tagged); on a signed overflow the
# constant instead (here %k), branch-free: add, cmovo
export function l $tag(l %x, l %k) {
@s
  %y =l add %x, %x
  %a =l xor %x, %y
  %o =w csltl %a, 0
  jnz %o, @big, @ok
@big
  jmp @j
@ok
  jmp @j
@j
  %r =l phi @big %k, @ok %y
  ret %r
}
# the other way round (the false branch on overflow): cmovno
export function l $tagn(l %x, l %k) {
@s
  %y =l add %x, %x
  %a =l xor %x, %y
  %o =w csltl %a, 0
  jnz %o, @big, @ok
@big
  jmp @j
@ok
  jmp @j
@j
  %r =l phi @big %y, @ok %k
  ret %r
}
# qbcl's shape: the doubled word made an object before the branch (a
# fixnum's bits whatever happened: an even word), the arms copies
export function l $tagobj(l %x, l %k) {
@s
  %y =l add %x, %x
  %yo =l copy %y
  %a =l xor %x, %y
  %o =w csltl %a, 0
  jnz %o, @big, @ok
@big
  %r =l copy %k
  jmp @j
@ok
  %r =l copy %yo
  jmp @j
@j
  ret %r
}
# the add's result selected by neither arm: no cmovo (the test is computed)
export function l $other(l %x, l %k, l %m) {
@s
  %y =l add %x, %x
  %a =l xor %x, %y
  %o =w csltl %a, 0
  jnz %o, @big, @ok
@big
  jmp @j
@ok
  jmp @j
@j
  %r =l phi @big %k, @ok %m
  ret %r
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
extern long tag(long, long), tagn(long, long), other(long, long, long), tagobj(long, long);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s %ld\\n\", name, (long)x); } } while (0)
int main(void) {
  long xs[] = {0, 1, -1, 12345, (1L << 62) - 1, 1L << 62, -(1L << 62), -(1L << 62) - 1,
               INT64_MAX, INT64_MIN, (1L << 61), -(1L << 61) - 7};
  for (int i = 0; i < (int)(sizeof xs / sizeof xs[0]); i++) {
    long x = xs[i], K = 777;
    int ovf = __builtin_add_overflow_p(x, x, (long)0);
    long y = (long)((unsigned long)x * 2);
    CHECK(\"tag\", tag(x, K) == (ovf ? K : y));
    CHECK(\"tagn\", tagn(x, K) == (ovf ? y : K));
    CHECK(\"other\", other(x, K, 5) == (ovf ? K : 5));
    CHECK(\"tagobj\", tagobj(x, K) == (ovf ? K : y));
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
         (dir (merge-pathnames (format nil "qbe-ovfsel-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    (flet ((want (name what n &optional (test #'=))
             (let ((got (count-of what (fn-body asm name))))
               (unless (funcall test got n)
                 (format t "~&~a: ~d of ~s, want ~a ~d:~%~a" name got what test n (fn-body asm name))
                 (setf ok nil)))))
      (want "tag" "cmovo" 1)
      (want "tag" "	j" 0)                  ; no jump at all
      (want "tag" "xor" 0)
      (want "tagn" "cmovno" 1)
      (want "tagobj" "cmovo" 1)
      (want "other" "cmovo" 0)))
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  ;; qbcl's own shape, a lisp function on amd64_sbcl: the doubled word made
  ;; an object (mkobj, pinned: before the branch, between the add and its
  ;; xor); the test is still read past it, the cmovo on the add's flags
  (let* ((il "export lisp function o $tagm(l %x, o %k) {
@s
  %y =l add %x, %x
  %yo =o mkobj %y
  %a =l xor %x, %y
  %o =w csltl %a, 0
  jnz %o, @big, @ok
@big
  %r =o copy %k
  jmp @j
@ok
  %r =o copy %yo
  jmp @j
@j
  ret %r
}
")
         (asm (let ((*target* *amd64-sbcl-target*))
                (reset-stash)
                (let ((fn (first (module-funcs (parse-string il)))))
                  (be-backend-pipeline fn)
                  (with-output-to-string (o) (be-emit-fn fn o 0))))))
    (unless (and (= 1 (count-of "cmovo" asm)) (zerop (count-of "xor" asm)) (zerop (count-of "cmp" asm)))
      (format t "~&tagm (amd64_sbcl, mkobj):~%~a" asm)
      (setf ok nil)))
  (format t "~&ovfsel: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
