;;;; arm64-ops.lisp --- the arm64 code of the declared target ops (qbcl #41, P7)
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-ops.lisp
;;;;
;;;; Not upstream QBE.  src/arm64-ops.lisp: umulh, smulh, msb, ctz, bswap, rotr,
;;;; shrd, popcnt on arm64 (ELF).  Compiled with the cross toolchain
;;;; (aarch64-linux-gnu-gcc), run under qemu-aarch64 against C's own answers,
;;;; and the encoder against `as`.  Without the toolchain only the text is made
;;;; and the refusals are checked.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *module*
  (with-output-to-string (s)
    (loop for (name params class . body) in
          '(("umulh_l" "l %a, l %b" "l" "%r =l umulh %a, %b")
            ("smulh_l" "l %a, l %b" "l" "%r =l smulh %a, %b")
            ("umulh_w" "w %a, w %b" "w" "%r =w umulh %a, %b")
            ("smulh_w" "w %a, w %b" "w" "%r =w smulh %a, %b")
            ("umulh_k" "l %a" "l" "%r =l umulh %a, 1000000007")
            ("msb" "l %a" "l" "%r =l msb %a")
            ("ctz" "l %a" "l" "%r =l ctz %a")
            ("bswap" "l %a" "l" "%r =l bswap %a")
            ("bswapk" "" "l" "%r =l bswap 81985529216486895")
            ("rotr9" "l %a" "l" "%r =l rotr %a, 9")
            ("rotr64" "l %a" "l" "%r =l rotr %a, 64")
            ("rotrv" "l %a, l %b" "l" "%r =l rotr %a, %b")
            ("shrd7" "l %a, l %b" "l" "%r =l shrd (%a, %b, 7)")
            ("shrd63" "l %a, l %b" "l" "%r =l shrd (%a, %b, 63)")
            ("shrdhi" "l %a, l %b" "l" "%t =l shrd (%a, %b, 13)" "%r =l xor %t, %a")
            ("shrdk" "l %a" "l" "%r =l shrd (%a, 81985529216486895, 20)")
            ("shrdkl" "l %a" "l" "%r =l shrd (81985529216486895, %a, 20)")
            ("popc" "l %a" "l" "%r =l popcnt %a")
            ("popc2" "l %a" "l" "%t =l popcnt %a" "%r =l add %t, %a"))
          do (format s "export function ~a $~a(~a) {~%@s~%~{  ~a~%~}  ret %r~%}~%" class name params body))))

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
typedef uint64_t u; typedef int64_t l; typedef unsigned __int128 uu; typedef __int128 ll;
extern u umulh_l(u,u), smulh_l(u,u), umulh_k(u), msb(u), ctz(u), bswap(u), bswapk(void), rotr9(u), rotr64(u), rotrv(u,u),
  shrd7(u,u), shrd63(u,u), shrdhi(u,u), shrdk(u), shrdkl(u), popc(u), popc2(u);
extern uint32_t umulh_w(uint32_t,uint32_t), smulh_w(uint32_t,uint32_t);
static long checks, fails;
#define CHECK(name, got, want) do { checks++; if ((got) != (want)) { if (fails++ < 10) printf(\"FAIL %s %lx %lx\\n\", name, (u)(got), (u)(want)); } } while (0)
static u sr(u lo, u hi, int n) { return (lo >> n) | (hi << (64 - n)); }
static u ror(u x, int n) { n &= 63; return n ? (x >> n) | (x << (64 - n)) : x; }
int main(void) {
  u K = 81985529216486895ull;
  u vs[] = {0, 1, 0x8000000000000000ull, 0xffffffffffffffffull, 0xdeadbeefcafebabeull, 0x0123456789abcdefull, 0x100000000ull, 0xffffffffull};
  for (int i = 0; i < 8; i++) {
    u a = vs[i];
    for (int j = 0; j < 8; j++) {
      u b = vs[j];
      CHECK(\"umulh_l\", umulh_l(a, b), (u)(((uu)a * b) >> 64));
      CHECK(\"smulh_l\", smulh_l(a, b), (u)(((ll)(l)a * (l)b) >> 64));
      CHECK(\"umulh_w\", umulh_w(a, b), (uint32_t)(((u)(uint32_t)a * (uint32_t)b) >> 32));
      CHECK(\"smulh_w\", smulh_w(a, b), (uint32_t)(((l)(int32_t)a * (int32_t)b) >> 32));
      CHECK(\"shrd7\", shrd7(a, b), sr(a, b, 7));
      CHECK(\"shrd63\", shrd63(a, b), sr(a, b, 63));
      CHECK(\"shrdhi\", shrdhi(a, b), sr(a, b, 13) ^ a);
    }
    for (int n = 0; n < 130; n += 13) CHECK(\"rotrv\", rotrv(a, n), ror(a, n));
    CHECK(\"umulh_k\", umulh_k(a), (u)(((uu)a * 1000000007) >> 64));
    if (a) CHECK(\"msb\", msb(a), (u)(63 - __builtin_clzll(a)));
    CHECK(\"ctz\", ctz(a), a ? (u)__builtin_ctzll(a) : 64);
    CHECK(\"bswap\", bswap(a), __builtin_bswap64(a));
    CHECK(\"rotr9\", rotr9(a), ror(a, 9));
    CHECK(\"rotr64\", rotr64(a), a);
    CHECK(\"shrdk\", shrdk(a), sr(a, K, 20));
    CHECK(\"shrdkl\", shrdkl(a), sr(K, a, 20));
    CHECK(\"popc\", popc(a), (u)__builtin_popcountll(a));
    CHECK(\"popc2\", popc2(a), (u)__builtin_popcountll(a) + a);
  }
  CHECK(\"bswapk\", bswapk(), __builtin_bswap64(K));
  printf(\"%ld checks, %ld failed\\n\", checks, fails);
  return fails != 0;
}
")

(defparameter *cc* "aarch64-linux-gnu-gcc")
(defun have (prog) (zerop (nth-value 2 (uiop:run-program (list "sh" "-c" (format nil "command -v ~a" prog)) :ignore-error-status t))))

(defun put (path text)
  (with-open-file (o path :direction :output :if-exists :supersede) (write-string text o)))
(defun read-octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v)))

(defun error-of (thunk) (handler-case (progn (funcall thunk) nil) (error (c) (princ-to-string c))))

(let* ((ok t) (*target* *arm64-elf-target*)
       (asm (a64-be-emit-module (parse-string *module*) *arm64-elf-target*))
       (dir (merge-pathnames (format nil "qbe-a64ops-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory))))
  (flet ((file (n) (namestring (merge-pathnames n dir))))
    (ensure-directories-exist dir)
    (if (not (and (have *cc*) (have "qemu-aarch64")))
        (format t "~&native: skipped (no ~a or qemu-aarch64)~%" *cc*)
        (progn
          (put (file "m.s") asm) (put (file "d.c") *driver*)
          (uiop:run-program (list *cc* "-O1" "-static" (file "m.s") (file "d.c") "-o" (file "t")) :output t :error-output t)
          (multiple-value-bind (out err code)
              (uiop:run-program (list "qemu-aarch64" (file "t")) :output :string :error-output :string :ignore-error-status t)
            (format t "~&native: ~a~a" out err)
            (unless (zerop code) (setf ok nil)))
          ;; the encoder, function by function, against as
          (let ((pass 0) (bad '()))
            (dolist (fn (module-funcs (parse-string *module*)))
              (handler-case
                  (progn
                    (a64-backend-pipeline fn)
                    (put (file "f.s") (with-output-to-string (s) (a64-be-emit-fn fn s)))
                    (uiop:run-program (list "aarch64-linux-gnu-as" (file "f.s") "-o" (file "f.o")) :error-output t)
                    (uiop:run-program (list "aarch64-linux-gnu-objcopy" "--only-section=.text" "-O" "binary" (file "f.o") (file "f.bin")))
                    ;; .balign 16 pads a function's end in the object only
                    (let* ((mine (aenc-fn fn)) (as (read-octets (file "f.bin"))))
                      (if (and (>= (length as) (length mine)) (equalp mine (subseq as 0 (length mine)))
                               (every #'zerop (subseq as (length mine))))
                          (incf pass) (push (fn-name fn) bad))))
                (error (c) (push (format nil "~a: ~a" (fn-name fn) c) bad))))
            (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
            (when bad (setf ok nil))))))
  ;; an op with amd64 code only is refused by name
  (let ((e (error-of (lambda () (a64-be-emit-module
                                 (parse-string "export function l $f(l %a) {
@s
  %r =l udiv2 (0, %a, 7)
  ret %r
}") *arm64-elf-target*)))))
    (unless (and e (search "`udiv2` is not available on target arm64" e))
      (format t "~&udiv2 on arm64: ~a~%" e) (setf ok nil)))
  (format t "~&arm64 ops: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
