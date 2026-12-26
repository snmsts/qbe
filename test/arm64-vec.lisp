;;;; arm64-vec.lisp --- class v and its ops on arm64 (qbcl #41, P7; src/arm64-vec.lisp)
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-vec.lisp
;;;;
;;;; Not upstream QBE.  The IL and the C of test/amd64-vclass.lisp and
;;;; test/amd64-vlane.lisp, whose results are the instructions' and not the
;;;; machine's, and here one function for each op, against C run under
;;;; qemu-aarch64 (skipped without the cross toolchain); the encoder against
;;;; `as`, also for arm64_sbcl.  The target for C is arm64 ELF with every fp
;;;; register the caller's: the C ABI preserves only the low half of v8-v15.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defun forms-of (file names)
  "The values of the DEFPARAMETERs NAMES of the test FILE, its DEFUNs evaluated."
  (with-open-file (s (merge-pathnames file *load-pathname*))
    (let ((*package* *package*) (got '()))
      (loop for f = (read s nil s) until (or (eq f s) (= (length got) (length names)))
            do (when (consp f)
                 (case (first f)
                   (defun (eval f))
                   (defparameter (when (member (second f) names) (push (cons (second f) (eval (third f))) got))))))
      (mapcar (lambda (n) (cdr (assoc n got))) names))))

(defparameter *vec-target*
  (let* ((tg (copy-target *arm64-elf-target*))
         (fp-saved (loop for r in (coerce (target-rclob tg) 'list) when (>= r +a64-v0+) collect r)))
    (setf (target-rclob tg) (remove-if (lambda (r) (member r fp-saved)) (target-rclob tg))
          (target-rsave tg) (concatenate 'vector (remove -1 (target-rsave tg)) fp-saved
                                         (if (find -1 (target-rsave tg)) #(-1) #()))
          (target-rsave-mask tg) (reduce (lambda (m r) (logior m (ash 1 r))) fp-saved :initial-value (target-rsave-mask tg))
          (target-nrsave tg) (vector (aref (target-nrsave tg) 0) (+ (aref (target-nrsave tg) 1) (length fp-saved)))
          (target-vec128 tg) t)
    tg))

;;; ---------------------------------------------------------------- one op each
(defparameter *bin* '("unpcklpd" "unpckhpd" "unpcklps" "punpcklqdq" "addpd" "subpd" "mulpd" "divpd" "addps"
                      "subps" "mulps" "divps" "xorpd" "xorps" "andpd" "andps" "cmpeqpd" "cmpeqps" "pcmpeqd"))
(defparameter *un* '("movq" "movddup" "movsldup" "movshdup"))
(defparameter *pd* '(0 1 2 3))
(defparameter *ps* '(0 27 78 177 225 241 252 253 255))
(defparameter *ops-module*
  (with-output-to-string (s)
    (dolist (o *bin*)
      (format s "export function $t_~a(l %a, l %b, l %o) {~%@s~%  %x =v loadv %a~%  %y =v loadv %b~%  %r =v ~a %x, %y~%  storev %r, %o~%  ret~%}~%" o o))
    (dolist (o *un*)
      (format s "export function $t_~a(l %a, l %b, l %o) {~%@s~%  %x =v loadv %a~%  %r =v ~a %x~%  storev %r, %o~%  ret~%}~%" o o))
    (loop for (o . ks) in (list (cons "shufpd" *pd*) (cons "shufps" *ps*))
          do (dolist (k ks)
               (format s "export function $t_~a_~d(l %a, l %b, l %o) {~%@s~%  %x =v loadv %a~%  %r =v ~a %x, ~d~%  storev %r, %o~%  ret~%}~%" o k o k)))
    (write-string "
export function $t_zero(l %a, l %b, l %o) {
@s
  %x =v zeropd
  storev %x, %o
  %y =v zerops
  %p =l add %o, 16
  storev %y, %p
  ret
}
# constants of class v in the ops that take one
export function $t_const(l %a, l %b, l %o) {
@s
  %x =v loadv %a
  %r =v xorpd %x, v_9223372036854775808_0
  storev %r, %o
  %q =v andps %x, v_81985529216486895_18364758544493064720
  %p =l add %o, 16
  storev %q, %p
  ret
}
export function w $t_mpd(l %a) {
@s
  %x =v loadv %a
  %r =w movmskpd %x
  ret %r
}
export function w $t_mps(l %a) {
@s
  %x =v loadv %a
  %r =w movmskps %x
  ret %r
}
export function l $t_rd(d %a) {
@s
  %r =l cvtsd2si %a
  ret %r
}
export function l $t_rs(s %a) {
@s
  %r =l cvtss2si %a
  ret %r
}
export function d $t_qd(d %a) {
@s
  %r =d sqrtsd %a
  ret %r
}
export function s $t_qs(s %a) {
@s
  %r =s sqrtss %a
  ret %r
}
# far and unaligned addresses
export function $t_far(l %a, l %b, l %o) {
@s
  %f =l add %a, 65520
  %x =v loadv %f
  %g =l add %a, 65536
  %y =v loadv %g
  %h =l add %a, 9
  %z =v loadv %h
  storev %x, %o
  %p =l add %o, 16
  storev %y, %p
  %q =l add %o, 33
  storev %z, %q
  ret
}
" s)))

(defparameter *ops-driver*
  (with-output-to-string (s)
    (format s "#include <stdio.h>~%#include <stdint.h>~%#include <string.h>~%#include <math.h>~%")
    (format s "extern void ~{t_~a(void *, void *, void *)~^, ~};~%"
            (append *bin* *un* (loop for k in *pd* collect (format nil "shufpd_~d" k))
                    (loop for k in *ps* collect (format nil "shufps_~d" k)) '("zero" "const" "far")))
    (format s "extern int t_mpd(void *), t_mps(void *); extern long t_rd(double), t_rs(float); extern double t_qd(double); extern float t_qs(float);
typedef union { double d[2]; float f[4]; uint64_t l[2]; uint32_t w[4]; unsigned char c[16]; } V;
static long checks, fails;
static void check(const char *n, void *p, void *q, int len) { checks++; if (memcmp(p, q, len)) { if (fails++ < 10) printf(\"FAIL %s\\n\", n); } }
#define T(op, body) { V w, r; memset(&w, 0, 16); memset(&r, 0xee, 16); body; t_##op(&x, &y, &r); check(#op, &r, &w, 16); }
#define PD(op, e) T(op, for (int k = 0; k < 2; k++) { e; })
#define PS(op, e) T(op, for (int k = 0; k < 4; k++) { e; })
static unsigned char big[65600];
int main(void) {
  V vs[7] = {{.d = {1.5, -2.25}}, {.d = {3.0, 1.0}}, {.d = {-0.0, 1e300}}, {.f = {1.5f, -2.5f, 3.0f, -0.0f}},
             {.f = {1.5f, 2.5f, -3.0f, 0.0f}}, {.l = {0xdeadbeefcafebabeull, 0x0123456789abcdefull}}, {.d = {INFINITY, 2.0}}};
  for (int i = 0; i < 7; i++) for (int j = 0; j < 7; j++) {
    V x = vs[i], y = vs[j];
    T(unpcklpd, w.l[0] = x.l[0]; w.l[1] = y.l[0]) T(unpckhpd, w.l[0] = x.l[1]; w.l[1] = y.l[1])
    T(punpcklqdq, w.l[0] = x.l[0]; w.l[1] = y.l[0])
    T(unpcklps, w.w[0] = x.w[0]; w.w[1] = y.w[0]; w.w[2] = x.w[1]; w.w[3] = y.w[1])
    if (i < 3 && j < 3) { PD(addpd, w.d[k] = x.d[k] + y.d[k]) PD(subpd, w.d[k] = x.d[k] - y.d[k]) PD(mulpd, w.d[k] = x.d[k] * y.d[k]) PD(divpd, w.d[k] = x.d[k] / y.d[k]) }
    if (i > 2 && i < 5 && j == 3) { PS(addps, w.f[k] = x.f[k] + y.f[k]) PS(subps, w.f[k] = x.f[k] - y.f[k]) PS(mulps, w.f[k] = x.f[k] * y.f[k]) }
    if (i == 3 && j == 3) { y.f[3] = 2.0f; PS(divps, w.f[k] = x.f[k] / y.f[k]) y = vs[j]; }
    PD(xorpd, w.l[k] = x.l[k] ^ y.l[k]) PD(xorps, w.l[k] = x.l[k] ^ y.l[k]) PD(andpd, w.l[k] = x.l[k] & y.l[k]) PD(andps, w.l[k] = x.l[k] & y.l[k])
    PD(cmpeqpd, w.l[k] = x.d[k] == y.d[k] ? ~~0ull : 0) PS(cmpeqps, w.w[k] = x.f[k] == y.f[k] ? ~~0u : 0) PS(pcmpeqd, w.w[k] = x.w[k] == y.w[k] ? ~~0u : 0)
    T(movq, w.l[0] = x.l[0]) T(movddup, w.l[0] = w.l[1] = x.l[0])
    PS(movsldup, w.w[k] = x.w[k & 2]) PS(movshdup, w.w[k] = x.w[k | 1])
")
    (dolist (k *pd*) (format s "    PD(shufpd_~d, w.l[k] = x.l[(~d >> k) & 1])~%" k k))
    (dolist (k *ps*) (format s "    PS(shufps_~d, w.w[k] = x.w[(~d >> (2 * k)) & 3])~%" k k))
    (format s "    { V r[2], w[2]; memset(w, 0, 32); memset(r, 0xee, 32); t_zero(&x, &y, r); check(\"zero\", r, w, 32);
      w[0] = w[1] = x; w[0].l[0] ^= 1ull << 63; w[1].l[0] &= 81985529216486895ull; w[1].l[1] &= 18364758544493064720ull;
      t_const(&x, &y, r); check(\"const\", r, w, 32); }
    { int a = t_mpd(&x), b = x.l[0] >> 63 | x.l[1] >> 63 << 1; check(\"mpd\", &a, &b, 4);
      a = t_mps(&x); b = x.w[0] >> 31 | x.w[1] >> 31 << 1 | x.w[2] >> 31 << 2 | x.w[3] >> 31 << 3; check(\"mps\", &a, &b, 4); }
  }
  double ds[] = {0.5, 1.5, 2.5, -0.5, -1.5, -2.5, 2.4999, 1e15, 7.0};
  for (int i = 0; i < 9; i++) { long a = t_rd(ds[i]), b = lrint(ds[i]); check(\"rd\", &a, &b, 8); a = t_rs(ds[i]); b = lrintf(ds[i]); check(\"rs\", &a, &b, 8);
    double p = t_qd(fabs(ds[i])), q = sqrt(fabs(ds[i])); check(\"qd\", &p, &q, 8); float e = t_qs(fabs(ds[i])), f = sqrtf(fabs(ds[i])); check(\"qs\", &e, &f, 4); }
  for (int i = 0; i < 65600; i++) big[i] = i * 7 + (i >> 8);
  { unsigned char r[64]; t_far(big, 0, r); check(\"far\", r, big + 65520, 32); check(\"near\", r + 33, big + 9, 16); }
  printf(\"%ld checks, %ld failed\\n\", checks, fails);
  return fails != 0;
}
")))

;;; ------------------------------------------------------------------ running
(defparameter *cc* "aarch64-linux-gnu-gcc")
(defun have (prog) (zerop (nth-value 2 (uiop:run-program (list "sh" "-c" (format nil "command -v ~a" prog)) :ignore-error-status t))))
(defun put (path text)
  (with-open-file (o path :direction :output :if-exists :supersede) (write-string text o)))
(defun octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v)))
(defun arm64-driver (text)
  "The C of an amd64 test with its clobber of the fp registers arm64's."
  (let* ((a (search "  __asm__" text)) (z (search ");" text :start2 a)))
    (concatenate 'string (subseq text 0 a)
                 (format nil "  __asm__ volatile (\"~{movi v~d.16b, #255\\n\\t~}\" ::: ~:*~{\"v~d\"~^, ~}" (loop for k below 32 collect k))
                 (subseq text z))))

(let ((ok t) (dir (merge-pathnames (format nil "qbe-a64vec-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory))))
  (ensure-directories-exist dir)
  (labels ((file (n) (namestring (merge-pathnames n dir)))
           (native (name module driver)
             (let ((*target* *vec-target*))
               (put (file "m.s") (a64-be-emit-module (parse-string module) *vec-target*)))
             (put (file "d.c") driver)
             (uiop:run-program (list *cc* "-O1" "-ffp-contract=off" "-static" (file "m.s") (file "d.c") "-lm" "-o" (file "t")) :output t :error-output t)
             (multiple-value-bind (out err code)
                 (uiop:run-program (list "qemu-aarch64" (file "t")) :output :string :error-output :string :ignore-error-status t)
               (format t "~&~a, native: ~a~a" name out err)
               (unless (zerop code) (setf ok nil))))
           (encoder (name module target)
             ;; the text and the code from a function each: writing the text
             ;; turns branches around
             (let ((pass 0) (bad '()) (*target* target))
               (loop for fn in (module-funcs (parse-string module))
                     for again in (module-funcs (parse-string module)) do
                 (handler-case
                     (progn
                       (a64-backend-pipeline fn)
                       (a64-backend-pipeline again)
                       (put (file "f.s") (with-output-to-string (s) (a64-be-emit-fn fn s)))
                       (uiop:run-program (list "aarch64-linux-gnu-as" (file "f.s") "-o" (file "f.o")) :error-output t)
                       (uiop:run-program (list "aarch64-linux-gnu-objcopy" "--only-section=.text" "-O" "binary" (file "f.o") (file "f.bin")))
                       (let* ((mine (aenc-fn again)) (as (octets (file "f.bin"))))
                         (if (and (>= (length as) (length mine)) (equalp mine (subseq as 0 (length mine)))
                                  (every #'zerop (subseq as (length mine))))
                             (incf pass) (push (fn-name fn) bad))))
                   (error (c) (push (format nil "~a: ~a" (fn-name fn) c) bad))))
               (format t "~&~a, encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" name pass bad)
               (when bad (setf ok nil)))))
    (if (not (and (have *cc*) (have "qemu-aarch64")))
        (format t "~&skipped (no ~a or qemu-aarch64)~%" *cc*)
        (let ((class (forms-of "amd64-vclass.lisp" '(*module* *driver*)))
              (lane (forms-of "amd64-vlane.lisp" '(*module* *driver*))))
          (native "class v" (first class) (arm64-driver (second class)))
          (native "lanes" (first lane) (arm64-driver (second lane)))
          (native "ops" *ops-module* *ops-driver*)
          (encoder "class v" (first class) *vec-target*)
          (encoder "lanes" (first lane) *vec-target*)
          (encoder "ops" *ops-module* *vec-target*))))
  (format t "~&arm64 vec: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
