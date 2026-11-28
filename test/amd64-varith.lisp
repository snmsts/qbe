;;;; amd64-varith.lisp --- packed arithmetic, bitwise ops and compares on class v (qbcl #41, step 3)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-varith.lisp
;;;;
;;;; Not upstream QBE (qbcl decision 244): addpd .. divps, addsubpd /
;;;; addsubps, movddup / movsldup / movshdup, xorpd .. andps, cmpeqpd /
;;;; cmpeqps, pcmpeqd, movmskpd / movmskps (src/amd64-vec.lisp).  The
;;;; functions are SBCL x86-64 VOPs' sequences (float.lisp: the complex + - * /,
;;;; */complex-double-float with and without SSE3, */complex-single-float/sse3,
;;;; %negate's xor, = and EQL), checked natively against C bit for bit (the C
;;;; compiled without FMA contraction, so each operation rounds alone), the
;;;; shapes, the encoder against `as`, and a context mark's report.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
# the packed + - * / of SBCL's complex floats: one instruction each
export function $arith(l %pa, l %pb, l %out) {
@s
  %a =v loadv %pa
  %b =v loadv %pb
  %r0 =v addpd %a, %b
  storev %r0, %out
  %r1 =v subpd %a, %b
  %o1 =l add %out, 16
  storev %r1, %o1
  %r2 =v mulpd %a, %b
  %o2 =l add %out, 32
  storev %r2, %o2
  %r3 =v divpd %a, %b
  %o3 =l add %out, 48
  storev %r3, %o3
  %r4 =v addps %a, %b
  %o4 =l add %out, 64
  storev %r4, %o4
  %r5 =v subps %a, %b
  %o5 =l add %out, 80
  storev %r5, %o5
  %r6 =v mulps %a, %b
  %o6 =l add %out, 96
  storev %r6, %o6
  %r7 =v divps %a, %b
  %o7 =l add %out, 112
  storev %r7, %o7
  %r8 =v addsubpd %a, %b
  %o8 =l add %out, 128
  storev %r8, %o8
  %r9 =v addsubps %a, %b
  %o9 =l add %out, 144
  storev %r9, %o9
  ret
}
# the result in b's register, b dying: subpd saves b in xmm15, addpd swaps
export function $second(l %pa, l %pb, l %out) {
@s
  %a =v loadv %pa
  %b =v loadv %pb
  %c =v loadv %pb
  %r =v subpd %a, %b
  storev %r, %out
  %s =v addpd %a, %c
  %o16 =l add %out, 16
  storev %s, %o16
  %o32 =l add %out, 32
  storev %a, %o32
  ret
}
# */complex-double-float (no SSE3): stock's sequence, the sign mask
# (register-inline-constant :oword (ash 1 63)) read from %pm
export function $cmul(l %px, l %py, l %pm, l %out) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %m =v loadv %pm
  %r0 =v unpcklpd %x, %x
  %im0 =v unpckhpd %x, %x
  %r1 =v mulpd %r0, %y
  %y1 =v shufpd %y, 1
  %y2 =v xorpd %y1, %m
  %im1 =v mulpd %im0, %y2
  %r =v addpd %r1, %im1
  storev %r, %out
  ret
}
# */complex-double-float/sse3
export function $cmul3(l %px, l %py, l %out) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %r0 =v shufpd %x, 1
  %t0 =v unpckhpd %y, %y
  %t =v mulpd %t0, %r0
  %r1 =v movddup %y
  %r2 =v mulpd %r1, %x
  %r =v addsubpd %r2, %t
  storev %r, %out
  ret
}
# */complex-single-float/sse3 (the low two lanes are the complex single)
export function $cmuls3(l %px, l %py, l %out) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %t10 =v movsldup %y
  %t1 =v mulps %t10, %x
  %t20 =v movshdup %y
  %r0 =v shufps %x, 225
  %t2 =v mulps %t20, %r0
  %r =v addsubps %t1, %t2
  %q =d movq %r
  stored %q, %out
  ret
}
# %negate / conjugate / abs: xor and and with a mask from %pm
export function $bits(l %px, l %pm, l %out) {
@s
  %x =v loadv %px
  %m =v loadv %pm
  %r0 =v xorpd %x, %m
  storev %r0, %out
  %r1 =v xorps %x, %m
  %o1 =l add %out, 16
  storev %r1, %o1
  %r2 =v andpd %x, %m
  %o2 =l add %out, 32
  storev %r2, %o2
  %r3 =v andps %x, %m
  %o3 =l add %out, 48
  storev %r3, %o3
  ret
}
# = on complex doubles / singles: cmpeqp?, movmskp?, cmp with all lanes
export function w $eqpd(l %px, l %py) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %c =v cmpeqpd %x, %y
  %k =w movmskpd %c
  %r =w ceqw %k, 3
  ret %r
}
# against a constant from the pool: the predicate byte after the RIP-relative
# displacement
export function w $eqpdk(l %px) {
@s
  %x =v loadv %px
  %c =v cmpeqpd %x, v_4607182418800017408_4611686018427387904
  %k =w movmskpd %c
  %r =w ceqw %k, 3
  ret %r
}
export function w $eqps(l %px, l %py) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %c =v cmpeqps %x, %y
  %k =w movmskps %c
  %r =w ceqw %k, 15
  ret %r
}
# EQL: pcmpeqd, movmskps, all four dwords equal
export function w $eqlv(l %px, l %py) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %c =v pcmpeqd %x, %y
  %k =w movmskps %c
  %r =w ceqw %k, 15
  ret %r
}
# 128-bit constants (decision 246): %negate, conjugate and abs of a complex
# double, and the sign masks of complex singles, as stock's xorpd / andpd on a
# register-inline-constant :oword; the integer 5 and v_5_0 are not one constant
export function $consts(l %px, l %out) {
@s
  %x =v loadv %px
  %n =v xorpd %x, v_0x8000000000000000_0x8000000000000000
  storev %n, %out
  %c =v xorpd %x, v_0_0x8000000000000000
  %o1 =l add %out, 16
  storev %c, %o1
  %a =v andpd %x, v_0x7fffffffffffffff_0x7fffffffffffffff
  %o2 =l add %out, 32
  storev %a, %o2
  %ns =v xorps %x, v_0x8000000080000000_0
  %o3 =l add %out, 48
  storev %ns, %o3
  %f =v xorps %x, v_5_0
  %o4 =l add %out, 5
  %o5 =l add %o4, 59
  storev %f, %o5
  ret
}
# */complex-double-float (no SSE3) with its mask as stock has it
export function $cmulc(l %px, l %py, l %out) {
@s
  %x =v loadv %px
  %y =v loadv %py
  %r0 =v unpcklpd %x, %x
  %im0 =v unpckhpd %x, %x
  %r1 =v mulpd %r0, %y
  %y1 =v shufpd %y, 1
  %y2 =v xorpd %y1, v_0x8000000000000000_0
  %im1 =v mulpd %im0, %y2
  %r =v addpd %r1, %im1
  storev %r, %out
  ret
}
# cvtsd2si / cvtss2si: the current rounding mode (round to even), as
# SBCL's %UNARY-ROUND; a constant operand is loaded first
export function l $rnd(l %px, l %py) {
@s
  %x =d loadd %px
  %y =s loads %py
  %a =l cvtsd2si %x
  %b =l cvtss2si %y
  %c =l cvtsd2si d_2.5
  %ab =l add %a, %b
  %r =l add %ab, %c
  ret %r
}
export function l $rndd(l %px) {
@s
  %x =d loadd %px
  %a =l cvtsd2si %x ctx 9
  ret %a
}
# context marks: the encoder reports the operands of the marked op
export function $ctxv(l %pa, l %pb, l %out) {
@s
  %a =v loadv %pa
  %b =v loadv %pb
  %r =v divpd %a, %b ctx 7
  storev %r, %out
  ret
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
extern void arith(void *, void *, void *), second(void *, void *, void *),
  cmul(void *, void *, void *, void *), cmul3(void *, void *, void *), cmuls3(void *, void *, void *),
  bits(void *, void *, void *), consts(void *, void *), cmulc(void *, void *, void *);
extern int eqpd(void *, void *), eqps(void *, void *), eqlv(void *, void *), eqpdk(void *);
extern long rnd(void *, void *), rndd(void *);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s\\n\", name); } } while (0)
static int same(const void *p, const void *q, int n) { return !memcmp(p, q, n); }
int main(void) {
  static unsigned char buf[4][256];
  unsigned char *a = buf[0] + 1, *b = buf[1] + 3, *o = buf[2] + 5, *mk = buf[3] + 7;
  double xs[][2] = {{1.5, -2.25}, {3.0, 0.1}, {-0.0, 1e300}, {7.0, -7.0}, {INFINITY, 2.0}, {NAN, 1.0}};
  int nx = sizeof xs / sizeof xs[0];
  for (int i = 0; i < nx; i++) for (int j = 0; j < nx; j++) {
    double x[2], y[2], w[2]; float fx[4], fy[4], fw[4];
    memcpy(x, xs[i], 16); memcpy(y, xs[j], 16);
    for (int k = 0; k < 4; k++) { fx[k] = (float)xs[i][k & 1] * (k + 1); fy[k] = (float)xs[j][(k + 1) & 1] - k; }
    /* arith on doubles */
    memcpy(a, x, 16); memcpy(b, y, 16); arith(a, b, o);
    w[0] = x[0] + y[0]; w[1] = x[1] + y[1]; CHECK(\"addpd\", same(o, w, 16));
    w[0] = x[0] - y[0]; w[1] = x[1] - y[1]; CHECK(\"subpd\", same(o + 16, w, 16));
    w[0] = x[0] * y[0]; w[1] = x[1] * y[1]; CHECK(\"mulpd\", same(o + 32, w, 16));
    w[0] = x[0] / y[0]; w[1] = x[1] / y[1]; CHECK(\"divpd\", same(o + 48, w, 16));
    w[0] = x[0] - y[0]; w[1] = x[1] + y[1]; CHECK(\"addsubpd\", same(o + 128, w, 16));
    /* arith on singles */
    memcpy(a, fx, 16); memcpy(b, fy, 16); arith(a, b, o);
    for (int k = 0; k < 4; k++) fw[k] = fx[k] + fy[k]; CHECK(\"addps\", same(o + 64, fw, 16));
    for (int k = 0; k < 4; k++) fw[k] = fx[k] - fy[k]; CHECK(\"subps\", same(o + 80, fw, 16));
    for (int k = 0; k < 4; k++) fw[k] = fx[k] * fy[k]; CHECK(\"mulps\", same(o + 96, fw, 16));
    for (int k = 0; k < 4; k++) fw[k] = fx[k] / fy[k]; CHECK(\"divps\", same(o + 112, fw, 16));
    for (int k = 0; k < 4; k++) fw[k] = k & 1 ? fx[k] + fy[k] : fx[k] - fy[k]; CHECK(\"addsubps\", same(o + 144, fw, 16));
    /* second */
    memcpy(a, x, 16); memcpy(b, y, 16); second(a, b, o);
    w[0] = x[0] - y[0]; w[1] = x[1] - y[1]; CHECK(\"second sub\", same(o, w, 16));
    w[0] = x[0] + y[0]; w[1] = x[1] + y[1]; CHECK(\"second add\", same(o + 16, w, 16));
    CHECK(\"second a\", same(o + 32, x, 16));
    /* complex multiply, stock's two forms */
    { uint64_t m[2] = {0x8000000000000000ull, 0}; memcpy(mk, m, 16); }
    memcpy(a, x, 16); memcpy(b, y, 16); cmul(a, b, mk, o);
    w[0] = x[0] * y[0] + x[1] * -y[1]; w[1] = x[0] * y[1] + x[1] * y[0]; CHECK(\"cmul\", same(o, w, 16));
    cmul3(a, b, o);
    w[0] = y[0] * x[0] - y[1] * x[1]; w[1] = y[0] * x[1] + y[1] * x[0]; CHECK(\"cmul3\", same(o, w, 16));
    memcpy(a, fx, 16); memcpy(b, fy, 16); cmuls3(a, b, o);
    fw[0] = fy[0] * fx[0] - fy[1] * fx[1]; fw[1] = fy[0] * fx[1] + fy[1] * fx[0]; CHECK(\"cmuls3\", same(o, fw, 8));
    /* bits */
    { uint64_t m[2] = {0x8000000000000000ull, 0x7fffffffffffffffull}; memcpy(mk, m, 16);
      uint64_t xb[2], r[2]; memcpy(xb, x, 16); memcpy(a, x, 16); bits(a, mk, o);
      r[0] = xb[0] ^ m[0]; r[1] = xb[1] ^ m[1]; CHECK(\"xorpd\", same(o, r, 16)); CHECK(\"xorps\", same(o + 16, r, 16));
      r[0] = xb[0] & m[0]; r[1] = xb[1] & m[1]; CHECK(\"andpd\", same(o + 32, r, 16)); CHECK(\"andps\", same(o + 48, r, 16)); }
    /* constants */
    { uint64_t xb[2], r[2]; memcpy(xb, x, 16); memcpy(a, x, 16); consts(a, o);
      r[0] = xb[0] ^ 0x8000000000000000ull; r[1] = xb[1] ^ 0x8000000000000000ull; CHECK(\"negate\", same(o, r, 16));
      r[0] = xb[0]; CHECK(\"conjugate\", same(o + 16, r, 16));
      r[0] = xb[0] & 0x7fffffffffffffffull; r[1] = xb[1] & 0x7fffffffffffffffull; CHECK(\"abs\", same(o + 32, r, 16));
      r[0] = xb[0] ^ 0x8000000080000000ull; r[1] = xb[1]; CHECK(\"negate ps\", same(o + 48, r, 16));
      r[0] = xb[0] ^ 5; r[1] = xb[1]; CHECK(\"v_5_0\", same(o + 64, r, 16)); }
    memcpy(a, x, 16); memcpy(b, y, 16); cmulc(a, b, o);
    w[0] = x[0] * y[0] + x[1] * -y[1]; w[1] = x[0] * y[1] + x[1] * y[0]; CHECK(\"cmulc\", same(o, w, 16));
    /* comparisons */
    memcpy(a, x, 16); memcpy(b, y, 16);
    CHECK(\"eqpd\", eqpd(a, b) == (x[0] == y[0] && x[1] == y[1]));
    CHECK(\"eqlv\", eqlv(a, b) == same(x, y, 16));
    CHECK(\"eqpdk\", eqpdk(a) == (x[0] == 1.0 && x[1] == 2.0));
    { double one2[2] = {1.0, 2.0}; memcpy(a, one2, 16); CHECK(\"eqpdk 1+2i\", eqpdk(a) == 1); memcpy(a, x, 16); }
    memcpy(a, fx, 16); memcpy(b, fy, 16);
    CHECK(\"eqps\", eqps(a, b) == (fx[0] == fy[0] && fx[1] == fy[1] && fx[2] == fy[2] && fx[3] == fy[3]));
    memcpy(b, fx, 16); CHECK(\"eqps self\", eqps(a, b) == (fx[0] == fx[0] && fx[1] == fx[1] && fx[2] == fx[2] && fx[3] == fx[3]));
  }
  { double ds[] = {2.5, 3.5, -2.5, -3.5, 0.49999999999999994, 1e15 + 0.5, -0.0, 7.0};
    float fs[] = {2.5f, 3.5f, -2.5f, 1.5f, 0.5f, -0.5f, 1e9f, 3.0f};
    for (int k = 0; k < 8; k++) {
      CHECK(\"rnd\", rnd(&ds[k], &fs[k]) == llrint(ds[k]) + llrintf(fs[k]) + 2);
      CHECK(\"rndd\", rndd(&ds[k]) == llrint(ds[k]));
    }
    double big = 1e300; CHECK(\"rndd invalid\", rndd(&big) == (long)0x8000000000000000ull); }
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
  ;; 1. natively, against C
  (let* ((asm (be-emit-module (parse-string *module*)))
         (dir (merge-pathnames (format nil "qbe-varith-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
         (s (merge-pathnames "m.s" dir)) (c (merge-pathnames "d.c" dir)) (exe (merge-pathnames "t" dir)))
    (ensure-directories-exist dir)
    (with-open-file (o s :direction :output :if-exists :supersede) (write-string asm o))
    (with-open-file (o c :direction :output :if-exists :supersede) (write-string *driver* o))
    (uiop:run-program (list "cc" "-O1" "-ffp-contract=off" (namestring s) (namestring c) "-o" (namestring exe) "-lm")
                      :output t :error-output t)
    (multiple-value-bind (out err code)
        (uiop:run-program (list (namestring exe)) :output :string :error-output :string
                                                  :ignore-error-status t)
      (declare (ignore err))
      (format t "~&native: ~a" out)
      (unless (zerop code) (setf ok nil)))
    ;; 2. the shapes
    (flet ((want (name what n &optional (test #'=))
             (let ((got (count-of what (if (eq name 'asm-all) asm (fn-body asm name)))))
               (unless (funcall test got n)
                 (format t "~&~a: ~d of ~s, want ~a ~d:~%~a" name got what test n (fn-body asm name))
                 (setf ok nil)))))
      (dolist (m '("addpd" "subpd" "mulpd" "divpd" "addps" "subps" "mulps" "divps" "addsubpd" "addsubps"))
        (want "arith" (format nil "~C~a %" #\Tab m) 1))
      (want "second" "xmm15" 2)              ; subpd: b saved; addpd: swapped, no copy
      (want "cmul" "mulpd" 2)
      (want "cmul3" "movddup" 1)
      (want "cmul3" "addsubpd" 1)
      (want "cmuls3" "movsldup" 1)
      (want "cmuls3" "movshdup" 1)
      (want "eqpd" "cmpeqpd" 1)
      (want "eqpd" "movmskpd" 1)
      (want "eqlv" "pcmpeqd" 1)
      (want "consts" "(%rip), %xmm" 5)       ; each mask read by its op, as stock
      (want "consts" "movupd" 6)             ; the load and the five stores: no mask loads
      (want "cmulc" "xorpd \".Lfp" 1)
      (want "rnd" "cvtsd2si %xmm" 2)            ; the constant loaded into a register first
      (want "rnd" "cvtss2si %xmm" 1)
      (want 'asm-all ".p2align 4" 1 #'>=)))
  ;; 3. the encoder against `as`, and the context mark's report
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (multiple-value-bind (bytes syms fixups) (enc-fn fn)
                   (declare (ignore syms))
                   (if (equalp bytes (as-bytes fn)) (incf pass)
                       (push (fn-name fn) bad))
                   ;; a RIP-relative constant before the predicate byte: the
                   ;; addend skips it (the bytes alone do not show it: the
                   ;; displacement is 0 there, in `as`'s object as in ours)
                   (when (equal (fn-name fn) "rndd")
                     (let ((f (find :ins-context fixups :key (lambda (f) (getf f :kind)))))
                       (unless (and f (eql (first (getf f :addend)) 9)
                                    (equal (mapcar #'first (rest (getf f :addend))) '(:gpr :xmm))
                                    (= (aref bytes (getf f :offset)) #xf2))
                         (format t "~&rndd: context ~s~%" f)
                         (push "rndd context" bad))))
                   (when (equal (fn-name fn) "eqpdk")
                     (let ((f (find :pc32 fixups :key (lambda (f) (getf f :kind)))))
                       (unless (and f (eql (getf f :addend) -5))
                         (format t "~&eqpdk: fixup ~s, want addend -5~%" f)
                         (push "eqpdk addend" bad))))
                   (when (equal (fn-name fn) "ctxv")
                     (let ((f (find :ins-context fixups :key (lambda (f) (getf f :kind)))))
                       (unless (and f (eql (first (getf f :addend)) 7)
                                    (equal (mapcar #'first (rest (getf f :addend))) '(:xmm :xmm))
                                    (equal (mapcar #'second (rest (getf f :addend))) '(:v :v))
                                    (= (aref bytes (getf f :offset)) #x66)
                                    (= (aref bytes (+ 2 (getf f :offset))) #x5e))
                         (format t "~&ctxv: context ~s~%" f)
                         (push "ctxv context" bad))))))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  ;; 4. the printer writes a constant back as it reads; refusals
  (let* ((il "export function $f(l %p) {~%@s~%  %x =v loadv %p~%  %y =v xorpd %x, v_0x8000000000000000_0x1~%  storev %y, %p~%  ret~%}~%")
         (txt (print-fn-to-string (first (module-funcs (parse-string (format nil il)))))))
    (unless (search "v_0x8000000000000000_0x1" txt)
      (format t "~&print: ~a~%" txt) (setf ok nil)))
  (let ((n 0) (cases 0))
    (dolist (text '("export function $f(l %p) {~%@s~%  %x =v copy v_1_2~%  storev %x, %p~%  ret~%}~%"
                    "export function $f(l %p) {~%@s~%  %x =v loadv %p~%  %y =v subpd v_1_2, %x~%  storev %y, %p~%  ret~%}~%"
                    "export function $f(l %p) {~%@s~%  storev v_1_2, %p~%  ret~%}~%"
                    "export function $f(l %p) {~%@s~%  %x =v loadv %p~%  %y =v xorpd %x, v_0x10000000000000000_0~%  storev %y, %p~%  ret~%}~%"
                    "export function $f(l %p) {~%@s~%  %x =v loadv %p~%  %y =v xorpd %x, v_1~%  storev %y, %p~%  ret~%}~%"))
      (incf cases)
      (let ((e (error-of (lambda () (be-emit-module (parse-string (format nil text)))))))
        (if (and e (or (search "class v" e) (search "unsupported" e))) (incf n)
            (progn (format t "~&not refused: ~a~%  ~a~%" (format nil text) e) (setf ok nil)))))
    (format t "~&refused: ~d of ~d~%" n cases))
  (format t "~&varith: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
