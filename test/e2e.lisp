;;;; e2e.lisp --- M4 end-to-end: full backend -> assemble -> link -> run.
;;;;
;;;; usage:  ros -Q run -- --script test/e2e.lisp
;;;;
;;;; Exercises the whole amd64 backend (ssa..gvn..gcm..ifconvert..abi..isel..
;;;; spill..rega..simpljmp..emit) on self-contained programs and checks the exit
;;;; code / driver output.  Deliberately covers the patterns where rega's
;;;; register CHOICE diverges from QBE (phi-carried loop variables, multiple
;;;; live phis, param coalescing, nested control) to arbitrate that those
;;;; divergences are functionally correct, not miscompiles.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(defpackage #:qbe-e2e (:use #:cl)) (in-package #:qbe-e2e)

(defvar *pass* 0) (defvar *fail* 0)

(defun asm-of (src) (qbe:be-emit-module (qbe:parse-string src)))

(defun build (asm &optional driver)
  "Assemble ASM (+ optional C DRIVER), return the executable pathname (kept)."
  (let ((sf (uiop:tmpize-pathname (merge-pathnames "e2e.s" (uiop:temporary-directory))))
        (exe (uiop:tmpize-pathname (merge-pathnames "e2e.out" (uiop:temporary-directory)))))
    (with-open-file (s sf :direction :output :if-exists :supersede) (write-string asm s))
    (let ((args (list "cc" (namestring sf))))
      (when driver
        (let ((cf (uiop:tmpize-pathname (merge-pathnames "e2e.c" (uiop:temporary-directory)))))
          (with-open-file (s cf :direction :output :if-exists :supersede) (write-string driver s))
          (setf args (append args (list (namestring cf))))))
      (uiop:run-program (append args (list "-o" (namestring exe))) :error-output :string))
    exe))

(defun run-exit (exe)
  (nth-value 2 (uiop:run-program (list (namestring exe)) :ignore-error-status t)))
(defun run-out (exe)
  (string-trim '(#\Newline #\Space)
               (uiop:run-program (list (namestring exe)) :output :string :ignore-error-status t)))

(defun check (name src expect &optional driver (reader #'run-exit))
  (handler-case
      (let* ((exe (build (asm-of src) driver)) (got (funcall reader exe)))
        (if (equal got expect)
            (progn (incf *pass*) (format t "~&  ok   ~a => ~a~%" name got))
            (progn (incf *fail*) (format t "~&  FAIL ~a: got ~a want ~a~%" name got expect))))
    (error (e) (incf *fail*) (format t "~&  FAIL ~a: ~a~%" name e))))

;; --- arithmetic / bitops ---
;; extsb of a constant folds to a sign-extended byte (gvn foldint: the
;; (int8) of fold.c; it used to widen only from 32 bits, so 156 stayed 156).
;; The store/load case reaches the same fold through loadopt (storeb then
;; loadsb of a constant: qbcl's SAP-REF found it).
(check "extsb-const" "export function w $main() {
@start
	%a =w extsb 156
	%b =l extsb 200
	%c =w csltw %a, 0
	%d =w csltl %b, 0
	%e =w and %c, %d
	%f =w extsh 40000
	%g =w csltw %f, 0
	%h =w and %e, %g
	ret %h
}" 1)
(check "extsb-store-load" "export function w $main() {
@start
	%p =l alloc8 8
	storeb -100, %p
	%a =w loadsb %p
	%b =w ceqw %a, -100
	%q =l add %p, 2
	storeh -30000, %q
	%c =l loadsh %q
	%d =w ceql %c, -30000
	%e =w and %b, %d
	ret %e
}" 1)
(check "arith" "export function w $main() {
@start
  %a =w mul 6, 7
  %b =w sub %a, 0
  %c =w and %b, 255
  ret %c
}" 42)

;; --- signed division / remainder ---
(check "sdiv" "export function w $main() {
@start
  %q =w div 100, 7
  %r =w rem 100, 7
  %x =w add %q, %r    # 14 + 2 = 16
  ret %x
}" 16)

;; --- unsigned compare + shift ---
(check "shift" "export function w $main() {
@start
  %a =w shl 1, 5      # 32
  %b =w shr %a, 2     # 8
  ret %b
}" 8)

;; --- single loop with phi (sum 1..9 = 45) ---
(check "loop-sum" "export function w $main() {
@start
  jmp @loop
@loop
  %s =w phi @start 0, @body %s2
  %i =w phi @start 0, @body %i2
  %c =w csltw %i, 9
  jnz %c, @body, @end
@body
  %i2 =w add %i, 1
  %s2 =w add %s, %i2
  jmp @loop
@end
  ret %s
}" 45)

;; --- multiple live phis (fib(10) = 55) ---
(check "fib" "export function w $main() {
@start
  jmp @loop
@loop
  %a =w phi @start 0, @body %b
  %b =w phi @start 1, @body %n
  %i =w phi @start 0, @body %i2
  %c =w csltw %i, 10
  jnz %c, @body, @end
@body
  %n =w add %a, %b
  %i2 =w add %i, 1
  jmp @loop
@end
  ret %a
}" 55)

;; --- if-conversion -> cmov (max) via driver over many inputs ---
(check "select-max" "export function w $maxw(w %a, w %b) {
@start
  %c =w csgtw %a, %b
  jnz %c, @ta, @tb
@ta
  jmp @end
@tb
  jmp @end
@end
  %m =w phi @ta %a, @tb %b
  ret %m
}"
  "77"
  "#include <stdio.h>
extern int maxw(int,int);
int main(){int s=0;int v[]={-3,5,5,-9,77,2};for(int i=0;i<6;i+=2){int m=maxw(v[i],v[i+1]);if(m>s)s=m;}printf(\"%d\",s);return 0;}"
  #'run-out)

;; --- recursion (factorial 5 = 120) exercises calls + callee-save ---
(check "fact" "export function w $fact(w %n) {
@start
  %c =w csgtw %n, 1
  jnz %c, @rec, @base
@base
  ret 1
@rec
  %n1 =w sub %n, 1
  %r =w call $fact(w %n1)
  %f =w mul %n, %r
  ret %f
}
export function w $main() {
@start
  %r =w call $fact(w 5)
  ret %r
}" 120)

;; --- nested loop (multiply via addition: 7*8 = 56) ---
(check "nested" "export function w $main() {
@start
  jmp @o
@o
  %i =w phi @start 0, @od %i1
  %acc =w phi @start 0, @od %acc2
  %co =w csltw %i, 8
  jnz %co, @ob, @done
@ob
  jmp @in
@in
  %j =w phi @ob 0, @ib %j1
  %acc1 =w phi @ob %acc, @ib %acc3
  %ci =w csltw %j, 7
  jnz %ci, @ib, @od
@ib
  %acc3 =w add %acc1, 1
  %j1 =w add %j, 1
  jmp @in
@od
  %acc2 =w copy %acc1
  %i1 =w add %i, 1
  jmp @o
@done
  ret %acc
}" 56)

;; --- slice d: a fast-local alloc + store + load ---
(check "local-mem" "export function w $main() {
@start
  %p =l alloc4 4
  storew 42, %p
  %v =w loadw %p
  ret %v
}" 42)

;; --- slice d: base + scale*index addressing over a summed local array ---
(check "array-sum" "export function w $main() {
@start
  %p =l alloc4 16
  storew 10, %p
  %p1 =l add %p, 4
  storew 20, %p1
  %p2 =l add %p, 8
  storew 30, %p2
  jmp @loop
@loop
  %i =w phi @start 0, @body %i2
  %s =w phi @start 0, @body %s2
  %c =w csltw %i, 3
  jnz %c, @body, @end
@body
  %io =l extsw %i
  %o =l mul %io, 4
  %e =l add %p, %o     # exercises [S0 + 4 * %io]
  %v =w loadw %e
  %s2 =w add %s, %v
  %i2 =w add %i, 1
  jmp @loop
@end
  ret %s
}" 60)

;; --- slice e-2b: float constants (stashed .Lfp slots) + dtosi ---
(check "float-arith" "export function w $main() {
@start
  %a =d add d_1.5, d_2.5    # 4.0
  %b =d mul %a, d_10.0      # 40.0
  %r =w dtosi %b            # 40
  ret %r
}" 40)

;; --- slice e-2b: float -> unsigned long (the magic-constant sequence) ---
(check "ftoui" "export function l $main() {
@start
  %a =d add d_0.0, d_100.0
  %r =l dtoui %a
  ret %r
}" 100)

;; --- abi B2: pass a 16-byte struct by value (2 integer eightbytes) ---
(check "struct-arg" "type :pair = { l, l }
export function l $sum(:pair %p) {
@start
  %a =l loadl %p
  %p8 =l add %p, 8
  %b =l loadl %p8
  %r =l add %a, %b
  ret %r
}
export function l $main() {
@start
  %s =l alloc8 16
  storel 30, %s
  %s8 =l add %s, 8
  storel 12, %s8
  %r =l call $sum(:pair %s)
  ret %r
}" 42)

;; --- abi B2: return a small struct by value (one integer eightbyte) ---
(check "struct-ret" "type :pt = { w, w }
export function :pt $mk(w %a, w %b) {
@start
  %p =l alloc4 8
  storew %a, %p
  %p4 =l add %p, 4
  storew %b, %p4
  ret %p
}
export function w $main() {
@start
  %r =:pt call $mk(w 30, w 12)
  %a =w loadw %r
  %r4 =l add %r, 4
  %b =w loadw %r4
  %s =w add %a, %b
  ret %s
}" 42)

;; --- abi B2: variadic call + va_start + va_arg ---
(check "vararg" "export function w $sum3(w %cnt, ...) {
@start
  %ap =l alloc8 24
  vastart %ap
  %a =w vaarg %ap
  %b =w vaarg %ap
  %c =w vaarg %ap
  %s1 =w add %a, %b
  %s =w add %s1, %c
  ret %s
}
export function w $main() {
@start
  %r =w call $sum3(w 3, ..., w 20, w 15, w 7)
  ret %r
}" 42)

;; --- float folding on constants (gvn foldflt / float compares) ---
;; Each function folds to a constant; the driver prints the results.  The
;; constants are literals and casts of integer bits.  A cast folds to the con
;; of the integer copy (cons dedup by bits), so the folds must decode the
;; float from the bits: on con-value they computed on the integers (1.0/2.0
;; gave 0.99.., -1.0 < 1.0 was false, the double ones errored in gvn).
(defparameter *float-fold-il* "
export function s $fdivl() {
@start
  %q =s div s_1, s_2
  ret %q
}
export function s $fdivc() {
@start
  %ka =w copy 1065353216
  %kb =w copy 1073741824
  %a =s cast %ka
  %b =s cast %kb
  %q =s div %a, %b
  ret %q
}
export function d $ddivl() {
@start
  %q =d div d_1, d_2
  ret %q
}
export function d $ddivc() {
@start
  %ka =l copy 4607182418800017408
  %kb =l copy 4611686018427387904
  %a =d cast %ka
  %b =d cast %kb
  %q =d div %a, %b
  ret %q
}
export function s $faddl() {
@start
  %q =s add s_1, s_2
  ret %q
}
export function s $faddc() {
@start
  %ka =w copy 1065353216
  %kb =w copy 1073741824
  %a =s cast %ka
  %b =s cast %kb
  %q =s add %a, %b
  ret %q
}
export function d $daddl() {
@start
  %q =d add d_1, d_2
  ret %q
}
export function d $daddc() {
@start
  %ka =l copy 4607182418800017408
  %kb =l copy 4611686018427387904
  %a =d cast %ka
  %b =d cast %kb
  %q =d add %a, %b
  ret %q
}
export function w $fltl() {
@start
  %c =w clts s_-1, s_1
  ret %c
}
export function w $fltc() {
@start
  %ka =w copy 3212836864
  %kb =w copy 1065353216
  %a =s cast %ka
  %b =s cast %kb
  %c =w clts %a, %b
  ret %c
}
export function w $dltl() {
@start
  %c =w cltd d_-1, d_1
  ret %c
}
export function w $dltc() {
@start
  %ka =l copy -4616189618054758400
  %kb =l copy 4607182418800017408
  %a =d cast %ka
  %b =d cast %kb
  %c =w cltd %a, %b
  ret %c
}
")
(defparameter *float-fold-driver* "
#include <stdio.h>
float fdivl(void), fdivc(void), faddl(void), faddc(void);
double ddivl(void), ddivc(void), daddl(void), daddc(void);
int fltl(void), fltc(void), dltl(void), dltc(void);
int main(void) {
  printf(\"%g %g %g %g | %g %g %g %g | %d %d %d %d\\n\",
         fdivl(), fdivc(), ddivl(), ddivc(), faddl(), faddc(), daddl(), daddc(),
         fltl(), fltc(), dltl(), dltc());
  return 0;
}
")
(let ((asm (handler-case (asm-of *float-fold-il*)
             (error (e) (format nil "ERROR ~a" e)))))
  ;; folded: no float arithmetic or compare left
  (let ((left (remove-if-not (lambda (m) (search m asm))
                             '("ERROR" "divss" "divsd" "addss" "addsd" "ucomis" "comis"))))
    (if left
        (progn (incf *fail*) (format t "~&  FAIL float-fold: not folded or failed: ~a~%" left))
        (progn (incf *pass*) (format t "~&  ok   float-fold: all twelve folded~%")))))
(check "float-fold" *float-fold-il* "0.5 0.5 0.5 0.5 | 3 3 3 3 | 1 1 1 1"
       *float-fold-driver* #'run-out)

;; --- a load of what a long blit wrote: from the blit's source ---
;; The class v guard of ld-def (a 16-byte access is not cut) also stopped at
;; every blit of more than 8 bytes, and the store below was not seen.
(let ((asm (asm-of "
export function l $blitfwd(l %x) {
@start
  %a =l alloc16 32
  %b =l alloc16 32
  storel %x, %a
  %a1 =l add %a, 8
  storel 41, %a1
  %b1 =l add %b, 8
  blit %a, %b, 24
  %r =l loadl %b1
  ret %r
}")))
  (if (search "$41, %eax" asm)
      (progn (incf *pass*) (format t "~&  ok   blit-forward~%"))
      (progn (incf *fail*) (format t "~&  FAIL blit-forward: the load is still there:~%~a~%" asm))))

;; --- float constants where the backend wants bits, and folds that trap ---
;; Found by comparing random programs with upstream's output.  `stored` of a
;; constant is a storel of its bits: past imm32 they need a register (it was
;; `movq $imm64, mem`, which `as` rejects).  A float and an integer constant
;; of the same bits are one con, so integer uses must read the bits: $shared
;; branches on one, and adds one.  A float neg flips the sign bit with a mask
;; (the encoder negated the register as an integer).  0/0, 1e308*10 and
;; dtosi of a NaN fold without a trap, to what upstream's folds give.
(defparameter *float-bits-il* "
export function $store(l %p) {
@start
  stored d_1000.3125, %p
  %q =l add %p, 8
  stores s_0.1, %q
  %r =l add %p, 16
  storel 4652010057620258816, %r
  ret
}
export function l $copied() {
@start
  %a =l alloc8 16
  stored d_1000.3125, %a
  %x =l loadl %a
  ret %x
}
export function w $shared(l %p) {
@start
  %d =d copy d_-1
  stored %d, %p
  %c =l copy -4616189618054758400
  %t =w cnel %c, 0
  jnz %t, @yes, @no
@yes
  jnz -4616189618054758400, @yes2, @no
@yes2
  ret 7
@no
  ret 8
}
export function d $dneg(d %x) {
@start
  %y =d neg %x
  ret %y
}
export function s $sneg(s %x) {
@start
  %y =s neg %x
  ret %y
}
export function w $nan() {
@start
  %n =d div d_0, d_0
  %c =w cuod %n, %n
  ret %c
}
export function w $nani() {
@start
  %n =d div d_0, d_0
  %i =w dtosi %n
  ret %i
}
export function d $inf() {
@start
  %n =d mul d_1e308, d_10
  ret %n
}
")
(check "float-bits" *float-bits-il*
       "1000.31 0.1 1000.31 408f428000000000 7 -1 -2.5 1.5 -0 1 -2147483648 inf" "
#include <stdio.h>
void store(void *); long copied(void); int shared(double *); double dneg(double); float sneg(float);
int nan_(void) __asm__(\"nan\"); int nani(void); double inf(void);
int main(void) {
  struct { double d; float s; int pad; double e; } b; double m;
  store(&b);
  printf(\"%g %g %g \", b.d * 1.0, b.s, b.e);
  printf(\"%lx \", copied());
  printf(\"%d \", shared(&m));
  printf(\"%g %g %g %g %d %d %g\\n\", m, dneg(2.5), sneg(-1.5f), dneg(0.0), nan_(), nani(), inf());
  return 0;
}
" #'run-out)

(format t "~&=== M4 e2e (full backend -> run) ===~%  ~d passed, ~d failed~%" *pass* *fail*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
