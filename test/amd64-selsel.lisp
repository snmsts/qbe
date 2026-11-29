;;;; amd64-selsel.lisp --- selsel with an instruction between the sel1s; a float copy into a slot (qbcl #41, run221)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-selsel.lisp
;;;;
;;;; Two qbe-cl errors qbcl's run221 found (components that fell back to
;;;; stock's code):
;;;; - selsel made every instruction from the sel0 to the last sel1 an xsel,
;;;;   so a keepalive between two sel1s (put there after a sel1's def in
;;;;   SBCL's INTEGER-/-INTEGER) became a cmov of nothing (the encoder failed
;;;;   on a NIL register).  Here ifconvert is wrapped, for this test only, to
;;;;   put a keepalive between the sel1s of a two-phi diamond.
;;;; - the encoder had no float copy from memory (a pool constant) into a
;;;;   slot (COMPLEX-TANH); the text emitter bounces it through xmm15.
;;;; Checked natively against C and the encoder against `as`.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
# a diamond with two phis: if-conversion makes one sel0 and two sel1s
export function l $two(l %x, l %y) {
@s
  %c =w csltl %x, 0
  jnz %c, @neg, @pos
@neg
  %n =l sub 0, %x
  %k =l copy -2
  %m =l copy %n
  jmp @j
@pos
  %k =l copy 2
  %m =l copy %x
  jmp @j
@j
  %s =l mul %k, %m
  %r =l add %s, %y
  ret %r
}
# a double phi of two constants (one temp, two definitions: no folding)
# live across calls among many: spilled, its definitions copies of the
# constants into its slot (the encoder through xmm15; COMPLEX-TANH's shape)
export function d $kspill(l %p, w %c) {
@s
  jnz %c, @a, @b
@a
  %k =d copy d_1.5
  jmp @j
@b
  %k =d copy d_2.5
  jmp @j
@j
  %a0 =l add %p, 0
  %v0 =d loadd %a0
  %a1 =l add %p, 8
  %v1 =d loadd %a1
  %a2 =l add %p, 16
  %v2 =d loadd %a2
  %a3 =l add %p, 24
  %v3 =d loadd %a3
  %a4 =l add %p, 32
  %v4 =d loadd %a4
  %a5 =l add %p, 40
  %v5 =d loadd %a5
  %a6 =l add %p, 48
  %v6 =d loadd %a6
  %a7 =l add %p, 56
  %v7 =d loadd %a7
  %a8 =l add %p, 64
  %v8 =d loadd %a8
  %a9 =l add %p, 72
  %v9 =d loadd %a9
  %a10 =l add %p, 80
  %v10 =d loadd %a10
  %a11 =l add %p, 88
  %v11 =d loadd %a11
  %a12 =l add %p, 96
  %v12 =d loadd %a12
  %a13 =l add %p, 104
  %v13 =d loadd %a13
  %a14 =l add %p, 112
  %v14 =d loadd %a14
  %a15 =l add %p, 120
  %v15 =d loadd %a15
  call $clobber()
  %s0 =d add %v0, %k
  %s1 =d add %s0, %v1
  %s2 =d add %s1, %v2
  %s3 =d add %s2, %v3
  %s4 =d add %s3, %v4
  %s5 =d add %s4, %v5
  %s6 =d add %s5, %v6
  %s7 =d add %s6, %v7
  %s8 =d add %s7, %v8
  %s9 =d add %s8, %v9
  %s10 =d add %s9, %v10
  %s11 =d add %s10, %v11
  %s12 =d add %s11, %v12
  %s13 =d add %s12, %v13
  %s14 =d add %s13, %v14
  %s15 =d add %s14, %v15
  call $clobber()
  %t =d mul %s15, %k
  ret %t
}
")

(defparameter *driver* "
#include <stdio.h>
extern long two(long, long);
extern double kspill(double *, int);
void clobber(void) {}
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s\\n\", name); } } while (0)
int main(void) {
  long xs[] = {0, 5, -5, -1, 1000};
  for (int i = 0; i < 5; i++) { long x = xs[i]; CHECK(\"two\", two(x, 7) == (x < 0 ? -2 * -x : 2 * x) + 7); }
  double v[16], s = 0; for (int i = 0; i < 16; i++) v[i] = i * 0.25 + 1;
  s = v[0] + 1.5; for (int i = 1; i < 16; i++) s += v[i];
  CHECK(\"kspill\", kspill(v, 1) == s * 1.5);
  { double s2 = v[0] + 2.5; for (int i = 1; i < 16; i++) s2 += v[i];
    CHECK(\"kspill 2\", kspill(v, 0) == s2 * 2.5); }
  printf(\"%ld checks, %ld failed\\n\", checks, fails);
  return fails != 0;
}
")

;;; this test only: after if-conversion, a keepalive right after the first
;;; sel1 of each sel group (of the sel0's condition, a word in a register)
(let ((orig (fdefinition 'ifconvert)))
  (setf (fdefinition 'ifconvert)
        (lambda (fn)
          (funcall orig fn)
          (dolist (b (fn-blocks fn))
            (let ((cell (member :sel1 (blk-ins b) :key #'ins-op)))
              (when (and cell (member :sel1 (cdr cell) :key #'ins-op))
                (let ((ka (make-ins :op :keepalive :cls :w :arg0 (ins-arg0 (find :sel0 (blk-ins b) :key #'ins-op)))))
                  (setf (cdr cell) (cons ka (cdr cell))))))))))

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
         (dir (merge-pathnames (format nil "qbe-selsel-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    ;; the constant's temp lives in a slot: its copy goes through xmm15
    (unless (plusp (count-of "%xmm15" (fn-body asm "kspill")))
      (format t "~&kspill: no copy through xmm15 (the case not reached):~%~a" (fn-body asm "kspill"))
      (setf ok nil))
    (unless (= 2 (count-of "cmov" (fn-body asm "two")))
      (format t "~&two: ~d cmov:~%~a" (count-of "cmov" (fn-body asm "two")) (fn-body asm "two"))
      (setf ok nil)))
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  (format t "~&selsel: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
