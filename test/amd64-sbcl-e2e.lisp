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
export lisp function l $dyncount(l %n) {
@start
  lispsetcount %n
  ret %n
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
  tls(), tlsacross(), isnil(), three(), recv3(), mvloop(), argc(), dyncount(),
  even(), odd(), tail5(), call_from5(), tailreg(), loop5_start(),
  catcher(), catcher_mv(), protect();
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

static void run_all(void) {
  check(\"id\", call(id, 42, 0, 0, 1), 42);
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
  check_mv(\"run-time count, single\", call(dyncount, 2, 0, 0, 1), 2, 2, 0);
  check_mv(\"run-time count, multiple\", call(dyncount, 8, 0, 0, 1), 8, 8, 1);
  check_mv(\"run-time count, zero\", call(dyncount, 0, 0, 0, 1), 0, 0, 1);
  /* tail calls: constant stack depth, more and fewer stack args, via a register */
  check(\"tail calls: even(10000000)\", call(even, 10000000, 0, 0, 1), 1);
  check(\"tail calls: odd(7)\", call(odd, 7, 0, 0, 1), 1);
  check(\"tail call, 1 in 5 out\", call(tail5, 5, 0, 0, 1), 55);
  check(\"tail call, 5 in 1 out\", call(call_from5, 10, 0, 0, 1), 14);
  check(\"tail call through a register\", call(tailreg, 5, 0, 0, 1), 105);
  check(\"a million tail calls with stack args\", call(loop5_start, 1000000, 0, 0, 1), 3000000);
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
  return fails;
}
")

(defun write-file (path text)
  (with-open-file (s path :direction :output :if-exists :supersede) (write-string text s))
  path)

(defun run ()
  (let* ((asm (qbe:be-emit-module (qbe:parse-string *lisp-module*) qbe:*amd64-sbcl-target*))
         (lisp-s (write-file (uiop:tmpize-pathname #p"/tmp/sbcl-e2e-lisp.s") asm))
         (drv-s (write-file (uiop:tmpize-pathname #p"/tmp/sbcl-e2e-drv.s") *driver-asm*))
         (drv-c (write-file (uiop:tmpize-pathname #p"/tmp/sbcl-e2e-main.c") *driver-c*))
         (exe (uiop:tmpize-pathname #p"/tmp/sbcl-e2e.out")))
    (uiop:run-program (list "cc" "-O0" "-fno-omit-frame-pointer"
                            (namestring lisp-s) (namestring drv-s) (namestring drv-c)
                            "-o" (namestring exe))
                      :output t :error-output t)
    (multiple-value-bind (out err code)
        (uiop:run-program (list (namestring exe)) :output :string :error-output :string
                                                  :ignore-error-status t)
      (declare (ignore err))
      (write-string out)
      (format t "~&amd64_sbcl e2e: ~:[FAIL (~d)~;all passed~*~]~%" (zerop code) code)
      (uiop:quit (if (zerop code) 0 1)))))

(run)
