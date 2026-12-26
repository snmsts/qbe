;;;; arm64-banks.lisp --- objects and words in registers and slots of their own (qbcl #41, P7)
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-banks.lisp
;;;;
;;;; Not upstream QBE.  A target with BANKS (target.lisp) keeps class `o` through
;;;; register allocation: objects only in BOXED registers and object slots, an
;;;; address into an object only where the object is in a register.  The target
;;;; here is arm64 ELF with such banks and the C ABI, so C can call the code:
;;;; run under qemu-aarch64 (skipped without the cross toolchain), the encoder
;;;; against `as`, the places read off the allocated code, and the refusals.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defun mask (&rest ids) (reduce #'logior ids :key (lambda (r) (ash 1 r))))
(defparameter *boxed*                   ; x10-x15, x18 (the swap's), x19-x22
  (apply #'mask +a64-r18+ (loop for n in '(10 11 12 13 14 15 19 20 21 22) collect (+ +a64-r0+ n))))
(defparameter *banks-target*
  (let ((tg (copy-target *arm64-elf-target*))
        (gp (loop for r from +a64-r0+ below (+ +a64-r0+ +a64-ngpr+) sum (ash 1 r)))
        (fp (loop for r from +a64-v0+ below (+ +a64-v0+ +a64-nfpr+) sum (ash 1 r))))
    (setf (target-banks tg) (vector (logandc2 gp *boxed*) fp *boxed*)
          (target-boxed-scratch tg) +a64-r18+
          (target-store-tmp tg) -1)
    tg))


(defparameter *module*
  (with-output-to-string (s)
    (write-string "
# car + cdr's sum over a list; a phi of objects
export function l $sum(l %p) {
@s
  %o0 =o mkobj %p
@loop
  %o =o phi @s %o0, @next %n
  %t =l phi @s 0, @next %t1
  %b =l objbits %o
  jnz %b, @next, @end
@next
  %a =l add %o, 1
  %v =l load %a
  %t1 =l add %t, %v
  %d =l add %o, 9
  %n =o load %d
  jmp @loop
@end
  ret %t
}
# two objects change places on every turn
export function l $flip(l %p, l %q, l %k) {
@s
  %a0 =o mkobj %p
  %b0 =o mkobj %q
@loop
  %a =o phi @s %a0, @loop %b
  %b =o phi @s %b0, @loop %a
  %i =l phi @s %k, @loop %i1
  %i1 =l sub %i, 1
  jnz %i1, @loop, @end
@end
  %x =l add %a, 1
  %v =l load %x
  %y =l add %b, 1
  %w =l load %y
  %v1 =l mul %v, 1000
  %r =l add %v1, %w
  ret %r
}
# an object's element at a computed index; the object live across a call
export function l $elt(l %p, l %i) {
@s
  %o =o mkobj %p
  %j =l shl %i, 3
  %a =l add %o, 1
  %b =l add %a, %j
  %v =l load %b
  call $gc()
  %w =l load %b
  %r =l add %v, %w
  ret %r
}
# an object stored in another, by itself and as its bits
export function $put(l %p, l %q) {
@s
  %o =o mkobj %p
  %x =o mkobj %q
  %a =l add %o, 1
  storel %x, %a
  %w =l copy %x
  %d =l add %o, 9
  storel %w, %d
  ret
}
# tagged immediates: 2 * (sum of i * k + (i & 6) for i < n), over a call
export function l $fix(l %n, l %k) {
@s
  %n2 =l shl %n, 1
  %in =i mkobj %n2
@loop
  %i =i phi @s 0, @next %i1
  %t =i phi @s 0, @next %t2
  %c =w csltl %i, %in
  jnz %c, @next, @end
@next
  %m =i mul %i, %k
  %a =i and 12, %i
  %u =i add %m, %a
  call $gc()
  %t1 =i add %t, %u
  %t2 =i sub %t1, 0
  %i1 =i add %i, 2
  jmp @loop
@end
  ret %t
}
# an immediate or an object, in an object phi and in a word phi; through memory
export function l $mix(l %p, l %q) {
@s
  %m =l alloc8 8
  %x =i shl 2, %q
  %o =o mkobj %p
  storel %x, %m
  jnz %q, @a, @b
@a
  %w0 =l copy %x
  jmp @c
@b
  jmp @c
@c
  %y =o phi @a %x, @b %o
  %w =l phi @a %w0, @b 100
  call $gc()
  %z =i load %m
  %l =l load %m
  %nz =i neg %z
  %b =l objbits %y
  %r0 =l add %b, %w
  %r1 =l add %r0, %nz
  %r2 =l add %r1, %l
  ret %r2
}
" s)
    ;; more objects and words than registers, across a call and not
    (format s "export function l $manyi(l %p) {~%@s~%  %s0 =i copy 0~%")
    (dotimes (i 20)
      (format s "  %a~d =l add %p, ~d~%  %w~d =l load %a~d~%  %x~d =i mkobj %w~d~%  %y~d =l add %w~d, 1~%"
              i (* 8 i) i i i i i i))
    (format s "  call $gc()~%  %z0 =l copy 0~%")
    (dotimes (i 20)
      (format s "  %s~d =i add %s~d, %x~d~%  %q~d =l mul %y~d, %x~d~%  %z~d =l add %z~d, %q~d~%"
              (1+ i) i i i i i (1+ i) i i))
    (format s "  %r =l add %s20, %z20~%  ret %r~%}~%")
    (loop for (name call) in '(("many" nil) ("manyc" t))
          do (format s "export function l $~a(l %p) {~%@s~%  %v =o mkobj %p~%" name)
             (dotimes (i 20)
               (format s "  %a~d =l add %v, ~d~%  %o~d =o load %a~d~%  %c~d =l add %o~d, 1~%  %w~d =l load %c~d~%"
                       i (1+ (* 8 i)) i i i i i i))
             (when call (format s "  call $gc()~%"))
             (format s "  %t0 =l copy 0~%")
             (dotimes (i 20)
               (format s "  %d~d =l add %o~d, 9~%  %x~d =l load %d~d~%  %y~d =l mul %x~d, %w~d~%  %t~d =l add %t~d, %y~d~%"
                       i i i i i i i (1+ i) i i))
             (format s "  ret %t20~%}~%"))))

(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
typedef uint64_t u;
struct o { u a, d; };
/* the code reads word i of an object at its bits + 1 + 8 i */
#define OBJ(p) ((u)(p) - 1)
extern u sum(u), flip(u,u,u), elt(u,u), many(u), manyc(u), fix(u,u), mix(u,u), manyi(u);
extern void put(u,u);
void gc(void) {   /* leaves nothing in a caller-save register */
  __asm__ volatile (\"mov x0,#-1\\nmov x1,#-1\\nmov x2,#-1\\nmov x3,#-1\\nmov x4,#-1\\nmov x5,#-1\\nmov x6,#-1\\nmov x7,#-1\\nmov x8,#-1\\nmov x9,#-1\\nmov x10,#-1\\nmov x11,#-1\\nmov x12,#-1\\nmov x13,#-1\\nmov x14,#-1\\nmov x15,#-1\\nmov x16,#-1\\nmov x17,#-1\\nmov x18,#-1\"
   : : : \"x0\",\"x1\",\"x2\",\"x3\",\"x4\",\"x5\",\"x6\",\"x7\",\"x8\",\"x9\",\"x10\",\"x11\",\"x12\",\"x13\",\"x14\",\"x15\",\"x16\",\"x17\",\"x18\");
}
static int fails, checks;
#define CHECK(n, g, w) do { checks++; if ((g) != (w)) { fails++; printf(\"FAIL %s %lx %lx\\n\", n, (u)(g), (u)(w)); } } while (0)
int main(void) {
  struct o c[20]; u v[20], want = 0, s = 0;
  for (int i = 0; i < 20; i++) { c[i].a = i + 3; c[i].d = 100 + 7 * i; v[i] = OBJ(&c[i]); want += c[i].a * c[i].d; }
  CHECK(\"many\", many(OBJ(v)), want);
  CHECK(\"manyc\", manyc(OBJ(v)), want);
  CHECK(\"elt\", elt(OBJ(v), 5), 2 * v[5]);
  CHECK(\"flip1\", flip(v[0], v[1], 1), 3004);
  CHECK(\"flip2\", flip(v[0], v[1], 2), 4003);
  CHECK(\"flip7\", flip(v[0], v[1], 7), 3004);
  for (int i = 0; i < 20; i++) { s += c[i].a; c[i].d = i < 19 ? OBJ(&c[i + 1]) : 0; }
  CHECK(\"sum\", sum(v[0]), s);
  put(v[3], v[4]); CHECK(\"put a\", c[3].a, v[4]); CHECK(\"put d\", c[3].d, v[4]);
  for (u n = 0; n < 12; n++) { u w = 0; for (u i = 0; i < n; i++) w += 2 * (i * (n + 3) + (i & 6)); CHECK(\"fix\", fix(n, n + 3), w); }
  CHECK(\"mix a\", mix(v[2], 3), 32); CHECK(\"mix b\", mix(v[2], 0), v[2] + 100);
  { u a[20], w = 0; for (u i = 0; i < 20; i++) { a[i] = 2 * i * i + 40; w += a[i] + (a[i] + 1) * a[i]; } CHECK(\"manyi\", manyi((u)a), w); }
  printf(\"%d checks, %d failed\\n\", checks, fails);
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
(defun compile-text (text) (a64-be-emit-module (parse-string text) *banks-target*))

(let* ((ok t) (*target* *banks-target*) (asm (compile-text *module*))
       (dir (merge-pathnames (format nil "qbe-a64banks-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory))))
  (flet ((file (n) (namestring (merge-pathnames n dir)))
         (check (what good) (unless good (format t "~&FAIL ~a~%" what) (setf ok nil))))
    (ensure-directories-exist dir)
    (if (not (and (have *cc*) (have "qemu-aarch64")))
        (format t "~&native: skipped (no ~a or qemu-aarch64)~%" *cc*)
        (progn
          (put (file "m.s") asm) (put (file "d.c") *driver*)
          (uiop:run-program (list *cc* "-O1" "-static" (file "m.s") (file "d.c") "-o" (file "t")) :output t :error-output t)
          (multiple-value-bind (out err code)
              (uiop:run-program (list "qemu-aarch64" (file "t")) :output :string :error-output :string :ignore-error-status t)
            (format t "~&native: ~a~a" out err)
            (check "native" (zerop code)))
          (let ((pass 0) (bad '()) mine)
            (dolist (fn (module-funcs (parse-string *module*)))
              (handler-case
                  (progn
                    (a64-backend-pipeline fn)
                    (setf mine (aenc-fn fn)) ; first: the text emitter turns jumps around in place
                    (put (file "f.s") (with-output-to-string (s) (a64-be-emit-fn fn s)))
                    (uiop:run-program (list "aarch64-linux-gnu-as" (file "f.s") "-o" (file "f.o")) :error-output t)
                    (uiop:run-program (list "aarch64-linux-gnu-objcopy" "--only-section=.text" "-O" "binary" (file "f.o") (file "f.bin")))
                    (let ((as (read-octets (file "f.bin"))))
                      (if (and (>= (length as) (length mine)) (equalp mine (subseq as 0 (length mine))))
                          (incf pass) (push (fn-name fn) bad))))
                (error (c) (push (format nil "~a: ~a" (fn-name fn) c) bad))))
            (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
            (check "encoder" (null bad)))))
    ;; the cases are what they are meant to be: a swap through the boxed
    ;; scratch, object slots in use
    (check "flip swaps through x18" (search "x18, " asm))
    (let ((slots (loop for fn in (module-funcs (parse-string *module*))
                       do (a64-backend-pipeline fn)
                       collect (list (fn-name fn) (fn-oslot fn) (fn-slot fn)))))
      (format t "~&slots (objects, others; 4-byte units): ~a~%" slots)
      (check "many spills objects and words" (every #'plusp (cdr (assoc "many" slots :test #'string=)))))
    ;; an object's bits are taken where the IL says, once for each time: the
    ;; producer keeps the object in place around each alone (it had been one
    ;; for both, and the GC moved the object between them); an unused one goes
    (let ((n '()))
      (sb-int:encapsulate 'gcroots 'count-bits
        (lambda (f fn &rest more)
          (push (loop for b in (fn-blocks fn) sum (count :objbits (blk-ins b) :key #'ins-op)) n)
          (apply f fn more)))
      (dolist (cls '("o" "i"))
        (compile-text (format nil "export function l $bits(l %p) {~%@s~%  %o =~a mkobj %p~%  %a =l objbits %o~%  call $touch(l %a)~%  %b =l objbits %o~%  %c =l objbits %o~%  call $touch(l %b)~%  ret 0~%}~%" cls)))
      (sb-int:unencapsulate 'gcroots 'count-bits)
      (check (format nil "an object's bits taken again, an immediate's not: ~s" n) (equal n '(1 2))))
    ;; what is refused
    (loop for (what text) in
          '(("the address of an object" "export function $f(l %p) {
@s
  %o =o mkobj %p
  %a =l add %o, 1
  call $g(l %a)
  ret
}")
            ("the word phi" "export function l $f(l %p, l %q) {
@s
  %o =o mkobj %p
  jnz %q, @a, @b
@a
@b
  %w =l phi @s %o, @a 0
  ret %w
}")
            ("derived pointer" "export function $f(l %p, l %q) {
@s
  %o =o mkobj %p
  %a =l add %o, 1
  storel %a, %q
  ret
}")
            ("add of class i reads a word" "export function l $f(l %p) {
@s
  %x =i add %p, 2
  ret %x
}")
            ("shr of class i" "export function l $f(l %p) {
@s
  %x =i mkobj %p
  %y =i shr %x, 2
  ret %y
}")
            ("copy of class i reads an object" "export function l $f(l %p) {
@s
  %o =o mkobj %p
  %y =i copy %o
  ret %y
}")
            ("of class i takes the object" "export function l $f(l %p, l %q) {
@s
  %o =o mkobj %p
  jnz %q, @a, @b
@a
@b
  %y =i phi @s %o, @a 0
  ret %y
}"))
          do (let ((e (error-of (lambda () (compile-text text)))))
               (check (format nil "refused (~a): ~a" what e) (and e (search what e)))))
    (check "arm64 without banks refuses class o"
           (search "class o is not supported on arm64" (or (error-of (lambda () (a64-be-emit-module (parse-string *module*) *arm64-elf-target*))) ""))))
  (format t "~&arm64 banks: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
