;;;; arm64-sbcl-e2e.lisp --- the arm64_sbcl target's Lisp calling convention, run
;;;; under qemu-aarch64 (not upstream QBE; see src/arm64-sbcl.lisp).
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-sbcl-e2e.lisp
;;;;
;;;; `lisp` functions are entered from C through call_lisp, a stub that sets up a
;;;; control stack and the global registers.  Assembly functions play SBCL's part:
;;;; one returns a single value and garbage in the other value registers, one
;;;; returns several, and `scan`, which every kind of spill is live across, looks
;;;; at the control stack as the collector would (a raw word there is an error:
;;;; the raw words here carry a mark in their top bits) and ruins every register.
;;;; Also: the encoder's bytes against `as`, and what is refused.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

;;; what an `argcheck`'s @bad runs here: returns 1000 + the count from the frame
;;; as the caller left it
(define-target-op :testbad :il-name "testbad" :targets () :result nil :args () :effect :writes-state)
(define-sa-op :testbad `((:addi ,(sx 10) ,+sa-nargs+ 1000) (:mov ,+sa-csp+ ,+sa-cfp+) (:cmpi0 ,+sa-null+)
                         (:ldp ,+sa-cfp+ ,+sa-lr+ ,+sa-cfp+) (:ret)))

(defparameter *module* "
export lisp function o $id(o %a) {
@s
  ret %a
}
export lisp function o $add3(o %a, o %b, o %c) {
@s
  %x =l objbits %a
  %y =l objbits %b
  %z =l objbits %c
  %y2 =l mul %y, 10
  %z2 =l mul %z, 100
  %s =l add %x, %y2
  %t =l add %s, %z2
  %r =o mkobj %t
  ret %r
}
# stack arguments, 0-based 4 and 5
export lisp function o $six(o %a, o %b, o %c, o %d, o %e, o %f) {
@s
  %x =l objbits %a
  %y =l objbits %e
  %z =l objbits %f
  %y2 =l mul %y, 10
  %z2 =l mul %z, 100
  %s =l add %x, %y2
  %t =l add %s, %z2
  %r =o mkobj %t
  ret %r
}
export lisp function o $via6(o %x) {
@s
  %r =o call lisp $six(o 2, o 4, o 6, o 8, o %x, o 12)
  %q =o call lisp $six(o %x, o 4, o 6, o 8, o %x, o %r)
  ret %q
}
# through a function object's word (x22), and tail calls: symbol, object, stack arguments
export lisp function o $viaobj(o %f, o %x) {
@s
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp %e(env %f, o %x, o 20, o 40)
  %n =o call lisp %e(env %f, o %r, o 0, o 0)
  ret %n
}
export lisp function o $tailobj(o %f, o %x) {
@s
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp tail %e(env %f, o %x, o 20, o 40)
  ret %r
}
export lisp function o $tail6(o %x) {
@s
  %r =o call lisp tail $six(o %x, o 4, o 6, o 8, o 10, o 12)
  ret %r
}
export lisp function o $env(env %f, o %x) {
@s
  %p =l add %f, 5
  %v =o load %p
  ret %v
}
export lisp function o $count(o %x) {
@s
  %n =l lispargc
  %r =o mkobj %n
  ret %r
}
# values
export lisp function o $ret0() {
@s
  lispsetcount 0
  ret
}
export lisp function o $ret3(o %a, o %b) {
@s
  lispsetval 1, %b
  lispsetval 2, %a
  lispsetcount 6
  ret %a
}
export lisp function o $three(o %a) {
@s
  lispsetval 1, 4
  lispsetval 2, 6
  lispsetcount 6
  ret %a
}
export lisp function o $recv1() {
@s
  %r =o call lisp $one(o 2)
  %v =o lispval %r, 1
  %n =l lispcount %r
  %nil =o nil
  %b1 =l objbits %v
  %b2 =l objbits %nil
  %eq =l ceql %b1, %b2
  %e8 =l mul %eq, 1000
  %b0 =l objbits %r
  %s =l add %e8, %n
  %t =l add %s, %b0
  %q =o mkobj %t
  ret %q
}
export lisp function o $recv5(o %x) {
@s
  %r =o call lisp $five(o %x)
  %v =o lispval %r, 3
  %n =l lispcount %r
  %b =l objbits %v
  %m =l mul %n, 1000
  %s =l add %b, %m
  %q0 =o mkobj %s
  %q =o call lisp $scan(o %q0)
  ret %q
}
# an unknown number of values: their count and the last one
export lisp function o $mvlast(o %f, o %x) {
@s
  %sp =l getsp
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp %e(env %f, o %x)
  %st =l lispmvstart %r
  %n =l lispcount %r
  %n4 =l mul %n, 4
  %q =l add %st, %n4
  %q1 =l sub %q, 8
  %o =o load %q1
  %g =o call lisp $scan(o %x)
  %b =l objbits %o
  %m =l mul %n, 1000
  %s =l add %m, %b
  setsp %sp
  %z =o mkobj %s
  ret %z
}
# ... and passed on to another function, with something of ours live across
export lisp function o $mvcall(o %f, o %x) {
@s
  %p =l add %f, -3
  %e =l load %p
  %r =o call lisp %e(env %f, o %x)
  %st =l lispmvstart %r
  %v =o call lisp pushed $sumall(l %st)
  %a =l objbits %v
  %b =l objbits %x
  %s =l add %a, %b
  %z =o mkobj %s
  ret %z
}
export lisp function o $more0() {
@s
  %ctx =l moreargs 0
  %argc =l lispargc
  %g =o call lisp $scan(o 2)
  %n2 =l sub %argc, 0
  %any =w csgtl %n2, 0
  jnz %any, @pre, @end
@pre
@loop
  %i =l phi @pre 0, @loop %i1
  %t =l phi @pre 0, @loop %t1
  %w8 =l mul %i, 4
  %p =l add %ctx, %w8
  %v =o load %p
  %b =l objbits %v
  %t10 =l mul %t, 10
  %t1 =l add %t10, %b
  %i1 =l add %i, 2
  %c =w csltl %i1, %n2
  jnz %c, @loop, @end
@end
  %r =l phi @s 0, @loop %t1
  %x0 =l copy %r
  %z =o mkobj %x0
  ret %z
}
export lisp function o $more1(o %a0) {
@s
  %ctx =l moreargs 1
  %argc =l lispargc
  %g =o call lisp $scan(o 2)
  %n2 =l sub %argc, 2
  %any =w csgtl %n2, 0
  jnz %any, @pre, @end
@pre
@loop
  %i =l phi @pre 0, @loop %i1
  %t =l phi @pre 0, @loop %t1
  %w8 =l mul %i, 4
  %p =l add %ctx, %w8
  %v =o load %p
  %b =l objbits %v
  %t10 =l mul %t, 10
  %t1 =l add %t10, %b
  %i1 =l add %i, 2
  %c =w csltl %i1, %n2
  jnz %c, @loop, @end
@end
  %r =l phi @s 0, @loop %t1
  %b0 =l objbits %a0
  %k0 =l mul %b0, 1000000000
  %x1 =l add %r, %k0
  %z =o mkobj %x1
  ret %z
}
export lisp function o $more3(o %a0, o %a1, o %a2) {
@s
  %ctx =l moreargs 3
  %argc =l lispargc
  %g =o call lisp $scan(o 2)
  %n2 =l sub %argc, 6
  %any =w csgtl %n2, 0
  jnz %any, @pre, @end
@pre
@loop
  %i =l phi @pre 0, @loop %i1
  %t =l phi @pre 0, @loop %t1
  %w8 =l mul %i, 4
  %p =l add %ctx, %w8
  %v =o load %p
  %b =l objbits %v
  %t10 =l mul %t, 10
  %t1 =l add %t10, %b
  %i1 =l add %i, 2
  %c =w csltl %i1, %n2
  jnz %c, @loop, @end
@end
  %r =l phi @s 0, @loop %t1
  %b0 =l objbits %a0
  %k0 =l mul %b0, 1000000000
  %x1 =l add %r, %k0
  %b1 =l objbits %a1
  %k1 =l mul %b1, 1000000000
  %x2 =l add %x1, %k1
  %b2 =l objbits %a2
  %k2 =l mul %b2, 1000000000
  %x3 =l add %x2, %k2
  %z =o mkobj %x3
  ret %z
}
export lisp function o $more5(o %a0, o %a1, o %a2, o %a3, o %a4) {
@s
  %ctx =l moreargs 5
  %argc =l lispargc
  %g =o call lisp $scan(o 2)
  %n2 =l sub %argc, 10
  %any =w csgtl %n2, 0
  jnz %any, @pre, @end
@pre
@loop
  %i =l phi @pre 0, @loop %i1
  %t =l phi @pre 0, @loop %t1
  %w8 =l mul %i, 4
  %p =l add %ctx, %w8
  %v =o load %p
  %b =l objbits %v
  %t10 =l mul %t, 10
  %t1 =l add %t10, %b
  %i1 =l add %i, 2
  %c =w csltl %i1, %n2
  jnz %c, @loop, @end
@end
  %r =l phi @s 0, @loop %t1
  %b0 =l objbits %a0
  %k0 =l mul %b0, 1000000000
  %x1 =l add %r, %k0
  %b1 =l objbits %a1
  %k1 =l mul %b1, 1000000000
  %x2 =l add %x1, %k1
  %b2 =l objbits %a2
  %k2 =l mul %b2, 1000000000
  %x3 =l add %x2, %k2
  %b3 =l objbits %a3
  %k3 =l mul %b3, 1000000000
  %x4 =l add %x3, %k3
  %b4 =l objbits %a4
  %k4 =l mul %b4, 1000000000
  %x5 =l add %x4, %k4
  %z =o mkobj %x5
  ret %z
}
export lisp function o $ck22() {
@s
  %x =o nil
  argcheck 2, 2, @bad, @ok
@ok
  %g =o call lisp $scan(o 2)
  ret %g
@bad
  testbad
  hlt
}
export lisp function o $ck0() {
@s
  %x =o nil
  argcheck 0, 0, @bad, @ok
@ok
  %g =o call lisp $scan(o 2)
  ret %g
@bad
  testbad
  hlt
}
export lisp function o $ck13() {
@s
  %x =o nil
  argcheck 1, 3, @bad, @ok
@ok
  %g =o call lisp $scan(o 2)
  ret %g
@bad
  testbad
  hlt
}
export lisp function o $ck02() {
@s
  %x =o nil
  argcheck 0, 2, @bad, @ok
@ok
  %g =o call lisp $scan(o 2)
  ret %g
@bad
  testbad
  hlt
}
export lisp function o $ck1() {
@s
  %x =o nil
  argcheck 1, @bad, @ok
@ok
  %g =o call lisp $scan(o 2)
  ret %g
@bad
  testbad
  hlt
}
export lisp function o $ck3() {
@s
  %x =o nil
  argcheck 3, @bad, @ok
@ok
  %g =o call lisp $scan(o 2)
  ret %g
@bad
  testbad
  hlt
}
# a jump-in entry: `throwit` unwinds to it with one value
export lisp function o $catch(o %x) {
@s
  %blk =l alloc16 32
  %csp =l getsp
  %fp =l getfp
  storel %fp, %blk
  %nsp =l getnsp
  %p16 =l add %blk, 16
  storel %nsp, %p16
  %w =l objbits %x
  %f =d sltof %w
  %pc =l blkaddr @entry
  %p8 =l add %blk, 8
  storel %pc, %p8
  %bo =o mkobj %blk
  %r =o call lisp $throwit(o %bo, o %x)
  ret %r
@entry
  %st =l nlxstart
  %n =l nlxcount
  %v =o load %st
  setsp %csp
  %g =o call lisp $scan(o 2)
  %a =l objbits %v
  %b =l objbits %x
  %fi =l dtosi %f
  %m =l mul %n, 1000
  %s1 =l add %a, %b
  %s2 =l add %s1, %m
  %s3 =l add %s2, %fi
  %z =o mkobj %s3
  ret %z
}
# a cleanup: `callclean` calls into it and goes on
export lisp function o $protect(o %x) {
@s
  %blk =l alloc16 32
  %fp =l getfp
  storel %fp, %blk
  %nsp =l getnsp
  %p16 =l add %blk, 16
  storel %nsp, %p16
  %p24 =l add %blk, 24
  storel 2, %p24
  %pc =l blkaddr @cleanup
  %p8 =l add %blk, 8
  storel %pc, %p8
  %bo =o mkobj %blk
  %r =o call lisp $callclean(o %bo)
  %v =l load %p24
  %a =l objbits %r
  %s =l add %v, %a
  %z =o mkobj %s
  ret %z
@cleanup
  %k =l getsp
  %g =o call lisp $scan(o 40)
  %b =l objbits %x
  %c =l objbits %g
  %t =l add %b, %c
  storel %t, %p24
  setsp %k
  nlxreturn
}
# fixed-args and unboxed functions: arguments and results by kind
export lisp fixed function o $fxin(o %a, d %x, l %b, o %c, s %f) {
@s
  %g =o call lisp $scan(o 2)
  %al =l objbits %a
  %cl =l objbits %c
  %xi =l dtosi %x
  %fi =l stosi %f
  %c2 =l mul %cl, 10
  %b2 =l mul %b, 100
  %x2 =l mul %xi, 1000
  %f2 =l mul %fi, 100000
  %s1 =l add %al, %c2
  %s2 =l add %s1, %b2
  %s3 =l add %s2, %x2
  %s4 =l add %s3, %f2
  %r =o mkobj %s4
  ret %r
}
export lisp function o $fxcall(o %a) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %f =s sltof %w
  %r =o call lisp fixed $fxin(o %a, d %d, l 3, o 4, s %f)
  %rl =l objbits %r
  %s =l add %rl, %w
  %z =o mkobj %s
  ret %z
}
# objects past r10: on the control stack, from word 4 on
export lisp fixed function o $fxmany(o %a, o %b, l %w, o %c, o %d, o %e, o %f, o %g, o %h, o %i, o %j, d %x, o %k, o %l) {
@s
  %g0 =o call lisp $scan(o 2)
  %kl =l objbits %k
  %ll =l objbits %l
  %al =l objbits %a
  %jl =l objbits %j
  %k2 =l mul %kl, 10
  %l2 =l mul %ll, 100
  %j2 =l mul %jl, 1000
  %w2 =l mul %w, 100000
  %s1 =l add %al, %k2
  %s2 =l add %s1, %l2
  %s3 =l add %s2, %j2
  %s4 =l add %s3, %w2
  %r =o mkobj %s4
  ret %r
}
export lisp function o $fxmcall(o %a) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %r =o call lisp fixed $fxmany(o 2, o 4, l 7, o 6, o 8, o 2, o 4, o 6, o 8, o 2, o 4, d %d, o %a, o 8)
  %rl =l objbits %r
  %s =l add %rl, %w
  %z =o mkobj %s
  ret %z
}
export lisp function o $fxmtail(o %a) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %r =o call lisp fixed tail $fxmany(o %a, o 4, l 7, o 6, o 8, o 2, o 4, o 6, o 8, o 2, o %a, d %d, o 4, o %a)
  ret %r
}
export lisp function o $fxtail(o %a) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %f =s sltof %w
  %r =o call lisp fixed tail $fxin(o 4, d %d, l %w, o %a, s %f)
  ret %r
}
export lisp fixed unboxed function l $ubret(l %a, l %b, o %o, d %x) {
@s
  %g =o call lisp $scan(o 2)
  %s =l add %a, %b
  %n =l mul %a, %b
  %y =d add %x, %x
  lispsetval 1, %n
  lispsetval 0, %y
  lispsetval 0, %o
  ret %s
}
export lisp unboxed function d $ubstd(o %a, o %b, o %c, o %d, o %e) {
@s
  %x =l objbits %a
  %y =l objbits %e
  %z =l add %x, %y
  %f =d sltof %z
  ret %f
}
export lisp unboxed function d $ubtail(o %a) {
@s
  %f =d call lisp fixed tail $ubsum(o %a, d d_4)
  ret %f
}
export lisp fixed unboxed function d $ubsum(o %a, d %x) {
@s
  %w =l objbits %a
  %f =d sltof %w
  %g =d add %f, %x
  ret %g
}
export lisp function o $ubcall(o %a) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %s =l call lisp fixed unboxed $ubret(l %w, l 3, o %a, d %d)
  %n =l lispval %s, 1
  %y =d lispval %s, 0
  %o =o lispval %s, 0
  %yi =l dtosi %y
  %ol =l objbits %o
  %u =d call lisp unboxed $ubstd(o %a, o 2, o 2, o 2, o 6)
  %v =d call lisp unboxed $ubtail(o %a)
  %ui =l dtosi %u
  %vi =l dtosi %v
  %n2 =l mul %n, 10
  %y2 =l mul %yi, 100
  %o2 =l mul %ol, 1000
  %u2 =l mul %ui, 10000
  %v2 =l mul %vi, 1000000
  %t1 =l add %s, %n2
  %t2 =l add %t1, %y2
  %t3 =l add %t2, %o2
  %t4 =l add %t3, %u2
  %t5 =l add %t4, %v2
  %z =o mkobj %t5
  ret %z
}
# through the env object, as a named call
export lisp function o $fxenv(o %f, o %a) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %p =l add %f, 5
  %c =l load %p
  %r =o call lisp fixed %c(env %f, o %a, d %d, l 1, o 2, s s_1)
  ret %r
}
# near data: loads from a symbol
section \".text\" data $near = align 8 { l 40, w -6, w 7, d d_2.5, s s_1.5, w 0, l $asub, l $aroutine }
export lisp function o $lits() {
@s
  %a =o load $near
  %nb8 =l add $near, 8
  %b =l loadsw %nb8
  %nc12 =l add $near, 12
  %c =l loaduw %nc12
  %nd16 =l add $near, 16
  %d =d loadd %nd16
  %ne24 =l add $near, 24
  %e =s loads %ne24
  %nf12 =l add $near, 12
  %f =l loadub %nf12
  %p =l add $near, 12
  %g =l loadsh %p
  %al =l objbits %a
  %d4 =d mul %d, d_4
  %e2 =s mul %e, s_4
  %di =l dtosi %d4
  %ei =l stosi %e2
  %s1 =l add %al, %b
  %s2 =l add %s1, %c
  %s3 =l add %s2, %di
  %s4 =l add %s3, %ei
  %s5 =l add %s4, %f
  %s6 =l add %s5, %g
  %m =l mul %s6, 2
  %r =o mkobj %m
  ret %r
}
# C calls: values live across, stack arguments, a function in a register
section \".text\" data $cfuncs = align 8 { l $cf10, l $cfd, l $cfs }
section \".text\" data $ccell = align 8 { l $cf10 }
type :pair = { l, l }
type :fl4 = { s, s, s, s }
section \".text\" data $cbell = align 8 { l $cbig }
section \".text\" data $csell = align 8 { l $cstk }
section \".text\" data $cf4ll = align 8 { l $cfl4 }
# a large structure's place in x8; arguments that go to the stack though registers are left; four floats back
export lisp function o $ccstr(o %a) {
@s
  %w =l objbits %a
  %b =l alloc8 24
  call $cbell(env %b, l %w)
  %b16 =l add %b, 16
  %x =l load %b
  %y =l load %b16
  %r =l call $csell(l 1, d d_2, ..., l %w, l 4, l 5)
  %f =:fl4 call $cf4ll(l %w)
  %f8 =l add %f, 8
  %f12 =l add %f, 12
  %u =s loads %f8
  %v =s loads %f12
  %uv =s sub %v, %u
  %i =l stosi %uv
  %s1 =l add %x, %y
  %s2 =l add %s1, %r
  %s3 =l add %s2, %i
  %z =o mkobj %s3
  ret %z
}
export lisp function o $ccall(o %a, o %b) {
@s
  %w =l objbits %a
  %d =d sltof %w
  %r =l call $ccell(l %w, w 2, l 3, l 4, l 5, l 6, l 7, l 8, l 9, w 10)
  %n8 =l add $cfuncs, 8
  %f =l load %n8
  %e =d call %f(d %d, l %w, d d_0.5)
  call %f(d %d, l %w, d d_0.5)
  %n16 =l add $cfuncs, 16
  %h =l load %n16
  %p =l alloc8 16
  storel %w, %p
  %p8 =l add %p, 8
  storel 5, %p8
  %q =:pair call %h(:pair %p, l %w)
  %q1 =l load %q
  %q8 =l add %q, 8
  %q2 =l load %q8
  %g =o call lisp $scan(o 2)
  %ei =l dtosi %e
  %di =l dtosi %d
  %al =l objbits %a
  %bl =l objbits %b
  %s1 =l add %r, %ei
  %s2 =l add %s1, %di
  %s3 =l add %s2, %al
  %s4 =l add %s3, %bl
  %m1 =l mul %q1, 1000
  %m2 =l mul %q2, 100000
  %s5 =l add %s4, %m1
  %s6 =l add %s5, %m2
  %z =o mkobj %s6
  ret %z
}
# returns through a routine, or its code in place
export lisp function o $retmv(o %f) {
@s
  %c =l lispentry %f, 5
  %v =o call lisp %c(env %f)
  %st =l lispmvstart %v
  %n =l lispcount %v
  lispsetreg 2, %st
  lispsetreg 24, %n
  lispretasm $__qbe_retmv
  ret
}
export lisp function o $tcv(o %f, o %g) {
@s
  %c =l lispentry %f, 5
  %v =o call lisp %c(env %f)
  %st =l lispmvstart %v
  lispsetreg 3, %st
  lispsetreg 23, %g
  lispretasm $__qbe_tcv
  ret
}
export lisp function o $retasm(o %a) {
@s
  %w =l objbits %a
  %w3 =l mul %w, 3
  lispsetreg 24, %w3
  lispsetreg 20, %a
  lispretasm $near3
  ret
}
# a function or something else in the call's env; a word at NIL + n, n in the
# load instruction or (1361) not
export lisp function o $desig(o %f, o %a) {
@s
  %c =l lispentry %f, $near2
  %r =o call lisp %c(env %f, o %a)
  %x =l objbits %r
  %y =l add %x, 2
  %z =o mkobj %y
  %d =l lispentry %f, $near2
  %t =o call lisp tail %d(env %f, o %z)
  ret %t
}
section \".text\" data $near2 = align 8 { l $asub }
section \".text\" data $near3 = align 8 { l $aroutine }
export lisp function o $stat(o %a) {
@s
  %c =l lispstatic 9
  %r =o call lisp %c(o %a)
  %e =l lispstatic 1361
  %s =o call lisp %e(o %r)
  %d =l lispstatic 1361
  %q =o call lisp tail %d(o %s)
  ret %q
}
# a frame area both functions of a tail call have at 8(4+2) from x29: fa2 gets
# fa1's object there, with the argument words below it and its own slots above
export lisp framearea 2 1 function o $fa1(o %a) {
@s
  %fp =l getfp
  %p =l add %fp, 48
  storel %a, %p
  %g =o call lisp $scan(o 2)
  %gl =l objbits %g
  %al =l objbits %a
  %s =l add %gl, %al
  %so =o mkobj %s
  %r =o call lisp tail $fa2(o %so, o 4, o 6, o 8, o 10, o 12)
  ret %r
}
export lisp framearea 2 1 function o $fa2(o %a, o %b, o %c, o %d, o %e, o %f) {
@s
  %g =o call lisp $scan(o %a)
  %fp =l getfp
  %p =l add %fp, 48
  %v =o load %p
  %gl =l objbits %g
  %vl =l objbits %v
  %el =l objbits %e
  %fl =l objbits %f
  %v2 =l mul %vl, 1000
  %e2 =l mul %el, 100000
  %f2 =l mul %fl, 10000000
  %s1 =l add %gl, %v2
  %s2 =l add %s1, %e2
  %s3 =l add %s2, %f2
  %r =o mkobj %s3
  ret %r
}
export lisp function o $recv0() {
@s
  %r =o call lisp $ret0()
  ret %r
}
")
(defparameter *spill*                   ; objects, words and doubles live across `scan`
  (with-output-to-string (s)
    (format s "export lisp function o $spill(o %a, o %b, o %c, o %d, o %last) {~%@s~%")
    (dotimes (i 20)
      (format s "  %b~d =l objbits %a~%  %w~d =l add %b~d, ~d~%  %m~d =l or %w~d, 6510615555426877440~%  %o~d =o mkobj %w~d~%  %f~d =d sltof %w~d~%"
              i i i (* 2 i) i i i i i i))
    (format s "  %g =o call lisp $scan(o %a)~%  %t0 =l objbits %g~%")
    (dotimes (i 20)
      (format s "  %n~d =l and %m~d, 65535~%  %k~d =l objbits %o~d~%  %e~d =l dtosi %f~d~%  %x~d =l add %n~d, %k~d~%  %y~d =l add %x~d, %e~d~%  %t~d =l add %t~d, %y~d~%"
              i i i i i i i i i i i i (1+ i) i i))
    (format s "  %l =l objbits %last~%  %z =l add %t20, %l~%  %r =o mkobj %z~%  ret %r~%}~%")))

(defparameter *asm* "
.text
/* u call_lisp(void *entry, u env, u *args, u n, u *cstack, u *out) */
.globl call_lisp
call_lisp:
  stp x29,x30,[sp,#-112]!
  stp x19,x20,[sp,#16]
  stp x21,x22,[sp,#32]
  stp x23,x24,[sp,#48]
  stp x25,x26,[sp,#64]
  stp x27,x28,[sp,#80]
  str x5,[sp,#96]
  mov x9,x0
  mov x22,x1
  lsl x23,x3,#1
  mov x27,x4
  str xzr,[x27]
  str xzr,[x27,#8]
  mov x29,x27            /* a frame of our own at the bottom */
  add x27,x27,#32
  mov x6,x27
  str x29,[x6]
  mov x0,#0
1: cmp x0,x3
  b.hs 2f
  ldr x1,[x2,x0,lsl #3]
  str x1,[x6,x0,lsl #3]
  add x0,x0,#1
  b 1b
2: ldp x10,x11,[x6]
  ldp x12,x13,[x6,#16]
  str x29,[x6]
  cmp x3,#4
  b.ls 3f
  add x27,x6,x3,lsl #3
3: adr x26,nilobj
  add x26,x26,#7
  ldr x21,=ccthread
  ldr x21,[x21]
  mov x28,#0x2800
  mov x25,x6
  mov x4,sp
  mov x29,x6
  str x4,[x4,#104]
  blr x9
  cset x1,eq
  csel x27,x25,x27,eq
  ldr x5,[sp,#96]
  ldr x4,[sp,#104]
  mov x9,sp
  cmp x4,x9
  cset x4,ne
  stp x10,x11,[x5]
  stp x12,x13,[x5,#16]
  stp x23,x1,[x5,#32]
  stp x27,x29,[x5,#48]
  adr x2,nilobj
  add x2,x2,#7
  sub x2,x26,x2
  orr x4,x4,x2
  str x4,[x5,#64]
  ldp x19,x20,[sp,#16]
  ldp x21,x22,[sp,#32]
  ldp x23,x24,[sp,#48]
  ldp x25,x26,[sp,#64]
  ldp x27,x28,[sp,#80]
  ldp x29,x30,[sp],#112
  mov x0,x1
  ret
.balign 16
nilobj: .quad 0,0,one
.skip 1368-24
.quad one                    /* at NIL + 1361, past ldur's reach */
/* the values 2, 4, 6, ..: one, two, three, four of them */
.macro retn n
  str x30,[x29,#8]
  mov x25,x29
  add x27,x25,#8*\\n
  mov x10,#2
  mov x11,#4
  mov x12,#6
  mov x13,#8
  .if \\n < 4
  mov x13,x26
  .endif
  .if \\n < 3
  mov x12,x26
  .endif
  mov x23,#2*\\n
  cmp xzr,xzr
  ldp x29,x30,[x29]
  ret
.endm
.globl ret2v
ret2v: retn 2
.globl ret3v
ret3v: retn 3
.globl ret4v
ret4v: retn 4
.globl one1
one1: mov x10,#2
  b one
.globl five2
five2: mov x10,#2
  b five
/* one value, garbage elsewhere */
.globl one
one: str x30,[x29,#8]
  mov x11,#0x77
  mov x12,#0x77
  mov x13,#0x77
  mov x23,#0x77
  mov x25,#0x77
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
/* five values: x, 4, 6, 8, 10 */
.globl five
five: str x30,[x29,#8]
  ldr x9,[x29]
  mov x11,#4
  mov x12,#6
  mov x13,#8
  mov x23,#10
  mov x25,x29
  add x27,x29,#40
  str x23,[x29,#32]
  cmp xzr,xzr
  mov x29,x9
  ret
/* the collector's look at the control stack; then every register is ruined */
/* what the cell of `desig` names: the callee when x22 is no function */
.globl asub
asub: str x30,[x29,#8]
  add x10,x10,#100
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
/* jumped to with x23 and x19: returns their sum */
.globl aroutine
aroutine: add x10,x23,x19
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
/* unwind to the block x10 with one value, x11 + 2 */
.globl throwit
throwit: str x30,[x29,#8]
  add x27,x29,#64
  add x11,x11,#2
  str x11,[x29,#40]
  add x19,x29,#40
  mov x23,#2
  mov x9,x10
  bl ruin
  ldp x29,x30,[x9]
  ldr x1,[x9,#16]
  mov sp,x1
  mov x1,x3
  blr x30
  brk #1
/* every register but those SBCL's unwind passes on */
ruin: mov x0,#0x5a5a000000000000
  .irp r,1,2,3,4,5,6,7,8,14,15,16,17,18,20,22,25,10,11,12,13
  mov x\\r,x0
  .endr
  .irp r,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
  fmov d\\r,x0
  .endr
  ret
/* call the cleanup of the block x10 as unwind does, then return 6 */
.globl callclean
callclean: str x30,[x29,#8]
  add x27,x29,#64
  str x29,[x29,#32]
  adr x0,1f
  str x0,[x27,#-8]
  str xzr,[x29,#40]
  mov x9,x10
  bl ruin
  ldp x29,x30,[x9]
  blr x30
1: ldr x29,[x27,#-32]
  mov x10,#6
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
/* count * 1000 + the sum of the arguments, from the registers and the frame */
.globl sumall
sumall: str x30,[x29,#8]
  mov x1,#1000
  mul x0,x23,x1
  cmp x23,#2
  b.lo 9f
  add x0,x0,x10
  cmp x23,#4
  b.lo 9f
  add x0,x0,x11
  cmp x23,#6
  b.lo 9f
  add x0,x0,x12
  cmp x23,#8
  b.lo 9f
  add x0,x0,x13
  cmp x23,#10
  b.lo 9f
  ldr x1,[x29,#32]
  add x0,x0,x1
9: mov x10,x0
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
.globl scan
scan: str x30,[x29,#8]
  ldr x0,=cstack
  ldr x0,[x0]
  mov x3,#0x5a5a
1: cmp x0,x29
  b.hs 2f
  ldr x1,[x0],#8
  lsr x2,x1,#48
  cmp x2,x3
  b.ne 1b
  ldr x4,=rawseen
  str x1,[x4]
  b 1b
2: mov x0,#0x5a5a000000000000
  .irp r,1,2,3,4,5,6,7,8,9,14,15,16,17,18,19,20,22,23,25,30,11,12,13
  mov x\\r,x0
  .endr
  .irp r,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
  fmov d\\r,x0
  .endr
  mov x27,x29
  cmp x26,#0
  ldp x29,x30,[x29]
  ret
")
(defparameter *driver* "
#include <stdio.h>
#include <stdint.h>
typedef uint64_t u;
u stack[4096] __attribute__((aligned(16))); u *cstack = stack; u rawseen;
extern u call_lisp(void*, u, u*, u, u*, u*);
extern char id[], add3[], via6[], viaobj[], tailobj[], tail6[], env[], count[], ret0[], ret3[], recv1[], recv5[], recv0[], fa1[], spill[], mvlast[], mvcall[], fxcall[], fxtail[], fxmcall[], fxmtail[], ubcall[], fxenv[], fxin[], lits[], retmv[], tcv[], retasm[], desig[], stat[], ccall[], ccstr[], ret2v[], ret3v[], ret4v[], five2[], one1[], catch[], protect[], more0[], more1[], more3[], more5[], ck22[], ck0[], ck13[], ck02[], ck1[], ck3[], three[], one[], five[];
static int fails, checks; static u o[9];
#define CHECK(n, g, w) do { checks++; if ((u)(g) != (u)(w)) { fails++; printf(\"FAIL %s: %lx, not %lx\\n\", n, (u)(g), (u)(w)); } } while (0)
extern u nilobj[]; u ccalls;
/* in C: the thread's words (x21 = 0x2100 is no pointer, so the test gives one: see ccthread) */
static u thr[64]; 
static void incall(void) { ccalls++; u csp = thr[34], cfp = thr[33]; checks++;
  if (csp != cfp + 16 || cfp < (u)stack || cfp >= (u)(stack + 4096) || *(u*)cfp < (u)stack || *(u*)cfp >= cfp || (*(u*)(cfp + 8) & 3)) { fails++; printf(\"FAIL c frame %lx %lx\\n\", csp, cfp); }
  __asm__ volatile(\"mov x9,%0; mov x10,%0; mov x11,%0; mov x12,%0; mov x13,%0; mov x14,%0; mov x15,%0; mov x16,%0; mov x17,%0; mov x18,%0\" :: \"r\"(0x5a5a000000000001UL) : \"x9\",\"x10\",\"x11\",\"x12\",\"x13\",\"x14\",\"x15\",\"x16\",\"x17\",\"x18\"); }
u cf10(u a, int b, u c, u d, u e, u f, u g, u h, u i, int j) { incall(); return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + 9 * i + 10 * j; }
double cfd(double x, u n, double y) { incall(); return x * n + 2 * y; }
struct pair { u a, b; };
struct big { u a, b, c; }; struct fl4 { float a, b, c, d; };
struct big cbig(u n) { incall(); struct big r = {n, 1, 100 * n}; return r; }
u cstk(u a, double d, u x2, u x3, u x4, u x5, u x6, u x7, u x8, u s0, u s1, u s2) { incall(); return 1000 * (a + d) + 10000 * s0 + 100000 * s1 + 1000000 * s2; }
struct fl4 cfl4(u n) { incall(); struct fl4 r = {1, 2, n, 3 * n}; return r; }
struct pair cfs(struct pair p, u n) { incall(); struct pair r = {p.a + n, p.b + 1}; return r; }
u *ccthread = thr;
static u run(const char *n, void *f, u e, u nargs, u a, u b, u c, u d, u x) {
  u args[8] = {a, b, c, d, x};
  u multi = call_lisp(f, e, args, nargs, stack, o);
  CHECK(n, o[6], (u)(stack + 4)); CHECK(n, o[7], (u)stack); CHECK(n, o[8], 0); CHECK(n, rawseen, 0);
  return multi;
}
int main(void) {
  static u fobj[2] __attribute__((aligned(16)));       /* word 0 is read at bits - 3, word 1 at bits + 5 */
  fobj[0] = (u)add3; fobj[1] = 4242;
  u F = (u)fobj + 3;
  CHECK(\"id\", run(\"id\", id, 0, 1, 14, 0, 0, 0, 0), 0); CHECK(\"id\", o[0], 14);
  run(\"add3\", add3, 0, 3, 2, 4, 6, 0, 0); CHECK(\"add3\", o[0], 642);
  run(\"via6\", via6, 0, 1, 10, 0, 0, 0, 0); CHECK(\"via6\", o[0], 10 + 100 + 100 * (2 + 100 + 1200));
  run(\"viaobj\", viaobj, 0, 2, F, 2, 0, 0, 0); CHECK(\"viaobj\", o[0], 4202);
  run(\"tailobj\", tailobj, 0, 2, F, 2, 0, 0, 0); CHECK(\"tailobj\", o[0], 4202);
  run(\"tail6\", tail6, 0, 1, 2, 0, 0, 0, 0); CHECK(\"tail6\", o[0], 1302);
  run(\"env\", env, F, 1, 2, 0, 0, 0, 0); CHECK(\"env\", o[0], 4242);
  run(\"count\", count, 0, 1, 2, 0, 0, 0, 0); CHECK(\"count\", o[0], 2);
  CHECK(\"ret0\", run(\"ret0\", ret0, 0, 0, 0, 0, 0, 0, 0), 1); CHECK(\"ret0\", o[4], 0); CHECK(\"ret0\", o[0], o[3]); CHECK(\"ret0\", o[0] & 15, 7);
  CHECK(\"ret3\", run(\"ret3\", ret3, 0, 2, 2, 4, 0, 0, 0), 1);
  CHECK(\"ret3\", o[0], 2); CHECK(\"ret3\", o[1], 4); CHECK(\"ret3\", o[2], 2); CHECK(\"ret3\", o[4], 6); CHECK(\"ret3\", o[3] & 15, 7);
  run(\"recv1\", recv1, 0, 0, 0, 0, 0, 0, 0); CHECK(\"recv1\", o[0], 1004);
  run(\"recv5\", recv5, 0, 1, 2, 0, 0, 0, 0); CHECK(\"recv5\", o[0], 10008);
  run(\"fa1\", fa1, 0, 1, 14, 0, 0, 0, 0); CHECK(\"fa1\", o[0], 121014016);
  run(\"recv0\", recv0, 0, 0, 0, 0, 0, 0, 0); CHECK(\"recv0\", o[0] & 15, 7);
  run(\"fxcall\", fxcall, 0, 1, 6, 0, 0, 0, 0); CHECK(\"fxcall\", o[0], 6 + 40 + 300 + 6000 + 600000 + 6);
  run(\"fxmcall\", fxmcall, 0, 1, 6, 0, 0, 0, 0); CHECK(\"fxmcall\", o[0], 2 + 60 + 800 + 4000 + 700000 + 6);
  run(\"fxmtail\", fxmtail, 0, 1, 6, 0, 0, 0, 0); CHECK(\"fxmtail\", o[0], 6 + 40 + 600 + 6000 + 700000);
  run(\"fxtail\", fxtail, 0, 1, 6, 0, 0, 0, 0); CHECK(\"fxtail\", o[0], 4 + 60 + 600 + 6000 + 600000);
  run(\"ubcall\", ubcall, 0, 1, 6, 0, 0, 0, 0); CHECK(\"ubcall\", o[0], 9 + 180 + 1200 + 6000 + 120000 + 10000000);
  fobj[1] = (u)fxin; run(\"fxenv\", fxenv, 0, 2, F, 6, 0, 0, 0); CHECK(\"fxenv\", o[0], 6 + 20 + 100 + 6000 + 100000); fobj[1] = 4242;
  run(\"lits\", lits, 0, 0, 0, 0, 0, 0, 0); CHECK(\"lits\", o[0], 2 * (40 - 6 + 7 + 10 + 6 + 7 + 7));
  run(\"retasm\", retasm, 0, 1, 20, 0, 0, 0, 0); CHECK(\"retasm\", o[0], 80);
  run(\"stat\", stat, 0, 1, 20, 0, 0, 0, 0); CHECK(\"stat\", o[0], 20);
  run(\"desig\", desig, 0, 2, 0x1001, 20, 0, 0, 0); CHECK(\"desig\", o[0], 222);
  { static u fn[2] __attribute__((aligned(16))); fn[1] = (u)id; run(\"desig fn\", desig, 0, 2, (u)fn + 11, 20, 0, 0, 0); CHECK(\"desig fn\", o[0], 22);
    void *vf[] = {ret0, one1, ret2v, ret3v, ret4v, five2}; int vn[] = {0, 1, 2, 3, 4, 5};
    fn[1] = (u)more0; u S = (u)fn + 11;
    for (int k = 0; k < 6; k++) { fobj[1] = (u)vf[k]; u m = call_lisp(retmv, 0, &F, 1, stack, o), w = 0;
      CHECK(\"retmv\", m, vn[k] != 1); if (vn[k] != 1) CHECK(\"retmv n\", o[4], 2 * vn[k]);
      for (int i = 0; i < 4; i++) if (i < vn[k]) CHECK(\"retmv v\", o[i], 2 * (i + 1)); else if (vn[k] != 1) CHECK(\"retmv nil\", o[i] & 15, 7);
      if (vn[k] == 5) CHECK(\"retmv 5\", stack[8], 10);
      CHECK(\"retmv csp\", o[6], (u)(stack + 4)); CHECK(\"retmv\", o[8], 0); CHECK(\"retmv\", rawseen, 0);
      for (int i = 0; i < vn[k]; i++) w = 10 * w + 2 * (i + 1);
      run(\"tcv\", tcv, 0, 2, F, S, 0, 0, 0); CHECK(\"tcv\", o[0], w); }
    fobj[1] = 4242; }
  run(\"ccall\", ccall, 0, 2, 20, 6, 0, 0, 0); CHECK(\"ccall\", o[0], (20 + 4 + 9 + 16 + 25 + 36 + 49 + 64 + 81 + 100) + 401 + 20 + 20 + 6 + 40000 + 600000);
  CHECK(\"ccall\", ccalls, 4); run(\"ccstr\", ccstr, 0, 1, 20, 0, 0, 0, 0); CHECK(\"ccstr\", o[0], 20 + 2000 + 3000 + 200000 + 400000 + 5000000 + 40); CHECK(\"ccall\", thr[34], 0); CHECK(\"ccall\", *(u*)thr[33] - (u)stack < 4096, 1);
  run(\"catch\", catch, 0, 1, 20, 0, 0, 0, 0); CHECK(\"catch\", o[0], 22 + 20 + 2000 + 20);
  run(\"protect\", protect, 0, 1, 20, 0, 0, 0, 0); CHECK(\"protect\", o[0], 66);
  { void *f[] = {more0, more1, more3, more5}; int fixed[] = {0, 1, 3, 5};
    void *ck[] = {ck22, ck0, ck13, ck02, ck1, ck3}; int lo[] = {2, 0, 1, 0, 1, 3}, hi[] = {2, 0, 3, 2, 99, 99};
    u args[12]; for (int i = 0; i < 12; i++) args[i] = 2 * (i % 4 + 1);
    for (int k = 0; k < 4; k++) for (int n = fixed[k]; n <= 12; n++) {
      u w = 0; for (int i = fixed[k]; i < n; i++) w = 10 * w + args[i];
      for (int i = 0; i < fixed[k]; i++) w += args[i] * 1000000000UL;
      call_lisp(f[k], 0, args, n, stack, o); CHECK(\"more\", o[0], w); CHECK(\"more csp\", o[6], (u)(stack + 4)); CHECK(\"more\", o[8], 0); CHECK(\"more\", rawseen, 0); }
    for (int k = 0; k < 6; k++) for (int n = 0; n <= 6; n++) {
      call_lisp(ck[k], 0, args, n, stack, o); CHECK(\"argcheck\", o[0], n < lo[k] || n > hi[k] ? 1000 + 2 * n : 2); CHECK(\"argcheck\", o[6], (u)(stack + 4)); } }
  { static u g[2] __attribute__((aligned(16))); u G = (u)g + 3;
    g[0] = (u)five;
    run(\"mvlast5\", mvlast, 0, 2, G, 2, 0, 0, 0); CHECK(\"mvlast5\", o[0], 10010);
    run(\"mvcall5\", mvcall, 0, 2, G, 2, 0, 0, 0); CHECK(\"mvcall5\", o[0], 10000 + 30 + 2);
    g[0] = (u)one;
    run(\"mvlast1\", mvlast, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvlast1\", o[0], 2020);
    run(\"mvcall1\", mvcall, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvcall1\", o[0], 2040);
    g[0] = (u)ret0;
    run(\"mvcall0\", mvcall, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvcall0\", o[0], 20);
    g[0] = (u)three;
    run(\"mvcall3\", mvcall, 0, 2, G, 20, 0, 0, 0); CHECK(\"mvcall3\", o[0], 6000 + 20 + 4 + 6 + 20); }
  run(\"spill\", spill, 0, 5, 2, 0, 0, 0, 6); CHECK(\"spill\", o[0], 2 + 6 + 3 * (20 * 2 + 380));
  printf(\"%d checks, %d failed\\n\", checks, fails);
  return fails != 0;
}
")

(defparameter *cc* "aarch64-linux-gnu-gcc")
(defun have (prog) (zerop (nth-value 2 (uiop:run-program (list "sh" "-c" (format nil "command -v ~a" prog)) :ignore-error-status t))))
(defun put (path text)
  (with-open-file (o path :direction :output :if-exists :supersede) (write-string text o)))
(defvar *test-gap* 0)
(defparameter *gap-il* "lisp function o $f(o %a, o %g) {
@s
  %x =l objbits %a
  %c =w ceql %x, 0
  jnz %c, @e, @m
@m
  storel 7, %x
  jmp @e
@e
  testgap
  ret %a
}")
(defun read-octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v)))
(defun error-of (thunk) (handler-case (progn (funcall thunk) nil) (error (c) (princ-to-string c))))
(defun compile-text (text) (a64-be-emit-module (parse-string text) *arm64-sbcl-target*))

(let* ((ok t) (*target* *arm64-sbcl-target*) (il (concatenate 'string *module* *spill*))
       (asm (compile-text il))
       (dir (merge-pathnames (format nil "qbe-a64sbcl-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory))))
  (flet ((file (n) (namestring (merge-pathnames n dir)))
         (check (what good) (unless good (format t "~&FAIL ~a~%" what) (setf ok nil))))
    (ensure-directories-exist dir)
    (if (not (and (have *cc*) (have "qemu-aarch64")))
        (format t "~&native: skipped (no ~a or qemu-aarch64)~%" *cc*)
        (progn
          (put (file "m.s") asm) (put (file "a.s") *asm*) (put (file "d.c") *driver*)
          (uiop:run-program (list *cc* "-O1" "-static" (file "m.s") (file "a.s") (file "d.c") "-o" (file "t")) :output t :error-output t)
          (multiple-value-bind (out err code)
              (uiop:run-program (list "qemu-aarch64" (file "t")) :output :string :error-output :string :ignore-error-status t)
            (format t "~&native: ~a~a" out err)
            (check "native" (zerop code)))
          (let ((pass 0) (bad '()) mine)
            (dolist (fn (module-funcs (parse-string il)))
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
            ;; a gap before a layout segment (qbcl #11 S5): @m falls through
            ;; into the segment @e without it, @s branches there
            (register-target-op :test-gap :il-name "testgap" :targets '() :result nil :args '()
              :effect :writes-state :boundary t :gap (lambda (i) (declare (ignore i)) *test-gap*)
              :emit (lambda (i e) (declare (ignore i e))) :encode (lambda (e i) (declare (ignore e i))))
            (register-target-impl :test-gap :arm64 :targets '("arm64_sbcl")
              :emit (lambda (i e) (declare (ignore i e))) :encode (lambda (e i) (declare (ignore e i))))
            (flet ((gapped (n)
                     (let ((*test-gap* n) (fn (first (module-funcs (parse-string *gap-il*)))))
                       (a64-backend-pipeline fn)
                       (multiple-value-bind (code syms fixups) (aenc-fn fn)
                         (declare (ignore syms))
                         (put (file "f.s") (with-output-to-string (s) (a64-be-emit-fn fn s)))
                         (uiop:run-program (list "aarch64-linux-gnu-as" (file "f.s") "-o" (file "f.o")) :error-output t)
                         (uiop:run-program (list "aarch64-linux-gnu-objcopy" "--only-section=.text" "-O" "binary" (file "f.o") (file "f.bin")))
                         (check (format nil "gap ~d: encoder vs as" n)
                                (equalp code (subseq (read-octets (file "f.bin")) 0 (length code))))
                         (values code (find :segment-gap fixups :key (lambda (f) (getf f :kind))))))))
              (multiple-value-bind (c0 r0) (gapped 0)
                (multiple-value-bind (c r) (gapped 200)
                  (check "a gap of 0 is not reported" (null r0))
                  (check "the gap is reported" (and r (= (getf r :addend) 200)))
                  (when r
                    (let ((at (getf r :offset)))
                      ;; the code before it is the control's plus a `b` over it
                      (check "the block before the gap jumps" (= (length c) (+ (length c0) 4 200)))
                      (check "the segment's code is the control's" (equalp (subseq c (+ at 200)) (subseq c0 (- at 4)))))))))
            (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
            (check "encoder" (null bad)))))
    (loop for (what text) in
          '(("a Lisp argument of class l" "export lisp function o $f(o %a) {
@s
  %x =l objbits %a
  %r =o call lisp $g(l %x)
  ret %r
}")
            ("a returned value of class l" "export lisp function l $f(o %a) {
@s
  %x =l objbits %a
  ret %x
}")
            ("a callee that is neither" "export lisp function o $f(o %a, o %b) {
@s
  %p =l add %a, 5
  %e =l load %p
  %r =o call lisp %e(env %b, o %a)
  ret %r
}")
            ("2 stack arguments, more than framearea's 1" "export lisp framearea 1 1 function o $f(o %a, o %b, o %c, o %d, o %e, o %f) {
@s
  ret %f
}")
            ("function of the C convention" "export function l $f(l %a) {
@s
  ret %a
}"))
          do (let ((e (error-of (lambda () (compile-text text)))))
               (check (format nil "refused (~a): ~a" what e) (and e (search what e)))))
    (format t "~&arm64_sbcl: ~:[FAIL~;all passed~]~%" ok)
    (uiop:quit (if ok 0 1))))
