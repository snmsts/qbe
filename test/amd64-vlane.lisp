;;;; amd64-vlane.lisp --- SSE lane ops on class v (qbcl #41, step 2)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-vlane.lisp
;;;;
;;;; Not upstream QBE (qbcl decision 244): unpcklpd, unpckhpd, unpcklps,
;;;; shufpd, shufps, movq, zeropd and zerops (src/amd64-vec.lisp), one IL op
;;;; per SSE instruction.  Each function below is the instruction sequence of
;;;; an SBCL x86-64 VOP (float.lisp: make-complex-*, complex-float-value's
;;;; realpart / imagpart, swap-complex-*), checked natively against C bit for
;;;; bit, the text's shape, the encoder against `as` byte for byte, and the
;;;; refusals (a constant operand, a bad selector, a target without class v).
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module* "
# make-complex-double-float: move r real; unpcklpd r imag
export function $mkcd(l %re, l %im, l %out) {
@s
  %r =d loadd %re
  %i =d loadd %im
  %c =v unpcklpd %r, %i
  storev %c, %out
  ret
}
# an integer simd-pack from two words (qbcl decision 276): movq, movq,
# punpcklqdq
export function $mkpk(l %lo, l %hi, l %out) {
@s
  %a =d cast %lo
  %b =d cast %hi
  %c =v punpcklqdq %a, %b
  storev %c, %out
  ret
}
# its real = 0 case: xorpd r r; unpcklpd r imag
export function $mkcd0(l %im, l %out) {
@s
  %i =d loadd %im
  %z =v zeropd
  %c =v unpcklpd %z, %i
  storev %c, %out
  ret
}
# its real = imag case: move r real; unpcklpd r r
export function $mkcdup(l %re, l %out) {
@s
  %r =d loadd %re
  %c =v unpcklpd %r, %r
  storev %c, %out
  ret
}
# the doubles live across a call: reloaded as d (8 bytes) before the op
export function $mkcdcall(l %re, l %im, l %out) {
@s
  %r =d loadd %re
  %i =d loadd %im
  call $clobber()
  %c =v unpcklpd %r, %i
  storev %c, %out
  ret
}
# realpart / imagpart of a complex double: move r x; xorpd zero zero;
# unpcklpd (unpckhpd) r zero.  As d (stored as 8 bytes) and as v (the upper
# lane must be 0)
export function $partd(l %src, l %out) {
@s
  %c =v loadv %src
  %z =v zeropd
  %re =d unpcklpd %c, %z
  %im =d unpckhpd %c, %z
  stored %re, %out
  %o8 =l add %out, 8
  stored %im, %o8
  %rv =v unpcklpd %c, %z
  %iv =v unpckhpd %c, %z
  %o16 =l add %out, 16
  storev %rv, %o16
  %o32 =l add %out, 32
  storev %iv, %o32
  ret
}
# make-complex-single-float: move r real; unpcklps r imag; the low 8 bytes
# kept by movq (complex-single's stack form is 8 bytes, stored with movq)
export function $mkcs(l %re, l %im, l %out) {
@s
  %r =s loads %re
  %i =s loads %im
  %c =v unpcklps %r, %i
  %q =v movq %c
  storev %q, %out
  %qd =d movq %c
  %o16 =l add %out, 16
  stored %qd, %o16
  ret
}
# realpart / imagpart of a complex single: shufps r r #b11111100 / #b11111101
export function $parts(l %src, l %out) {
@s
  %c =v loadv %src
  %re =s shufps %c, 252
  %im =s shufps %c, 253
  stores %re, %out
  %o4 =l add %out, 4
  stores %im, %o4
  ret
}
# swap-complex: shufpd r r #b01 / shufps r r #b11110001; and xorps for a zero
export function $swaps(l %src, l %out) {
@s
  %c =v loadv %src
  %d =v shufpd %c, 1
  storev %d, %out
  %s =v shufps %c, 241
  %o16 =l add %out, 16
  storev %s, %o16
  %z =v zerops
  %o32 =l add %out, 32
  storev %z, %o32
  ret
}
# a double constant operand: loaded into a register first (SBCL's load TN)
export function $mkcdk(l %re, l %out) {
@s
  %r =d loadd %re
  %c =v unpcklpd %r, d_2.5
  storev %c, %out
  %e =v unpcklpd d_-1.5, %r
  %o16 =l add %out, 16
  storev %e, %o16
  # as qbcl's translator builds a constant (pi): its bits cast to d, which
  # gvn folds to an integer constant that must keep all 64 bits
  %pb =l copy 4614256656552045848
  %pi =d cast %pb
  %f =v unpcklpd %pi, %r
  %o32 =l add %out, 32
  storev %f, %o32
  ret
}
# the result in the second operand's register: %b dies here, %a lives on
export function $second(l %pa, l %pb, l %out) {
@s
  %a =v loadv %pa
  %b =v loadv %pb
  %r =v unpckhpd %a, %b
  storev %r, %out
  %o16 =l add %out, 16
  storev %a, %o16
  ret
}
")

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <string.h>
extern void mkpk(uint64_t, uint64_t, void *);
extern void mkcd(void *, void *, void *), mkcd0(void *, void *), mkcdup(void *, void *),
  mkcdcall(void *, void *, void *), partd(void *, void *), mkcs(void *, void *, void *),
  parts(void *, void *), swaps(void *, void *), second(void *, void *, void *), mkcdk(void *, void *);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s\\n\", name); } } while (0)
void clobber(void) {
  __asm__ volatile (\"pcmpeqd %%xmm0, %%xmm0\\n\\t\"
    \"movapd %%xmm0, %%xmm1\\n\\tmovapd %%xmm0, %%xmm2\\n\\tmovapd %%xmm0, %%xmm3\\n\\t\"
    \"movapd %%xmm0, %%xmm4\\n\\tmovapd %%xmm0, %%xmm5\\n\\tmovapd %%xmm0, %%xmm6\\n\\t\"
    \"movapd %%xmm0, %%xmm7\\n\\tmovapd %%xmm0, %%xmm8\\n\\tmovapd %%xmm0, %%xmm9\\n\\t\"
    \"movapd %%xmm0, %%xmm10\\n\\tmovapd %%xmm0, %%xmm11\\n\\tmovapd %%xmm0, %%xmm12\\n\\t\"
    \"movapd %%xmm0, %%xmm13\\n\\tmovapd %%xmm0, %%xmm14\\n\\tmovapd %%xmm0, %%xmm15\"
    ::: \"xmm0\",\"xmm1\",\"xmm2\",\"xmm3\",\"xmm4\",\"xmm5\",\"xmm6\",\"xmm7\",
        \"xmm8\",\"xmm9\",\"xmm10\",\"xmm11\",\"xmm12\",\"xmm13\",\"xmm14\",\"xmm15\");
}
static void fill(unsigned char *p, int n, int seed) { for (int i = 0; i < n; i++) p[i] = (unsigned char)(seed * 131 + i * 7 + 1); }
static int is(const unsigned char *p, const void *q, int n) { return !memcmp(p, q, n); }
static int zero(const unsigned char *p, int n) { for (int i = 0; i < n; i++) if (p[i]) return 0; return 1; }
int main(void) {
  static unsigned char buf[3][256];
  unsigned char *a = buf[0] + 1, *b = buf[1] + 3, *o = buf[2] + 5;
  fill(a, 64, 1); fill(b, 64, 2);
  memset(o, 0xee, 64); mkcd(a, b, o); CHECK(\"mkcd\", is(o, a, 8) && is(o + 8, b, 8));
  { uint64_t lo = 0xdeadbeefcafebabeull, hi = 0x0123456789abcdefull;
    memset(o, 0xee, 64); mkpk(lo, hi, o); CHECK(\"mkpk\", is(o, &lo, 8) && is(o + 8, &hi, 8)); }
  memset(o, 0xee, 64); mkcd0(b, o); CHECK(\"mkcd0\", zero(o, 8) && is(o + 8, b, 8));
  memset(o, 0xee, 64); mkcdup(a, o); CHECK(\"mkcdup\", is(o, a, 8) && is(o + 8, a, 8));
  memset(o, 0xee, 64); mkcdcall(a, b, o); CHECK(\"mkcdcall\", is(o, a, 8) && is(o + 8, b, 8));
  memset(o, 0xee, 64); partd(a, o);
  CHECK(\"partd d\", is(o, a, 8) && is(o + 8, a + 8, 8));
  CHECK(\"partd v\", is(o + 16, a, 8) && zero(o + 24, 8) && is(o + 32, a + 8, 8) && zero(o + 40, 8));
  memset(o, 0xee, 64); mkcs(a, b, o);
  CHECK(\"mkcs\", is(o, a, 4) && is(o + 4, b, 4) && zero(o + 8, 8) && is(o + 16, a, 4) && is(o + 20, b, 4));
  memset(o, 0xee, 64); parts(a, o); CHECK(\"parts\", is(o, a, 4) && is(o + 4, a + 4, 4));
  memset(o, 0xee, 64); swaps(a, o);
  CHECK(\"swaps pd\", is(o, a + 8, 8) && is(o + 8, a, 8));
  CHECK(\"swaps ps\", is(o + 16, a + 4, 4) && is(o + 20, a, 4) && is(o + 24, a + 12, 4) && is(o + 28, a + 12, 4));
  CHECK(\"zerops\", zero(o + 32, 16));
  { double k = 2.5, m = -1.5; memset(o, 0xee, 64); mkcdk(a, o);
    double pi = 3.141592653589793;
    CHECK(\"mkcdk\", is(o, a, 8) && is(o + 8, &k, 8) && is(o + 16, &m, 8) && is(o + 24, a, 8));
    CHECK(\"mkcdk pi\", is(o + 32, &pi, 8) && is(o + 40, a, 8)); }
  memset(o, 0xee, 64); second(a, b, o); CHECK(\"second\", is(o, a + 8, 8) && is(o + 8, b + 8, 8) && is(o + 16, a, 16));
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
         (dir (merge-pathnames (format nil "qbe-vlane-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    ;; 2. the shapes: stock's instructions, the two-address copy as movapd
    (flet ((want (name what n &optional (test #'=))
             (let ((got (count-of what (fn-body asm name))))
               (unless (funcall test got n)
                 (format t "~&~a: ~d of ~s, want ~a ~d:~%~a" name got what test n (fn-body asm name))
                 (setf ok nil)))))
      (want "mkcd" "unpcklpd" 1)
      (want "mkpk" "punpcklqdq" 1)
      (want "mkpk" "movq" 2)
      (want "mkcd0" "xorpd" 1)
      (want "mkcdup" "unpcklpd" 1)
      (want "partd" "unpckhpd" 2)
      (want "partd" "movapd" 3 #'>=)         ; the two-address copies are movapd
      (want "partd" "movsd %xmm0, %xmm" 0)
      (want "mkcs" "unpcklps" 1)
      (want "mkcs" "movq" 2)
      (want "mkcs" "movapd" 0)               ; movq writes the whole register
      (want "parts" "shufps $252" 1)
      (want "parts" "shufps $253" 1)
      (want "swaps" "shufpd $1" 1)
      (want "swaps" "xorps" 1)
      (want "second" "xmm15" 2)
      (want "mkcdk" "movsd \".Lfp" 3)))      ; each constant loaded, then unpacked            ; %b saved before %a is copied in
  ;; 3. the encoder against `as`
  (let ((pass 0) (bad '()))
    (dolist (fn (module-funcs (parse-string *module*)))
      (handler-case
          (progn (be-backend-pipeline fn)
                 (if (equalp (nth-value 0 (enc-fn fn)) (as-bytes fn)) (incf pass)
                     (push (fn-name fn) bad)))
        (error (e) (push (format nil "~a: ~a" (fn-name fn) e) bad))))
    (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
    (when bad (setf ok nil)))
  ;; 4. refusals
  (let ((n 0) (cases 0))
    (flet ((refused (text what thunk)
             (incf cases)
             (let ((e (error-of thunk)))
               (if (and e (search what e)) (incf n)
                   (progn (format t "~&not refused (~a): ~a~%  ~a~%" what text e) (setf ok nil))))))
      (dolist (text '("export function $f(l %p) {~%@s~%  %a =v loadv %p~%  %r =v unpcklpd v_1_2, %a~%  storev %r, %p~%  ret~%}~%"
                      "export function $f(l %p) {~%@s~%  %a =v loadv %p~%  %r =v shufpd %a, 4~%  storev %r, %p~%  ret~%}~%"
                      "export function $f(l %p, w %k) {~%@s~%  %a =v loadv %p~%  %r =v shufps %a, %k~%  storev %r, %p~%  ret~%}~%"
                      "export function $f(l %p) {~%@s~%  %a =v loadv %p~%  %r =v movq %p~%  storev %r, %p~%  ret~%}~%"))
        (refused text "unsupported" (lambda () (be-emit-module (parse-string (format nil text))))))
      (let ((il "export function $f(l %p) {~%@s~%  %z =v zeropd~%  storev %z, %p~%  ret~%}~%"))
        (refused "arm64" "class v" (lambda () (a64-be-emit-module (parse-string (format nil il)) *arm64-elf-target*)))
        (refused "rv64" "class v" (lambda () (rv64-emit-module (parse-string (format nil il)) *rv64-target*)))))
    (format t "~&refused: ~d of ~d~%" n cases))
  (format t "~&vlane: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
