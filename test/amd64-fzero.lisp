;;;; amd64-fzero.lisp --- the lanes above a single or a double stay 0 (qbcl #41, decision 247)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-fzero.lisp
;;;;
;;;; Not upstream QBE.  SBCL's x86-64 float VOPs keep the bits of an XMM
;;;; register above a single-float or a double-float 0, and its complex VOPs
;;;; rely on it (an addps over a complex single's upper lanes, a real added to
;;;; a complex double with addpd).  qbe-cl keeps them 0 the same way: copies
;;;; between registers are movaps / movapd, a conversion to a float zeroes its
;;;; destination first (xorps / xorpd) unless it is the source, and a cvtsd2ss
;;;; in place clears the double's upper half after (shufps $252).  Checked
;;;; natively (each result written whole, after the registers were filled with
;;;; non-zero bits), the shapes, and the encoder against `as`.
;;;; Only on amd64_sbcl and in functions that use class v (fn-zero-lanes-p):
;;;; elsewhere the scalar code is upstream's.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
# each result written whole: xorpd / xorps with a zero mask is the identity,
# so its 16 bytes are the register's.  %junk fills the registers with ones
# first (a v value, all lanes set, dead before the conversions).
export function $conv(l %junk, l %i, l %out) {
@s
  %j0 =v loadv %junk
  %j1 =v loadv %junk
  %j2 =v loadv %junk
  %j3 =v loadv %junk
  %k0 =v addpd %j0, %j1
  %k1 =v addpd %j2, %j3
  %k =v addpd %k0, %k1
  storev %k, %junk
  %n =l loadl %i
  %w =w loadw %i
  %a =d sltof %n
  %b =s sltof %n
  %c =d swtof %w
  %e =s swtof %w
  %f =d exts %b
  %g =s truncd %a
  %va =v xorpd %a, v_0_0
  storev %va, %out
  %vb =v xorps %b, v_0_0
  %o1 =l add %out, 16
  storev %vb, %o1
  %vc =v xorpd %c, v_0_0
  %o2 =l add %out, 32
  storev %vc, %o2
  %ve =v xorps %e, v_0_0
  %o3 =l add %out, 48
  storev %ve, %o3
  %vf =v xorpd %f, v_0_0
  %o4 =l add %out, 64
  storev %vf, %o4
  %vg =v xorps %g, v_0_0
  %o5 =l add %out, 80
  storev %vg, %o5
  ret
}
# a cvtsd2ss in place (its source dies there) and a chain of arithmetic
export function $inplace(l %junk, l %pd, l %out) {
@s
  %j =v loadv %junk
  %j2 =v addpd %j, %j
  storev %j2, %junk
  %x =d loadd %pd
  %y =d add %x, %x
  %s =s truncd %y
  %t =s mul %s, %s
  %vt =v xorps %t, v_0_0
  storev %vt, %out
  ret
}
# sqrtsd / sqrtss (SBCL's FSQRT: xorp of the destination first unless it is
# the source), the registers full of ones before
export function $sq(l %junk, l %pd, l %ps, l %out) {
@s
  %j =v loadv %junk
  %j2 =v addpd %j, %j
  storev %j2, %junk
  %x =d loadd %pd
  %y =d sqrtsd %x
  %f =s loads %ps
  %g =s sqrtss %f
  %h =d sqrtsd d_2
  %vy =v xorpd %y, v_0_0
  storev %vy, %out
  %vg =v xorps %g, v_0_0
  %o1 =l add %out, 16
  storev %vg, %o1
  %vh =v xorpd %h, v_0_0
  %o2 =l add %out, 32
  storev %vh, %o2
  %o3 =l add %out, 48
  stored %x, %o3
  ret
}
# a word cast to a single: movd, the lanes above it 0 even when the word's
# register holds it sign-extended (SBCL's MAKE-SINGLE-FLOAT of -2.0's bits)
export function $castw(l %pw, l %out) {
@s
  %x =l loadsw %pw
  %w =w copy %x
  %f =s cast %w
  %vf =v xorps %f, v_0_0
  storev %vf, %out
  ret
}
# a parallel move of doubles through a loop's phis (register copies and swaps)
export function $moves(l %pa, l %pb, w %n, l %out) {
@s
  %a0 =d loadd %pa
  %b0 =d loadd %pb
@loop
  %a =d phi @s %a0, @loop %b
  %b =d phi @s %b0, @loop %a
  %i =w phi @s %n, @loop %i1
  %i1 =w sub %i, 1
  jnz %i1, @loop, @end
@end
  %c =d sub %a, %b
  %va =v xorpd %a, v_0_0
  storev %va, %out
  %vc =v xorpd %c, v_0_0
  %o1 =l add %out, 16
  storev %vc, %o1
  ret
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
extern void conv(void *, void *, void *), inplace(void *, void *, void *), moves(void *, void *, int, void *),
  sq(void *, void *, void *, void *), castw(void *, void *);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s\\n\", name); } } while (0)
static int zero(const unsigned char *p, int n) { for (int i = 0; i < n; i++) if (p[i]) return 0; return 1; }
int main(void) {
  static unsigned char junk[32], out[128], in[16];
  int64_t vals[] = {0, 1, -1, 12345678901LL, -7, 1LL << 40};
  for (int k = 0; k < 6; k++) {
    memset(junk, 0xff, 32); memset(junk, 0x41, 16); memset(out, 0xee, 128);
    memcpy(in, &vals[k], 8);
    conv(junk, in, out);
    double a = (double)vals[k], c = (double)(int32_t)vals[k], f = (double)(float)vals[k];
    float b = (float)vals[k], e = (float)(int32_t)vals[k], g = (float)(double)vals[k];
    CHECK(\"sltof d\", !memcmp(out, &a, 8) && zero(out + 8, 8));
    CHECK(\"sltof s\", !memcmp(out + 16, &b, 4) && zero(out + 20, 12));
    CHECK(\"swtof d\", !memcmp(out + 32, &c, 8) && zero(out + 40, 8));
    CHECK(\"swtof s\", !memcmp(out + 48, &e, 4) && zero(out + 52, 12));
    CHECK(\"exts\", !memcmp(out + 64, &f, 8) && zero(out + 72, 8));
    CHECK(\"truncd\", !memcmp(out + 80, &g, 4) && zero(out + 84, 12));
    double x = (double)vals[k] * 1.25 + 0.5; memcpy(in, &x, 8);
    memset(junk, 0x41, 16); memset(out, 0xee, 128);
    inplace(junk, in, out);
    float s = (float)(x + x), t = s * s;
    CHECK(\"inplace\", !memcmp(out, &t, 4) && zero(out + 4, 12));
  }
  { double ds[] = {2.0, 0.25, 1e300, 0.0, 123.456}; float fs[] = {2.0f, 0.25f, 1e30f, 0.0f, 9.0f};
    for (int k = 0; k < 5; k++) {
      double y = sqrt(ds[k]), h = sqrt(2.0); float g = sqrtf(fs[k]);
      memset(junk, 0x41, 16); memset(out, 0xee, 128);
      sq(junk, &ds[k], &fs[k], out);
      CHECK(\"sqrtsd\", !memcmp(out, &y, 8) && zero(out + 8, 8));
      CHECK(\"sqrtss\", !memcmp(out + 16, &g, 4) && zero(out + 20, 12));
      CHECK(\"sqrtsd const\", !memcmp(out + 32, &h, 8) && zero(out + 40, 8));
      CHECK(\"sqrt source kept\", !memcmp(out + 48, &ds[k], 8));
    } }
  { float m2 = -2.0f; int32_t b; memcpy(&b, &m2, 4); memset(out, 0xee, 128);
    castw(&b, out); CHECK(\"castw\", !memcmp(out, &m2, 4) && zero(out + 4, 12)); }
  for (int n = 1; n <= 4; n++) {
    double a = 1.5, b = -3.25, w[2]; memset(out, 0xee, 128);
    moves(&a, &b, n, out);
    w[0] = (n - 1) & 1 ? b : a; w[1] = (n - 1) & 1 ? b - a : a - b;
    CHECK(\"moves\", !memcmp(out, &w[0], 8) && zero(out + 8, 8) && !memcmp(out + 16, &w[1], 8) && zero(out + 24, 8));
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
         (dir (merge-pathnames (format nil "qbe-fzero-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
      (unless (zerop code) (setf ok nil)))
    (flet ((want (name what n &optional (test #'=))
             (let ((got (count-of what (fn-body asm name))))
               (unless (funcall test got n)
                 (format t "~&~a: ~d of ~s, want ~a ~d:~%~a" name got what test n (fn-body asm name))
                 (setf ok nil)))))
      (want "conv" "cvtsi2" 4)
      (want "conv" "xorp" 8 #'>=)           ; 4 before cvtsi2s*, 2 before cvts*2s*, 6 masks
      (want "inplace" "shufps $252" 1)
      (want "sq" "sqrtsd" 2)
      (want "sq" "sqrtss" 1)
      (want "castw" "movd %e" 1)
      (want "moves" "movsd %xmm" 0)         ; no register-to-register movsd
      (want "moves" "movapd %xmm" 1 #'>=)))
  ;; only where the lanes matter: a function without class v on another target
  ;; is upstream's (a bare cvtsi2sd, movsd between registers, movq for a cast)
  (let ((il "export function d $plain(l %i, w %w, d %x, d %y) {
@s
  %a =d sltof %i
  %f =s cast %w
  %g =d exts %f
  %b =d add %a, %g
  %r =d sub %y, %b
  ret %r
}"))
    (dolist (c (list (list *amd64-sysv-target* nil) (list *amd64-win-target* nil)
                     (list *amd64-apple-target* nil) (list *amd64-sbcl-target* t)))
      (destructuring-bind (tg zeroed) c
        (let ((asm (be-emit-module (parse-string il) tg)))
          (dolist (m '("xorp" "movapd" "movd "))
            (unless (eq zeroed (and (search m asm) t))
              (format t "~&~a: ~:[no ~;~]~a wanted:~%~a" (target-name tg) zeroed m asm)
              (setf ok nil)))))))
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  (format t "~&fzero: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
