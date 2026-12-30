;;;; amd64-sbcl-e2e.lisp --- the amd64_sbcl target's Lisp calling convention,
;;;; run natively (not upstream QBE; see src/amd64-sbcl.lisp).
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-sbcl-e2e.lisp
;;;;
;;;; `lisp` functions are compiled for amd64_sbcl and entered from C through
;;;; `call_lisp`, an assembly stub that builds the frame the same way SBCL's
;;;; call_into_lisp does: rbp = newFP, [newFP] = caller's rbp, args in
;;;; RDI/RSI/RDX, fixnum count in RCX, function in RAX.  main() checks the
;;;; results, the returned count (RCX = fixnum 1) and CF = 0, that R12/R13
;;;; survive, and that the rbp chain through Lisp frames is walkable.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(defpackage #:qbe-sbcl-e2e (:use #:cl)) (in-package #:qbe-sbcl-e2e)
;; testtrap4/8 (qbcl #27 option (c)): error-trap ops with more than two values
(load (merge-pathnames "sbcl-trap-op.lisp" (directory-namestring *load-truename*)))

(defparameter *lisp-module* "
# identity, and plain register arguments
export lisp function l $id(l %a) {
@start
  ret %a
}
export lisp function l $add3(l %a, l %b, l %c) {
@start
  %b2 =l mul %b, 2
  %c3 =l mul %c, 3
  %s =l add %a, %b2
  %t =l add %s, %c3
  ret %t
}

# stack arguments (4th and 5th) on both sides of a Lisp call
export lisp function l $sum5(l %a, l %b, l %c, l %d, l %e) {
@start
  %b2 =l mul %b, 2
  %c3 =l mul %c, 3
  %d4 =l mul %d, 4
  %e5 =l mul %e, 5
  %s1 =l add %a, %b2
  %s2 =l add %s1, %c3
  %s3 =l add %s2, %d4
  %s4 =l add %s3, %e5
  ret %s4
}
export lisp function l $via5(l %x) {
@start
  %r =l call lisp $sum5(l 1, l 2, l 3, l 4, l %x)
  %q =l add %r, %x
  ret %q
}

# values live across a call: every register is clobbered by a Lisp call
export lisp function l $clobber(l %x) {
@start
  %a =l add %x, 1
  %b =l mul %a, 3
  %c =l xor %b, 85
  %d =l add %c, %a
  %e =l mul %d, 7
  %f =l sub %e, %b
  %g =l or %f, 17
  %h =l add %g, %c
  %i =l mul %h, 5
  %j =l add %i, %d
  %k =l xor %j, %e
  %l =l add %k, %f
  %m =l add %l, %g
  %n =l add %m, %h
  ret %n
}
export lisp function l $live(l %x) {
@start
  %t1 =l add %x, 1
  %t2 =l add %x, 2
  %t3 =l add %x, 3
  %t4 =l add %x, 4
  %t5 =l add %x, 5
  %t6 =l add %x, 6
  %t7 =l add %x, 7
  %t8 =l add %x, 8
  %t9 =l add %x, 9
  %t10 =l add %x, 10
  %t11 =l add %x, 11
  %t12 =l add %x, 12
  %r =l call lisp $clobber(l %x)
  %s1 =l add %r, %t1
  %s2 =l add %s1, %t2
  %s3 =l add %s2, %t3
  %s4 =l add %s3, %t4
  %s5 =l add %s4, %t5
  %s6 =l add %s5, %t6
  %s7 =l add %s6, %t7
  %s8 =l add %s7, %t8
  %s9 =l add %s8, %t9
  %s10 =l add %s9, %t10
  %s11 =l add %s10, %t11
  %s12 =l add %s11, %t12
  ret %s12
}

# recursion through Lisp calls
export lisp function l $fib(l %n) {
@start
  %small =l csltl %n, 2
  jnz %small, @base, @rec
@base
  ret %n
@rec
  %n1 =l sub %n, 1
  %n2 =l sub %n, 2
  %a =l call lisp $fib(l %n1)
  %b =l call lisp $fib(l %n2)
  %s =l add %a, %b
  ret %s
}

# the function object rides in RAX (env); call through a register
export lisp function l $adder(env %e, l %x) {
@start
  %r =l add %e, %x
  ret %r
}
export lisp function l $viareg(l %x) {
@start
  %f =l copy $adder
  %r =l call lisp %f(env 100, l %x)
  ret %r
}

# thread / nil: R13 and R12, readable from the IL (qbcl #15)
export lisp function l $tls(l %x) {
@start
  %t =l thread
  %a =l add %t, 8
  %v =l load %a
  %b =l add %t, 16
  storel %x, %b
  %s =l add %v, %x
  ret %s
}
export lisp function l $tlsacross(l %x) {
@start
  %t1 =l thread
  %r =l call lisp $id(l %x)
  %t2 =l thread
  %d =l sub %t2, %t1
  %s =l add %d, %r
  ret %s
}
export lisp function l $isnil(l %x) {
@start
  %n =l nil
  %e =l ceql %x, %n
  ret %e
}

# multiple values and the argument count (qbcl #14)
export lisp function l $three(l %a) {
@start
  %b =l add %a, 1
  %c =l add %a, 2
  lispsetval 1, %b
  lispsetval 2, %c
  lispsetcount 6
  ret %a
}
export lisp function l $recv3(l %x) {
@start
  %v0 =l call lisp $three(l %x)
  %x2 =l mul %x, 1000
  %v1 =l lispval %v0, 1
  %v2 =l lispval %v0, 2
  %n =l lispcount %v0
  %s1 =l add %v0, %v1
  %s2 =l add %s1, %v2
  %s3 =l add %s2, %n
  %s4 =l add %s3, %x2
  ret %s4
}
# a Lisp call whose callee returns multiple values (CF set) resets rsp to
# RBX, the rsp before the callee's frame (`cmovcq %rbx, %rsp`).  $three's
# values are all in registers, so its rsp is already right and this checks
# that the reset to its RBX keeps it so (sp_now reads the same after 1 and
# 1000 calls).  A callee that leaves values on the stack (SBCL's
# return-multiple, 4+ values) is exercised from qbcl's spike (q_mv_loop).
export lisp function l $mvloop(l %n) {
@start
  %s0 =l call $sp_now()
  jmp @loop
@loop
  %i =l phi @start %n, @body %i1
  jnz %i, @body, @done
@body
  %v =l call lisp $three(l %i)
  %i1 =l sub %i, 1
  jmp @loop
@done
  %s1 =l call $sp_now()
  %d =l sub %s0, %s1
  ret %d
}
export lisp function l $argc(l %a) {
@start
  %n =l lispargc
  ret %n
}
# A run-time `lispsetcount` is refused (qbcl #17, the rsp audit): the plain
# return leaves rsp at the frame's top, so values 4 and up would sit below
# rsp.  See *refused-modules* below.

# &more (qbcl #17): the prologue moves the arguments past the fixed ones
# below the frame; six values live across a call make the frame's slots
# overlap where the caller put the stack arguments.
export lisp function l $more0() {
@start
  %ctx =l moreargs 0
  %argc =l lispargc
  %k =l sub %argc, 0
  %pos =w csgtl %k, 0
  jnz %pos, @have, @none
@none
  %k0 =l copy 0
  jmp @go
@have
  %k1 =l shr %k, 1
  jmp @go
@go
  %cnt =l phi @none %k0, @have %k1
  %jm1 =l mul %cnt, 1
  %j1 =l add %jm1, 1
  %jm2 =l mul %cnt, 2
  %j2 =l add %jm2, 2
  %jm3 =l mul %cnt, 3
  %j3 =l add %jm3, 3
  %jm4 =l mul %cnt, 4
  %j4 =l add %jm4, 4
  %jm5 =l mul %cnt, 5
  %j5 =l add %jm5, 5
  %jm6 =l mul %cnt, 6
  %j6 =l add %jm6, 6
  %fw =l call lisp $id(l 0)
  jmp @loop
@loop
  %i =l phi @go 0, @body %i1
  %s =l phi @go 0, @body %s1
  %more =w csltl %i, %cnt
  jnz %more, @body, @done
@body
  %off =l mul %i, 8
  %p =l sub %ctx, %off
  %v =l load %p
  %w =l add %i, 1
  %vw =l mul %v, %w
  %s1 =l add %s, %vw
  %i1 =l add %i, 1
  jmp @loop
@done
  %r0 =l mul %fw, 1000000
  %c4 =l mul %cnt, 10000
  %r1 =l add %r0, %c4
  %r2 =l add %r1, %s
  %q1 =l add %r2, %j1
  %q2 =l add %q1, %j2
  %q3 =l add %q2, %j3
  %q4 =l add %q3, %j4
  %q5 =l add %q4, %j5
  %q6 =l add %q5, %j6
  ret %q6
}
export lisp function l $more1(l %a) {
@start
  %ctx =l moreargs 1
  %argc =l lispargc
  %k =l sub %argc, 2
  %pos =w csgtl %k, 0
  jnz %pos, @have, @none
@none
  %k0 =l copy 0
  jmp @go
@have
  %k1 =l shr %k, 1
  jmp @go
@go
  %cnt =l phi @none %k0, @have %k1
  %jm1 =l mul %a, 1
  %j1 =l add %jm1, 1
  %jm2 =l mul %a, 2
  %j2 =l add %jm2, 2
  %jm3 =l mul %a, 3
  %j3 =l add %jm3, 3
  %jm4 =l mul %a, 4
  %j4 =l add %jm4, 4
  %jm5 =l mul %a, 5
  %j5 =l add %jm5, 5
  %jm6 =l mul %a, 6
  %j6 =l add %jm6, 6
  %fw =l call lisp $id(l %a)
  jmp @loop
@loop
  %i =l phi @go 0, @body %i1
  %s =l phi @go 0, @body %s1
  %more =w csltl %i, %cnt
  jnz %more, @body, @done
@body
  %off =l mul %i, 8
  %p =l sub %ctx, %off
  %v =l load %p
  %w =l add %i, 1
  %vw =l mul %v, %w
  %s1 =l add %s, %vw
  %i1 =l add %i, 1
  jmp @loop
@done
  %r0 =l mul %fw, 1000000
  %c4 =l mul %cnt, 10000
  %r1 =l add %r0, %c4
  %r2 =l add %r1, %s
  %q1 =l add %r2, %j1
  %q2 =l add %q1, %j2
  %q3 =l add %q2, %j3
  %q4 =l add %q3, %j4
  %q5 =l add %q4, %j5
  %q6 =l add %q5, %j6
  ret %q6
}
export lisp function l $more4(l %a, l %b, l %c, l %d) {
@start
  %ctx =l moreargs 4
  %argc =l lispargc
  %k =l sub %argc, 8
  %pos =w csgtl %k, 0
  jnz %pos, @have, @none
@none
  %k0 =l copy 0
  jmp @go
@have
  %k1 =l shr %k, 1
  jmp @go
@go
  %cnt =l phi @none %k0, @have %k1
  %jm1 =l mul %a, 1
  %j1 =l add %jm1, 1
  %jm2 =l mul %a, 2
  %j2 =l add %jm2, 2
  %jm3 =l mul %a, 3
  %j3 =l add %jm3, 3
  %jm4 =l mul %a, 4
  %j4 =l add %jm4, 4
  %jm5 =l mul %a, 5
  %j5 =l add %jm5, 5
  %jm6 =l mul %a, 6
  %j6 =l add %jm6, 6
  %b2 =l mul %b, 2
  %c3 =l mul %c, 3
  %d4 =l mul %d, 4
  %f1 =l add %a, %b2
  %f2 =l add %f1, %c3
  %f3 =l add %f2, %d4
  %fw =l call lisp $id(l %f3)
  jmp @loop
@loop
  %i =l phi @go 0, @body %i1
  %s =l phi @go 0, @body %s1
  %more =w csltl %i, %cnt
  jnz %more, @body, @done
@body
  %off =l mul %i, 8
  %p =l sub %ctx, %off
  %v =l load %p
  %w =l add %i, 1
  %vw =l mul %v, %w
  %s1 =l add %s, %vw
  %i1 =l add %i, 1
  jmp @loop
@done
  %r0 =l mul %fw, 1000000
  %c4 =l mul %cnt, 10000
  %r1 =l add %r0, %c4
  %r2 =l add %r1, %s
  %q1 =l add %r2, %j1
  %q2 =l add %q1, %j2
  %q3 =l add %q2, %j3
  %q4 =l add %q3, %j4
  %q5 =l add %q4, %j5
  %q6 =l add %q5, %j6
  ret %q6
}
export lisp function l $m1_7(l %x) {
@start
  %r =l call lisp $more1(l %x, l 2, l 3, l 4, l 5, l 6, l 7)
  ret %r
}
export lisp function l $m1_1(l %x) {
@start
  %r =l call lisp $more1(l %x)
  ret %r
}
export lisp function l $m0_5(l %x) {
@start
  %r =l call lisp $more0(l %x, l 2, l 3, l 4, l 5)
  ret %r
}
export lisp function l $m0_9(l %x) {
@start
  %r =l call lisp $more0(l %x, l 2, l 3, l 4, l 5, l 6, l 7, l 8, l 9)
  ret %r
}
export lisp function l $m4_9(l %x) {
@start
  %r =l call lisp $more4(l %x, l 2, l 3, l 4, l 5, l 6, l 7, l 8, l 9)
  ret %r
}
export lisp function l $m4_4(l %x) {
@start
  %r =l call lisp $more4(l %x, l 2, l 3, l 4)
  ret %r
}
export lisp function l $m4_12(l %x) {
@start
  %r =l call lisp $more4(l %x, l 2, l 3, l 4, l 5, l 6, l 7, l 8, l 9, l 10, l 11, l 12)
  ret %r
}
# `argcheck` (qbcl #11, SBCL-EXTENSIONS.md A11): the argument count checked in
# the prologue, before rsp moves; a wrong count reaches @bad with the state the
# caller left (RCX, RDI/RSI/RDX, RAX, the stack arguments, rsp), which the
# SIGTRAP handler of the trap driver checks.  One function per compare form:
# exact (cmp / test, jne), a range (lea + cmp, ja; cmp, ja from 0), a minimum
# only (test, je; cmp, jb; before the &more copy).  The bodies move the
# arguments around first, as a translated XEP does.
export lisp function l $ac2(l %a, l %b) {
@start
  argcheck 2, 2, @bad, @ok
@ok
  %r =l call lisp $add3(l %b, l %a, l 1)
  ret %r
@bad
  testargtrap
  hlt
}
export lisp function l $ac5(l %a, l %b, l %c, l %d, l %e) {
@start
  argcheck 5, 5, @bad, @ok
@ok
  %r =l call lisp $sum5(l %e, l %d, l %c, l %b, l %a)
  ret %r
@bad
  testargtrap
  hlt
}
export lisp function l $ac0() {
@start
  argcheck 0, 0, @bad, @ok
@ok
  ret 7
@bad
  testargtrap
  hlt
}
export lisp function l $acr(l %a, l %b, l %c) {
@start
  %n =l lispargc
  argcheck 1, 3, @bad, @ok
@ok
  %s =l add %n, %a
  ret %s
@bad
  testargtrap
  hlt
}
export lisp function l $acz(l %a, l %b) {
@start
  %n =l lispargc
  argcheck 0, 2, @bad, @ok
@ok
  ret %n
@bad
  testargtrap
  hlt
}
export lisp function l $acm(l %a) {
@start
  %n =l lispargc
  %m =l moreargs 1
  argcheck 1, @bad, @ok
@ok
  %s =l add %n, %a
  ret %s
@bad
  testargtrap
  hlt
}
export lisp function l $acm2(l %a, l %b) {
@start
  %n =l lispargc
  %m =l moreargs 2
  argcheck 2, @bad, @ok
@ok
  %r =l call lisp $add3(l %b, l %a, l %n)
  ret %r
@bad
  testargtrap
  hlt
}
# `holdargs` (qbcl #11, SBCL-EXTENSIONS.md A12): the arguments and the count
# keep the homes the caller passed them in through the entry's range (up to
# `testlamstart`), whatever the register pressure there (the test reads every
# value computed there); a trap in the range (a = 7777) sees RCX, RDI/RSI/RDX and the stack arguments as the caller left
# them.  hdm's range calls (every register is written), so qbe-cl moves its
# homes to slots of their own first: the trap reads them at the offsets the
# encoder reports (trap-table-c).
export lisp holdargs 5 count function l $hd5(l %a, l %b, l %c, l %d, l %e) {
@start
  %n =l lispargc
  argcheck 5, 5, @bad, @ok
@ok
  %x1 =l add %a, 1
  %x2 =l mul %b, 3
  %x3 =l add %c, %x1
  %x4 =l xor %d, %x2
  %x5 =l sub %e, %x3
  %x6 =l add %x1, %x2
  %x7 =l mul %x3, %x4
  %x8 =l add %x5, %x6
  %x9 =l xor %x7, %x8
  %x10 =l add %x9, %n
  %s1 =l add %x1, %x2
  %s2 =l add %s1, %x3
  %s3 =l add %s2, %x4
  %s4 =l add %s3, %x5
  %s5 =l add %s4, %x6
  %s6 =l add %s5, %x7
  %s7 =l add %s6, %x8
  %s8 =l add %s7, %x9
  %s =l add %s8, %x10
  %u =l xor %a, 7777
  %v =l mul %u, %s
  %t1 =l ceql %v, 0
  jnz %t1, @trap, @body
@trap
  testargtrap
  hlt
@body
  testlamstart
  %r =l call lisp $sum5(l %e, l %d, l %c, l %b, l %a)
  %q =l add %r, %s
  ret %q
@bad
  testargtrap
  hlt
}
export lisp holdargs 3 count function l $hdm(l %a, l %b, l %c) {
@start
  %n =l lispargc
  argcheck 3, 3, @bad, @ok
@ok
  %y =l call lisp $add3(l %c, l %b, l %a)
  %t1 =l ceql %a, 7777
  jnz %t1, @trap, @body
@trap
  testargtrap
  hlt
@body
  testlamstart
  %q =l add %y, %n
  ret %q
@bad
  testargtrap
  hlt
}
# hdel: a segment that does not end the range (testelsstart, as an entry's own
# elsewhere code) is in it: its call moves the homes, and it may jump back.
export lisp holdargs 2 function l $hdel(l %a, l %b) {
@start
  argcheck 2, 2, @bad, @ok
@ok
  %c =l ceql %a, 0
  jnz %c, @slow, @join
@join
  %z =l phi @ok 1, @slow %y
  %t1 =l ceql %b, 7777
  jnz %t1, @trap, @body
@trap
  testargtrap
  hlt
@body
  testlamstart
  %r =l add %a, %b
  %q =l add %r, %z
  ret %q
@slow
  testelsstart
  %y =l call lisp $id(l %b)
  jmp @join
@bad
  testargtrap
  hlt
}
# `call lisp pushed` (qbcl #31, SBCL's CALL-VARIABLE): N values pushed below
# %st (value i at [%st-8(i+1)], i+2 here) become %fn's arguments in place.
# The callee pops them: rsp must be back at %st after the call, which the
# result checks (a difference adds 10^9 per byte).
export lisp function l $pushcall(l %fn, l %n) {
@start
  %st =l getsp
  %nb =l mul %n, 8
  %p =l sub %st, %nb
  setsp %p
  jmp @loop
@loop
  %i =l phi @start 0, @body %i1
  %c =w csltl %i, %n
  jnz %c, @body, @call
@body
  %v =l add %i, 2
  %o =l mul %i, 8
  %a0 =l sub %st, %o
  %a =l sub %a0, 8
  storel %v, %a
  %i1 =l add %i, 1
  jmp @loop
@call
  %r =l call lisp pushed %fn(env %fn, l %st)
  %sp1 =l getsp
  %d =l sub %st, %sp1
  %d9 =l mul %d, 1000000000
  %u =l add %r, %d9
  setsp %st
  ret %u
}
# ... and receiving unknown values from it: one value pushed, $three returns
# three.  Their start must be %st (the pushed value was popped by the call).
export lisp function l $pushmv(l %x) {
@start
  %st =l getsp
  %p =l sub %st, 8
  setsp %p
  storel %x, %p
  %r =l call lisp pushed $three(l %st)
  %s =l lispmvstart %r
  %ct =l lispcount %r
  %k =l sar %ct, 1
  jmp @loop
@loop
  %i =l phi @start 0, @body %i1
  %acc =l phi @start 0, @body %acc1
  %c =w csltl %i, %k
  jnz %c, @body, @done
@body
  %o =l mul %i, 8
  %a0 =l sub %s, %o
  %a =l sub %a0, 8
  %v =l load %a
  %acc1 =l add %acc, %v
  %i1 =l add %i, 1
  jmp @loop
@done
  setsp %s
  %sp2 =l getsp
  %d =l sub %st, %sp2
  %d9 =l mul %d, 1000000000
  %ct3 =l mul %ct, 1000
  %t =l add %acc, %ct3
  %u =l add %t, %d9
  ret %u
}


# Entering Lisp from C, written in IL instead of assembly (qbcl #25): a SysV
# function that sets R13/R12 for Lisp, calls with the Lisp convention, and
# puts the caller's R13/R12 back.  The count is a run-time value, so there is
# one call per count.  It records what the assembly stub records (but not CF,
# which the IL cannot read).
export function l $call_lisp_il(l %fn, l %a0, l %a1, l %a2, l %nargs, l %thread, l %nilv) {
@start
  %oth =l thread
  %onil =l nil
  setthread %thread
  setnil %nilv
  %is0 =l ceql %nargs, 0
  jnz %is0, @c0, @n1
@n1
  %is1 =l ceql %nargs, 1
  jnz %is1, @c1, @n2
@n2
  %is2 =l ceql %nargs, 2
  jnz %is2, @c2, @c3
@c0
  %r0 =l call lisp %fn(env %fn)
  %k0 =l lispcount %r0
  jmp @done
@c1
  %r1 =l call lisp %fn(env %fn, l %a0)
  %k1 =l lispcount %r1
  jmp @done
@c2
  %r2 =l call lisp %fn(env %fn, l %a0, l %a1)
  %k2 =l lispcount %r2
  jmp @done
@c3
  %r3 =l call lisp %fn(env %fn, l %a0, l %a1, l %a2)
  %k3 =l lispcount %r3
  jmp @done
@done
  %r =l phi @c0 %r0, @c1 %r1, @c2 %r2, @c3 %r3
  %k =l phi @c0 %k0, @c1 %k1, @c2 %k2, @c3 %k3
  storel %k, $last_count
  %t13 =l thread
  %t12 =l nil
  storel %t13, $last_r13
  storel %t12, $last_r12
  setthread %oth
  setnil %onil
  ret %r
}

# tail calls (qbcl #16): even/odd bounce ten million times, which would run
# out of stack if each call kept a frame
export lisp function l $even(l %n) {
@start
  jnz %n, @rec, @yes
@yes
  ret 1
@rec
  %m =l sub %n, 1
  %r =l call lisp tail $odd(l %m)
  ret %r
}
export lisp function l $odd(l %n) {
@start
  jnz %n, @rec, @no
@no
  ret 0
@rec
  %m =l sub %n, 1
  %r =l call lisp tail $even(l %m)
  ret %r
}
# more stack arguments going out than coming in (1 in, 5 out) ...
export lisp function l $tail5(l %x) {
@start
  %r =l call lisp tail $sum5(l 1, l 2, l 3, l 4, l %x)
  ret %r
}
# ... and fewer (5 in, 1 out), using the incoming stack arguments first
export lisp function l $tail_from5(l %a, l %b, l %c, l %d, l %e) {
@start
  %s =l add %d, %e
  %r =l call lisp tail $id(l %s)
  ret %r
}
export lisp function l $call_from5(l %x) {
@start
  %r =l call lisp $tail_from5(l 1, l 2, l 3, l 4, l %x)
  ret %r
}
# through a register, with the function object in RAX
export lisp function l $tailreg(l %x) {
@start
  %f =l copy $adder
  %r =l call lisp tail %f(env 100, l %x)
  ret %r
}
# gcm's sink copies a cheap address (%a) into the tail call's block, and with
# it a dead copy of the value it is computed from (%p); that copy landed after
# the `call lisp tail`, which must stay last, and the abi refused the function
# (qbcl P3).  Compiled (and encoded) only; nothing calls it.
export lisp function l $sinktail(l %x) {
@start
  %p =l or %x, 7
  %a =l add %p, 1
  %w =l load %a
  jnz %w, @t, @f
@f
  ret 0
@t
  storel 5, %x
  %v =l load %a
  %r =l call lisp tail $id(l %v)
  ret %r
}
# a constant wider than imm32 (SBCL's T, 0x5200000fff1f) joined by a phi and
# live across Lisp calls: rega writes the phi's copy straight into the spill
# slot.  The encoder stored it as `movq $imm32, slot` (sign-extending 0xfff1f,
# dropping the high half); emit.c uses two movl (low, then high at 4+slot).
# qbcl P3's IL for ansi-test MACROLET.22A, (destructuring-bind (&optional
# ((y z) '(2 3) y-z-p)) ...), with its error traps made into hlt, its calls
# into $id and its allocation into adds.  Compiled (and encoded) only.
export lisp function l $bigslot(l %p0) {
@b10
  %argc =l lispargc
  %nilv =l nil
  %vlo1 =w csltl %argc, 2
  %vhi1 =w csgtl %argc, 2
  %vbad1 =w or %vlo1, %vhi1
  jnz %vbad1, @argerr, @b10_v1
@b10_v1
  %t10 =l copy %p0
  %t3 =l copy %t10
  jmp @b9
@b9
  %t29.th =l thread
  %t29.a =l add %t29.th, 16
  %t29 =l load %t29.a
  %k1 =l copy 400
  %t35 =l call lisp $id(l %t3)
  %t11 =l copy %t35
  %c11 =w ceql %t11, %nilv
  jnz %c11, @b8, @b7
@b7
  %ty3 =l and %t11, 15
  %c11 =w ceql %ty3, 7
  jnz %c11, @b6, @b0
@b6
  %sla4 =l add %t11, -7
  %t12 =l load %sla4
  %t13 =l copy %t12
  %t14 =l copy 90159954525983
  jmp @b5
@b5
  %t7 =l copy %t13
  %t8 =l copy %t14
  %k2 =l copy 500
  %t55 =l call lisp $id(l %t7)
  %t15 =l copy %t55
  %t6 =l copy %t15
  %ty6 =l and %t6, 15
  %c6 =w ceql %ty6, 7
  jnz %c6, @b4, @b1
@b4
  %sla7 =l add %t6, -7
  %t19 =l load %sla7
  %sla8 =l add %t6, 1
  %t17 =l load %sla8
  %t6 =l copy %t17
  %ty9 =l and %t6, 15
  %c6 =w ceql %ty9, 7
  jnz %c6, @b3, @b2
@b2
  hlt
@b3
  %sla10 =l add %t6, -7
  %t20 =l load %sla10
  %x1 =l add %t19, %t20
  %x =l add %x1, %t8
  ret %x
@b1
  hlt
@b0
  hlt
@b8
  %k3 =l copy 600
  %t13 =l copy %k3
  %t14 =l copy %nilv
  jmp @b5
@argerr
  hlt
}
# UNDEF (a temp read where no definition reaches it) as an operand: %v is
# defined only when %c is nonzero, and read only then, but SSA gives the other
# path an UNDEF phi argument.  UNDEF was a constant kind that isel, the emitter
# and the encoder rejected (qbcl P5 self-build measure, %FILE-ERROR: enc: TODO
# copy rcx <- UNDEF); upstream it is con[0], the integer 0xdeaddead.
export lisp function l $undefcopy(l %c, l %x) {
@start
  jnz %c, @a, @b
@a
  %v =l add %x, 1
  jmp @j
@b
  jmp @j
@j
  %d =l add %x, 5
  jnz %c, @use, @skip
@use
  %r =l call lisp $id(l %v)
  %r2 =l add %r, %d
  ret %r2
@skip
  ret %d
}
# float operations on constants are not folded on amd64_sbcl (qbcl #31): the
# instruction runs, so its trap and rounding follow the run-time MXCSR as in
# stock SBCL.  The result comes back as its bits.  Constants as literals and
# as a cast of integer bits (the form qbcl's spike emits).
export lisp function l $fdivc() {
@start
  %q =s div s_1, s_2
  %k =w cast %q
  %r =l extuw %k
  ret %r
}
export lisp function l $fcastdiv() {
@start
  %ka =w copy 1065353216
  %kb =w copy 1073741824
  %a =s cast %ka
  %b =s cast %kb
  %q =s div %a, %b
  %k =w cast %q
  %r =l extuw %k
  ret %r
}
export lisp function l $dcastadd() {
@start
  %ka =l copy 4607182418800017408
  %kb =l copy 4611686018427387904
  %a =d cast %ka
  %b =d cast %kb
  %s =d add %a, %b
  %r =l cast %s
  ret %r
}
export lisp function l $fcastlt() {
@start
  %ka =w copy 3212836864
  %kb =w copy 1065353216
  %a =s cast %ka
  %b =s cast %kb
  %c =w clts %a, %b
  %r =l extuw %c
  ret %r
}
export lisp function l $dtoic() {
@start
  %r =l dtosi d_-7.5
  ret %r
}
# context marks (qbcl #31, ins-ctx): each marked instruction reports its SSE
# instruction's start and final operand locations (check-contexts below); the
# code is the same as without the marks (amd64-sbcl-encode compares it with `as`).
# A constant arg0 (div) is loaded by the two-address copy, a constant arg1 (mul)
# stays a RIP operand; the compare's mark goes on its ucomisd.
export lisp function l $ctxarith(l %x) {
@start
  %a =d sltof %x ctx 1
  %b =d div d_1, %a ctx 2
  %c =d mul %a, d_3 ctx 3
  %d =d sub %c, %b ctx 4
  %e =s truncd %d ctx 5
  %f =d exts %e ctx 6
  %g =w ceqd %f, %d ctx 7
  %h =l dtosi %f ctx 8
  %gl =l extuw %g
  %r =l add %h, %gl
  ret %r
}
# eighteen live doubles: some mulsd read a spill slot directly (a :frame operand)
export lisp function l $ctxpress(l %x) {
@start
  %i0 =l add %x, 1
  %v0 =d sltof %i0
  %i1 =l add %x, 2
  %v1 =d sltof %i1
  %i2 =l add %x, 3
  %v2 =d sltof %i2
  %i3 =l add %x, 4
  %v3 =d sltof %i3
  %i4 =l add %x, 5
  %v4 =d sltof %i4
  %i5 =l add %x, 6
  %v5 =d sltof %i5
  %i6 =l add %x, 7
  %v6 =d sltof %i6
  %i7 =l add %x, 8
  %v7 =d sltof %i7
  %i8 =l add %x, 9
  %v8 =d sltof %i8
  %i9 =l add %x, 10
  %v9 =d sltof %i9
  %i10 =l add %x, 11
  %v10 =d sltof %i10
  %i11 =l add %x, 12
  %v11 =d sltof %i11
  %i12 =l add %x, 13
  %v12 =d sltof %i12
  %i13 =l add %x, 14
  %v13 =d sltof %i13
  %i14 =l add %x, 15
  %v14 =d sltof %i14
  %i15 =l add %x, 16
  %v15 =d sltof %i15
  %i16 =l add %x, 17
  %v16 =d sltof %i16
  %i17 =l add %x, 18
  %v17 =d sltof %i17
  %q0 =d mul %v0, %v7 ctx 20
  %q1 =d mul %v1, %v8 ctx 21
  %q2 =d mul %v2, %v9 ctx 22
  %q3 =d mul %v3, %v10 ctx 23
  %q4 =d mul %v4, %v11 ctx 24
  %q5 =d mul %v5, %v12 ctx 25
  %q6 =d mul %v6, %v13 ctx 26
  %q7 =d mul %v7, %v14 ctx 27
  %q8 =d mul %v8, %v15 ctx 28
  %q9 =d mul %v9, %v16 ctx 29
  %q10 =d mul %v10, %v17 ctx 30
  %q11 =d mul %v11, %v0 ctx 31
  %q12 =d mul %v12, %v1 ctx 32
  %q13 =d mul %v13, %v2 ctx 33
  %q14 =d mul %v14, %v3 ctx 34
  %q15 =d mul %v15, %v4 ctx 35
  %q16 =d mul %v16, %v5 ctx 36
  %q17 =d mul %v17, %v6 ctx 37
  %a1 =d add %q0, %q1
  %a2 =d add %a1, %q2
  %a3 =d add %a2, %q3
  %a4 =d add %a3, %q4
  %a5 =d add %a4, %q5
  %a6 =d add %a5, %q6
  %a7 =d add %a6, %q7
  %a8 =d add %a7, %q8
  %a9 =d add %a8, %q9
  %a10 =d add %a9, %q10
  %a11 =d add %a10, %q11
  %a12 =d add %a11, %q12
  %a13 =d add %a12, %q13
  %a14 =d add %a13, %q14
  %a15 =d add %a14, %q15
  %a16 =d add %a15, %q16
  %a17 =d add %a16, %q17
  %b0 =d add %a17, %v0
  %b1 =d add %b0, %v1
  %b2 =d add %b1, %v2
  %b3 =d add %b2, %v3
  %b4 =d add %b3, %v4
  %b5 =d add %b4, %v5
  %b6 =d add %b5, %v6
  %b7 =d add %b6, %v7
  %b8 =d add %b7, %v8
  %b9 =d add %b8, %v9
  %b10 =d add %b9, %v10
  %b11 =d add %b10, %v11
  %b12 =d add %b11, %v12
  %b13 =d add %b12, %v13
  %b14 =d add %b13, %v14
  %b15 =d add %b14, %v15
  %b16 =d add %b15, %v16
  %b17 =d add %b16, %v17
  %r =l dtosi %b17
  ret %r
}
# eighteen live singles in a lisp function: each spilled single has an 8-byte
# slot of its own (spill.lisp sp-slot8-p, qbcl #31), so every mulss slot
# operand is word-aligned and nameable as an SBCL single-stack slot
export lisp function l $ctxpresss(l %x) {
@start
  %i0 =l add %x, 1
  %v0 =s sltof %i0
  %i1 =l add %x, 2
  %v1 =s sltof %i1
  %i2 =l add %x, 3
  %v2 =s sltof %i2
  %i3 =l add %x, 4
  %v3 =s sltof %i3
  %i4 =l add %x, 5
  %v4 =s sltof %i4
  %i5 =l add %x, 6
  %v5 =s sltof %i5
  %i6 =l add %x, 7
  %v6 =s sltof %i6
  %i7 =l add %x, 8
  %v7 =s sltof %i7
  %i8 =l add %x, 9
  %v8 =s sltof %i8
  %i9 =l add %x, 10
  %v9 =s sltof %i9
  %i10 =l add %x, 11
  %v10 =s sltof %i10
  %i11 =l add %x, 12
  %v11 =s sltof %i11
  %i12 =l add %x, 13
  %v12 =s sltof %i12
  %i13 =l add %x, 14
  %v13 =s sltof %i13
  %i14 =l add %x, 15
  %v14 =s sltof %i14
  %i15 =l add %x, 16
  %v15 =s sltof %i15
  %i16 =l add %x, 17
  %v16 =s sltof %i16
  %i17 =l add %x, 18
  %v17 =s sltof %i17
  %q0 =s mul %v0, %v7 ctx 40
  %q1 =s mul %v1, %v8 ctx 41
  %q2 =s mul %v2, %v9 ctx 42
  %q3 =s mul %v3, %v10 ctx 43
  %q4 =s mul %v4, %v11 ctx 44
  %q5 =s mul %v5, %v12 ctx 45
  %q6 =s mul %v6, %v13 ctx 46
  %q7 =s mul %v7, %v14 ctx 47
  %q8 =s mul %v8, %v15 ctx 48
  %q9 =s mul %v9, %v16 ctx 49
  %q10 =s mul %v10, %v17 ctx 50
  %q11 =s mul %v11, %v0 ctx 51
  %q12 =s mul %v12, %v1 ctx 52
  %q13 =s mul %v13, %v2 ctx 53
  %q14 =s mul %v14, %v3 ctx 54
  %q15 =s mul %v15, %v4 ctx 55
  %q16 =s mul %v16, %v5 ctx 56
  %q17 =s mul %v17, %v6 ctx 57
  %a1 =s add %q0, %q1
  %a2 =s add %a1, %q2
  %a3 =s add %a2, %q3
  %a4 =s add %a3, %q4
  %a5 =s add %a4, %q5
  %a6 =s add %a5, %q6
  %a7 =s add %a6, %q7
  %a8 =s add %a7, %q8
  %a9 =s add %a8, %q9
  %a10 =s add %a9, %q10
  %a11 =s add %a10, %q11
  %a12 =s add %a11, %q12
  %a13 =s add %a12, %q13
  %a14 =s add %a13, %q14
  %a15 =s add %a14, %q15
  %a16 =s add %a15, %q16
  %a17 =s add %a16, %q17
  %b0 =s add %a17, %v0
  %b1 =s add %b0, %v1
  %b2 =s add %b1, %v2
  %b3 =s add %b2, %v3
  %b4 =s add %b3, %v4
  %b5 =s add %b4, %v5
  %b6 =s add %b5, %v6
  %b7 =s add %b6, %v7
  %b8 =s add %b7, %v8
  %b9 =s add %b8, %v9
  %b10 =s add %b9, %v10
  %b11 =s add %b10, %v11
  %b12 =s add %b11, %v12
  %b13 =s add %b12, %v13
  %b14 =s add %b13, %v14
  %b15 =s add %b14, %v15
  %b16 =s add %b15, %v16
  %b17 =s add %b16, %v17
  %r =l stosi %b17
  ret %r
}
# the same in a C function: 4-byte single slots still pack two to a unit
export function l $spillsc(l %x) {
@start
  %i0 =l add %x, 1
  %v0 =s sltof %i0
  %i1 =l add %x, 2
  %v1 =s sltof %i1
  %i2 =l add %x, 3
  %v2 =s sltof %i2
  %i3 =l add %x, 4
  %v3 =s sltof %i3
  %i4 =l add %x, 5
  %v4 =s sltof %i4
  %i5 =l add %x, 6
  %v5 =s sltof %i5
  %i6 =l add %x, 7
  %v6 =s sltof %i6
  %i7 =l add %x, 8
  %v7 =s sltof %i7
  %i8 =l add %x, 9
  %v8 =s sltof %i8
  %i9 =l add %x, 10
  %v9 =s sltof %i9
  %i10 =l add %x, 11
  %v10 =s sltof %i10
  %i11 =l add %x, 12
  %v11 =s sltof %i11
  %i12 =l add %x, 13
  %v12 =s sltof %i12
  %i13 =l add %x, 14
  %v13 =s sltof %i13
  %i14 =l add %x, 15
  %v14 =s sltof %i14
  %i15 =l add %x, 16
  %v15 =s sltof %i15
  %i16 =l add %x, 17
  %v16 =s sltof %i16
  %i17 =l add %x, 18
  %v17 =s sltof %i17
  %q0 =s mul %v0, %v7
  %q1 =s mul %v1, %v8
  %q2 =s mul %v2, %v9
  %q3 =s mul %v3, %v10
  %q4 =s mul %v4, %v11
  %q5 =s mul %v5, %v12
  %q6 =s mul %v6, %v13
  %q7 =s mul %v7, %v14
  %q8 =s mul %v8, %v15
  %q9 =s mul %v9, %v16
  %q10 =s mul %v10, %v17
  %q11 =s mul %v11, %v0
  %q12 =s mul %v12, %v1
  %q13 =s mul %v13, %v2
  %q14 =s mul %v14, %v3
  %q15 =s mul %v15, %v4
  %q16 =s mul %v16, %v5
  %q17 =s mul %v17, %v6
  %a1 =s add %q0, %q1
  %a2 =s add %a1, %q2
  %a3 =s add %a2, %q3
  %a4 =s add %a3, %q4
  %a5 =s add %a4, %q5
  %a6 =s add %a5, %q6
  %a7 =s add %a6, %q7
  %a8 =s add %a7, %q8
  %a9 =s add %a8, %q9
  %a10 =s add %a9, %q10
  %a11 =s add %a10, %q11
  %a12 =s add %a11, %q12
  %a13 =s add %a12, %q13
  %a14 =s add %a13, %q14
  %a15 =s add %a14, %q15
  %a16 =s add %a15, %q16
  %a17 =s add %a16, %q17
  %b0 =s add %a17, %v0
  %b1 =s add %b0, %v1
  %b2 =s add %b1, %v2
  %b3 =s add %b2, %v3
  %b4 =s add %b3, %v4
  %b5 =s add %b4, %v5
  %b6 =s add %b5, %v6
  %b7 =s add %b6, %v7
  %b8 =s add %b7, %v8
  %b9 =s add %b8, %v9
  %b10 =s add %b9, %v10
  %b11 =s add %b10, %v11
  %b12 =s add %b11, %v12
  %b13 =s add %b12, %v13
  %b14 =s add %b13, %v14
  %b15 =s add %b14, %v15
  %b16 =s add %b15, %v16
  %b17 =s add %b16, %v17
  %r =l stosi %b17
  ret %r
}
# imul with a spill-slot source under register pressure: `imulq -40(%rbp), %r15`,
# which the encoder lacked (0F AF over memory).  A qbcl P3 component in
# alieneval.lisp fell back to stock with enc: TODO.  Compiled (and encoded) only.
export lisp function l $mulslot(l %a, l %b) {
@start
  %v0 =l add %a, 1
  %v1 =l add %a, 2
  %v2 =l add %a, 3
  %v3 =l add %a, 4
  %v4 =l add %a, 5
  %v5 =l add %a, 6
  %v6 =l add %a, 7
  %v7 =l add %a, 8
  %v8 =l add %a, 9
  %v9 =l add %a, 10
  %v10 =l add %a, 11
  %v11 =l add %a, 12
  %v12 =l add %a, 13
  %v13 =l add %a, 14
  %v14 =l add %a, 15
  %v15 =l add %a, 16
  %v16 =l add %a, 17
  %v17 =l add %a, 18
  %v18 =l add %a, 19
  %v19 =l add %a, 20
  %acc0 =l copy %b
  %acc1 =l mul %acc0, %v0
  %acc2 =l mul %acc1, %v1
  %acc3 =l mul %acc2, %v2
  %acc4 =l mul %acc3, %v3
  %acc5 =l mul %acc4, %v4
  %acc6 =l mul %acc5, %v5
  %acc7 =l mul %acc6, %v6
  %acc8 =l mul %acc7, %v7
  %acc9 =l mul %acc8, %v8
  %acc10 =l mul %acc9, %v9
  %acc11 =l mul %acc10, %v10
  %acc12 =l mul %acc11, %v11
  %acc13 =l mul %acc12, %v12
  %acc14 =l mul %acc13, %v13
  %acc15 =l mul %acc14, %v14
  %acc16 =l mul %acc15, %v15
  %acc17 =l mul %acc16, %v16
  %acc18 =l mul %acc17, %v17
  %acc19 =l mul %acc18, %v18
  %acc20 =l mul %acc19, %v19
  %acc21 =l mul %acc20, %v19
  %acc22 =l mul %acc21, %v18
  %acc23 =l mul %acc22, %v17
  %acc24 =l mul %acc23, %v16
  %acc25 =l mul %acc24, %v15
  %acc26 =l mul %acc25, %v14
  %acc27 =l mul %acc26, %v13
  %acc28 =l mul %acc27, %v12
  %acc29 =l mul %acc28, %v11
  %acc30 =l mul %acc29, %v10
  %acc31 =l mul %acc30, %v9
  %acc32 =l mul %acc31, %v8
  %acc33 =l mul %acc32, %v7
  %acc34 =l mul %acc33, %v6
  %acc35 =l mul %acc34, %v5
  %acc36 =l mul %acc35, %v4
  %acc37 =l mul %acc36, %v3
  %acc38 =l mul %acc37, %v2
  %acc39 =l mul %acc38, %v1
  %acc40 =l mul %acc39, %v0
  ret %acc40
}
# a w flag spilled under register pressure, then tested by jnz: `cmp $0,
# slot`, which the encoder lacked.  qbcl P3's IL for a 16-argument
# (char< c0 ... cf) as translated (its error traps, qbcl ops, made into rets of the same values);
# that component fell back to stock with enc: TODO cmp.  Compiled (and
# encoded) only.
export lisp function l $cmpslot(l %p0, l %p1, l %p2, l %p3, l %p4, l %p5, l %p6, l %p7, l %p8, l %p9, l %p10, l %p11, l %p12, l %p13, l %p14, l %p15) {
@b51
  %argc =l lispargc
  %nilv =l nil
  %vlo1 =w csltl %argc, 32
  %vhi1 =w csgtl %argc, 32
  %vbad1 =w or %vlo1, %vhi1
  jnz %vbad1, @argerr, @b51_v1
@b51_v1
  %t19 =l copy %p0
  %t20 =l copy %p1
  %t21 =l copy %p2
  %t22 =l copy %p3
  %t23 =l copy %p4
  %t24 =l copy %p5
  %t25 =l copy %p6
  %t26 =l copy %p7
  %t27 =l copy %p8
  %t28 =l copy %p9
  %t29 =l copy %p10
  %t30 =l copy %p11
  %t31 =l copy %p12
  %t32 =l copy %p13
  %t33 =l copy %p14
  %t34 =l copy %p15
  %ti2_1 =l and %t19, 255
  %tic2_1 =w ceql %ti2_1, 81
  jnz %tic2_1, @tty2, @tt2_1
@tt2_1
  jmp @ttn2
@tty2
  %c19 =w copy 1
  jmp @ttj2
@ttn2
  %c19 =w copy 0
@ttj2
  jnz %c19, @b50, @b0
@b50
  %ti3_1 =l and %t20, 255
  %tic3_1 =w ceql %ti3_1, 81
  jnz %tic3_1, @tty3, @tt3_1
@tt3_1
  jmp @ttn3
@tty3
  %c20 =w copy 1
  jmp @ttj3
@ttn3
  %c20 =w copy 0
@ttj3
  jnz %c20, @b49, @b1
@b49
  %ti4_1 =l and %t21, 255
  %tic4_1 =w ceql %ti4_1, 81
  jnz %tic4_1, @tty4, @tt4_1
@tt4_1
  jmp @ttn4
@tty4
  %c21 =w copy 1
  jmp @ttj4
@ttn4
  %c21 =w copy 0
@ttj4
  jnz %c21, @b48, @b2
@b48
  %ti5_1 =l and %t22, 255
  %tic5_1 =w ceql %ti5_1, 81
  jnz %tic5_1, @tty5, @tt5_1
@tt5_1
  jmp @ttn5
@tty5
  %c22 =w copy 1
  jmp @ttj5
@ttn5
  %c22 =w copy 0
@ttj5
  jnz %c22, @b47, @b3
@b47
  %ti6_1 =l and %t23, 255
  %tic6_1 =w ceql %ti6_1, 81
  jnz %tic6_1, @tty6, @tt6_1
@tt6_1
  jmp @ttn6
@tty6
  %c23 =w copy 1
  jmp @ttj6
@ttn6
  %c23 =w copy 0
@ttj6
  jnz %c23, @b46, @b4
@b46
  %ti7_1 =l and %t24, 255
  %tic7_1 =w ceql %ti7_1, 81
  jnz %tic7_1, @tty7, @tt7_1
@tt7_1
  jmp @ttn7
@tty7
  %c24 =w copy 1
  jmp @ttj7
@ttn7
  %c24 =w copy 0
@ttj7
  jnz %c24, @b45, @b5
@b45
  %ti8_1 =l and %t25, 255
  %tic8_1 =w ceql %ti8_1, 81
  jnz %tic8_1, @tty8, @tt8_1
@tt8_1
  jmp @ttn8
@tty8
  %c25 =w copy 1
  jmp @ttj8
@ttn8
  %c25 =w copy 0
@ttj8
  jnz %c25, @b44, @b6
@b44
  %ti9_1 =l and %t26, 255
  %tic9_1 =w ceql %ti9_1, 81
  jnz %tic9_1, @tty9, @tt9_1
@tt9_1
  jmp @ttn9
@tty9
  %c26 =w copy 1
  jmp @ttj9
@ttn9
  %c26 =w copy 0
@ttj9
  jnz %c26, @b43, @b7
@b43
  %ti10_1 =l and %t27, 255
  %tic10_1 =w ceql %ti10_1, 81
  jnz %tic10_1, @tty10, @tt10_1
@tt10_1
  jmp @ttn10
@tty10
  %c27 =w copy 1
  jmp @ttj10
@ttn10
  %c27 =w copy 0
@ttj10
  jnz %c27, @b42, @b8
@b42
  %ti11_1 =l and %t28, 255
  %tic11_1 =w ceql %ti11_1, 81
  jnz %tic11_1, @tty11, @tt11_1
@tt11_1
  jmp @ttn11
@tty11
  %c28 =w copy 1
  jmp @ttj11
@ttn11
  %c28 =w copy 0
@ttj11
  jnz %c28, @b41, @b9
@b41
  %ti12_1 =l and %t29, 255
  %tic12_1 =w ceql %ti12_1, 81
  jnz %tic12_1, @tty12, @tt12_1
@tt12_1
  jmp @ttn12
@tty12
  %c29 =w copy 1
  jmp @ttj12
@ttn12
  %c29 =w copy 0
@ttj12
  jnz %c29, @b40, @b10
@b40
  %ti13_1 =l and %t30, 255
  %tic13_1 =w ceql %ti13_1, 81
  jnz %tic13_1, @tty13, @tt13_1
@tt13_1
  jmp @ttn13
@tty13
  %c30 =w copy 1
  jmp @ttj13
@ttn13
  %c30 =w copy 0
@ttj13
  jnz %c30, @b39, @b11
@b39
  %ti14_1 =l and %t31, 255
  %tic14_1 =w ceql %ti14_1, 81
  jnz %tic14_1, @tty14, @tt14_1
@tt14_1
  jmp @ttn14
@tty14
  %c31 =w copy 1
  jmp @ttj14
@ttn14
  %c31 =w copy 0
@ttj14
  jnz %c31, @b38, @b12
@b38
  %ti15_1 =l and %t32, 255
  %tic15_1 =w ceql %ti15_1, 81
  jnz %tic15_1, @tty15, @tt15_1
@tt15_1
  jmp @ttn15
@tty15
  %c32 =w copy 1
  jmp @ttj15
@ttn15
  %c32 =w copy 0
@ttj15
  jnz %c32, @b37, @b13
@b37
  %ti16_1 =l and %t33, 255
  %tic16_1 =w ceql %ti16_1, 81
  jnz %tic16_1, @tty16, @tt16_1
@tt16_1
  jmp @ttn16
@tty16
  %c33 =w copy 1
  jmp @ttj16
@ttn16
  %c33 =w copy 0
@ttj16
  jnz %c33, @b36, @b14
@b36
  %ti17_1 =l and %t34, 255
  %tic17_1 =w ceql %ti17_1, 81
  jnz %tic17_1, @tty17, @tt17_1
@tt17_1
  jmp @ttn17
@tty17
  %c34 =w copy 1
  jmp @ttj17
@ttn17
  %c34 =w copy 0
@ttj17
  jnz %c34, @b35, @b15
@b35
  %t126 =l copy %t19
  %t72 =l shr %t126, 8
  %t128 =l copy %t20
  %t74 =l shr %t128, 8
  %t130 =l copy %t21
  %t76 =l shr %t130, 8
  %t132 =l copy %t22
  %t78 =l shr %t132, 8
  %t134 =l copy %t23
  %t80 =l shr %t134, 8
  %t136 =l copy %t24
  %t82 =l shr %t136, 8
  %t138 =l copy %t25
  %t84 =l shr %t138, 8
  %t140 =l copy %t26
  %t86 =l shr %t140, 8
  %t142 =l copy %t27
  %t88 =l shr %t142, 8
  %t144 =l copy %t28
  %t90 =l shr %t144, 8
  %t146 =l copy %t29
  %t92 =l shr %t146, 8
  jmp @b34
@b34
  %t148 =l copy %t30
  %t94 =l shr %t148, 8
  %t150 =l copy %t31
  %t96 =l shr %t150, 8
  %t152 =l copy %t32
  %t98 =l shr %t152, 8
  %t154 =l copy %t33
  %t100 =l shr %t154, 8
  %t156 =l copy %t34
  %t102 =l shr %t156, 8
  %t3 =l copy %t72
  %t4 =l copy %t74
  %t5 =l copy %t76
  %t6 =l copy %t78
  %t7 =l copy %t80
  %t8 =l copy %t82
  %t9 =l copy %t84
  %t10 =l copy %t86
  %t11 =l copy %t88
  %t12 =l copy %t90
  %t13 =l copy %t92
  %t14 =l copy %t94
  %t15 =l copy %t96
  %t16 =l copy %t98
  %t17 =l copy %t100
  %t18 =l copy %t102
  jmp @b33
@b15
  ret %t34
@b14
  ret %t33
@b13
  ret %t32
@b12
  ret %t31
@b11
  ret %t30
@b10
  ret %t29
@b9
  ret %t28
@b8
  ret %t27
@b7
  ret %t26
@b6
  ret %t25
@b5
  ret %t24
@b4
  ret %t23
@b3
  ret %t22
@b2
  ret %t21
@b1
  ret %t20
@b0
  ret %t19
@b33
  %t120.th =l thread
  %t120.a =l add %t120.th, 16
  %t120 =l load %t120.a
  %c3 =w cultw %t3, %t4
  jnz %c3, @b32, @b17
@b17
  %t35 =l copy %nilv
  jmp @b16
@b16
  %t123 =l copy %t35
  ret %t123
@b32
  %c4 =w cultw %t4, %t5
  jnz %c4, @b31, @b17
@b31
  %c5 =w cultw %t5, %t6
  jnz %c5, @b30, @b17
@b30
  %c6 =w cultw %t6, %t7
  jnz %c6, @b29, @b17
@b29
  %c7 =w cultw %t7, %t8
  jnz %c7, @b28, @b17
@b28
  %c8 =w cultw %t8, %t9
  jnz %c8, @b27, @b17
@b27
  %c9 =w cultw %t9, %t10
  jnz %c9, @b26, @b17
@b26
  %c10 =w cultw %t10, %t11
  jnz %c10, @b25, @b17
@b25
  %c11 =w cultw %t11, %t12
  jnz %c11, @b24, @b17
@b24
  %c12 =w cultw %t12, %t13
  jnz %c12, @b23, @b17
@b23
  %c13 =w cultw %t13, %t14
  jnz %c13, @b22, @b17
@b22
  %c14 =w cultw %t14, %t15
  jnz %c14, @b21, @b17
@b21
  %c15 =w cultw %t15, %t16
  jnz %c15, @b20, @b17
@b20
  %c16 =w cultw %t16, %t17
  jnz %c16, @b19, @b17
@b19
  %c17 =w cultw %t17, %t18
  jnz %c17, @b18, @b17
@b18
  %t35 =l copy 90159954525983
  jmp @b16
@argerr
  ret %argc
}
# a million self tail calls, each passing two stack arguments
export lisp function l $loop5(l %n, l %a, l %b, l %c, l %acc) {
@start
  jnz %n, @rec, @done
@done
  ret %acc
@rec
  %m =l sub %n, 1
  %acc2 =l add %acc, %c
  %r =l call lisp tail $loop5(l %m, l %a, l %b, l %c, l %acc2)
  ret %r
}
export lisp function l $loop5_start(l %n) {
@start
  %r =l call lisp $loop5(l %n, l 1, l 2, l 3, l 0)
  ret %r
}

# a frame area kept across tail calls (qbcl #33, `framearea K N`): fa_start
# puts a count and a sum in the area (K=2, N=2: rbp-40 .. rbp-25) and the
# functions bounce fa_l1 -> fa_l2 -> fa_l1 ... by tail calls, which keep rbp.
# Each fills locals of its own with 0 (passed to a call, so they are in the
# frame) and receives a different number of stack arguments (2 and 1); fa_l1
# adds its stack arguments (3 + 4) to the sum.  Without the reservation the
# locals land on the area; the guard %g, passed in a register, then ends the
# loop with -1.  A million rounds also keep the stack flat.
export lisp framearea 2 2 function l $fa_start(l %n) {
@start
  %fp =l getfp
  %a =l add %fp, -40
  storel %n, %a
  %a1 =l add %a, 8
  storel 0, %a1
  %g =l add %n, 1
  %r =l call lisp tail $fa_l1(l %a, l %g, l 2, l 3, l 4)
  ret %r
}
export lisp framearea 2 2 function l $fa_l1(l %a, l %g, l %c, l %d, l %e) {
@start
  %x =l alloc8 32
  storel 0, %x
  %x1 =l add %x, 8
  storel 0, %x1
  %x2 =l add %x, 16
  storel 0, %x2
  %x3 =l add %x, 24
  storel 0, %x3
  %y =l call lisp $id(l %x)
  jnz %g, @go, @bad
@bad
  ret -1
@go
  %n =l load %a
  jnz %n, @rec, @done
@done
  %r =l call lisp tail $fa_end(l %a)
  ret %r
@rec
  %m =l sub %n, 1
  storel %m, %a
  %a1 =l add %a, 8
  %s =l load %a1
  %de =l add %d, %e
  %s2 =l add %s, %de
  storel %s2, %a1
  %g2 =l sub %g, 1
  %r2 =l call lisp tail $fa_l2(l %a, l %g2, l 9, l 9)
  ret %r2
}
export lisp framearea 2 2 function l $fa_l2(l %a, l %g, l %c, l %d) {
@start
  %x =l alloc8 16
  storel 0, %x
  %x1 =l add %x, 8
  storel 0, %x1
  %y =l call lisp $id(l %x)
  %r =l call lisp tail $fa_l1(l %a, l %g, l 2, l 3, l 4)
  ret %r
}
export lisp framearea 2 2 function l $fa_end(l %a) {
@start
  %a1 =l add %a, 8
  %s =l load %a1
  ret %s
}

# rsp from the IL (qbcl #18's first step): read it, and run a call on
# another stack.  A function that writes rsp keeps an rbp frame and its
# epilogue puts rsp back.
export function l $sp_now() {
@start
  %s =l getsp
  ret %s
}
export function l $call_on_stack(l %fn, l %top, l %arg) {
@start
  setsp %top
  %r =l call %fn(l %arg)
  %r2 =l add %r, 1
  ret %r2
}

# non-local exits (qbcl #18).  `blkaddr @L` gives the address of a jump-in
# entry; C (do_nlx) jumps there with rbp = our frame and every register
# filled with junk, or calls it as an unwind-protect cleanup that ends in
# `nlxreturn`.  %y2 is defined after the last Lisp call and used only in
# @entry: it survives only because the entry's invisible edge keeps it live
# and the entry's clobber puts it in a slot.
export lisp function l $catcher(l %x) {
@start
  %y1 =l call lisp $id(l %x)
  %x2 =l add %x, 10
  %y2 =l call lisp $id(l %x2)
  %fp =l getfp
  %pc =l blkaddr @entry
  call $nlx_register(l %fp, l %pc)
  %r =l call lisp $thrower(l %x)
  ret %r
@entry
  %m =l mul %y1, 1000
  %s =l add %m, %y2
  ret %s
}
export lisp function l $thrower(l %x) {
@start
  %r =l call $do_nlx(l %x)
  ret %r
}
# what the unwinder passes (qbcl #18 decision 4): SBCL's unwind jumps in with
# the start of the values in RBX and their count in RCX; the entry reads them
# with nlxstart / nlxcount, the first instructions of the entry
export lisp function l $catcher_mv(l %x) {
@start
  %y1 =l call lisp $id(l %x)
  %fp =l getfp
  %pc =l blkaddr @entry
  call $nlx_register(l %fp, l %pc)
  %r =l call lisp $thrower(l %x)
  ret %r
@entry
  %st =l nlxstart
  %ct =l nlxcount
  %m =l mul %y1, 1000
  %a =l add %m, %st
  %c =l mul %ct, 100
  %s =l add %a, %c
  ret %s
}
# a cleanup entry: called with rbp = our frame and the unwind block pushed
# just above the return address, it reads that block, records what it saw
# (through a Lisp call with stack arguments, which must leave rsp where it
# found it), and returns into the unwinder with nlxreturn
export lisp function l $protect(l %x) {
@start
  %x7 =l mul %x, 7
  %y =l call lisp $id(l %x7)
  %fp =l getfp
  %pc =l blkaddr @cleanup
  call $nlx_register(l %fp, l %pc)
  %r =l call lisp $thrower(l %x)
  %r1 =l add %r, 1
  ret %r1
@cleanup
  %sp =l getsp
  %p =l add %sp, 8
  %blk =l load %p
  %v =l add %y, %blk
  %w =l call lisp $sum5(l %v, l 0, l 0, l 0, l 0)
  storel %w, $cleanup_seen
  nlxreturn
}

# unknown values on the stack (qbcl #14).  $mvn returns n values 100 ..
# 100+n-1 the way SBCL's RETURN-MULTIPLE does: they go below rsp (value i at
# [start-8(i+1)]) and the block jumps to the return-multiple routine through
# its NIL-relative cell (`lispretasm`), RSI = start, RCX = count (`lispsetreg`).
# Here the routine is mv_return_routine, the driver's copy of SBCL's
# (assembly/x86-64/assem-rtns.lisp), and NIL (r12) points into fake_nil so
# that its cell is at fake_nil+2048-1480.
export lisp function $mvn(l %n) {
@start
  %st =l getsp
  %b =l mul %n, 8
  %p =l sub %st, %b
  setsp %p
  jmp @loop
@loop
  %i =l phi @start 0, @body %i1
  %c =l csltl %i, %n
  jnz %c, @body, @done
@body
  %v =l add %i, 100
  %o =l mul %i, 8
  %a0 =l sub %st, %o
  %a =l sub %a0, 8
  storel %v, %a
  %i1 =l add %i, 1
  jmp @loop
@done
  %cnt =l mul %n, 2
  lispsetreg 4, %st
  lispsetreg 2, %cnt
  lispretasm -1480
  ret
}
# the receiving side: `lispmvstart` makes the call run SBCL's
# receive-unknown-values after it, so every count arrives the same way --
# start in RBX, count in RCX, the values at [start-8(i+1)], rsp below them.
# Returns sum + 1000 * (bytes the values took) + 1000000 * (rsp after
# `setsp start` - rsp before the call), which must be 0.
export lisp function l $mvsumf(l %fn, l %x) {
@start
  %sp0 =l getsp
  %r =l call lisp %fn(env %fn, l %x)
  %st =l lispmvstart %r
  %ct =l lispcount %r
  %k =l sar %ct, 1
  jmp @loop
@loop
  %i =l phi @start 0, @body %i1
  %s =l phi @start 0, @body %s1
  %c =l csltl %i, %k
  jnz %c, @body, @done
@body
  %o =l mul %i, 8
  %a0 =l sub %st, %o
  %a =l sub %a0, 8
  %v =l load %a
  %s1 =l add %s, %v
  %i1 =l add %i, 1
  jmp @loop
@done
  %sp1 =l getsp
  %below =l sub %st, %sp1
  setsp %st
  %sp2 =l getsp
  %d =l sub %sp2, %sp0
  %d6 =l mul %d, 1000000
  %b3 =l mul %below, 1000
  %t =l add %s, %b3
  %u =l add %t, %d6
  ret %u
}
export lisp function l $mvtest(l %n) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  %r =l call lisp $mvsumf(l $mvn, l %n)
  setnil %onil
  ret %r
}
# many calls with values left on the stack: rsp must come back each time
export lisp function l $mvmany(l %n) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  %s0 =l call $sp_now()
  jmp @loop
@loop
  %i =l phi @start %n, @body %i1
  %acc =l phi @start 0, @body %acc1
  jnz %i, @body, @done
@body
  %r =l call lisp $mvsumf(l $mvn, l 7)
  %acc1 =l add %acc, %r
  %i1 =l sub %i, 1
  jmp @loop
@done
  %s1 =l call $sp_now()
  %d =l sub %s0, %s1
  setnil %onil
  %d6 =l mul %d, 1000000
  %r2 =l add %acc, %d6
  ret %r2
}

# a C call from Lisp code, and a walk of the rbp chain from C
export lisp function l $deep(l %n) {
@start
  jnz %n, @rec, @bottom
@bottom
  %w =l call $walk()
  ret %w
@rec
  %n1 =l sub %n, 1
  %r =l call lisp $deep(l %n1)
  ret %r
}

# qbcl #37 D1: an assembly-routine call with two results (RDI and RSI), as
# SBCL's %DATA-VECTOR-AND-INDEX.  `tasm2` (test/sbcl-trap-op.lisp) calls the
# driver's dv2_routine through its NIL-relative cell (fake_nil+2048-1472):
# RDI = a + 1000, RSI = 3*i, and it clobbers RCX and RAX as SBCL's routine
# clobbers its temp.  asm2: both results.  asm2live: values made before the
# call and the second result used after a Lisp call (all live across calls).
# asm2loop: the pair inside a loop, the second result summed.
export lisp function l $asm2(l %a, l %i) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  %v =l tasm2 %a, %i
  %w =l asmval %v, 1
  setnil %onil
  %h =l mul %v, 1000000
  %r =l add %h, %w
  ret %r
}
export lisp function l $asm2live(l %a, l %i) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  %x =l mul %a, 3
  %y =l add %i, 5
  %v =l tasm2 %x, %y
  %w =l asmval %v, 1
  %z =l call lisp $id(l %v)
  setnil %onil
  %s1 =l add %z, %w
  %s2 =l mul %x, 100
  %s3 =l add %s1, %s2
  %s4 =l mul %y, 10000
  %r =l add %s3, %s4
  ret %r
}
export lisp function l $asm2loop(l %n) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  jmp @loop
@loop
  %i =l phi @start %n, @body %i1
  %acc =l phi @start 0, @body %acc1
  jnz %i, @body, @done
@body
  %v =l tasm2 %i, %i
  %w =l asmval %v, 1
  %t =l add %w, %v
  %acc1 =l add %acc, %t
  %i1 =l sub %i, 1
  jmp @loop
@done
  setnil %onil
  ret %acc
}
# qbcl #37 D4/D10/D18: assembly-routine calls with named registers.  `tasmr`
# (test/sbcl-trap-op.lisp) calls regs_routine (cell -1464) with RAX RBX RCX
# RSI = a b c d and gets RAX = a + 10b + 100c + 1000d back; it clobbers RDI
# and RDX.  `tasmr1` calls regs1_routine (cell -1456): RAX = 7a.  asmr: the
# call; asmrlive: values made before it used after a Lisp call; asmrloop: in
# a loop, with tasmr1 too.
export lisp function l $asmr(l %a, l %b, l %c) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  %d =l add %a, %b
  %v =l tasmr (%a, %b, %c, %d)
  setnil %onil
  ret %v
}
export lisp function l $asmrlive(l %a, l %b, l %c) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  %x =l mul %a, 3
  %y =l add %b, 5
  %v =l tasmr (%c, %x, %y, %a)
  %z =l call lisp $id(l %v)
  setnil %onil
  %s1 =l mul %x, 100000
  %s2 =l mul %y, 10000000
  %s3 =l add %z, %s1
  %r =l add %s3, %s2
  ret %r
}
export lisp function l $asmrloop(l %n) {
@start
  %onil =l nil
  %fake =l add $fake_nil, 2048
  setnil %fake
  jmp @loop
@loop
  %i =l phi @start %n, @body %i1
  %acc =l phi @start 0, @body %acc1
  jnz %i, @body, @done
@body
  %v =l tasmr (%i, %i, %i, %i)
  %w =l tasmr1 %i
  %t =l add %w, %v
  %acc1 =l add %acc, %t
  %i1 =l sub %i, 1
  jmp @loop
@done
  setnil %onil
  ret %acc
}
# qbcl #37 D22: an instruction that can raise a float exception runs only on
# the paths it is on in the source.  SBCL runs with the invalid trap enabled;
# the driver unmasks it (fptrap_tests) and passes x whose high dword is a
# signalling NaN, with flags that take no path to the conversion.  Upstream's
# code motion would run the CVTSS2SD anyway (GVN merging @a's and @c's copies
# at @start; GCM hoisting out of the loop; if-conversion speculating the arm).
# GVN + GCM: the same conversion on two branches; the path through @b/@e runs none
export lisp function l $fpgvn(l %x, l %p, l %q) {
@start
  %h =l shr %x, 32
  %f =s cast %h
  jnz %p, @a, @b
@a
  %d =d exts %f
  %r =l cast %d
  ret %r
@b
  jnz %q, @c, @e
@c
  %d2 =d exts %f
  %r2 =l cast %d2
  %r3 =l add %r2, 1
  ret %r3
@e
  ret %x
}
# GCM loop hoisting: a conversion in a loop on a branch the loop never takes
export lisp function l $fploop(l %x, l %n, l %p) {
@start
  %h =l shr %x, 32
  %f =s cast %h
  jmp @loop
@loop
  %i =l phi @start %n, @next %i1
  %acc =l phi @start 0, @next %acc1
  jnz %p, @conv, @next0
@conv
  %d =d exts %f
  %k =l cast %d
  jmp @next
@next0
  jmp @next
@next
  %v =l phi @conv %k, @next0 %i
  %acc1 =l add %acc, %v
  %i1 =l sub %i, 1
  jnz %i1, @loop, @done
@done
  ret %acc1
}
# if-conversion: both arms short, so they are merged into @start with a select
export lisp function l $fpsel(l %x, l %p) {
@start
  %h =l shr %x, 32
  %f =s cast %h
  jnz %p, @a, @b
@a
  %d =d exts %f
  %r =l cast %d
  jmp @j
@b
  %w =w cast %f
  %r2 =l extuw %w
  jmp @j
@j
  %v =l phi @a %r, @b %r2
  ret %v
}
# qbcl #27 option (c): traps with more than two values (test/sbcl-trap-op.lisp).
# The driver's SIGTRAP handler decodes the sc+offsets after the int3 and
# reads each named register out of the signal context.  trap4: a repeated
# temp and a constant among the values past two.  trap8: eight values made
# before a Lisp call (every register clobbered) and used on both paths, so
# they are spilled across the call and reloaded for the trap.
export lisp function l $trap4(l %a, l %b, l %n) {
@start
  %c =l add %a, 5
  %d =l mul %b, 3
  jnz %n, @t, @f
@t
  testtrap4 (%c, %d, %c, 77)
  hlt
@f
  %r =l add %c, %d
  ret %r
}
# trap4loop: the values are made before a loop and read only by the trap in
# it; the loop's call clobbers every register, so they live in slots around
# the back edge (the liveness of the xargs must reach the loop header).
export lisp function l $trap4loop(l %a, l %b, l %n) {
@start
  %c =l add %a, 5
  %d =l mul %b, 3
  %e0 =l xor %a, 9
  %f0 =l add %b, 11
  # through calls, so that gcm cannot sink them into @trap
  %e =l call lisp $id(l %e0)
  %f =l call lisp $id(l %f0)
  jmp @loop
@loop
  %i =l phi @start %n, @body %i1
  %acc =l phi @start 0, @body %acc1
  %t =l ceql %i, 2
  jnz %t, @trap, @body
@trap
  testtrap4 (%c, %d, %e, %f)
  hlt
@body
  %r =l call lisp $id(l %i)
  %acc1 =l add %acc, %r
  %i1 =l sub %i, 1
  jnz %i1, @loop, @done
@done
  ret %acc1
}
export lisp function l $trap8(l %a, l %b, l %n) {
@start
  %v1 =l add %a, 1
  %v2 =l add %a, 2
  %v3 =l add %b, 3
  %v4 =l add %b, 4
  %v5 =l mul %a, 5
  %v6 =l mul %b, 6
  %v7 =l xor %a, 7
  %v8 =l xor %b, 8
  %r =l call lisp $id(l %n)
  jnz %r, @t, @f
@t
  testtrap8 (%v1, %v2, %v3, %v4, %v5, %v6, %v7, %v8)
  hlt
@f
  %s1 =l add %v1, %v2
  %s2 =l add %v3, %v4
  %s3 =l add %v5, %v6
  %s4 =l add %v7, %v8
  %s5 =l add %s1, %s2
  %s6 =l add %s3, %s4
  %s7 =l add %s5, %s6
  ret %s7
}

# a call whose argument count is a run-time value (qbcl #25, C's
# call_into_lisp): the callee sees the count and all three registers
export lisp function l $cntsee(l %a, l %b, l %c) {
@start
  %n =l lispargc
  %t =l mul %n, 1000
  %u =l mul %b, 10
  %v =l mul %c, 100
  %t =l add %t, %u
  %t =l add %t, %v
  %t =l add %t, %a
  ret %t
}
export lisp function l $cntcall(l %n, l %a) {
@start
  %m =l shl %n, 1
  %r =l call lisp counted $cntsee(l %a, l 2, l 0, l %m)
  %z =l call lisp $id(l %r)
  ret %z
}
# an unboxed call (qbcl #41, SBCL's UNBOXED-CALL-NAMED): ub_lisp (assembly,
# the driver) returns raw values where SBCL's fixed-call table puts them --
# XMM0 = x as a double, RDX = x + 1, XMM1 = x + 10 as a double -- and no
# count; the caller reads them as the call's value and lispval of its class
export lisp function l $ubcall(l %x) {
@start
  %f =d call lisp unboxed $ub_lisp(l %x)
  %w =l lispval %f, 0
  %g =d lispval %f, 1
  %s =d add %f, %g
  %i =l dtosi %s
  %r =l add %i, %w
  # a call after it uses RSP (a CF-driven `cmovc %rbx, %rsp` would break it)
  %z =l call lisp $id(l %r)
  ret %z
}
# fixed-args calls (qbcl #41, SBCL's FIXED-CALL-NAMED / FIXED-TAIL-CALL-NAMED /
# FIXED-UNBOXED-CALL-NAMED): the arguments by class in the fixed-call registers
# (words RDX RDI RSI ..., floats XMM0 ..), no count.  fx_lisp (assembly) returns
# a + 10*x + 100*b by the standard convention; fxu_lisp returns 2*x in XMM0
export lisp function l $fxcall(l %a, l %b) {
@start
  %x =d sltof %a
  %r =l call lisp fixed $fx_lisp(l %a, d %x, l %b)
  %z =l call lisp $id(l %r)
  ret %z
}
export lisp function l $fxucall(l %a) {
@start
  %x =d sltof %a
  %f =d call lisp fixed unboxed $fxu_lisp(d %x)
  %i =l dtosi %f
  %z =l call lisp $id(l %i)
  ret %z
}
export lisp function l $fxtail(l %a, l %b) {
@start
  %x =d sltof %b
  %r =l call lisp fixed tail $fx_lisp(l %a, d %x, l 1)
  ret %r
}
# a function returning raw values (qbcl #41, SBCL's KNOWN-RETURN of an
# UNBOXED-RETURN function): XMM0 = 4x + 0.5 as a double, RDX = x + 1; leave;
# ret, no count, CF untouched.  ubret_user calls it unboxed.
export lisp unboxed function d $ubret(l %x) {
@start
  %x4 =l mul %x, 4
  %d =d sltof %x4
  %e =d add %d, d_0.5
  %w =l add %x, 1
  lispsetval 0, %w
  ret %e
}
# fixed-args entries (qbcl #41, SBCL's FIXED-ARGS / SPECIALIZED-XEP): the
# parameters by class in the fixed-call registers, no count.  fxin is fx_lisp
# in IL; fxuin also returns raw (fixed + unboxed)
export lisp fixed function l $fxin(l %a, d %x, l %b) {
@start
  %xi =l dtosi %x
  %x10 =l mul %xi, 10
  %b100 =l mul %b, 100
  %s =l add %a, %x10
  %t =l add %s, %b100
  ret %t
}
export lisp fixed unboxed function d $fxuin(d %x, l %k) {
@start
  %kd =d sltof %k
  %y =d mul %x, %kd
  ret %y
}
export lisp function l $fxin_user(l %a, l %b) {
@start
  %x =d sltof %a
  %r =l call lisp fixed $fxin(l %a, d %x, l %b)
  %f =d call lisp fixed unboxed $fxuin(d %x, l 3)
  %i =l dtosi %f
  %s =l add %r, %i
  %z =l call lisp $id(l %s)
  ret %z
}
# more words than the fixed-call registers (nine): the rest are stack arguments,
# a standard call's argument 3 on.  fx11 folds its 11 words by s = 3 s + p, plus
# the double; through a call, and a tail call from a function without any
export lisp fixed function l $fx11(l %p1, l %p2, l %p3, l %p4, l %p5, d %x, l %p6, l %p7, l %p8, l %p9, l %p10, l %p11) {
@start
  %s1 =l copy %p1
  %m2 =l mul %s1, 3
  %s2 =l add %m2, %p2
  %m3 =l mul %s2, 3
  %s3 =l add %m3, %p3
  %m4 =l mul %s3, 3
  %s4 =l add %m4, %p4
  %m5 =l mul %s4, 3
  %s5 =l add %m5, %p5
  %m6 =l mul %s5, 3
  %s6 =l add %m6, %p6
  %m7 =l mul %s6, 3
  %s7 =l add %m7, %p7
  %m8 =l mul %s7, 3
  %s8 =l add %m8, %p8
  %m9 =l mul %s8, 3
  %s9 =l add %m9, %p9
  %m10 =l mul %s9, 3
  %s10 =l add %m10, %p10
  %m11 =l mul %s10, 3
  %s11 =l add %m11, %p11
  %xi =l dtosi %x
  %t =l add %s11, %xi
  %z =l call lisp $id(l %t)
  ret %z
}
export lisp function l $fx11_tail(l %a, l %b) {
@start
  %x =d sltof %b
  %r =l call lisp fixed tail $fx11(l %a, l 2, l 3, l 4, l 5, d %x, l 6, l 7, l 8, l 9, l %b, l %a)
  ret %r
}
export lisp function l $fx11_user(l %a, l %b) {
@start
  %x =d sltof %b
  %r =l call lisp fixed $fx11(l %a, l 2, l 3, l 4, l 5, d %x, l 6, l 7, l 8, l 9, l %b, l %a)
  %q =l call lisp $fx11_tail(l %a, l %b)
  # %a, %b read again: the stores did not land on them
  %d =l sub %r, %q
  %e =l mul %d, 1000
  %f =l add %r, %e
  %g =l add %f, %a
  %h =l add %g, %b
  ret %h
}
# an unboxed function tail-calling another: the callee returns for it
export lisp unboxed function d $ubtail(l %x) {
@start
  %y =l add %x, 1
  %t =l call lisp tail $ubret(l %y)
  ret %t
}
export lisp function l $ubret_user(l %x) {
@start
  %f0 =d call lisp unboxed $ubtail(l %x)
  %x1 =l sub %x, 1
  %f =d call lisp unboxed $ubret(l %x1)
  %f1 =d sub %f0, %f
  %f2 =d sub %f1, d_8
  %f3 =d mul %f2, d_1000000
  %ib =l dtosi %f3
  %x2 =l add %x, %ib
  %w0 =l lispval %f, 0
  %w =l add %w0, 1
  %g0 =d mul %f, d_2
  %g =d add %g0, d_8
  %i =l dtosi %g
  %r0 =l add %i, %w
  %r =l add %r0, %ib
  %z =l call lisp $id(l %r)
  ret %z
}
# the same with a value live across the call (all registers are clobbered)
export lisp function l $ubcall_live(l %x) {
@start
  %k =l mul %x, 100
  %f =d call lisp unboxed $ub_lisp(l %x)
  %i =l dtosi %f
  %r =l add %i, %k
  ret %r
}
")

(defparameter *driver-asm* "
	.text
	.globl call_lisp
# long call_lisp(void *fn, long a0, long a1, long a2, long nargs)
# Enters Lisp the way SBCL's call_into_lisp does.
call_lisp:
	pushq %rbp
	movq %rsp, %rbp
	pushq %rbx
	pushq %r12
	pushq %r13
	pushq %r14
	pushq %r15
	subq $8, %rsp
	movq $0x1234, %r12
	leaq thread_block(%rip), %r13
	movq %rdi, %rax
	movq %rsi, %rdi
	movq %rdx, %rsi
	movq %rcx, %rdx
	movq %r8, %rcx
	shlq $1, %rcx
	pushq %rbp              # becomes [newFP+8], the return-address slot
	pushq %rbp              # [newFP]: our frame pointer
	movq %rsp, %rbp
	movq %rbp, lisp_entry_fp(%rip)
	callq *%rax
	setc %r8b
	movzbq %r8b, %r8
	movq %r8, last_cf(%rip)
	movq %rbx, last_rbx(%rip)
	movq %rcx, last_count(%rip)
	movq %r12, last_r12(%rip)
	movq %r13, last_r13(%rip)
	movq %rdi, %rax
	addq $8, %rsp
	popq %r15
	popq %r14
	popq %r13
	popq %r12
	popq %rbx
	popq %rbp
	ret

# long call_lisp5(void *fn, long a0, long a1, long a2, long a3, long a4, long nargs)
# As call_lisp, with arguments 3 and 4 in the callee's frame ([newFP-16] and
# [newFP-24]) and rsp at the last of them (qbcl #11, argcheck).
	.globl call_lisp5
call_lisp5:
	pushq %rbp
	movq %rsp, %rbp
	pushq %rbx
	pushq %r12
	pushq %r13
	pushq %r14
	pushq %r15
	subq $8, %rsp
	movq 16(%rbp), %r10
	movq $0x1234, %r12
	leaq thread_block(%rip), %r13
	movq %rdi, %rax
	movq %rsi, %rdi
	movq %rdx, %rsi
	movq %rcx, %rdx
	movq %r10, %rcx
	shlq $1, %rcx
	pushq %rbp
	pushq %rbp
	movq %rsp, %rbp
	subq $24, %rsp
	movq %r8, -16(%rbp)
	movq %r9, -24(%rbp)
	movq %rbp, lisp_entry_fp(%rip)
	callq *%rax
	setc %r8b
	movzbq %r8b, %r8
	movq %r8, last_cf(%rip)
	movq %rcx, last_count(%rip)
	movq %rdi, %rax
	addq $8, %rsp
	popq %r15
	popq %r14
	popq %r13
	popq %r12
	popq %rbx
	popq %rbp
	ret

# void nlx_jump(long fp, void *pc): what an unwinder's final jump does
	.globl nlx_jump
nlx_jump:
	movq %rsi, %r11
	movq %rdi, %rbp
	movabsq $0x5a5a5a5a5a5a5a5a, %rax
	movq %rax, %rbx
	movq %rax, %rcx
	movq %rax, %rdx
	movq %rax, %rsi
	movq %rax, %rdi
	movq %rax, %r8
	movq %rax, %r9
	movq %rax, %r10
	movq %rax, %r14
	movq %rax, %r15
	jmpq *%r11

# void nlx_jump_mv(long fp, void *pc, long start, long count): the same, with
# start in rbx and count in rcx (SBCL's unwind, assem-rtns.lisp:358)
	.globl nlx_jump_mv
nlx_jump_mv:
	movq %rsi, %r11
	movq %rdi, %rbp
	movq %rdx, %r8
	movq %rcx, %r9
	movabsq $0x5a5a5a5a5a5a5a5a, %rax
	movq %rax, %rdx
	movq %rax, %rsi
	movq %rax, %rdi
	movq %rax, %r10
	movq %rax, %r14
	movq %rax, %r15
	movq %r8, %rbx
	movq %r9, %rcx
	movq %rax, %r8
	movq %rax, %r9
	jmpq *%r11

# void nlx_call(long fp, void *pc, long block): an unwinder calling a cleanup
# (qbcl docs/nlx-design.md, call_with_fp): block sits just above the return
# address.  The cleanup is Lisp code, so it keeps no register of ours.
	.globl nlx_call
nlx_call:
	pushq %rbp
	pushq %rbx
	pushq %r14
	pushq %r15
	pushq %rdx
	movq %rsi, %r11
	movq %rdi, %rbp
	movabsq $0x5a5a5a5a5a5a5a5a, %rax
	movq %rax, %rbx
	movq %rax, %rcx
	movq %rax, %rdx
	movq %rax, %rsi
	movq %rax, %rdi
	movq %rax, %r8
	movq %rax, %r9
	movq %rax, %r10
	movq %rax, %r14
	movq %rax, %r15
	callq *%r11
	addq $8, %rsp
	popq %r15
	popq %r14
	popq %rbx
	popq %rbp
	ret

# ub_lisp (qbcl #41): a Lisp function with SBCL's unboxed return (KNOWN-RETURN:
# leave; ret, no count, CF untouched): its argument in RDI, the values XMM0 =
# x, RDX = x + 1, XMM1 = x + 10 (as doubles); RCX, RDI, RSI, RBX clobbered, CF set
	.globl ub_lisp
ub_lisp:
	popq 8(%rbp)
	cvtsi2sdq %rdi, %xmm0
	leaq 1(%rdi), %rdx
	leaq 10(%rdi), %rsi
	cvtsi2sdq %rsi, %xmm1
	movq $-1, %rcx
	movq $-1, %rdi
	movq $-1, %rsi
	movq $8, %rbx           # a caller that moved RSP to RBX on CF would crash (qbcl run190)
	stc
	leave
	ret

# fx_lisp (qbcl #41): fixed args RDX = a, XMM0 = x (a double), RDI = b; returns
# a + 10*x + 100*b in RDI by the standard convention (RCX = fixnum 1, CF clear)
	.globl fx_lisp
fx_lisp:
	popq 8(%rbp)
	cvttsd2siq %xmm0, %rax
	imulq $10, %rax, %rax
	addq %rdx, %rax
	imulq $100, %rdi, %rdi
	addq %rax, %rdi
	movl $2, %ecx
	movq $-1, %rsi
	clc
	leave
	ret
# fxu_lisp: a fixed arg XMM0 = x; returns 2*x raw in XMM0 (KNOWN-RETURN), CF set
	.globl fxu_lisp
fxu_lisp:
	popq 8(%rbp)
	addsd %xmm0, %xmm0
	movq $8, %rbx
	movq $-1, %rcx
	stc
	leave
	ret

# dv2_routine (qbcl #37 D1): two results, RDI = RDI + 1000 and RSI = 3 * RSI;
# RCX and RAX are scratch, as SBCL's %DATA-VECTOR-AND-INDEX uses RCX.
	.globl dv2_routine
dv2_routine:
	movq $-1, %rcx
	movq $-1, %rax
	addq $1000, %rdi
	leaq (%rsi,%rsi,2), %rsi
	ret

# regs_routine / regs1_routine (qbcl #37 D4/D10/D18): arguments in RAX RBX
# RCX RSI, the result in RAX; RDI and RDX are scratch.
	.globl regs_routine
regs_routine:
	imulq $10, %rbx, %rbx
	addq %rbx, %rax
	imulq $100, %rcx, %rcx
	addq %rcx, %rax
	imulq $1000, %rsi, %rsi
	addq %rsi, %rax
	movq $-1, %rdi
	movq $-1, %rdx
	ret
	.globl regs1_routine
regs1_routine:
	imulq $7, %rax, %rax
	movq $-1, %rdi
	ret

# mv_return_routine: SBCL's return-multiple (assembly/x86-64/assem-rtns.lisp,
# not tls-based-mv-return), with NIL = r12: RCX = count (fixnum), RSI = where
# the values are ([rsi-8], [rsi-16], ...); the frame to return from is rbp's.
	.globl mv_return_routine
mv_return_routine:
	cmpl $2, %ecx
	je 1f
	jb 0f
	cmpl $6, %ecx
	jb 4f
	je 5f
	leaq 16(%rbp), %rbx
	movq %rcx, %rdx
	movq 8(%rbp), %rax
	movq 0(%rbp), %rbp
	xorl %r9d, %r9d
6:	subq $8, %r9
	movq (%rsi,%r9), %r8
	movq %r8, (%rbx,%r9)
	subq $2, %rdx
	jnz 6b
	leaq (%rbx,%r9), %rsp
	movq -8(%rbx), %rdi
	movq -16(%rbx), %rsi
	movq -24(%rbx), %rdx
	stc
	jmpq *%rax
0:	leaq 16(%rbp), %rbx
	movq %r12, %rdi
	movq %r12, %rsi
	movq %r12, %rdx
	stc
	leave
	ret
1:	movq -8(%rsi), %rdi
	clc
	leave
	ret
4:	leaq 16(%rbp), %rbx
	movq -8(%rsi), %rdi
	movq %r12, %rdx
	movq -16(%rsi), %rsi
	stc
	leave
	ret
5:	leaq 16(%rbp), %rbx
	movq -8(%rsi), %rdi
	movq -24(%rsi), %rdx
	movq -16(%rsi), %rsi
	stc
	leave
	ret
	.section .note.GNU-stack,\"\",@progbits
")

(defparameter *driver-c* "
#include <stdio.h>
extern long call_lisp(void *fn, long a0, long a1, long a2, long nargs);
extern long call_lisp_il(void *fn, long a0, long a1, long a2, long nargs,
                         long thread, long nilv);
extern long sp_now(void);
extern long call_on_stack(void *fn, void *top, long arg);
long other_stack[512] __attribute__((aligned(16)));
long seen_frame;
long on_other_stack(long x) { seen_frame = (long)__builtin_frame_address(0); return x * 2; }
extern long id(), add3(), via5(), live(), clobber(), fib(), viareg(), deep(),
  tls(), tlsacross(), isnil(), three(), recv3(), mvloop(), argc(),
  even(), odd(), tail5(), call_from5(), tailreg(), loop5_start(), fa_start(),
  catcher(), catcher_mv(), protect(), mvsumf(), mvtest(), mvmany(), asm2(), asm2live(), asm2loop(), asmr(), asmrlive(), asmrloop(),
  more0(), more1(), m1_7(), m1_1(), m0_5(), m0_9(), m4_9(), m4_4(), m4_12(),
  pushcall(), pushmv(), undefcopy(), fdivc(), fcastdiv(), dcastadd(), fcastlt(), dtoic(),
  ctxarith(), ctxpress(), ctxpresss(), cntcall(), ubcall(), ubcall_live(), fxcall(), fxucall(), fxtail(), ubret_user(), fxin_user(), fx11_user();
extern long spillsc(long);
extern int trap_tests(void);
extern void mv_return_routine(void);
extern void dv2_routine(void);
extern void regs_routine(void), regs1_routine(void);
long fake_nil[512] __attribute__((aligned(16)));
extern void nlx_jump(long fp, void *pc);
extern void nlx_jump_mv(long fp, void *pc, long start, long count);
extern void nlx_call(long fp, void *pc, long block);
static long nlx_fp, nlx_mode, nlx_calls;
static void *nlx_pc;
long cleanup_seen;
void nlx_register(long fp, void *pc) { nlx_fp = fp; nlx_pc = pc; }
long do_nlx(long x) {
  if (nlx_mode == 1) nlx_jump(nlx_fp, nlx_pc);
  if (nlx_mode == 3) nlx_jump_mv(nlx_fp, nlx_pc, 7, 4);
  if (nlx_mode == 2) { nlx_call(nlx_fp, nlx_pc, 0xb10c); nlx_calls++; return 5; }
  return x;
}
long last_cf, last_count, last_r12, last_r13, lisp_entry_fp, last_rbx;
long thread_block[8];

/* The entry under test: the assembly stub, or the IL one (qbcl #25). */
static int use_il, cf_known = 1;
static long chain_extra;
static long call(void *fn, long a0, long a1, long a2, long nargs) {
  if (!use_il) return call_lisp(fn, a0, a1, a2, nargs);
  /* the IL entry is a normal SysV frame below us: deep's chain ends at ours */
  lisp_entry_fp = (long)__builtin_frame_address(0);
  return call_lisp_il(fn, a0, a1, a2, nargs, (long)thread_block, 0x1234);
}

/* Called from Lisp: count the rbp hops up to the frame call_lisp built. */
long walk(void) {
  long *fp = __builtin_frame_address(0);
  long hops = 0;
  /* SysV: rsp was 16-aligned at the call, so after push rbp, rbp is too */
  if ((long)fp % 16 != 0) return -2;
  while ((long)fp != lisp_entry_fp) {
    if (fp[1] == 0 || hops > 1000) return -1;    /* return address present */
    fp = (long *)fp[0];
    hops++;
  }
  return hops;
}

static long cl(long x) {           /* C model of $clobber */
  long a = x + 1, b = a * 3, c = b ^ 85, d = c + a, e = d * 7, f = e - b;
  long g = f | 17, h = g + c, i = h * 5, j = i + d, k = j ^ e;
  long l = k + f, m = l + g, n = m + h;
  return n;
}

static int fails;
static void check(const char *name, long got, long want) {
  int ok = got == want && last_count == 2 && (!cf_known || last_cf == 0)
           && last_r12 == 0x1234 && last_r13 == (long)thread_block;
  printf(\"%s %s => %ld (want %ld) rcx=%ld cf=%ld r12=%s r13=%s\\n\", ok ? \"ok  \" : \"FAIL\",
         name, got, want, last_count, last_cf,
         last_r12 == 0x1234 ? \"kept\" : \"LOST\",
         last_r13 == (long)thread_block ? \"kept\" : \"LOST\");
  if (!ok) fails++;
}

/* a call whose returned count / CF are the point */
static void check_mv(const char *name, long got, long want, long count, long cf) {
  /* with CF set, RBX = the rsp before the callee's frame (newFP + 16) */
  int rbx_ok = !cf_known || cf == 0 || last_rbx == lisp_entry_fp + 16;
  int ok = got == want && last_count == count && (!cf_known || last_cf == cf) && rbx_ok;
  printf(\"%s %s => %ld (want %ld) rcx=%ld (want %ld) cf=%ld (want %ld) rbx=%s\\n\",
         ok ? \"ok  \" : \"FAIL\", name, got, want, last_count, count, last_cf, cf,
         rbx_ok ? \"ok\" : \"WRONG\");
  if (!ok) fails++;
}

/* C model of $more0/$more1/$more4 (qbcl #17): FW the fixed-argument weight,
   A the base of the six values kept across the call, EX the extra arguments */
static long more_model(long fw, long a, const long *ex, long n) {
  long s = 0, j = 0;
  for (long i = 0; i < n; i++) s += (i + 1) * ex[i];
  for (long k = 1; k <= 6; k++) j += a * k + k;
  return fw * 1000000 + n * 10000 + s + j;
}
static const long seq[] = {2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12};

static void run_all(void) {
  check(\"id\", call(id, 42, 0, 0, 1), 42);
  check(\"counted call, 1\", call(cntcall, 1, 7, 0, 2), 2000 + 20 + 7);
  check(\"counted call, 0\", call(cntcall, 0, 0, 0, 2), 20);
  check(\"unboxed call\", call(ubcall, 5, 0, 0, 1), 5 + 15 + 6);
  check(\"unboxed call, a value across it\", call(ubcall_live, 7, 0, 0, 1), 7 + 700);
  check(\"fixed-args call\", call(fxcall, 3, 4, 0, 2), 3 + 30 + 400);
  check(\"fixed-args unboxed call\", call(fxucall, 21, 0, 0, 1), 42);
  check(\"fixed-args tail call\", call(fxtail, 5, 6, 0, 2), 5 + 60 + 100);
  check(\"unboxed return\", call(ubret_user, 10, 0, 0, 1), 81 + 11);
  check(\"fixed-args entries\", call(fxin_user, 3, 4, 0, 2), (3 + 30 + 400) + 9);
  check(\"fixed-args stack arguments\", call(fx11_user, 7, 50, 0, 2), 487371);
  check(\"add3\", call(add3, 10, 20, 30, 3), 10 + 40 + 90);
  check(\"stack args\", call(via5, 5, 0, 0, 1), (1 + 4 + 9 + 16 + 25) + 5);
  long want = cl(7);
  for (int k = 1; k <= 12; k++) want += 7 + k;
  check(\"live across call\", call(live, 7, 0, 0, 1), want);
  check(\"fib\", call(fib, 20, 0, 0, 1), 6765);
  check(\"env/register call\", call(viareg, 5, 0, 0, 1), 105);
  thread_block[1] = 1000;
  check(\"thread load\", call(tls, 5, 0, 0, 1), 1005);
  check(\"thread store\", thread_block[2], 5);
  check(\"thread across a call\", call(tlsacross, 9, 0, 0, 1), 9);
  check(\"nil is R12\", call(isnil, 0x1234, 0, 0, 1), 1);
  check(\"nil is not 7\", call(isnil, 7, 0, 0, 1), 0);
  /* three(10) returns 10, 11, 12 with count 3 (fixnum 6) and CF = 1 */
  check_mv(\"3 values returned\", call(three, 10, 0, 0, 1), 10, 6, 1);
  check(\"3 values received\", call(recv3, 10, 0, 0, 1), 10 + 11 + 12 + 6 + 10000);
  check(\"multiple-value calls keep rsp\", call(mvloop, 1000, 0, 0, 1), call(mvloop, 1, 0, 0, 1));
  check_mv(\"argument count\", call(argc, 1, 2, 3, 3), 6, 2, 0);
  check(\"UNDEF on the path that does not read it\", call(undefcopy, 2, 10, 0, 2), 11 + 15);
  check(\"UNDEF path not taken\", call(undefcopy, 0, 10, 0, 2), 15);
  /* float ops on constants run, not folded (qbcl #31); bits of the result */
  check(\"float: 1.0/2.0 literals\", call(fdivc, 0, 0, 0, 0), 0x3f000000);
  check(\"float: 1.0/2.0 cast of bits\", call(fcastdiv, 0, 0, 0, 0), 0x3f000000);
  check(\"double: 1.0+2.0 cast of bits\", call(dcastadd, 0, 0, 0, 0), 0x4008000000000000L);
  check(\"float: -1.0 < 1.0 cast of bits\", call(fcastlt, 0, 0, 0, 0), 1);
  check(\"double: dtosi -7.5\", call(dtoic, 0, 0, 0, 0), -7);
  check(\"ctx marks: arithmetic, compare, conversions\", call(ctxarith, 2, 0, 0, 1), 6);
  check(\"ctx marks: spilled operands\", call(ctxpress, 1, 0, 0, 1), 1965);
  check(\"ctx marks: spilled single operands\", call(ctxpresss, 1, 0, 0, 1), 1965);
  check(\"C function: spilled singles\", spillsc(1), 1965);
  /* tail calls: constant stack depth, more and fewer stack args, via a register */
  check(\"tail calls: even(10000000)\", call(even, 10000000, 0, 0, 1), 1);
  check(\"tail calls: odd(7)\", call(odd, 7, 0, 0, 1), 1);
  check(\"tail call, 1 in 5 out\", call(tail5, 5, 0, 0, 1), 55);
  check(\"tail call, 5 in 1 out\", call(call_from5, 10, 0, 0, 1), 14);
  check(\"tail call through a register\", call(tailreg, 5, 0, 0, 1), 105);
  check(\"a million tail calls with stack args\", call(loop5_start, 1000000, 0, 0, 1), 3000000);
  check(\"a frame area kept across a million tail calls\", call(fa_start, 1000000, 0, 0, 1), 7000000);
  /* unknown values on the stack (qbcl #14) */
  fake_nil[(2048 - 1480) / 8] = (long)mv_return_routine;
  /* an assembly routine with two results (qbcl #37 D1) */
  fake_nil[(2048 - 1472) / 8] = (long)dv2_routine;
  check(\"asm routine, two results\", call(asm2, 5, 7, 0, 2), 1005L * 1000000 + 21);
  check(\"asm routine, two results live across calls\", call(asm2live, 5, 7, 0, 2),
        (15 + 1000) + 3 * 12 + 1500 + 120000);
  check(\"asm routine, two results in a loop\", call(asm2loop, 10, 0, 0, 1), 4 * 55 + 10 * 1000);
  /* assembly routines with named registers (qbcl #37 D4/D10/D18) */
  fake_nil[(2048 - 1464) / 8] = (long)regs_routine;
  fake_nil[(2048 - 1456) / 8] = (long)regs1_routine;
  check(\"asm routine, named registers\", call(asmr, 1, 2, 3, 3), 1 + 20 + 300 + 3000);
  check(\"asm routine, named registers, values live across calls\", call(asmrlive, 5, 7, 9, 3),
        (9 + 150 + 1200 + 5000) + 1500000 + 120000000);
  check(\"asm routine, named registers in a loop\", call(asmrloop, 10, 0, 0, 1), 1111 * 55 + 7 * 55);
  check(\"mv: 0 values on the stack\", call(mvtest, 0, 0, 0, 1), 0);
  check(\"mv: 1 value\", call(mvtest, 1, 0, 0, 1), 100 + 8000);
  check(\"mv: 3 values\", call(mvtest, 3, 0, 0, 1), 303 + 24000);
  check(\"mv: 4 values\", call(mvtest, 4, 0, 0, 1), 406 + 32000);
  check(\"mv: 40 values\", call(mvtest, 40, 0, 0, 1), 4780 + 320000);
  check(\"mv: receive 3 register values\", call(mvsumf, (long)three, 10, 0, 2), 33 + 24000);
  check(\"mv: receive a single value\", call(mvsumf, (long)id, 42, 0, 2), 42 + 8000);
  check(\"mv: 100000 receives keep rsp\", call(mvmany, 100000, 0, 0, 1), 100000L * (721 + 56000));
  /* &more (qbcl #17) */
  { long ex[] = {6, 7};
    check(\"more: 2 extra in registers\", call(more1, 5, 6, 7, 3), more_model(5, 5, ex, 2)); }
  check(\"more: no extra\", call(more1, 5, 0, 0, 1), more_model(5, 5, seq, 0));
  check(\"more: 6 extra, 4 on the stack\", call(m1_7, 5, 0, 0, 1), more_model(5, 5, seq, 6));
  check(\"more: called with exactly the fixed\", call(m1_1, 5, 0, 0, 1), more_model(5, 5, seq, 0));
  { long ex[] = {5, 2, 3, 4, 5};
    check(\"more: no fixed, 5 extra\", call(m0_5, 5, 0, 0, 1), more_model(0, 5, ex, 5)); }
  { long ex[] = {5, 2, 3, 4, 5, 6, 7, 8, 9};
    check(\"more: no fixed, 9 extra\", call(m0_9, 5, 0, 0, 1), more_model(0, 9, ex, 9)); }
  { long ex[] = {6, 7};
    check(\"more: no fixed, from C\", call(more0, 5, 6, 7, 3), more_model(0, 3, (long[]){5, 6, 7}, 3)); (void)ex; }
  check(\"more: 4 fixed (one on the stack), 5 extra\", call(m4_9, 5, 0, 0, 1),
        more_model(5 + 4 + 9 + 16, 5, seq + 3, 5));
  check(\"more: 4 fixed, none extra\", call(m4_4, 5, 0, 0, 1), more_model(5 + 4 + 9 + 16, 5, seq, 0));
  check(\"more: 4 fixed, 8 extra\", call(m4_12, 5, 0, 0, 1), more_model(5 + 4 + 9 + 16, 5, seq + 3, 8));
  /* call lisp pushed (qbcl #31): 0, 1, 3, 4 and 11 values */
  { long ns[] = {0, 1, 2, 3, 4, 11};
    for (int q = 0; q < 6; q++) {
      long n = ns[q]; char name[64];
      sprintf(name, \"pushed: %ld values to more0\", n);
      check(name, call(pushcall, (long)more0, n, 0, 2), more_model(0, n, seq, n));
      if (n >= 1) {
        sprintf(name, \"pushed: %ld values to more1\", n);
        check(name, call(pushcall, (long)more1, n, 0, 2), more_model(2, 2, seq + 1, n - 1));
      } } }
  check(\"pushed: unknown values back\", call(pushmv, 10, 0, 0, 1), 33 + 6000);
  /* non-local exits (qbcl #18) */
  nlx_mode = 0;
  check(\"nlx: no exit, normal return\", call(catcher, 5, 0, 0, 1), 5);
  nlx_mode = 1;
  check(\"nlx: jump into the entry, values kept\", call(catcher, 5, 0, 0, 1), 5 * 1000 + 15);
  nlx_mode = 3;
  check(\"nlx: entry reads start (rbx) and count (rcx)\", call(catcher_mv, 5, 0, 0, 1), 5 * 1000 + 7 + 400);
  nlx_mode = 2; cleanup_seen = 0; nlx_calls = 0;
  check(\"nlx: cleanup called, returns, caller goes on\", call(protect, 3, 0, 0, 1), 6);
  check(\"nlx: cleanup saw its value and the block\", cleanup_seen, 21 + 0xb10c);
  check(\"nlx: cleanup returned into the unwinder\", nlx_calls, 1);
  nlx_mode = 0;
  /* walk's frame -> deep(0) -> ... -> deep(6): 7 hops to call_lisp's frame */
  check(\"rbp chain\", call(deep, 6, 0, 0, 1), 7 + chain_extra);
}

int main(void) {
  printf(\"-- entry: assembly stub\\n\");
  run_all();
  /* through the IL entry: CF is not recorded, and the walk ends at call()'s
     own frame, two hops past deep(6): deep(6) -> call_lisp_il -> call() */
  use_il = 1; cf_known = 0; chain_extra = 2; thread_block[2] = 0;
  printf(\"-- entry: IL (call_lisp_il)\\n\");
  run_all();
  printf(\"-- rsp from the IL\\n\");
  {
    long here = (long)__builtin_frame_address(0);
    long sp = sp_now();
    int ok = sp < here && here - sp < 4096;
    printf(\"%s getsp: %ld bytes below the C caller's frame\\n\", ok ? \"ok  \" : \"FAIL\", here - sp);
    if (!ok) fails++;
    volatile long canary = 99;
    long r = call_on_stack((void *)on_other_stack, &other_stack[512], 20);
    int on = seen_frame > (long)other_stack && seen_frame < (long)&other_stack[512];
    ok = r == 41 && on && seen_frame % 16 == 0 && canary == 99;
    printf(\"%s setsp: result %ld (want 41), callee %s the other stack, caller's stack %s\\n\",
           ok ? \"ok  \" : \"FAIL\", r, on ? \"on\" : \"NOT on\", canary == 99 ? \"intact\" : \"BROKEN\");
    if (!ok) fails++;
  }
  printf(\"-- traps with more than two values (qbcl #27 option (c))\\n\");
  fails += trap_tests();
  return fails;
}
")

;;; The SIGTRAP side of $trap4/$trap8 (a translation unit of its own, for
;;; _GNU_SOURCE).  ~a is the table of the sc+offset bytes the host SBCL
;;; writes for a descriptor-reg in each of the 16 registers, and the code byte.
(defparameter *trap-driver-c* "
#define _GNU_SOURCE
#include <signal.h>
#include <setjmp.h>
#include <stdio.h>
#include <string.h>
#include <ucontext.h>
extern long call_lisp(void *fn, long a0, long a1, long a2, long nargs);
extern long trap4(), trap4loop(), trap8();
extern long fpgvn(), fploop(), fpsel();
extern long call_lisp5(void *fn, long a0, long a1, long a2, long a3, long a4, long nargs);
extern long ac2(), ac5(), ac0(), acr(), acz(), acm(), acm2();
extern long hd5(), hdm(), hdel();
~a
static const int hw2greg[16] = { REG_RAX, REG_RCX, REG_RDX, REG_RBX, REG_RSP, REG_RBP, REG_RSI,
  REG_RDI, REG_R8, REG_R9, REG_R10, REG_R11, REG_R12, REG_R13, REG_R14, REG_R15 };
static sigjmp_buf trap_jb;
static int trap_n, trap_bad, trap_regs[16];
static long trap_vals[16];
static void on_trap(int sig, siginfo_t *si, void *ctx) {
  ucontext_t *uc = ctx;
  unsigned char *pc = (unsigned char *)uc->uc_mcontext.gregs[REG_RIP];  /* after the CC */
  unsigned char *p = pc + 1;
  (void)sig; (void)si;
  trap_bad = pc[-1] != 0xcc ? 1 : pc[0] != trap_code ? 2 : 0;
  for (int k = 0; k < trap_n && !trap_bad; k++) {
    int r = -1;
    for (int j = 0; j < 16; j++)
      if (memcmp(p, trap_enc[j], trap_enc_len[j]) == 0) { r = j; break; }
    if (r < 0) { trap_bad = 3; break; }
    trap_regs[k] = r;
    trap_vals[k] = uc->uc_mcontext.gregs[hw2greg[r]];
    p += trap_enc_len[r];
  }
  siglongjmp(trap_jb, 1);
}
static int fails;
static void trap_case(const char *name, void *fn, long a, long b, int n, const long *want, long nontrap,
                      long n_ok, long n_trap) {
  long r = call_lisp(fn, a, b, n_ok, 3);
  int ok = r == nontrap;
  printf(\"%s %s without the trap => %ld (want %ld)\\n\", ok ? \"ok  \" : \"FAIL\", name, r, nontrap);
  if (!ok) fails++;
  trap_n = n; trap_bad = -1;
  if (sigsetjmp(trap_jb, 1) == 0) {
    call_lisp(fn, a, b, n_trap, 3);
    printf(\"FAIL %s: no trap\\n\", name); fails++; return;
  }
  ok = trap_bad == 0;
  for (int k = 0; k < n && ok; k++) ok = trap_vals[k] == want[k];
  printf(\"%s %s trap: \", ok ? \"ok  \" : \"FAIL\", name);
  for (int k = 0; k < n; k++) printf(\"%ld@r%d%s\", trap_vals[k], trap_regs[k], k + 1 < n ? \" \" : \"\");
  printf(\" (bad=%d)\\n\", trap_bad);
  if (!ok) fails++;
}
/* qbcl #37 D22: float conversions with the invalid trap unmasked */
static sigjmp_buf fpe_jb;
static void on_fpe(int sig, siginfo_t *si, void *ctx) { (void)sig; (void)si; (void)ctx; siglongjmp(fpe_jb, 1); }
static unsigned get_mxcsr(void) { unsigned m; __asm__ volatile(\"stmxcsr %0\" : \"=m\"(m)); return m; }
static void set_mxcsr(unsigned m) { __asm__ volatile(\"ldmxcsr %0\" : : \"m\"(m)); }
static void fp_case(const char *name, void *fn, long a, long b, long c, int want_trap, long want) {
  unsigned saved = get_mxcsr();
  volatile int trapped = 0;
  volatile long r = 0;
  if (sigsetjmp(fpe_jb, 1) == 0) {
    set_mxcsr(saved & ~~0x80u & ~~0x3fu);          /* unmask invalid, clear the flags */
    r = call_lisp(fn, a, b, c, 3);
  } else trapped = 1;
  set_mxcsr(saved);
  int ok = want_trap ? trapped : (!trapped && r == want);
  if (want_trap)
    printf(\"%s %s: %s (want SIGFPE)\\n\", ok ? \"ok  \" : \"FAIL\", name, trapped ? \"SIGFPE\" : \"no trap\");
  else if (trapped)
    printf(\"FAIL %s: SIGFPE on a path without the conversion\\n\", name);
  else
    printf(\"%s %s => %ld (want %ld, no trap)\\n\", ok ? \"ok  \" : \"FAIL\", name, (long)r, want);
  if (!ok) fails++;
}
static int fptrap_tests(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = on_fpe; sa.sa_flags = SA_SIGINFO;
  sigaction(SIGFPE, &sa, 0);
  long snan = 0x7fa00000L << 32;                 /* high dword: a signalling NaN */
  fp_case(\"fpgvn no conversion\", fpgvn, snan, 0, 0, 0, snan);
  fp_case(\"fploop no conversion\", fploop, snan, 4, 0, 0, 10);
  fp_case(\"fpsel no conversion\", fpsel, snan, 0, 0, 0, 0x7fa00000L);
  fp_case(\"fpgvn converting\", fpgvn, snan, 1, 0, 1, 0);
  fp_case(\"fploop converting\", fploop, snan, 4, 1, 1, 0);
  fp_case(\"fpsel converting\", fpsel, snan, 1, 0, 1, 0);
  signal(SIGFPE, SIG_DFL);
  return 0;
}
/* qbcl #11 (argcheck): at the trap of a wrong count, what the caller left:
   RCX = 2n, RDI/RSI/RDX = arguments 0-2, RAX = the function, rsp = rbp - 24
   (call_lisp5's), arguments 3 and 4 in their slots [rbp-16], [rbp-24]. */
static sigjmp_buf ac_jb;
static long ac_seen[9];
static void on_argtrap(int sig, siginfo_t *si, void *ctx) {
  ucontext_t *uc = ctx;
  greg_t *g = uc->uc_mcontext.gregs;
  unsigned char *pc = (unsigned char *)g[REG_RIP];
  long *fp = (long *)g[REG_RBP];
  (void)sig; (void)si;
  ac_seen[0] = pc[-1] == 0xcc && pc[0] == argtrap_code;
  ac_seen[1] = g[REG_RCX]; ac_seen[2] = g[REG_RDI]; ac_seen[3] = g[REG_RSI];
  ac_seen[4] = g[REG_RDX]; ac_seen[5] = g[REG_RAX]; ac_seen[6] = g[REG_RSP] - g[REG_RBP];
  ac_seen[7] = fp[-2]; ac_seen[8] = fp[-3];
  siglongjmp(ac_jb, 1);
}
static void ac_case(const char *name, void *fn, long nargs, int want_trap, long want) {
  const long a[5] = {101, 202, 303, 404, 505};
  volatile int trapped = 0;
  long r = 0;
  memset(ac_seen, 0, sizeof ac_seen);
  if (sigsetjmp(ac_jb, 1) == 0) r = call_lisp5(fn, a[0], a[1], a[2], a[3], a[4], nargs);
  else trapped = 1;
  int ok;
  if (!want_trap) {
    ok = !trapped && r == want;
    printf(\"%s %s with %ld => %ld (want %ld)\\n\", ok ? \"ok  \" : \"FAIL\", name, nargs, r, want);
  } else {
    ok = trapped && ac_seen[0] && ac_seen[1] == 2 * nargs && ac_seen[2] == a[0] && ac_seen[3] == a[1]
         && ac_seen[4] == a[2] && ac_seen[5] == (long)fn && ac_seen[6] == -24
         && ac_seen[7] == a[3] && ac_seen[8] == a[4];
    printf(\"%s %s with %ld: %s, rcx=%ld rdi=%ld rsi=%ld rdx=%ld rax=%s rsp-rbp=%ld [rbp-16]=%ld [rbp-24]=%ld\\n\",
           ok ? \"ok  \" : \"FAIL\", name, nargs, trapped ? (ac_seen[0] ? \"trap\" : \"another trap\") : \"no trap\",
           ac_seen[1], ac_seen[2], ac_seen[3], ac_seen[4], ac_seen[5] == (long)fn ? \"fn\" : \"WRONG\",
           ac_seen[6], ac_seen[7], ac_seen[8]);
  }
  if (!ok) fails++;
}
static void argcheck_tests(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = on_argtrap; sa.sa_flags = SA_SIGINFO;
  sigaction(SIGTRAP, &sa, 0);
  ac_case(\"ac2 (exactly 2)\", ac2, 2, 0, 202 + 2 * 101 + 3);
  for (long n = 0; n <= 5; n++) if (n != 2) ac_case(\"ac2 (exactly 2)\", ac2, n, 1, 0);
  ac_case(\"ac5 (exactly 5)\", ac5, 5, 0, 505 + 2 * 404 + 3 * 303 + 4 * 202 + 5 * 101);
  ac_case(\"ac5 (exactly 5)\", ac5, 4, 1, 0);
  ac_case(\"ac5 (exactly 5)\", ac5, 1, 1, 0);
  ac_case(\"ac0 (none)\", ac0, 0, 0, 7);
  ac_case(\"ac0 (none)\", ac0, 1, 1, 0);
  ac_case(\"ac0 (none)\", ac0, 5, 1, 0);
  for (long n = 1; n <= 3; n++) ac_case(\"acr (1 to 3)\", acr, n, 0, 2 * n + 101);
  ac_case(\"acr (1 to 3)\", acr, 0, 1, 0);
  ac_case(\"acr (1 to 3)\", acr, 4, 1, 0);
  for (long n = 0; n <= 2; n++) ac_case(\"acz (0 to 2)\", acz, n, 0, 2 * n);
  ac_case(\"acz (0 to 2)\", acz, 3, 1, 0);
  for (long n = 1; n <= 5; n++) ac_case(\"acm (1 or more, &more)\", acm, n, 0, 2 * n + 101);
  ac_case(\"acm (1 or more, &more)\", acm, 0, 1, 0);
  for (long n = 2; n <= 5; n++) ac_case(\"acm2 (2 or more, &more)\", acm2, n, 0, 202 + 2 * 101 + 3 * 2 * n);
  ac_case(\"acm2 (2 or more, &more)\", acm2, 1, 1, 0);
  ac_case(\"acm2 (2 or more, &more)\", acm2, 0, 1, 0);
  signal(SIGTRAP, SIG_DFL);
}
/* qbcl #11 (holdargs): at a trap inside the entry's range the homes still hold
   what the caller passed: RCX = 2n, RDI/RSI/RDX, the stack arguments at
   [rbp-16] and [rbp-24] (hd5); for hdm, whose range calls, the slots qbe-cl
   moved them to, at the offsets its encoder reported (hm_off: a, b, c, the
   count). */
static long hd_seen[11];
static void on_holdtrap(int sig, siginfo_t *si, void *ctx) {
  ucontext_t *uc = ctx;
  greg_t *g = uc->uc_mcontext.gregs;
  unsigned char *pc = (unsigned char *)g[REG_RIP];
  long *fp = (long *)g[REG_RBP];
  (void)sig; (void)si;
  hd_seen[0] = pc[-1] == 0xcc && pc[0] == argtrap_code;
  hd_seen[1] = g[REG_RCX]; hd_seen[2] = g[REG_RDI]; hd_seen[3] = g[REG_RSI]; hd_seen[4] = g[REG_RDX];
  hd_seen[5] = fp[-2]; hd_seen[6] = fp[-3];
  for (int k = 0; k < 4; k++) hd_seen[7 + k] = fp[hm_off[k] / 8];
  siglongjmp(ac_jb, 1);
}
static long hd5_want(const long *a) {
  long n = 10, x1 = a[0] + 1, x2 = a[1] * 3, x3 = a[2] + x1, x4 = a[3] ^ x2, x5 = a[4] - x3, x6 = x1 + x2,
       x7 = x3 * x4, x8 = x5 + x6, x9 = x7 ^ x8, x10 = x9 + n;
  return a[4] + 2 * a[3] + 3 * a[2] + 4 * a[1] + 5 * a[0]
         + x1 + x2 + x3 + x4 + x5 + x6 + x7 + x8 + x9 + x10;
}
static void hold_tests(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = on_holdtrap; sa.sa_flags = SA_SIGINFO;
  sigaction(SIGTRAP, &sa, 0);
  const long a[5] = {101, 202, 303, 404, 505}, t[5] = {7777, 202, 303, 404, 505};
  volatile int trapped;
  long r = call_lisp5(hd5, a[0], a[1], a[2], a[3], a[4], 5);
  int ok = r == hd5_want(a);
  printf(\"%s hd5 (holdargs 5 count) => %ld (want %ld)\\n\", ok ? \"ok  \" : \"FAIL\", r, hd5_want(a));
  if (!ok) fails++;
  trapped = 0; memset(hd_seen, 0, sizeof hd_seen);
  if (sigsetjmp(ac_jb, 1) == 0) call_lisp5(hd5, t[0], t[1], t[2], t[3], t[4], 5); else trapped = 1;
  ok = trapped && hd_seen[0] && hd_seen[1] == 10 && hd_seen[2] == t[0] && hd_seen[3] == t[1]
       && hd_seen[4] == t[2] && hd_seen[5] == t[3] && hd_seen[6] == t[4];
  printf(\"%s hd5 trap in the range: %s, rcx=%ld rdi=%ld rsi=%ld rdx=%ld [rbp-16]=%ld [rbp-24]=%ld\\n\",
         ok ? \"ok  \" : \"FAIL\", trapped ? \"trap\" : \"no trap\",
         hd_seen[1], hd_seen[2], hd_seen[3], hd_seen[4], hd_seen[5], hd_seen[6]);
  if (!ok) fails++;
  r = call_lisp(hdm, a[0], a[1], a[2], 3);
  ok = r == a[2] + 2 * a[1] + 3 * a[0] + 6;
  printf(\"%s hdm (homes moved) => %ld (want %ld)\\n\", ok ? \"ok  \" : \"FAIL\", r, a[2] + 2 * a[1] + 3 * a[0] + 6);
  if (!ok) fails++;
  trapped = 0; memset(hd_seen, 0, sizeof hd_seen);
  if (sigsetjmp(ac_jb, 1) == 0) call_lisp(hdm, t[0], t[1], t[2], 3); else trapped = 1;
  ok = trapped && hd_seen[0] && hd_seen[7] == t[0] && hd_seen[8] == t[1] && hd_seen[9] == t[2] && hd_seen[10] == 6;
  printf(\"%s hdm trap after the call: %s, homes %ld %ld %ld count %ld\\n\", ok ? \"ok  \" : \"FAIL\",
         trapped ? \"trap\" : \"no trap\", hd_seen[7], hd_seen[8], hd_seen[9], hd_seen[10]);
  if (!ok) fails++;
  r = call_lisp(hdel, 5, 6, 0, 2);
  ok = r == 12;
  printf(\"%s hdel (no elsewhere call) => %ld (want 12)\\n\", ok ? \"ok  \" : \"FAIL\", r);
  if (!ok) fails++;
  r = call_lisp(hdel, 0, 6, 0, 2);
  ok = r == 12;
  printf(\"%s hdel (the elsewhere call) => %ld (want 12)\\n\", ok ? \"ok  \" : \"FAIL\", r);
  if (!ok) fails++;
  signal(SIGTRAP, SIG_DFL);
}
int trap_tests(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = on_trap; sa.sa_flags = SA_SIGINFO;
  sigaction(SIGTRAP, &sa, 0);
  long a = 1000, b = 37;
  long w4[4] = { a + 5, b * 3, a + 5, 77 };
  trap_case(\"trap4\", trap4, a, b, 4, w4, a + 5 + b * 3, 0, 1);
  long w4l[4] = { a + 5, b * 3, a ^ 9, b + 11 };
  trap_case(\"trap4loop\", trap4loop, a, b, 4, w4l, 1, 1, 5);
  long w8[8] = { a + 1, a + 2, b + 3, b + 4, a * 5, b * 6, a ^ 7, b ^ 8 };
  long s8 = 0; for (int k = 0; k < 8; k++) s8 += w8[k];
  trap_case(\"trap8\", trap8, a, b, 8, w8, s8, 0, 1);
  signal(SIGTRAP, SIG_DFL);
  printf(\"-- float traps only where the source converts (qbcl #37 D22)\\n\");
  fptrap_tests();
  printf(\"-- argcheck: the entry's argument count, checked before rsp moves (qbcl #11)\\n\");
  argcheck_tests();
  printf(\"-- holdargs: the arguments' homes kept through the entry's range (qbcl #11)\\n\");
  hold_tests();
  return fails;
}
")

(defun trap-table-c ()
  "The C table of sc+offset bytes per register (test/sbcl-trap-op.lisp)."
  (with-output-to-string (s)
    (format s "static const int trap_code = ~d;~%" (qbe::test-trap-code))
    (format s "static const int argtrap_code = ~d;~%" (qbe::test-argtrap-code))
    (format s "static const unsigned char trap_enc[16][8] = {~{~a~^, ~}};~%"
            (loop for r below 16
                  collect (format nil "{~{~d~^, ~}}" (qbe::test-trap-sc+offset-bytes r))))
    (format s "static const int trap_enc_len[16] = {~{~d~^, ~}};~%"
            (loop for r below 16 collect (length (qbe::test-trap-sc+offset-bytes r))))
    ;; qbcl #11 (holdargs): where hdm's homes are (its :arg-homes report)
    (format s "static const int hm_off[4] = {~{~d~^, ~}};~%"
            (loop for (nil (kind nil disp) moved) in (arg-homes-of "hdm")
                  collect (if (and moved (eq kind :frame)) disp (error "hdm: a home not moved to a slot"))))))

(defun arg-homes-of (name &optional (module *lisp-module*))
  "Function NAME of MODULE through the pipeline and the encoder: its
:arg-homes report's homes, or NIL (with its fixups and fn as more values)."
  (let ((qbe::*target* qbe::*amd64-sbcl-target*))
    (qbe::reset-stash)
    (let ((fn (find name (qbe::module-funcs (qbe:parse-string module)) :key #'qbe::fn-name :test #'string=)))
      (qbe::be-backend-pipeline fn)
      (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
        (declare (ignore code syms))
        (values (getf (find :arg-homes fixups :key (lambda (f) (getf f :kind))) :addend) fixups fn)))))

;;; qbcl #11 (holdargs): what the encoder reports (one :arg-homes, where the
;;; caller passed each value unless the range writes its register), none for
;;; a function without holdargs; and the post-allocation check: an
;;; instruction written into the range afterwards that writes a held home is
;;; refused.
(defun check-arg-homes ()
  (flet ((fail (fmt &rest args) (format t "FAIL arg homes: ~?~%" fmt args) (uiop:quit 1)))
    (multiple-value-bind (homes fixups) (arg-homes-of "hd5")
      (unless (= 1 (count :arg-homes fixups :key (lambda (f) (getf f :kind))))
        (fail "hd5: not one :arg-homes report"))
      (unless (equal homes '((0 (:gpr :l 7) nil) (1 (:gpr :l 6) nil) (2 (:gpr :l 2) nil)
                             (3 (:frame :l -16 5) nil) (4 (:frame :l -24 5) nil) (:count (:gpr :l 1) nil)))
        (fail "hd5 reports ~s" homes))
      (format t "ok   arg homes: hd5 ~s~%" homes))
    (let ((homes (arg-homes-of "hdm")))
      (unless (and (equal (mapcar #'first homes) '(0 1 2 :count))
                   (every (lambda (h) (and (third h) (eq (first (second h)) :frame))) homes)
                   (= 4 (length (remove-duplicates (mapcar (lambda (h) (third (second h))) homes)))))
        (fail "hdm reports ~s" homes))
      (format t "ok   arg homes: hdm (moved) ~s~%" homes))
    (let ((homes (arg-homes-of "hdel")))
      (unless (and (equal (mapcar #'first homes) '(0 1)) (every #'third homes))
        (fail "hdel (a call in a segment inside the range) reports ~s" homes))
      (format t "ok   arg homes: hdel (the range's own other segment calls: moved) ~s~%" homes))
    (multiple-value-bind (homes fixups) (arg-homes-of "ac2")
      (when (or homes (find :arg-homes fixups :key (lambda (f) (getf f :kind))))
        (fail "ac2 (no holdargs) reports homes"))
      (format t "ok   arg homes: none without holdargs~%"))
    (dolist (w (list (list "a held register written" "register"
                           (qbe::make-ins :op :copy :cls :l :to (qbe::rg qbe::+rdi+) :arg0 (qbe::rg qbe::+rax+)))
                     (list "a call" "register"
                           (qbe::make-ins :op :call :cls :l :arg0 (qbe::rg qbe::+rax+)
                                          :arg1 (qbe::make-call-ref (qbe::lisp-mask :nreg 0))))
                     (list "a stack home written" "slot"
                           (qbe::make-ins :op :storel :cls :w :arg0 (qbe::rg qbe::+rax+)
                                          :arg1 (qbe::lisp-stack-arg-slot 0)))))
      (destructuring-bind (what needle ins) w
        (let ((fn (nth-value 2 (arg-homes-of "hd5"))))
          (let* ((start (qbe::fn-start fn)) (at (position :holdready (qbe::blk-ins start) :key #'qbe::ins-op)))
            (setf (qbe::blk-ins start) (append (subseq (qbe::blk-ins start) 0 (1+ at)) (list ins)
                                               (subseq (qbe::blk-ins start) (1+ at)))))
          (let ((err (let ((qbe::*target* qbe::*amd64-sbcl-target*))
                       (handler-case (progn (qbe::argholds-check fn) nil) (error (c) (princ-to-string c))))))
            (unless (and err (search "a held home inside the entry's range" err) (search needle err))
              (fail "~a in the range not refused (~a)" what err))
            (format t "ok   arg homes: ~a in the range refused~%" what)))))))

(defun write-file (path text)
  (with-open-file (s path :direction :output :if-exists :supersede) (write-string text s))
  path)

;;; IL qbe-cl must refuse (it would compile it into code that is wrong
;;; under a GC or a signal): (name substring-of-the-error il).
(defparameter *refused-modules*
  '(;; qbcl #25: a counted call takes the three argument registers at most
    ("counted call with a stack argument" "call lisp counted takes register arguments"
     "export lisp function l $cntbad(l %a) {
@start
  %r =l call lisp counted $f(l %a, l %a, l %a, l %a, l 8)
  ret %r
}")
    ;; qbcl #37 D1: asmval reads RSI only right after a two-result routine call
    ("asmval after a one-result routine call" "no assembly-routine call with a second result"
     "export lisp function l $asmbad(l %a) {
@start
  %v =l tasm2bad %a, 1
  %w =l asmval %v, 1
  ret %w
}")
    ("asmval not right after its op" "asmval not right after"
     "export lisp function l $asmapart(l %a) {
@start
  %v =l tasm2 %a, 1
  %x =l call lisp $id(l %a)
  %w =l asmval %v, 1
  %r =l add %w, %x
  ret %r
}")
    ("asmval of a Lisp call" "asmval not right after"
     "export lisp function l $asmlisp(l %a) {
@start
  %v =l call lisp $id(l %a)
  %w =l asmval %v, 1
  ret %w
}")
    ("stack arguments beyond framearea's K" "more than framearea"
     "export lisp framearea 1 2 function l $fabad(l %x) {
@start
  %r =l call lisp tail $sum5(l 1, l 2, l 3, l 4, l %x)
  ret %r
}")
    ("run-time lispsetcount" "lispsetcount"
     "export lisp function l $dyncount(l %n) {
@start
  lispsetcount %n
  ret %n
}")
    ("ctx on an integer op" "ctx on"
     "export lisp function l $ctxint(l %n) {
@start
  %r =l add %n, 1 ctx 1
  ret %r
}")
    ;; qbcl #11 (argcheck): the shapes it needs (amd64-sbcl.lisp lisp-argcheck-entry)
    ("argcheck in a plain function" "argcheck outside a `lisp` function"
     "export function l $acplain(l %a) {
@start
  argcheck 1, 1, @bad, @ok
@ok
  ret %a
@bad
  testargtrap
  hlt
}")
    ("argcheck not in the start block" "argcheck must end the start block"
     "export lisp function l $aclate(l %a) {
@start
  jmp @c
@c
  argcheck 1, 1, @bad, @ok
@ok
  ret %a
@bad
  testargtrap
  hlt
}")
    ("argcheck's @bad reached another way" "also reached another way"
     "export lisp function l $acshared(l %a) {
@start
  argcheck 1, 1, @bad, @ok
@ok
  %c =l csltl %a, 0
  jnz %c, @bad, @out
@out
  ret %a
@bad
  testargtrap
  hlt
}")
    ("argcheck's @bad reading a value" "only target ops without operands"
     "export lisp function l $acread(l %a) {
@start
  argcheck 1, 1, @bad, @ok
@ok
  ret %a
@bad
  testtrap4 (%a, %a, %a, %a)
  hlt
}")
    ("argcheck's @bad going on" "must end in hlt"
     "export lisp function l $acgoes(l %a) {
@start
  argcheck 1, 1, @bad, @ok
@ok
  ret %a
@bad
  testargtrap
  jmp @ok
}")
    ;; qbcl #11 (holdargs): nothing outside the entry's range enters it or
    ;; one of its exits (backend.lisp argholds-plan); the parameters named
    ;; exist; `lisp` only
    ("holdargs: an exit also reached from outside the range" "also reached from @e1"
     "export lisp holdargs 1 function l $hdout(l %a) {
@start
  %c =l ceql %a, 0
  jnz %c, @e1, @e2
@e1
  testlamstart
  jmp @e2
@e2
  testlamstart
  ret %a
}")
    ("holdargs: a range block entered from outside" "also reached from @e1"
     "export lisp holdargs 1 function l $hdin(l %a) {
@start
  %c =l ceql %a, 0
  jnz %c, @r, @e1
@r
  %b =l add %a, 1
  jmp @e2
@e1
  testlamstart
  jmp @r
@e2
  testlamstart
  ret %a
}")
    ("holdargs: more than the parameters" "holdargs 2, but"
     "export lisp holdargs 2 function l $hdmany(l %a) {
@start
  ret %a
}")
    ("holdargs on a plain function" "holdargs without lisp"
     "export holdargs 1 function l $hdplain(l %a) {
@start
  ret %a
}")
    ("lispsetcount for 4 values" "lispsetcount"
     "export lisp function l $four(l %n) {
@start
  lispsetval 1, %n
  lispsetval 2, %n
  lispsetcount 8
  ret %n
}")))

(defun check-refused ()
  (dolist (r *refused-modules*)
    (destructuring-bind (name needle il) r
      (let ((err (handler-case
                     (progn (qbe:be-emit-module (qbe:parse-string il) qbe:*amd64-sbcl-target*) nil)
                   (error (c) (princ-to-string c)))))
        (cond ((and err (search needle err)) (format t "ok   refused: ~a~%" name))
              (t (format t "FAIL refused: ~a (~:[compiled~;~:*~a~])~%" name err)
                 (uiop:quit 1)))))))

;;; Float operations on constants that must stay instructions on amd64_sbcl
;;; (gvn's sbcl-float-env-p, qbcl #31): (function mnemonic).
(defparameter *unfolded-float-ops*
  '(("fdivc" "divss") ("fcastdiv" "divss") ("dcastadd" "addsd")
    ("fcastlt" "ucomiss") ("dtoic" "cvttsd2si")))

(defun check-not-folded (asm)
  (dolist (f *unfolded-float-ops*)
    (destructuring-bind (name mnemonic) f
      (let* ((start (search (format nil "~%~a:~%" name) asm))
             (end (and start (search (format nil "/* end function ~a */" name) asm :start2 start))))
        (cond ((and end (search mnemonic asm :start2 start :end2 end))
               (format t "ok   not folded: ~a keeps ~a~%" name mnemonic))
              (t (format t "FAIL not folded: ~a has no ~a~%" name mnemonic)
                 (uiop:quit 1)))))))

;;; Context marks (qbcl #31, ins-ctx): every :ins-context pseudo-fixup must
;;; name the start of its SSE instruction, and its operands must be what that
;;; instruction's bytes say (decoded here, independently of the encoder):
;;; ModRM reg = the first operand, r/m = the second -- a register, an rbp
;;; slot (disp8/disp32), or a RIP constant whose pool entry has the reported
;;; bits.  (function (ctx opcode-byte operand-kinds)...), and the functions
;;; that must report at least one :frame operand.
(defparameter *context-expect*
  '(("ctxarith" (1 #x2a (:xmm :gpr)) (2 #x5e (:xmm :xmm)) (3 #x59 (:xmm :const))
     (4 #x5c (:xmm :xmm)) (5 #x5a (:xmm :xmm)) (6 #x5a (:xmm :xmm))
     (7 #x2e (:xmm :xmm)) (8 #x2c (:gpr :xmm)))))

(defun decode-sse (code off fixups)
  "Operands (kind n-or-disp-or-bits) of the SSE instruction at OFF, and its opcode."
  (let ((p off) (rex 0))
    (when (member (aref code p) '(#x66 #xf2 #xf3)) (incf p))
    (when (= (logand (aref code p) #xf0) #x40) (setf rex (aref code p)) (incf p))
    (assert (= (aref code p) #x0f) () "no 0F at ~d" p)
    (let* ((opc (aref code (+ p 1))) (m (aref code (+ p 2)))
           (md (ash m -6)) (reg (logior (ash (logand rex 4) 1) (logand (ash m -3) 7)))
           (rm (logior (ash (logand rex 1) 3) (logand m 7)))
           (dpos (+ p 3)))
      (flet ((reg-op (n) (list :reg n))
             (s8 (b) (if (>= b 128) (- b 256) b))
             (s32 (k) (let ((v (loop for j below 4 sum (ash (aref code (+ k j)) (* 8 j)))))
                        (if (>= v #x80000000) (- v #x100000000) v))))
        (values opc
                (reg-op reg)
                (cond ((= md 3) (reg-op rm))
                      ((and (= md 0) (= (logand m 7) 5))
                       (let ((f (find-if (lambda (f) (and (= (getf f :offset) dpos) (eq (getf f :kind) :pc32)))
                                         fixups)))
                         (list :rip (and f (qbe::fp-pool-con-bits
                                            (qbe::make-con :kind :addr :symname (getf f :symbol)))))))
                      ((and (= (logand m 7) 5) (= (logand rex 1) 0))
                       (list :rbp (if (= md 1) (s8 (aref code dpos)) (s32 dpos))))
                      (t (list :other))))))))

(defun operand-matches (reported decoded)
  (destructuring-bind (kind cls x &optional fp) reported
    (ecase kind
      ((:xmm :gpr) (equal decoded (list :reg x)))
      (:frame (and (eql fp 5) (equal decoded (list :rbp x))))
      (:const (and (eq (first decoded) :rip) (second decoded)
                   (= x (ldb (byte (if (member cls '(:l :d)) 64 32) 0) (second decoded))))))))

(defun check-contexts ()
  (let ((qbe::*target* qbe::*amd64-sbcl-target*) (frames 0) (sframes 0))
    (qbe::reset-stash)
    (dolist (fn (qbe::module-funcs (qbe:parse-string *lisp-module*)))
      (when (member (qbe::fn-name fn) '("ctxarith" "ctxpress" "ctxpresss") :test #'string=)
        (qbe::be-backend-pipeline fn)
        (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
          (declare (ignore syms))
          (let ((ctxs (remove :ins-context fixups :key (lambda (f) (getf f :kind)) :test-not #'eq))
                (expect (cdr (assoc (qbe::fn-name fn) *context-expect* :test #'string=))))
            (flet ((fail (fmt &rest args)
                     (format t "FAIL context: ~a: ~?~%" (qbe::fn-name fn) fmt args) (uiop:quit 1)))
              (dolist (f ctxs)
                (destructuring-bind (ctx op1 op2) (getf f :addend)
                  (multiple-value-bind (opc d1 d2) (decode-sse code (getf f :offset) fixups)
                    (unless (and (operand-matches op1 d1) (operand-matches op2 d2))
                      (fail "ctx ~d reports ~s ~s, the bytes say ~s ~s" ctx op1 op2 d1 d2))
                    (when (eq (first op2) :frame) (incf frames))
                    ;; a single in a slot of a lisp function: word-aligned
                    ;; (spill.lisp sp-slot8-p), so SBCL can name it
                    (when (and (eq (first op2) :frame) (eq (second op2) :s))
                      (incf sframes)
                      (unless (zerop (mod (third op2) 8))
                        (fail "ctx ~d: single slot operand at rbp~@d, not word-aligned"
                              ctx (third op2))))
                    (let ((e (assoc ctx expect)))
                      (when (and e (not (and (= opc (second e))
                                             (equal (third e) (list (first op1) (first op2))))))
                        (fail "ctx ~d: opcode ~x ~s, expected ~x ~s" ctx opc
                              (list (first op1) (first op2)) (second e) (third e)))))))
              (let ((want (cond (expect (mapcar #'first expect))
                                ((string= (qbe::fn-name fn) "ctxpresss")
                                 (loop for k from 40 below 58 collect k))
                                (t (loop for k from 20 below 38 collect k))))
                    (got (mapcar (lambda (f) (first (getf f :addend))) ctxs)))
                (unless (equal (sort (copy-list got) #'<) want)
                  (fail "contexts ~s, expected ~s" (sort (copy-list got) #'<) want)))
              (format t "ok   contexts: ~a (~d, operands match the bytes)~%"
                      (qbe::fn-name fn) (length ctxs)))))))
    (if (plusp frames)
        (format t "ok   contexts: ~d spill-slot operands~%" frames)
        (progn (format t "FAIL contexts: no spill-slot operand~%") (uiop:quit 1)))
    (if (plusp sframes)
        (format t "ok   contexts: ~d single spill-slot operands, all word-aligned~%" sframes)
        (progn (format t "FAIL contexts: no single spill-slot operand~%") (uiop:quit 1)))
    ;; the mark prints, and only on what it marks
    (let ((text (with-output-to-string (s)
                  (dolist (fn (qbe::module-funcs (qbe:parse-string *lisp-module*)))
                    (when (string= (qbe::fn-name fn) "ctxarith") (qbe::print-fn fn s))))))
      (if (and (search "div d_1.000000, %a ctx 2" text) (= 8 (count-substr " ctx " text)))
          (format t "ok   contexts: printed~%")
          (progn (format t "FAIL contexts: printed as~%~a~%" text) (uiop:quit 1))))))

;;; Spill slots of class s temps (spill.lisp sp-slot8-p, qbcl #31): in the
;;; lisp function every one is 8-byte (an even slot number in a frame of an
;;; even number of 4-byte units); in the C function, on amd64_sbcl and on
;;; amd64_sysv, they still pack two to an 8-byte unit (some slot is odd).
(defun spill-s-slots (fn)
  (loop for tm across (qbe::fn-tmp fn)
        for k from 0 below (qbe::fn-ntmp fn)
        when (and (>= k qbe::+tmp0+) (eq (qbe::tmp-cls tm) :s) (>= (qbe::tmp-slot tm) 0))
          collect (qbe::tmp-slot tm)))

(defun check-spill-slots ()
  (dolist (case `(("ctxpresss" ,qbe::*amd64-sbcl-target* :wide)
                  ("spillsc" ,qbe::*amd64-sbcl-target* :packed)
                  ("spillsc" ,qbe::*amd64-sysv-target* :packed)))
    (destructuring-bind (name target want) case
      (let ((qbe::*target* target))
        (qbe::reset-stash)
        (let* ((fn (find name (qbe::module-funcs (qbe:parse-string *lisp-module*))
                         :key #'qbe::fn-name :test #'string=))
               (slots (progn (qbe::be-backend-pipeline fn) (spill-s-slots fn)))
               (ok (and (> (length slots) 1)
                        (ecase want
                          (:wide (and (every #'evenp slots) (evenp (qbe::fn-slot fn))
                                      (= (length slots) (length (remove-duplicates slots)))))
                          (:packed (some #'oddp slots))))))
          (format t "~:[FAIL~;ok  ~] spill slots: ~a (~a) ~(~a~): single slots ~s, frame ~d~%"
                  ok name (qbe::target-name target) want (sort (copy-list slots) #'<) (qbe::fn-slot fn))
          (unless ok (uiop:quit 1)))))))

;;; Call return marks (qbcl #11 S2): `call lisp F(...) ctx N` reports the
;;; return address of the machine call as a :call-return pseudo-fixup with
;;; addend N: the byte right after a call instruction (E8 rel32 or FF /2),
;;; before the receive sequence of an unknown-values call or the cmov; and the
;;; byte the call instruction starts at as a :call-site one.  A tail call has
;;; the second only, at its jump.  Encoded only (not run).  A C call with ctx
;;; is refused.
(defparameter *call-return-module* "
export lisp function l $cr1(l %f, l %x) {
@start
  %a =l call lisp %f(l %x) ctx 5
  %b =l call lisp $cr1(l %a, l %x, l %a, l %x, l %a) ctx 6
  %c =l call lisp %f(env %f, l %b)
  %st =l lispmvstart %c
  %d =l call lisp %f(l %b) ctx 7
  %st2 =l lispmvstart %d
  %sp =l getsp
  %p =l sub %sp, 8
  setsp %p
  storel %x, %p
  %e =l call lisp pushed %f(l %sp) ctx 8
  call lisp %f(l %e) ctx 9
  ret %e
}
export lisp function l $cr2(l %f, l %x) {
@start
  %r =l call lisp tail %f(l %x) ctx 5
  ret %r
}
")

(defun call-insn-end-p (code end)
  "Does a call instruction end right before byte END: E8 rel32, or FF /2 on a
register (with or without REX)?"
  (or (and (>= end 5) (= (aref code (- end 5)) #xe8))
      (and (>= end 2) (= (aref code (- end 2)) #xff) (= (logand (aref code (- end 1)) #o370) #o320))))

(defun check-call-returns ()
  (let ((qbe::*target* qbe::*amd64-sbcl-target*))
    (qbe::reset-stash)
    (flet ((fail (fmt &rest args)
             (format t "FAIL call returns: ~?~%" fmt args) (uiop:quit 1)))
      (dolist (fn (qbe::module-funcs (qbe:parse-string *call-return-module*)))
        (qbe::be-backend-pipeline fn)
        (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
          (declare (ignore syms))
          (let* ((tail (search "cr2" (qbe::fn-name fn)))
                 (rets (remove :call-return fixups :key (lambda (f) (getf f :kind)) :test-not #'eq))
                 (sites (remove :call-site fixups :key (lambda (f) (getf f :kind)) :test-not #'eq))
                 (marks (lambda (l) (sort (mapcar (lambda (f) (getf f :addend)) l) #'<))))
            (unless (equal (funcall marks rets) (if tail '() '(5 6 7 8 9)))
              (fail "marks ~s, expected (5 6 7 8 9)" (funcall marks rets)))
            (unless (equal (funcall marks sites) (if tail '(5) '(5 6 7 8 9)))
              (fail "sites ~s" (funcall marks sites)))
            (dolist (f sites)
              (let* ((at (getf f :offset))
                     (ret (find (getf f :addend) rets :key (lambda (f) (getf f :addend))))
                     (op (position-if-not (lambda (b) (= (logand b #xf0) #x40)) code :start at)))
                (unless (if tail
                            ;; jmpq *%r11
                            (and (= (aref code op) #xff) (= (logand (aref code (1+ op)) #o370) #o340))
                            (= (getf ret :offset) (+ op (if (= (aref code op) #xe8) 5 2))))
                  (fail "site ~d at ~d is not its call instruction's start" (getf f :addend) at))))
            (dolist (f rets)
              (unless (call-insn-end-p code (getf f :offset))
                (fail "mark ~d at ~d is not right after a call instruction" (getf f :addend) (getf f :offset))))
            ;; nothing else in the function is a call: one call per mark, and
            ;; the unmarked one (the third)
            (format t "ok   call returns: ~a (~d marks, each right after its call)~%"
                    (qbe::fn-name fn) (length rets))))))
    ;; refused: a C call
    (dolist (bad '("export function l $c(l %f) {~%@s~%  %r =l call %f(l %f) ctx 1~%  ret %r~%}~%"))
      (if (ignore-errors (qbe:parse-string (format nil bad)) t)
          (progn (format t "FAIL call returns: accepted ~a~%" (format nil bad)) (uiop:quit 1))
          (format t "ok   call returns: refused ~a~%" (subseq (format nil bad) 0 30))))))

;;; Debug points (qbcl #11 S3, src/dbglive.lisp): a `ctx N` mark on a Lisp
;;; call, on a target op declared :ctx :before (a trap) or :ctx :after (an
;;; assembly-routine call its isel lowers), reports the temps live there and
;;; where each is, as a :debug-live pseudo-fixup.  Encoded only (not run): the
;;; reports are checked against what the IL says is live, and every location
;;; at a call's return must be a frame slot (no register survives a call).
;;; gvn's replacement is followed: %e2 equals %e1 and gvn keeps only %e1, so
;;; %e2's value is reported at %e1's location, under %e2's name.
(qbe::register-target-op :dbgtrap :il-name "dbgtrap" :targets '("amd64_sbcl") :result nil
  :args '(:l) :effect :writes-state :ctx :before
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore i)) (qbe::e8 e #xcc)))
(qbe::register-target-op :dbgrtn :il-name "dbgrtn" :targets '("amd64_sbcl") :result :l
  :args '(:l) :effect :barrier :ctx :after
  ;; isel: copy RDI <- x ; call [r12+64] (an assembly routine) ; copy r <- RDI,
  ;; the mark moved onto the call, as qbcl's sbcl-ops/generic-arith.lisp does
  :isel (lambda (i fn)
          (qbe::emit :copy :l (qbe::ins-to i) (qbe::rg qbe::+rdi+) nil)
          (qbe::emit :call :l nil (qbe::getcon 64 fn) (qbe::make-call-ref (qbe::asmcall-mask 1)))
          (setf (qbe::ins-ctx (first qbe::*emitted*)) (qbe::ins-ctx i))
          (qbe::emit :copy :l (qbe::rg qbe::+rdi+) (qbe::ins-arg0 i) nil)
          (setf (qbe::ins-arg0 (car qbe::*emitted*))
                (qbe::fixarg (qbe::ins-arg0 (car qbe::*emitted*)) :copy :l fn)))
  :emit (lambda (i e) (declare (ignore i e)) (error "dbgrtn reached emit"))
  :encode (lambda (e i) (declare (ignore i e)) (error "dbgrtn reached the encoder")))

(defparameter *debug-point-module* "
export lisp function l $dp1(l %x, l %y) {
@start
  %a =l add %x, 1
  %b =l call lisp %y(l %a) ctx 3
  %c =l add %b, %a
  dbgtrap %c ctx 4
  %e1 =l mul %c, 3
  %e2 =l mul %c, 3
  %a =l add %c, %x
  %b =l call lisp %y(l %a) ctx 5
  %r =l dbgrtn %b ctx 6
  %d =l add %r, %a
  %d =l add %d, %e1
  %d =l add %d, %e2
  ret %d
}
")

(defun check-debug-points ()
  (let ((qbe::*target* qbe::*amd64-sbcl-target*))
    (qbe::reset-stash)
    (flet ((fail (fmt &rest args)
             (format t "FAIL debug points: ~?~%" fmt args) (uiop:quit 1)))
      (dolist (fn (qbe::module-funcs (qbe:parse-string *debug-point-module*)))
        (qbe::be-backend-pipeline fn)
        (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
          (declare (ignore syms))
          (let ((pts (remove :debug-live fixups :key (lambda (f) (getf f :kind)) :test-not #'eq))
                (rets (remove :call-return fixups :key (lambda (f) (getf f :kind)) :test-not #'eq)))
            (flet ((point (n)
                     (or (find n pts :key (lambda (f) (second (getf f :addend))))
                         (fail "no report for mark ~d" n)))
                   (names (f) (sort (mapcar #'first (third (getf f :addend))) #'string<))
                   (strip (name) (subseq name 0 (or (position #\. name) (length name)))))
              ;; what the IL has live at each point (versions by their base name)
              (loop for (n want) in '((3 ("a" "x" "y")) (4 ("c" "x" "y")) (5 ("a" "e1" "e2")) (6 ("a" "e1" "e2")))
                    for f = (point n)
                    do (unless (equal (mapcar #'strip (names f)) want)
                         (fail "mark ~d reports ~s, expected ~s" n (names f) want))
                       (unless (eq (first (getf f :addend)) :loc)
                         (fail "mark ~d not in the :loc namespace" n)))
              ;; at a call's return, every value is in a frame slot, and the
              ;; report is at the return address the :call-return names
              (dolist (n '(3 5 6))
                (let ((f (point n)) (r (find n rets :key (lambda (f) (getf f :addend)))))
                  (unless (and r (= (getf r :offset) (getf f :offset)))
                    (fail "mark ~d: report at ~s, return address ~s" n (getf f :offset) (and r (getf r :offset))))
                  (dolist (e (third (getf f :addend)))
                    (unless (eq (first (second e)) :frame)
                      (fail "mark ~d: ~a at ~s, not a frame slot" n (first e) (second e))))))
              ;; the routine call's return: right after its call [r12+disp32]
              (let ((off (getf (point 6) :offset)))
                (unless (and (>= off 8) (= (aref code (- off 8)) #x41) (= (aref code (- off 7)) #xff))
                  (fail "mark 6 at ~d is not right after the routine's call" off)))
              ;; the trap: c is live in a register, x in its slot, and the
              ;; report is where the trap's byte is
              (let ((f (point 4)))
                (unless (= (aref code (getf f :offset)) #xcc)
                  (fail "mark 4 is not at the trap's byte"))
                (unless (eq (first (second (assoc "c" (third (getf f :addend)) :test #'string=))) :gpr)
                  (fail "mark 4: c not in a register: ~s" (third (getf f :addend)))))
              ;; gvn: e2 is e1's value, reported at e1's place under e2's name;
              ;; every other name has a place of its own
              (dolist (n '(5 6))
                (let* ((entries (third (getf (point n) :addend)))
                       (e1 (second (assoc "e1" entries :test #'string=)))
                       (e2 (second (assoc "e2" entries :test #'string=))))
                  (unless (equal e1 e2)
                    (fail "mark ~d: e1 at ~s, e2 at ~s" n e1 e2))
                  (unless (= (length (remove-duplicates (mapcar #'second entries) :test #'equal))
                             (1- (length entries)))
                    (fail "mark ~d: places shared: ~s" n entries))))
              (format t "ok   debug points: ~a (~d points: ~{~a~^; ~})~%"
                      (qbe::fn-name fn) (length pts)
                      (mapcar (lambda (f) (format nil "~d ~s" (second (getf f :addend))
                                                  (third (getf f :addend))))
                              pts)))))))
    ;; refused: ctx on a target op not declared with :ctx
    (if (ignore-errors (qbe:parse-string (format nil "export lisp function l $t(l %x) {~%@s~%  %r =l getfp ctx 1~%  ret %r~%}~%")) t)
        (progn (format t "FAIL debug points: ctx accepted on getfp~%") (uiop:quit 1))
        (format t "ok   debug points: ctx refused on an op not declared with :ctx~%"))))

;;; Start points (qbcl #11, src/dbglive.lisp): a target op declared :ctx
;;; :start and marked reports the temps whose value is in one frame slot from
;;; the op to the function's end (an IL temp defined once whose value has a
;;; spill slot), as a :debug-start pseudo-fixup, and the other temps live
;;; there with the reason.  Encoded only.  In $ds1: %a and %x are live across
;;; the call (slots); %e is gvn's copy of %a (reported at %a's slot under its
;;; own name); %v is defined twice (:versions); %f is live there but not
;;; across the call (:no-slot); %c becomes a constant (:gone).  In $ds2 the op
;;; is not in the start block, so nothing is reported (:not-start).
(qbe::register-target-op :dbgstart :il-name "dbgstart" :targets '("amd64_sbcl") :result nil
  :args '() :effect :writes-state :ctx :start
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))

(defparameter *debug-start-module* "
export lisp function l $ds1(l %x, l %y, l %f) {
@start
  %a =l add %x, 1
  %e =l add %x, 1
  %v =l copy %y
  %c =l copy 5
  dbgstart ctx 0
  %b =l call lisp %f(l %a) ctx 1
  %v =l add %v, %b
  %r =l add %v, %a
  %r =l add %r, %x
  %r =l add %r, %e
  %r =l add %r, %c
  ret %r
}
export lisp function l $ds2(l %x, l %f) {
@start
  %a =l add %x, 1
  jnz %x, @b2, @end
@b2
  dbgstart ctx 0
  %b =l call lisp %f(l %a) ctx 1
  %t =l add %b, %a
  ret %t
@end
  ret %a
}
")

(defun check-debug-start ()
  (let ((qbe::*target* qbe::*amd64-sbcl-target*))
    (qbe::reset-stash)
    (flet ((fail (fmt &rest args)
             (format t "FAIL debug start: ~?~%" fmt args) (uiop:quit 1)))
      (dolist (fn (qbe::module-funcs (qbe:parse-string *debug-start-module*)))
        (let ((name (qbe::fn-name fn)))
          (qbe::be-backend-pipeline fn)
          (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
            (declare (ignore code syms))
            (let* ((pts (remove :debug-start fixups :key (lambda (f) (getf f :kind)) :test-not #'eq))
                   (f (first pts))
                   (entries (second (getf f :addend)))
                   (skipped (third (getf f :addend))))
              (unless (and (= (length pts) 1) (eql (first (getf f :addend)) 0))
                (fail "~a: ~d start reports ~s" name (length pts) pts))
              (cond
                ((string= name "ds1")
                 (unless (equal (sort (mapcar #'first entries) #'string<) '("a" "e" "x"))
                   (fail "ds1 reports ~s" entries))
                 (dolist (e entries)
                   (unless (eq (first (second e)) :frame) (fail "ds1: ~a at ~s, not a frame slot" (first e) (second e))))
                 (unless (equal (second (assoc "a" entries :test #'string=)) (second (assoc "e" entries :test #'string=)))
                   (fail "ds1: e not at a's slot: ~s" entries))
                 (unless (equal (sort (mapcar (lambda (x) (list (subseq (first x) 0 (or (position #\. (first x)) (length (first x))))
                                                                (second x)))
                                              skipped)
                                      #'string< :key #'first)
                                '(("c" :gone) ("f" :no-slot) ("v" :versions)))
                   (fail "ds1 skipped ~s" skipped))
                 ;; the call's own report still lists every live value
                 (let ((live (find 1 (remove :debug-live fixups :key (lambda (f) (getf f :kind)) :test-not #'eq)
                                   :key (lambda (f) (second (getf f :addend))))))
                   (unless live (fail "ds1: no :debug-live report at the call"))))
                (t
                 (unless (and (null entries) skipped (every (lambda (x) (eq (second x) :not-start)) skipped))
                   (fail "ds2 reports ~s, skipped ~s" entries skipped))))
              (format t "ok   debug start: ~a (~s; skipped ~s)~%" name entries skipped))))))
    ;; refused: a :ctx :start op with arguments
    (if (ignore-errors (qbe::register-target-op :dbgstartbad :il-name "dbgstartbad" :targets '("amd64_sbcl")
                                                 :result nil :args '(:l) :ctx :start
                                                 :emit (lambda (i e) (declare (ignore i e)))
                                                 :encode (lambda (e i) (declare (ignore e i))))
                       t)
        (progn (format t "FAIL debug start: a :ctx :start op with an argument accepted~%") (uiop:quit 1))
        (format t "ok   debug start: a :ctx :start op with an argument refused~%"))))

;;; dbgkeep (qbcl #11, the constants of debug variables;
;;; src/amd64-sbcl-ops.lisp): `%j =l dbgkeep 10` is a copy the optimizer does
;;; not see through.  Encoded only, as the debug points above.  In $dk1, %k
;;; (copy 10) becomes the constant 10 in gvn and no point reports it; %j
;;; (dbgkeep 10) and %f (dbgkeep of a double) stay temps and are reported at
;;; both points, %j at the trap in a register that the code loads with 10.
;;; In $dk2 (the shape of a definition gcm would move past the point: used in
;;; one successor only) %m (an add) moves to @b and is not reported at mark 5;
;;; %j (dbgkeep) stays in @start, live across the call, and is.  $dk3 and
;;; $dk4 differ only by an unused dbgkeep: dropped, the same bytes.
(defparameter *dbgkeep-module* "
export lisp function l $dk1(l %x, l %y) {
@start
  %k =l copy 10
  %j =l dbgkeep 10
  %f =d dbgkeep d_1.5
  %b =l call lisp %y(l %x) ctx 3
  dbgtrap %b ctx 4
  %g =d add %f, %f
  %gi =l dtosi %g
  %r =l add %k, %j
  %r =l add %r, %gi
  %r =l add %r, %b
  ret %r
}
export lisp function l $dk2(l %x, l %y) {
@start
  %j =l dbgkeep 7
  %m =l add %x, 7
  %b =l call lisp %y(l %x) ctx 5
  jnz %b, @a, @b
@a
  ret %b
@b
  %r =l add %j, %m
  ret %r
}
export lisp function l $dk3(l %x) {
@start
  %r =l add %x, 1
  ret %r
}
export lisp function l $dk4(l %x) {
@start
  %u =l dbgkeep 99
  %r =l add %x, 1
  ret %r
}
")

(defun check-dbgkeep ()
  (let ((qbe::*target* qbe::*amd64-sbcl-target*) (bytes '()))
    (qbe::reset-stash)
    (flet ((fail (fmt &rest args)
             (format t "FAIL dbgkeep: ~?~%" fmt args) (uiop:quit 1)))
      (dolist (fn (qbe::module-funcs (qbe:parse-string *dbgkeep-module*)))
        (let ((name (qbe::fn-name fn)))
          (qbe::be-backend-pipeline fn)
          (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
            (declare (ignore syms))
            (push (cons name code) bytes)
            (let ((pts (remove :debug-live fixups :key (lambda (f) (getf f :kind)) :test-not #'eq)))
              (flet ((entries (n)
                       (let ((f (find n pts :key (lambda (f) (second (getf f :addend))))))
                         (unless f (fail "~a: no report for mark ~d" name n))
                         (values (third (getf f :addend)) (getf f :offset))))
                     (has (name entries) (assoc name entries :test #'string=)))
                (cond
                  ((string= name "dk1")
                   (dolist (n '(3 4))
                     (let ((e (entries n)))
                       (when (has "k" e) (fail "dk1 mark ~d reports k (a copy of a constant): ~s" n e))
                       (unless (and (has "j" e) (has "f" e)) (fail "dk1 mark ~d lacks j or f: ~s" n e))))
                   ;; at the trap j is where the code wrote 10: a register
                   ;; (movl $10, r32), or its frame slot (live across the
                   ;; call: that, then movq r64, disp8(%rbp))
                   (multiple-value-bind (e off) (entries 4)
                     (let ((loc (second (has "j" e))) (before (coerce (subseq code 0 off) 'list)))
                       (flet ((movimm (r) (append (if (>= r 8) (list #x41) '()) (list (+ #xb8 (logand r 7)) 10 0 0 0))))
                         (unless (ecase (first loc)
                                   (:gpr (search (movimm (car (last loc))) before))
                                   (:frame (loop for r below 16
                                                 thereis (search (append (movimm r)
                                                                         (list (if (>= r 8) #x4c #x48) #x89
                                                                               (logior #x45 (ash (logand r 7) 3))
                                                                               (logand (third loc) #xff)))
                                                                 before))))
                           (fail "dk1: j at ~s, but no write of 10 there before the trap" loc)))))
                   (format t "ok   dbgkeep: dk1 (k gone, j and f reported: ~s)~%" (entries 4)))
                  ((string= name "dk2")
                   (let ((e (entries 5)))
                     (when (has "m" e) (fail "dk2 mark 5 reports m (control: gcm moves it to @b): ~s" e))
                     (unless (has "j" e) (fail "dk2 mark 5 lacks j (dbgkeep kept in @start): ~s" e))
                     (format t "ok   dbgkeep: dk2 (m moved and not reported, j kept: ~s)~%" e))))))))))
    (unless (equalp (cdr (assoc "dk3" bytes :test #'string=)) (cdr (assoc "dk4" bytes :test #'string=)))
      (format t "FAIL dbgkeep: an unused dbgkeep changed the code~%") (uiop:quit 1))
    (format t "ok   dbgkeep: an unused dbgkeep is dropped (dk3 = dk4, ~d bytes)~%"
            (length (cdr (assoc "dk3" bytes :test #'string=))))))

;;; Same values through copies (qbcl #11, src/dbglive.lisp step 2): when a
;;; recorded temp and what gvn replaced it with are dead at a point, a temp
;;; holding the same value through `copy` chains (isel makes dbgkeep a copy)
;;; and live there is reported under the recorded name.  Encoded only.  In
;;; each function gcm hoists the loop-invariant `mul` out of the loop, so its
;;; operand dies before the call.  $fc1: %a dies, %j (a copy of %a) lives:
;;; a is reported at j's place.  $fc2: the other way (%j dies, its source %a
;;; lives).  $fc4: two copies deep (%a, %j die; %k = copy of %j lives).
;;; $fc3: %j is a `w` copy of the `l` %a (another width): a is not reported.
(defparameter *follow-copies-module* "
export lisp function l $fc1(l %x, l %y) {
@start
  %a =l add %x, 1
  %j =l dbgkeep %a
  jmp @loop
@loop
  %i =l phi @start 0, @loop %i2
  %b =l call lisp %y(l %i) ctx 3
  %m =l mul %a, 3
  %i2 =l add %b, %m
  jnz %i2, @loop, @end
@end
  %r =l add %i2, %j
  ret %r
}
export lisp function l $fc2(l %x, l %y) {
@start
  %a =l add %x, 1
  %j =l dbgkeep %a
  jmp @loop
@loop
  %i =l phi @start 0, @loop %i2
  %b =l call lisp %y(l %i) ctx 3
  %m =l mul %j, 3
  %i2 =l add %b, %m
  jnz %i2, @loop, @end
@end
  %r =l add %i2, %a
  ret %r
}
export lisp function l $fc3(l %x, l %y) {
@start
  %a =l add %x, 1
  %j =w dbgkeep %a
  jmp @loop
@loop
  %i =l phi @start 0, @loop %i2
  %b =l call lisp %y(l %i) ctx 3
  %m =l mul %a, 3
  %i2 =l add %b, %m
  jnz %i2, @loop, @end
@end
  %jl =l extsw %j
  %r =l add %i2, %jl
  ret %r
}
export lisp function l $fc4(l %x, l %y) {
@start
  %a =l add %x, 1
  %j =l dbgkeep %a
  %k =l dbgkeep %j
  jmp @loop
@loop
  %i =l phi @start 0, @loop %i2
  %b =l call lisp %y(l %i) ctx 3
  %m =l mul %a, 3
  %n =l mul %j, 5
  %i2 =l add %b, %m
  %i2 =l add %i2, %n
  jnz %i2, @loop, @end
@end
  %r =l add %i2, %k
  ret %r
}
")

(defun check-follow-copies ()
  (let ((qbe::*target* qbe::*amd64-sbcl-target*))
    (qbe::reset-stash)
    (flet ((fail (fmt &rest args)
             (format t "FAIL follow copies: ~?~%" fmt args) (uiop:quit 1)))
      (dolist (fn (qbe::module-funcs (qbe:parse-string *follow-copies-module*)))
        (let ((name (qbe::fn-name fn)))
          (qbe::be-backend-pipeline fn)
          (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
            (declare (ignore code syms))
            (let* ((f (find 3 (remove :debug-live fixups :key (lambda (f) (getf f :kind)) :test-not #'eq)
                            :key (lambda (f) (second (getf f :addend)))))
                   (e (if f (third (getf f :addend)) (fail "~a: no report for mark 3" name))))
              (flet ((loc (n) (second (assoc n e :test #'string=))))
                (multiple-value-bind (same absent)
                    (cond ((string= name "fc3") (values '("j") '("a")))
                          ((string= name "fc4") (values '("a" "j" "k") '()))
                          (t (values '("a" "j") '())))
                  (dolist (n same) (unless (loc n) (fail "~a: ~a not reported: ~s" name n e)))
                  (unless (every (lambda (n) (equal (loc n) (loc (first same)))) same)
                    (fail "~a: ~{~a~^, ~} not at one place: ~s" name same e))
                  (dolist (n absent) (when (loc n) (fail "~a: ~a reported (another width): ~s" name n e)))
                  (format t "ok   follow copies: ~a (~s)~%" name e))))))))))

;;; Slot reports (qbcl #11, SBCL's closure-save; src/dbglive.lisp "Slot
;;; reports", src/amd64-sbcl-ops.lisp dbgslot): `dbgslot %s, N` reports the
;;; frame location of %s, a fixed-size alloc of the start block, under key N,
;;; and emits nothing.  Encoded only, as the debug points above.  $sl1: two
;;; slots, each stored once (one value is also live across the call, so it
;;; has a spill slot too): two reports, two 8-byte slots off rbp, each
;;; written by a `movq %reg, disp(%rbp)` before the call.  $sl0: $sl1 without
;;; the ops: no report, and promote turns the slots into temps (the stores
;;; go: fewer bytes).  $sl3 / $sl4: one slot reported once / twice (keys 5
;;; and 6): the same bytes, both reports at one place.  Refused: a parameter
;;; as the slot, a key that is not a constant.
(defparameter *debug-slot-module* "
export lisp function l $sl1(l %x, l %y) {
@start
  %cs =l alloc8 8
  %c2 =l alloc8 8
  dbgslot %cs, 3
  dbgslot %c2, 4
  storel %x, %cs
  storel %y, %c2
  %b =l call lisp %y(l %x)
  %r =l add %b, %x
  ret %r
}
export lisp function l $sl0(l %x, l %y) {
@start
  %cs =l alloc8 8
  %c2 =l alloc8 8
  storel %x, %cs
  storel %y, %c2
  %b =l call lisp %y(l %x)
  %r =l add %b, %x
  ret %r
}
export lisp function l $sl3(l %x, l %y) {
@start
  %cs =l alloc8 8
  dbgslot %cs, 5
  storel %y, %cs
  %b =l call lisp %y(l %x)
  ret %b
}
export lisp function l $sl4(l %x, l %y) {
@start
  %cs =l alloc8 8
  dbgslot %cs, 5
  dbgslot %cs, 6
  storel %y, %cs
  %b =l call lisp %y(l %x)
  ret %b
}
")

(defun debug-slot-encode (text)
  "Each function of TEXT through the pipeline and the encoder: ((name code
reports) ...), REPORTS its :debug-slot addends."
  (let ((qbe::*target* qbe::*amd64-sbcl-target*))
    (qbe::reset-stash)
    (loop for fn in (qbe::module-funcs (qbe:parse-string text))
          collect (progn
                    (qbe::be-backend-pipeline fn)
                    (multiple-value-bind (code syms fixups) (qbe::enc-fn fn)
                      (declare (ignore syms))
                      (list (qbe::fn-name fn) code
                            (loop for f in fixups when (eq (getf f :kind) :debug-slot) collect (getf f :addend))))))))

(defun check-debug-slots ()
  (flet ((fail (fmt &rest args)
           (format t "FAIL debug slots: ~?~%" fmt args) (uiop:quit 1))
         (stores-to (code disp)
           ;; movq r64, disp8(%rbp): REX.W(.R) 89 /r with mod 01, rm 101
           (loop for r below 16
                 thereis (search (list (if (>= r 8) #x4c #x48) #x89 (logior #x45 (ash (logand r 7) 3))
                                       (logand disp #xff))
                                 code)))
         (rbp () (qbe::rhw (qbe::rg qbe::+rbp+))))
    (let* ((all (debug-slot-encode *debug-slot-module*))
           (by (lambda (n) (or (assoc n all :test #'string=) (fail "no function ~a" n)))))
      (destructuring-bind (code reps) (rest (funcall by "sl1"))
        (unless (equal (sort (mapcar #'first reps) #'<) '(3 4)) (fail "sl1: reports ~s" reps))
        (let ((locs (mapcar #'second reps)))
          (dolist (l locs)
            (destructuring-bind (kind cls disp fp) l
              (unless (and (eq kind :frame) (eq cls :l) (eql fp (rbp)) (minusp disp) (zerop (mod disp 8))
                           (>= disp -128))
                (fail "sl1: location ~s" l))
              (unless (stores-to (coerce code 'list) disp)
                (fail "sl1: no movq to ~d(%rbp) for ~s" disp l))))
          (unless (/= (third (first locs)) (third (second locs))) (fail "sl1: one place for two slots ~s" locs))
          (format t "ok   debug slots: sl1 (~s, each stored)~%" reps)))
      (destructuring-bind (code reps) (rest (funcall by "sl0"))
        (when reps (fail "sl0: reports ~s" reps))
        (unless (< (length code) (length (second (funcall by "sl1"))))
          (fail "sl0: ~d bytes, not fewer than sl1's ~d (the stores kept?)" (length code) (length (second (funcall by "sl1")))))
        (format t "ok   debug slots: sl0 (no op: no report, slots promoted, ~d bytes)~%" (length code)))
      (destructuring-bind (c3 r3) (rest (funcall by "sl3"))
        (destructuring-bind (c4 r4) (rest (funcall by "sl4"))
          (unless (equalp c3 c4) (fail "sl3 / sl4: a second dbgslot changed the code"))
          (unless (and (= 1 (length r3)) (= 2 (length r4))
                       (equal (sort (mapcar #'first r4) #'<) '(5 6))
                       (every (lambda (r) (equal (second r) (second (first r3)))) r4))
            (fail "sl3 / sl4: reports ~s / ~s" r3 r4))
          (unless (stores-to (coerce c3 'list) (third (second (first r3)))) (fail "sl3: no store to ~s" r3))
          (format t "ok   debug slots: sl3 = sl4 (~d bytes; ~s)~%" (length c3) r4))))
    (dolist (bad '(("a parameter" "export lisp function l $sb1(l %x) {
@start
  dbgslot %x, 1
  ret %x
}")
                   ("a key that is not a constant" "export lisp function l $sb2(l %x) {
@start
  %cs =l alloc8 8
  storel %x, %cs
  dbgslot %cs, %x
  ret %x
}")))
      (if (ignore-errors (debug-slot-encode (second bad)) t)
          (fail "~a accepted" (first bad))
          (format t "ok   debug slots: ~a refused~%" (first bad))))))

(defun count-substr (needle hay)
  (loop with start = 0 for p = (search needle hay :start2 start)
        while p count t do (setf start (1+ p))))

(defun run ()
  (check-refused)
  (check-arg-homes)
  (check-contexts)
  (check-call-returns)
  (check-debug-points)
  (check-debug-start)
  (check-dbgkeep)
  (check-follow-copies)
  (check-debug-slots)
  (check-spill-slots)
  (let* ((asm (qbe:be-emit-module (qbe:parse-string *lisp-module*) qbe:*amd64-sbcl-target*))
         (lisp-s (write-file (uiop:tmpize-pathname (merge-pathnames "sbcl-e2e-lisp.s" (uiop:temporary-directory))) asm))
         (drv-s (write-file (uiop:tmpize-pathname (merge-pathnames "sbcl-e2e-drv.s" (uiop:temporary-directory))) *driver-asm*))
         (drv-c (write-file (uiop:tmpize-pathname (merge-pathnames "sbcl-e2e-main.c" (uiop:temporary-directory))) *driver-c*))
         (trap-c (write-file (uiop:tmpize-pathname (merge-pathnames "sbcl-e2e-trap.c" (uiop:temporary-directory)))
                             (format nil *trap-driver-c* (trap-table-c))))
         (exe (uiop:tmpize-pathname (merge-pathnames "sbcl-e2e.out" (uiop:temporary-directory)))))
    (check-not-folded asm)
    (uiop:run-program (list "cc" "-O0" "-fno-omit-frame-pointer"
                            (namestring lisp-s) (namestring drv-s) (namestring drv-c)
                            (namestring trap-c) "-o" (namestring exe))
                      :output t :error-output t)
    (multiple-value-bind (out err code)
        (uiop:run-program (list (namestring exe)) :output :string :error-output :string
                                                  :ignore-error-status t)
      (declare (ignore err))
      (write-string out)
      (format t "~&amd64_sbcl e2e: ~:[FAIL (~d)~;all passed~*~]~%" (zerop code) code)
      (uiop:quit (if (zerop code) 0 1)))))

(run)
