;;;; amd64-vclass.lisp --- class v, a whole 128-bit vector register (qbcl #41)
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-vclass.lisp
;;;;
;;;; Not upstream QBE (qbcl decisions 241-243): class `v` holds an XMM
;;;; register whole, for SBCL's complex floats and SIMD packs.  Step 1: loadv,
;;;; storev, copy, phi, spill (16-byte slots), and the load forwarding and slot
;;;; promotion that must not cut a 16-byte value into words.  Checked natively
;;;; against C (memcpy of 16 bytes), the encoder against `as` byte for byte,
;;;; and refused on every target without such registers and as a parameter,
;;;; argument, result or constant.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defun spill-fn ()
  "vspill: 20 vectors live across a call (every XMM is caller-saved in SysV),
stored back in reverse order, with a double and words in between so 16-byte
slots are packed among 4- and 8-byte ones."
  (with-output-to-string (s)
    (format s "export function $vspill(l %p, l %q) {~%@s~%")
    (dotimes (k 20)
      (format s "  %a~d =l add %p, ~d~%  %v~d =v loadv %a~d~%" k (* 16 k) k k))
    (format s "  %d =d loadd %q~%  %w =w loadw %q~%  %pq =l add %q, 8~%  %w2 =w loadw %pq~%")
    (format s "  call $clobber()~%")
    (dotimes (k 20)
      (format s "  %b~d =l add %q, ~d~%  storev %v~d, %b~d~%" k (+ 16 (* 16 k)) (- 19 k) k))
    (format s "  %e =l add %q, 336~%  stored %d, %e~%  %f =l add %q, 344~%  storew %w, %f~%")
    (format s "  %g =l add %q, 348~%  storew %w2, %g~%  ret~%}~%")))

(defparameter *module*
  (concatenate 'string "
export function $vcopy(l %dst, l %src) {
@s
  %v =v loadv %src
  %u =v copy %v
  storev %u, %dst
  ret
}
# swaps the two vectors %n - 1 times through phis: a parallel move of class v
export function $vswap(l %a, l %b, w %n) {
@s
  %x0 =v loadv %a
  %y0 =v loadv %b
@loop
  %x =v phi @s %x0, @loop %y
  %y =v phi @s %y0, @loop %x
  %i =w phi @s %n, @loop %i1
  %i1 =w sub %i, 1
  jnz %i1, @loop, @end
@end
  storev %x, %a
  storev %y, %b
  ret
}
# a 16-byte stack slot, stored whole and read back by halves: load forwarding
# must load the halves, not forward a piece of the vector
export function $vhalves(l %src, l %out) {
@s
  %s =l alloc16 16
  %v =v loadv %src
  storev %v, %s
  %sh =l add %s, 8
  %lo =d loadd %s
  %hi =l loadl %sh
  stored %lo, %out
  %o8 =l add %out, 8
  storel %hi, %o8
  ret
}
# the other way: two doubles stored, the slot read back whole
export function $vjoin(l %src, l %out) {
@s
  %s =l alloc16 16
  %lo =d loadd %src
  %s8 =l add %src, 8
  %hi =d loadd %s8
  stored %lo, %s
  %sh =l add %s, 8
  stored %hi, %sh
  %v =v loadv %s
  storev %v, %out
  ret
}
# a slot only ever stored and loaded whole as v: promoted to a temp (mem.lisp)
export function $vpromote(l %src, l %out, w %c) {
@s
  %s =l alloc16 16
  %v =v loadv %src
  storev %v, %s
  jnz %c, @t, @f
@t
  %o16 =l add %src, 16
  %u =v loadv %o16
  storev %u, %s
  jmp @f
@f
  %r =v loadv %s
  storev %r, %out
  ret
}
" (spill-fn)))

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
#include <string.h>
extern void vcopy(void *, void *), vswap(void *, void *, int), vhalves(void *, void *),
  vjoin(void *, void *), vpromote(void *, void *, int), vspill(void *, void *);
static long checks, fails;
#define CHECK(name, ok) do { checks++; if (!(ok)) { if (fails++ < 10) printf(\"FAIL %s\\n\", name); } } while (0)
void clobber(void) {
  /* overwrite every XMM register, as any C function may */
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
int main(void) {
  /* unaligned on purpose: the code reads and writes with movupd */
  static unsigned char buf[2][512];
  unsigned char *a = buf[0] + 1, *b = buf[1] + 3, x[16], y[16];
  fill(a, 16, 1); memset(b, 0, 16); vcopy(b, a); CHECK(\"vcopy\", !memcmp(a, b, 16));
  for (int n = 1; n <= 5; n++) {
    fill(a, 16, 2); fill(b, 16, 3); memcpy(x, a, 16); memcpy(y, b, 16);
    vswap(a, b, n);
    CHECK(\"vswap\", (n - 1) & 1 ? !memcmp(a, y, 16) && !memcmp(b, x, 16) : !memcmp(a, x, 16) && !memcmp(b, y, 16));
  }
  fill(a, 16, 4); memset(b, 0, 16); vhalves(a, b); CHECK(\"vhalves\", !memcmp(a, b, 16));
  fill(a, 16, 5); memset(b, 0, 16); vjoin(a, b); CHECK(\"vjoin\", !memcmp(a, b, 16));
  fill(a, 32, 6); memset(b, 0, 16); vpromote(a, b, 0); CHECK(\"vpromote 0\", !memcmp(a, b, 16));
  memset(b, 0, 16); vpromote(a, b, 1); CHECK(\"vpromote 1\", !memcmp(a + 16, b, 16));
  fill(a, 320, 7); fill(b, 400, 8);
  { unsigned char want[400]; memcpy(want, b, 400);
    for (int k = 0; k < 20; k++) memcpy(want + 16 + 16 * k, a + 16 * (19 - k), 16);
    memcpy(want + 336, b, 8); memcpy(want + 344, b, 4); memcpy(want + 348, b + 8, 4);
    vspill(a, b); CHECK(\"vspill\", !memcmp(want, b, 400)); }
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
         (dir (merge-pathnames (format nil "qbe-vclass-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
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
    ;; 2. the shapes: SBCL's moves (movapd between registers, movupd to and
    ;; from memory); vspill really spills 16-byte values; vhalves loads the
    ;; halves from the slot, vpromote keeps no slot
    (flet ((want (name what n &optional (test #'=))
             (let ((got (count-of what (fn-body asm name))))
               (unless (funcall test got n)
                 (format t "~&~a: ~d of ~s, want ~a ~d:~%~a" name got what test n (fn-body asm name))
                 (setf ok nil)))))
      (want "vcopy" "movupd" 2)
      (want "vswap" "movapd" 1 #'>=)
      (want "vspill" "movupd" 60 #'>=)       ; 20 loads, 20 stores, and the spills
      (want "vhalves" "movsd" 2 #'>=)        ; the low half read back, then stored
      (want "vpromote" "(%rbp)" 0)))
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
  ;; 4. refusals: every target without 128-bit vector registers, and class v
  ;; where no ABI says how to pass it, and a constant of class v
  (let ((il "export function $f(l %p) {~%@s~%  %v =v loadv %p~%  storev %v, %p~%  ret~%}~%")
        (n 0))
    (dolist (tg (list (cons "arm64" (lambda (m) (a64-be-emit-module m *arm64-elf-target*)))
                      (cons "rv64" (lambda (m) (rv64-emit-module m *rv64-target*)))))
      (let ((e (error-of (lambda () (funcall (cdr tg) (parse-string (format nil il)))))))
        (if (and e (search "class v" e)) (incf n)
            (progn (format t "~&~a: not refused as class v: ~a~%" (car tg) e) (setf ok nil)))))
    (dolist (text '("export function $f(v %x) {~%@s~%  ret~%}~%"
                    "export function v $f(l %p) {~%@s~%  %v =v loadv %p~%  ret %v~%}~%"
                    "export function $f(l %p) {~%@s~%  %v =v loadv %p~%  call $g(v %v)~%  ret~%}~%"
                    "export function $f(l %p) {~%@s~%  %v =v call $g()~%  ret~%}~%"
                    "export function $f(l %p) {~%@s~%  %v =v copy 0~%  storev %v, %p~%  ret~%}~%"))
      (let ((e (error-of (lambda () (be-emit-module (parse-string (format nil text)))))))
        (if (and e (search "class v" e)) (incf n)
            (progn (format t "~&not refused as class v: ~a~%  ~a~%" (format nil text) e) (setf ok nil)))))
    (format t "~&refused: ~d of 7~%" n))
  (format t "~&vclass: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
