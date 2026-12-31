# What qbe-cl adds for SBCL

qbe-cl is a port of QBE. Everything in this file is **not upstream QBE**. It was
added so that qbe-cl can generate code for SBCL, for the qbcl project, which
replaces SBCL's x86-64 VOP backend with qbe-cl. In the source, these changes
carry a `not upstream` comment.

**About the references.** The qbcl repository is not public yet. "qbcl #N"
(an issue there), "decision N", "worklog N", "runN" and "qbcl docs/..." in this
file, the source, the tests and the commit messages say where a change came
from, for those who can look it up; nothing needed to understand or change the
code should be only there. If a comment leans on one of them, that is a defect
of the comment.

This file is the map: what each extension is, why SBCL needs it, where it lives,
which tests guard it, and whether it is target-agnostic or amd64-only. The
README's `amd64_sbcl` section describes the IL a producer writes; this file
describes the parts and how they hang together.

## 1. How the pieces fit

**Three layers.**

1. *Target-agnostic mechanisms in the shared core.* New IL syntax (`lisp`,
   `ctx N`, `abs $name`, class `o`, list arguments), declared target ops
   (`src/target-ops.lisp`), the Lisp-object pass (`src/gcroots.lisp`), the
   debug-point pass (`src/dbglive.lisp`), and the float-trap rules in gvn/gcm/
   ifopt. They parse on every target and the target-independent passes run
   them everywhere. A target that cannot lower one of them **refuses the
   function with an error naming it**, never lowers it as something else.
2. *amd64 code shared by every amd64 target* (`amd64-abi`, `amd64-isel`,
   `amd64-emit`, `amd64-encode`). The branches for SBCL here are keyed by the
   function's convention (`lisp-fn-p`), by an RCall mask bit that only
   `amd64_sbcl`'s abi1 produces, by an op only `amd64_sbcl` accepts, by the
   target (`lisp-target-p`), or, for keeping the upper lanes of an XMM register
   0, by `fn-zero-lanes-p` (`amd64_sbcl`, or a function that uses class v). On
   `amd64_sysv` / `_apple` / `_win` none of them is taken for ordinary QBE IL,
   which the fidelity tests (golden `-d` dumps), the corpus `as`-diff and
   `test/amd64-fzero.lisp` confirm.
3. *`amd64_sbcl` only*: `src/amd64-sbcl.lisp` (the Lisp calling convention:
   abi1 for Lisp functions and calls, RCall masks, register sets) and
   `src/amd64-sbcl-ops.lisp` (its declared target ops). The target instance is
   `*amd64-sbcl-target*` in `src/amd64-targ.lisp`.

**Where each extension acts in the pipeline** (`be-backend-pipeline`,
`src/amd64-emit.lisp`):

```
parse            lisp / framearea / holdargs / call lisp [tail|pushed|counted] / ctx N /
                 abs $x / class o / name (a, b, c) -> xarg / blkaddr -> :nlx /
                 argcheck / target ops
fill-cfg         a lisp function keeps each ret (no merged return block)
gcr-check-classes  class o as written
promote/loadopt/coalesce   skipped in a function with jump-in entries (:nlx)
ssa, dbg-snapshot          debug points: temps live at each ctx mark
gvn              no float folding; trap-capable float ins pinned; replaced
                 temps recorded for debug points (fn-dbg-repl)
simplcfg         a block holding a :boundary op is not joined to its predecessor
gcm              trap-capable float ins pinned; xarg runs stay with their op;
                 nothing sunk after a `call lisp tail`
ifconvert        no speculation of a pinned (trap-capable) instruction
gcroots          class o lowered to l; keepalive for derived pointers
abi1             lisp-conv-check / target-op-check; Lisp convention; jump-in entries;
                 argcheck's shape
isel             check-abs-cons; target ops (:fixed-regs, :isel, xargs);
                 asmval; ctx moved onto the SSE instruction
argholds-plan    holdargs: each held value's home; the moved values' stores,
                 holdready, hold marks at the range's exits (A12)
dbg-final-live   debug points: which recorded temps are still live (or a
                 temp of the same value through copies)
spill            8-byte slots for single floats in lisp functions; xargs in regs;
                 held registers live in the entry's range
rega             dbg-rega-note (locations); a dead non-removable target op kept;
                 edge-move blocks at the end of their predecessor's segment;
                 no temp in a held register in the entry's range
argholds-check   holdargs: nothing in the entry's range writes a home
emit / encode    Lisp prologue/epilogue (argcheck's compare and jump before rsp
                 moves), call sequences; the encoder's reports; the gap a
                 :boundary op's :gap asks for before its segment
```

**Reports.** The amd64 encoder (`enc-fn`, `src/amd64-encode.lisp`) returns
code bytes, symbols and fixups. Besides real relocations it records
*pseudo-fixups*: entries of the same shape `(:offset :symbol :kind :addend)`
that patch nothing. A consumer that does not know a kind drops it. The text
emitter writes none of them; only the encoder reports them.

| `:kind` | Reported at | Trigger | `:addend` |
|---|---|---|---|
| `:abs32` (a real fixup) | a 4-byte field | an `abs $name` operand | the offset added to the symbol's value |
| `:frame-ready` | right after `popq 8(%rbp)` | every `lisp` function's prologue | nil |
| `:ins-context` | the SSE instruction's start | a float instruction marked `ctx N` | `(N operand...)` |
| `:call-site` | the call instruction's start (a tail call: its jump) | `call lisp ... ctx N` | `N` |
| `:call-return` | the call's return address | `call lisp ... ctx N` (not tail) | `N` |
| `:debug-live` | a debug point | a `ctx N` mark on a Lisp call, a `:ctx` target op, or a float instruction | `(namespace N ((name location)...))` |
| `:debug-start` | the op's address | a target op declared `:ctx :start`, marked | `(N ((name slot)...) ((name reason)...))` |
| `:segment-gap` | the gap's first byte | a `:boundary` op whose `:gap` asks for N > 0 bytes (E7) | `N` |
| `:arg-check` | the first byte of the argument-count check | a `lisp` function with `argcheck` (A11) | `(MIN . MAX)` |
| `:arg-homes` | where every held value is in its home (`holdready`) | a `lisp` function with `holdargs` (A12) | `((key location moved) ...)` |
| `:debug-slot` | the op's address (meaningless) | `dbgslot %s, N` on a fixed-size alloc of the start block (E8) | `(N location)` |

**The `ctx N` mark** (`ins-ctx`, `src/ir.lisp`) is the one hook behind four of
these. It is an integer the producer gives meaning to (qbcl: an index into its
own table of code locations). It rides on the instruction through every pass
(`copy-ins`, rega's copy) and isel moves it onto the machine instruction that
matters. Then:

- on a float instruction (namespace `:float`): `:ins-context` (where the SIMD
  exception faults, and where each operand is), and `:debug-live` (`:before`);
- on `call lisp` (namespace `:loc`): `:call-return`, and `:debug-live`
  (`:after`, at the return address);
- on a target op declared `:ctx :before` / `:after` (namespace `:loc`):
  `:debug-live` as the op starts (a trap) or right after the assembly-routine
  call its isel makes;
- on a target op declared `:ctx :start`: `:debug-start` instead.

`:debug-live` / `:debug-start` are computed in three steps: `dbg-snapshot`
(after SSA), `dbg-final-live` (before spill), `dbg-rega-note` (in rega). A
function with no mark does none of it (`fn-dbg` stays nil).

**Refusals.** Each extension that a target cannot lower is refused where it
would first be lowered:

| Extension | Refused by | Where |
|---|---|---|
| `lisp function`, `call lisp`, Lisp-only ops | `lisp-conv-check` (not `amd64_sbcl`) | abi1 of amd64_sysv/apple, amd64_win, arm64*, rv64; `wa-emit-module` (wasm) |
| a declared target op / jump on another target | `target-op-check` (its `:targets`) | the same places |
| a target op with a `:gap` (E7) | `target-op-check` (`target-segment-gaps` nil) | the same places but the abi1 of the amd64 targets and `arm64_sbcl` |
| `argcheck` (A11) | `target-op-check` (`target-arg-check` nil) | the same places as `lisp function` |
| `holdargs` (A12) | `target-op-check` (`target-arg-holds` nil) | the same places as `lisp function` |
| `abs $name` | `check-abs-cons` (`target-abs-cons` nil) | isel of amd64 (non-sbcl), arm64, rv64; wasm |
| class `o` | `gcr-has-o-p` | arm64 and rv64 pipelines |

`lisp-conv-check` and `target-op-check` are in `src/target-ops.lisp`;
`check-abs-cons` is in `src/target.lisp`. wasm (`src/wasm.lisp`) has no abi1
and no target record: `wa-emit-module` runs `lisp-conv-check` on every function
first, under `*wasm-target*`, a record that holds only the name `wasm64`
(qbcl #38 QP4; before, wasm compiled a `lisp function` as an ordinary function
and stopped on the rest with internal names). `test/sbcl-refusals.lisp` checks
that every target but `amd64_sbcl` refuses each form of `lisp function` and
`call lisp`, each Lisp-only op and each op declared for `amd64_sbcl` only, with
these messages; that every target but the amd64 ones (and
`arm64_sbcl`, not in that test) refuses a `:gap` op declared for all of them; and that every target but `amd64_sbcl` refuses
`argcheck` and `holdargs`.

## 2. Catalogue

Each entry: **What** (IL syntax, attribute, op or report), **Why** (the SBCL
reason), **Where** (file: function), **Tests**, **Scope**. Test names are
files under `test/`; `sbcl-e2e` is `amd64-sbcl-e2e.lisp` (it runs compiled
Lisp-convention code natively through a stub that builds frames as SBCL's
`call_into_lisp` does), and `sbcl-encode` is `amd64-sbcl-encode.lisp` (the
encoder's bytes and fixups for the whole `sbcl-e2e` module, against `as`).

### A. The target and the Lisp calling convention

**A1. The `amd64_sbcl` target.**
What: `amd64_sysv` plus SBCL's Lisp convention for functions and calls marked
`lisp`. R12 (NIL) and R13 (thread base) are reserved (`rglob`); every
allocatable register is caller-save, for C calls too; a SysV function compiled
for it still saves RBX/R14/R15 for its C caller.
Why: SBCL's runtime, debugger and conservative GC must keep working unchanged.
With no callee-saved registers, every value live across any call is in the
frame, where the conservative stack scan sees it even if a C callee triggers GC.
Where: `src/amd64-targ.lisp` `*amd64-sbcl-target*`; `src/amd64-sbcl.lisp`
`*sbcl-rsave*`, `*sbcl-rclob*`, `*sbcl-rglob*`, `sbcl-retregs`,
`sbcl-argregs`; `src/target.lisp` the `lisp-conv` slot and `lisp-target-p`,
which reads it.
Tests: sbcl-e2e, sbcl-encode. Scope: amd64_sbcl only.

**A2. `lisp function` and `call lisp`.**
What: `lisp function l $f(...)` defines a function with the Lisp convention
(`fn-conv :lisp`); `call lisp $f(...)` calls one; unmarked ones stay SysV.
Arguments in RDI/RSI/RDX, the fixnum count in RCX, the function object (`env`)
in RAX. The caller builds the callee's frame (stack arguments below the callee's
rbp); the callee starts with `popq 8(%rbp)`; rbp is always kept; no
callee-saves; no `endbr64`. A Lisp function keeps each `ret` (fill-cfg does not
merge them) because each return's RCall mask decides how its epilogue sets CF.
Why: it is SBCL's own x86-64 convention, so qbe-cl code and SBCL code call each
other directly. No `endbr64`: SBCL's code has none and its disassembler cannot
decode it, which breaks tools that walk code (qbcl P3, editcore's ELF split).
Where: `src/parse.lisp` `parse-string` (the `lisp` prefix), `lisp-call-p`
(local in `parse-fn`); `src/ir.lisp` `fn-conv`, `lisp-fn-p`;
`src/amd64-sbcl.lisp` `sel-par-lisp`, `sel-call-lisp`, `sel-ret-lisp`,
`lisp-argarea`, `lisp-call-ins-p`; `src/amd64-abi.lisp` `amd64-abi`
(dispatch); `src/target-ops.lisp` `lisp-conv-check` (refusal elsewhere); `src/amd64-emit.lisp` `be-slot`, `be-framesz`,
`be-emit-call`, `be-emit-epilogue`, `be-emit-fn`; `src/amd64-encode.lisp`
`enc-call`, `enc-epilogue`, `enc-prologue`; `src/cfg.lisp` (ret merging);
`src/rega.lisp` (RDI and RCX are both argument and return registers here,
which no upstream convention has: rega reserves such a register again before
the call's argument copies).
Tests: sbcl-e2e (results, count, CF, R12/R13 kept, stack arguments, values
live across calls, recursion, `env`, C call from Lisp, rbp-chain walk),
sbcl-encode, sbcl-refusals (every other target, wasm included, refuses
`lisp function`, `lisp framearea`, and `call lisp` plain, `ctx`, `tail`,
`pushed`). Scope: syntax parses everywhere; lowered on amd64_sbcl only.

**A3. Values and the argument count.**
What: `%v =l lispval %r, 1|2` (RSI/RDX), `%n =l lispcount %r` (RCX) read a
Lisp call's extra results; `%n =l lispargc` the incoming count; `lispsetval
1|2, %v` and `lispsetcount %n` set a return's. CF says single (0) or multiple
(1) values, set statically or from RCX. After a Lisp call that returned
multiple values the caller resets RSP to RBX (`cmovcq %rbx, %rsp`).
Why: SBCL returns up to three values in registers with the count in RCX and CF
set for multiple values; values from the fourth on go through the thread
structure (`:tls-based-mv-return`), which the IL writes itself via `thread`.
The RSP reset is what SBCL's single-value callers do (`default-unknown-values`);
without it each such call leaks stack.
Where: `src/ops.lisp` (optab rows, aliases); `src/amd64-sbcl.lisp`
`lisp-prepare-block`, `sel-lispres`, `sel-ret-lisp`; `src/amd64-emit.lisp`
`be-emit-call`, `be-emit-epilogue`; `src/amd64-encode.lisp` `enc-call`,
`enc-epilogue`. These ops are pinned: abi1 finds them by position.
Tests: sbcl-e2e (three values, CF for constant and run-time counts, the
incoming count), sbcl-refusals (each Lisp-only op refused on every other
target). Scope: amd64_sbcl only (refused elsewhere, `*lisp-only-ops*`).

**A4. Unknown values (qbcl #14).**
What: `%s =l lispmvstart %call` makes the call receive unknown values: SBCL's
`receive-unknown-values` sequence follows it (start in RBX, count in RCX, the
values at `[RBX-8]`, ...). `lispsetreg R, %v` loads register R and `lispretasm
DISP` makes the block's return a jump to the SBCL assembly routine whose
NIL-relative cell is at DISP (`return-multiple`, `tail-call-variable`,
`unwind`), reading what `lispsetreg` loaded. A run-time `lispsetcount` on a
plain return is refused.
Why: SBCL returns more than three values on the stack and leaves the frame
through its assembly routines.
Where: `src/amd64-sbcl.lisp` `lisp-prepare-block`, `sel-ret-lisp`;
`src/amd64-emit.lisp` `*mv-receive-text*`, `be-emit-epilogue`;
`src/amd64-encode.lisp` `*mv-receive-bytes*`, `enc-epilogue`.
Tests: sbcl-e2e (values on the stack, many calls keeping rsp flat,
`lispretasm` with an `abs` displacement), sbcl-encode, amd64-sbcl-abs.
Scope: amd64_sbcl only.

**A5. Tail calls (qbcl #16).**
What: `%r =l call lisp tail $f(...)` followed by `ret %r` reuses the frame:
stack arguments are written into this function's own argument area, the return
address is re-pushed, and it jumps. gcm never sinks an instruction after the
tail call (it must stay last), and gcroots refuses a derived pointer passed in
one.
Why: SBCL code relies on proper tail calls (constant stack for mutual
recursion), and SBCL does them this way.
Where: `src/amd64-sbcl.lisp` `lisp-tail-call-p`, `sel-tail-lisp`;
`src/gcm.lisp` `lisp-tail-group-start`; `src/amd64-emit.lisp`
`be-emit-epilogue`; `src/amd64-encode.lisp` `enc-epilogue`.
Tests: sbcl-e2e (ten million mutual tail calls, more and fewer stack arguments
out than in, through a register with `env`, the gcm sink case).
Scope: amd64_sbcl only.

**A5b. `call lisp counted` (qbcl #25).**
What: `call lisp counted F(env E, l A0, l A1, l A2, l N)`: at most three
arguments, and N, the content of the count register (a fixnum), known only at
run time. Why: SBCL's C-to-Lisp entry (`call_into_lisp`) sets every argument
register, whatever the count. Where: parse; amd64-sbcl.lisp `sel-call-lisp`;
refused on arm64_sbcl. Tests: sbcl-e2e.

**A6. `call lisp pushed` (qbcl #31).**
What: `call lisp pushed F(env E, l START)` passes the values already pushed
below START as the arguments, in place; the callee pops them.
Why: SBCL's `CALL-VARIABLE` (apply with a spread argument list) calls this way.
Where: `src/parse.lisp` `lisp-call-p`; `src/amd64-sbcl.lisp`
`sel-call-lisp-pushed`. Tests: sbcl-e2e (rsp back at START; with unknown values
received). Scope: amd64_sbcl only.

**A7. `lisp framearea K N function` (qbcl #33).**
What: the function's incoming stack-argument area is exactly K words, with N
reserved words below it, at a fixed offset from rbp (read it via `getfp`).
The area is the same in every function declaring the same K and N.
Why: a tail call keeps rbp, so the area survives tail calls between such
functions, the way SBCL keeps a closed-over variable's stack slot for the
functions of its tail set.
Where: `src/parse.lisp` `parse-string`; `src/ir.lisp` `fn-lispframek`,
`fn-lispframen`; `src/amd64-sbcl.lisp` `lisp-argarea` (`be-slot` and
`be-framesz` follow it). Tests: sbcl-e2e (a million tail-call rounds keeping
the area). Scope: amd64_sbcl only.

**A8. `&more` arguments: `%ctx =l moreargs N` (qbcl #17).**
What: in the start block of a `lisp` function with N fixed arguments, the
prologue moves the arguments past the N-th below the frame (argument N+i at
`[ctx-8i]`) and sets rsp once, never above an argument not yet moved.
Why: SBCL's `COPY-MORE-ARG`. Setting rsp in one step matters: SBCL's
conservative stack scan starts at the interrupted rsp, so an argument briefly
below rsp would be missed by a GC and later copied stale (it happened about
once in 20,000 calls).
Where: `src/amd64-sbcl.lisp` `sel-par-lisp`, `lisp-more-prologue-text`,
`lisp-more-prologue-bytes`; `src/ir.lisp` `fn-lispmore`. Tests: sbcl-e2e
(`&more` with values live across a call), sbcl-encode. Scope: amd64_sbcl only.

**A9. Non-local exits (qbcl #18).**
What: `%pc =l blkaddr @L` is the address of L, a *jump-in entry* an unwinder
jumps or calls into with rbp set to the frame. `blkaddr` ends its block with
the terminator `:nlx`: control goes on to a fresh block (s1), with an
invisible edge to L (s2) so every analysis sees what is live into L. L starts
with a pseudo-call that clobbers every register (so everything L uses is
reloaded from the frame); `%s =l nlxstart` / `%n =l nlxcount` at its head read
what the unwinder passed (RBX/RCX); a cleanup entry ends in `nlxreturn` (a bare
`ret`). `%fp =l getfp` reads rbp for the unwind block. A function with jump-in
entries skips slot promotion, load forwarding and slot coalescing.
Why: SBCL's `unwind-protect`, `catch`, `block`/`return-from` across frames
re-enter a frame from its unwinder. A value stored after `blkaddr` reaches
the entry only through memory (C's volatile-across-setjmp rule), and none of
those three passes sees the unwinder's edges.
Where: `src/parse.lisp` (`blkaddr` in `parse-fn`); `src/print.lisp`
`print-ins`, `print-jmp`; `src/amd64-sbcl.lisp` `lisp-nlx-entries`;
`src/amd64-sbcl-ops.lisp` `nlxreturn`, `getfp`; `src/amd64-emit.lisp`
`nlx-target`, `nlx-targets`, `be-emitins`, `be-backend-pipeline`;
`src/amd64-encode.lisp` `enc-fn`. Tests: sbcl-e2e (jumping in with junk in
every register, a cleanup entry reading the unwind block, `nlxstart`/
`nlxcount`), target-ops (`nlxreturn` refused elsewhere). Scope: amd64_sbcl
only.

**A10. Assembly-routine calls and `asmval` (qbcl #23, #37 D1).**
What: a `call` whose RCall mask has the assembly-routine bit
(`asmcall-mask`) is `call *DISP(%r12)` through the routine's NIL-relative
cell, leaving rbp alone; its result is in RDI, or in the flags (a `setcc`
makes it 0/1 in RAX), or RDI and RSI. The IL does not write it directly: a
declared target op's `:isel` function emits it. `%w =l asmval %v, 1`, right
after the target op defining `%v`, reads the routine's second result (RSI).
Why: SBCL's generic arithmetic and array access VOPs call assembly routines
this way (`invoke-asm-routine`); `%DATA-VECTOR-AND-INDEX` returns two values.
Where: `src/amd64-sbcl.lisp` `asmcall-mask`, `asmcall-p`, `sbcl-retregs`;
`src/amd64-isel.lisp` `sel-asmval`; `src/amd64-emit.lisp` `be-emit-call`;
`src/amd64-encode.lisp` `enc-call`. Tests: sbcl-e2e (asm2, asm2live, asm2loop,
and three refused forms), `test/sbcl-trap-op.lisp` (`tasm2`). Scope:
amd64_sbcl only.
Since 2026-11-25 (qbcl #37, `e43b56d`): a target op may declare
`:second-result REG`, a register its machine instruction leaves a second
result in (qbcl's `cas16`, cmpxchg16b: RDX); `asmval %v, 1` right after such
an op reads REG instead of RSI, and `sel-asmval` collects the op's `xarg`s as
the isel loop does for a list op. The op's own isel keeps REG busy up to the
op (it puts a value there first). Where: `src/target-ops.lisp`
(`second-result`), `src/amd64-isel.lisp` `sel-asmval`.

**A10b. A hook for calls to a symbol: `*call-symbol-encoder*` (qbcl #37 D9 (b)).**
What: `enc-call` first offers a call whose callee is a symbol constant to
`*call-symbol-encoder*`, a function of the encoder state and the symbol name;
if it returns true it has written the call, else the plain `call rel32` is
written. NIL by default (upstream behaviour).
Why: qbcl writes SBCL's alien call-outs as one IL `call $__fx<n>(...)`; the
hook makes it stock's call for code outside text space (`mov ebx, fixup; add
rbx, [r12 + table]; call rbx`), wherever the code is placed. RBX is free at
the call because every allocatable register is caller-save on amd64_sbcl.
Where: `src/amd64-encode.lisp` `enc-call`. Tests: qbcl's spike (C calls).
Scope: the hook is target-agnostic; only qbcl's amd64_sbcl sets it.

**A11. The entry's argument-count check: `argcheck` (qbcl #11).**
What: `argcheck MIN, MAX, @bad, @ok` (or `argcheck MIN, @bad, @ok`, no upper
bound) ends the start block of a `lisp` function (`fn-argcheck` = `(MIN .
MAX)`, counts of arguments). Its meaning is target-agnostic: on entry, before
the function's frame is set up and before anything else of it runs, an
argument count outside MIN..MAX goes to `@bad` with the entry state the caller
left (the count, the arguments in registers and on the stack, the function
object, the stack pointer); otherwise control goes on to `@ok`. The CFG keeps an
ordinary edge to `@bad` (s2), which every pass sees; control takes it from the
prologue. Nothing flows along it, because `@bad` has no other predecessor, no
phi, holds only target ops without operands or result (a trap and its
markers, e.g. qbcl's) and ends in `hlt`: no pass can put a value, a move or a
reload there. The start block may hold anything else; on the `@bad` path none
of it has run (so a start point's slots, E5, are not written at `@bad`'s
pcs). amd64_sbcl: right after `popq 8(%rbp)`, before `leaq
-fsz(%rbp), %rsp` (and before the `&more` copy, A8), the compare of stock's
VERIFY-ARG-COUNT on the fixnum count in RCX (`cmpl`/`testl` and `jne`, `leal`
into RBX and `cmpl` and `ja`, `testl` and `je`, `cmpl` and `jb`; RBX is the
scratch, as stock's temporary); the encoder reports the check's first byte as
`:arg-check` (where a restart that runs the check again starts) and relaxes
the jump with the others. MIN 0 without MAX checks nothing.
Why: SBCL's debugger shows the arguments of a frame stopped by a wrong
argument count from the signal context (sb-debug `early-frame-args`: RCX and
the argument registers and stack slots), and the invalid-arg-count restarts
(`replace-function`, `call-form`, interr.lisp) call another function with
them (`context-call-function`). SBCL checks before it moves the stack pointer
"so that the extra arguments are still present when the error is signalled"
(ir2tran.lisp `init-xep-environment`). A check in ordinary IL leaves the
allocator free to reuse those registers and the prologue moves rsp first
(qbcl docs/debug-info-study.md 17).
Where: `src/parse.lisp` (the terminator, the start-block rule); `src/ir.lisp`
`fn-argcheck`; `src/print.lisp` `print-jmp`; `src/target.lisp` `arg-check`
(amd64_sbcl's in `src/amd64-targ.lisp`); `src/target-ops.lisp`
`target-op-check` (the refusal); `src/amd64-sbcl.lisp` `lisp-argcheck-entry`
(the shape, in abi1), `lisp-argcheck-target` (checked again at emission),
`lisp-argcheck-plan`, `-text`, `-bytes`, `*lisp-argcheck-scratch-reg*`;
`src/amd64-abi.lisp` `amd64-abi`; `src/amd64-emit.lisp` `be-emit-fn`,
`be-emit-jmp`; `src/amd64-encode.lisp` `enc-prologue`, `enc-fn`, `plan-term`.
Tests: sbcl-e2e (each compare form called with right and wrong counts through
a stub that passes two stack arguments: the trap's RCX, RDI/RSI/RDX, RAX, rsp
and stack slots are the caller's; the refused shapes), sbcl-encode,
sbcl-refusals. Scope: the meaning is target-agnostic; amd64_sbcl implements
it; the other targets refuse it.

**A12. The arguments' homes through the entry's range: `holdargs` (qbcl #11).**
What: `lisp holdargs N [count] function ...` (`fn-argholds` = `(N . COUNT-P)`)
gives each of the function's first N parameters, and with `count` the
incoming argument count, ONE home from the entry until the function's *entry
range* ends. Its meaning is target-agnostic. The entry range is the start
block and every block reachable from it without entering a block that holds
a target op declared `:range-end t` (qbcl's `lamstart.K`, where its next
lambda starts), `argcheck`'s `@bad` left out (A11: the prologue enters it
before the start block runs, with the entry state); the `:range-end` blocks it
reaches are its exits. Other layout segments (E6) it reaches are in it (qbcl's
`elsstart.0`: the entry's own elsewhere code, such as an allocation's slow
path, which jumps back), as SBCL's XEP covers its elsewhere code. No block outside the range may enter it or one of its
exits (refused: the producer gives such an exit a block of its own). A value's
home is where the caller passed it (`target-arg-holds`: amd64_sbcl's
RDI/RSI/RDX, the incoming stack slot `[rbp-16-8j]`, RCX for the count),
unless the range's own code writes that register (an explicit definition, or
a call, which clobbers every caller-save register): then the start block
stores the register into a fresh 8-byte slot of the function's own, first
thing (the passing registers are as the caller left them there), and that
slot is the home. A register home is kept by a code-less `hold` mark that
reads it at each exit, right after the `:range-end` op, and at the end of each
range block without a successor: liveness has the register live through the
range, spill counts it, and rega gives it to no temp there (a temp rega gave
that register after the mark moves out of it at the mark; a parameter's temp
is not hinted to its held register, which it could have only past the range,
at the cost of edge moves). A stack home is
only read (qbe-cl stores to an incoming argument slot only for a tail call;
nothing else gets a moved home's slot). `argholds-check`, after rega,
refuses the function if anything in the range (rega's edge blocks included)
writes a home anyway. Stores through a pointer the IL computes (a `getfp`
offset) are the IL's own business. `holdready`, after the moved values'
stores, is reported by the encoder as `:arg-homes`, `((key location moved)
...)`: KEY a parameter index or `:count`, LOCATION as E4 writes it, MOVED
true for a slot the value was stored into. The common case is the same plan
with no store: one report, every home in it.
Why: SBCL keeps each of an XEP's argument variables in one home for the
whole XEP (a `:debug-environment` TN, environment-live: ir2tran.lisp
`init-xep-environment`, gtn.lisp `assign-lambda-var-tns`): normally where the
argument was passed, and where the XEP's code needs that register, another
home it moves the argument to first. sb-di reads an environment-live
variable at one location at every pc from its debug function's start, so a
debugger stopped anywhere in the XEP -- the argument-count trap, a
breakpoint at its start, an interrupt -- shows the arguments only if each
stays in one place there. Without this, qbe-cl's allocator reused the passing
registers inside the XEP (qbcl docs/debug-info-study.md 18.5, 19, 20).
Where: `src/parse.lisp` (the attribute); `src/ir.lisp` `fn-argholds`,
`fn-argholds-plan`; `src/target.lisp` `arg-holds` (amd64_sbcl's
`lisp-arg-passing-location`, `src/amd64-sbcl.lisp`, set in
`src/amd64-targ.lisp`); `src/target-ops.lisp` `target-op-check` (the
refusal), `:range-end`, `blk-range-end-p`; `src/backend.lisp` `argholds-range`, `ins-reg-writes`,
`argholds-plan`, `argholds-live-regs`, `argholds-check`; `src/ops.lisp`
(`hold`, `holdready`); `src/spill.lisp` (the block-start invariant);
`src/rega.lisp` `ra-doblk` (the `hold` mark), `rega` (hints past the
stores); `src/amd64-emit.lisp` `be-backend-pipeline`, `be-emitins`;
`src/amd64-encode.lisp` `enc-ins`, `enc-note-arg-homes`.
Tests: sbcl-e2e (a range under register pressure trapping with RCX,
RDI/RSI/RDX and the stack arguments as the caller left them; a range that
calls, its homes moved, trapping with the values at the reported slots; a
range reaching a segment that does not end it, which calls and jumps back; the
reports; the shapes refused; a write to a held register, a call and a store
to a stack home put into the range after allocation, each refused by
`argholds-check`), sbcl-encode, sbcl-refusals. Scope: the meaning and the
passes are target-agnostic; amd64_sbcl implements it; the other targets
refuse it.

### B. Ops and constants

**B1. Declared target ops: `define-target-op`, `define-target-jump`.**
What: an op (or terminator) that exists for some targets only is declared
once, and every stage reads the declaration: the parser, optab, print, the
abi1 refusal, isel, the text emitter and the encoder. Properties:
`:il-name`, `:targets` (others refuse it, naming it), `:result`, `:args`,
`:effect` (`:pure`; `:reads-state`, pinned but droppable; `:opaque`, the same
for every pass, for a value the optimizer must not see through (B6); `:writes-state`;
`:mem-write`; `:barrier`: anything but `:pure` sets optab's pinned flag, which
gvn and gcm read, and gcm's `canelim`, loadopt, isel's dead code elimination
and rega read the effect itself), `:commutes`, `:needs-frame` (keeps an rbp frame),
`:fixed-regs` / `:clobbers` / `:lower` (operands pinned to registers, lowered
the way div is), `:isel` (the op selects itself), `:list-args` (B2), `:ctx`
(E4/E5), `:boundary` (E6), `:gap` (E7), `:emit`, `:encode`. `register-target-op` is an ordinary function, so
code outside qbe-cl declares ops too (qbcl's own: error traps, allocation,
pseudo-atomic, generic arithmetic, write barriers).
Why: SBCL needs many small machine-level ops; adding each by hand touched about
eight places.
Where: `src/target-ops.lisp`; users in `src/ops.lisp` `op-name`,
`src/parse.lisp`, `src/print.lisp`, `src/gvn.lisp`, `src/gcm.lisp` `canelim`,
`src/load.lisp`, `target-op-check` (in `src/target-ops.lisp`), `src/amd64-isel.lisp`
`sel-target-op`, `src/rega.lisp`, `src/amd64-emit.lisp` `be-emitins`,
`src/amd64-encode.lisp` `enc-ins`. Tests: target-ops, sbcl-e2e, amd64-mulh,
sbcl-refusals.
Scope: the mechanism is target-agnostic; isel/emit/encode support is amd64
only (other targets can only refuse declared ops so far).

**B2. List arguments: `name (a, b, c, ...)` and `xarg` (qbcl #27 option (c)).**
What: a target op declared `:list-args` is written with its arguments as a
list. Values past the first two travel as `xarg` pseudo-instructions right
before the op (so every mid-end pass sees ordinary uses); isel moves them into
`ins-xargs`, where liveness, spill and rega treat each as a register use at
the op.
Why: SBCL's error traps name any number of values (`encode-internal-error-args`).
Where: `src/parse.lisp` `parse-list-args`; `src/ir.lisp` `ins-xargs`;
`src/print.lisp` `print-fn`; `src/gcm.lisp` (xarg runs stay with their op);
`src/amd64-isel.lisp` `amd64-isel`, `sel-target-op`; `src/backend.lisp`;
`src/spill.lisp`; `src/rega.lisp`. Tests: target-ops, sbcl-e2e (trap4, trap8,
trap4loop), `test/sbcl-trap-op.lisp`. Scope: target-agnostic syntax; amd64
selection.

**B3. Register access ops of `amd64_sbcl`.**
What: `%t =l thread` / `%n =l nil` read R13 / R12; `setthread` / `setnil`
write them; `getsp` / `setsp` read and write rsp; `getfp` reads rbp.
Why: Lisp code reads thread-local state through R13 and compares against NIL in
R12; a SysV function that enters Lisp from C (as `call_into_lisp` does) must
set and restore them; stack switching and scrubbing need rsp.
Where: `src/amd64-sbcl-ops.lisp`. Tests: sbcl-e2e (thread-base loads/stores,
entering Lisp from C in IL, a call on another stack), target-ops (refused on
other targets), sbcl-refusals (each refused on every other target, naming it).
Scope: amd64_sbcl only.

**B4. `umulh` / `smulh` (qbcl #20).**
What: the high half of the unsigned / signed full product.
Why: SBCL's bignum and overflow-checking arithmetic. Overflow and carry checks
themselves need no new op (`test/amd64-mulh.lisp` writes them in plain IL).
Where: `src/amd64-ops.lisp` (declared with `:fixed-regs`, lowered to
`:xumul` / `:xsmul`). Tests: amd64-mulh, target-ops. Scope: every amd64 target.

**B5. `abs $name` (qbcl fasl step 3).**
What: a constant that is not an address but a 32-bit integer, the symbol's
value, known only at load time (con symtype `:abs`). `amd64_sbcl` keeps it as
an imm32 or disp32 field wherever the encoder has one (ALU ops, compares,
test, copy, stores of w/l, any memory displacement beside a base or index,
`lispretasm`, target-op operands) and records an `(:offset :symbol :kind
:abs32 :addend)` fixup; elsewhere it is loaded into a register first. The text
emitter writes `$name` / `name(%reg)` for `as` (`R_X86_64_32S` / `_32`).
`enc-abs32` and `enc-note-fixup` are exported for target ops' encoders.
Why: SBCL's `:abs32` fixups (a layout, a TLS index, an assembly routine's cell)
are patched when a fasl is loaded.
Where: `src/parse.lisp` `parse-abs`; `src/ir.lisp` `abscon-p`;
`src/target.lisp` `abs-cons` slot, `fn-abs-con`, `check-abs-cons`;
`src/amd64-isel.lisp` `abs-imm-ok-p`, `fixarg`; `src/amd64-emit.lisp`;
`src/amd64-encode.lisp` `enc-abs32`. Tests: amd64-sbcl-abs (every form vs
`as`, bytes and relocations; refused on the other amd64 targets).
Scope: syntax everywhere; taken by amd64_sbcl only (`abs-cons t`), refused by
the others.

**B6. `dbgkeep` (qbcl #11, the constants of debug variables).**
What: `%x =l dbgkeep 10` is `copy` that the optimizer does not see through
(effect `:opaque`: pinned, droppable when unused). gvn does not replace `%x`
by its operand, gcm does not move it out of its block, ifconvert leaves its
branch alone; isel selects it as a plain `copy`, so nothing after isel sees
it. Any class (w, l, s, d, o). A function without it compiles as before.
Why: SBCL keeps a variable's value in its TN even when the value is a
constant (a `MOVE` that copy propagation left), so the debugger shows it. In
qbe-cl gvn turns `%x =l copy 10` into the constant 10, and a debug point
(E4) has no temp to report. qbcl writes `dbgkeep` instead of `copy` for a
constant moved into a variable that some code location shows (qbcl
docs/debug-info-study.md 24, 25).
Where: `src/amd64-sbcl-ops.lisp` (the declaration and its `:isel`);
`src/target-ops.lisp` (`:opaque`, `target-op-removable-p`); `src/gcm.lisp`
`canelim`. Tests: target-ops (gvn keeps it where a copy is replaced, gcm
leaves it in its block and removes it unused), sbcl-e2e (`check-dbgkeep`: a
debug point reports it, the copy of the same constant is not reported, the
code writes the constant where it is reported, an unused one leaves the code
unchanged), sbcl-refusals (refused on every other target, naming it).
Scope: the meaning is target-agnostic; declared for amd64_sbcl only (the
target that reports debug points), so other targets refuse it as any
declared op. Moving it into optab later changes only where it is declared.

### C. The garbage collector

**C1. Class `o`, `mkobj`, `objbits`, `keepalive`: the `gcroots` pass.**
What: `o` is a 64-bit class whose value is always a valid Lisp object. `%o =o
mkobj %w` makes a word an object (a fresh allocation just tagged, or an
immediate); `%w =l objbits %o` takes an immediate's bits, or bits the producer
uses as a number while it keeps the object from moving itself (an object's
address, a vector's SAP under the program's pinning; NIL in static space): no
alias, no derived pointer, no keepalive. gcroots checks where
an `o` may come from, finds *derived pointers* (words computed from an object
by address arithmetic, or by any arithmetic under the default `:c` rule), adds
`keepalive %base` after their last use in each block so the base object stays
live and visible to the GC while they are, refuses a derived pointer that is
stored, returned, merged by a phi, passed in a tail call or made an object
again, and lowers `o` to `l`. `mkobj` is pinned. loadopt forwards a word stored
and loaded back as `o` through `mkobj`. `tmp-boxed` remembers which temps were
objects.
Why: SBCL's GC moves objects; a pointer into an object is safe only while the
object itself is visible to the GC. SBCL's own VOPs keep the object in a
register as long as they use an address inside it; qbe-cl must keep that
contract instead of SBCL's GC changing to fit qbe-cl's code. `mkobj` is pinned
because producers tag inside pseudo-atomic: GCM had sunk a tagging past
`pa_end` and past a second allocation that can collect.
Where: `src/gcroots.lisp`; `src/ops.lisp` (`keepalive`, `mkobj`, `objbits`,
class char `o`); `src/parse.lisp` (class `o`); `src/ir.lisp` `tmp-boxed`;
`src/load.lisp` (mkobj forwarding); `src/mem.lisp`, `src/gvn.lisp`
`cls-code`, `src/amd64-abi.lisp` `cls-base` (`o` reads as `l`);
`src/amd64-emit.lisp` `be-backend-pipeline`. The check that the word mkobj
tags is dead after the mkobj leaves out words from `objbits` (qbcl #37, worklog
165) and words a foreign (non-Lisp) `call` returned (qbcl #37 D9 (b),
`b9759ee`: the callee's memory, not an allocation of this function; both
provisional until reviewed), and steps by even constants only (a fixnum's 1+;
an object's tag is odd). Tests: gcroots (33 cases),
target-ops (keepalive with xargs). Scope: the pass is target-agnostic but
stage 1 assumes x86-64's conservative scan of registers and stack; arm64 and
rv64 refuse class `o` until the register-bank split (stage 3).

### D. Floating point

**D1. No float constant folding (qbcl #31).**
What: in a `lisp` function, or anywhere on `amd64_sbcl`, gvn does not fold
float arithmetic, int/float conversions or float compares (`cast` and integer
ops still fold).
Why: SBCL runs with the invalid, overflow and divide-by-zero traps enabled
and its rounding follows the run-time MXCSR; stock SBCL's float VOPs never
fold. SBCL's front end has already folded every constant float operation that
cannot trap, so what reaches qbe-cl with constant arguments is mostly the
trapping kind, e.g. `(* 1f30 1f30)`, which must trap at run time.
Where: `src/gvn.lisp` `sbcl-float-env-p` (the switch, shared with D2; its
comment gives the reason), `float-op-p`, `opfold`. Tests: sbcl-e2e (float
operations on constants stay instructions). Scope: target-agnostic pass,
switched on by `amd64_sbcl` or a `lisp` function.

**D2. Float instructions that can trap are pinned (qbcl #37 D22).**
What: on `amd64_sbcl` or in a `lisp` function, float add/sub/mul/div,
int/float and float/float conversions and float compares are pinned like an
integer division: kept in their block, never merged by gvn, never hoisted or
sunk by gcm, never speculated by if-conversion; dropped when unused.
Why: the same traps. Upstream's code motion assumes masked exceptions and
would run, e.g., a CVTSS2SD of a fixnum's high dword (a signalling NaN) ahead
of the type test that keeps it to floats: stock SBCL never runs it there.
Where: `src/gvn.lisp` `fptrap-ins-p`, `sbcl-float-env-p`, `pinned-ins`;
`src/gcm.lisp` `canelim`; `src/ifopt.lisp` `ok-branch`. Tests: sbcl-e2e (the
driver unmasks the invalid trap; gvn, gcm and if-conversion cases).
Scope: target-agnostic passes, switched on as D1.

**D3. 8-byte spill slots for single floats in `lisp` functions (qbcl #31).**
What: a class `s` spill temp gets an 8-byte slot of its own instead of sharing
an 8-byte unit with another 4-byte slot.
Why: SBCL gives a single-float stack TN one word, and its debug info can name
only a word-aligned stack slot, so a single in the upper half of a packed unit
could not be named in a float trap's error context.
Where: `src/spill.lisp` `sp-slot8-p`. Tests: sbcl-e2e (eighteen live singles:
every slot 8-byte in the `lisp` function, packed in the C function on
amd64_sbcl and amd64_sysv). Scope: target-agnostic, `lisp` functions only.

### E. Debug information and reports

**E1. `ctx N` on float instructions: `:ins-context` (qbcl #31).**
What: `%q =d div %a, %b ctx N` marks an instruction that is one SSE instruction
after isel (float arithmetic, a float compare, the one-instruction
conversions; `ctx-op-p`). isel keeps the mark on the SSE instruction (a
compare's `ucomis`, never a two-address copy) and the encoder reports where
it starts and where each operand is: `(:xmm cls n)`, `(:gpr cls n)`,
`(:frame cls disp fp)`, `(:const cls bits)` or `(:mem cls)`.
Why: when a SIMD float exception traps, SBCL's handler reports the operation
and its operands from the signal context; for qbe-cl's code it needs to know
which instruction faulted and where its operands are.
Where: `src/parse.lisp` `ctx-op-p`, `parse-ctx`; `src/ir.lisp` `ins-ctx`;
`src/amd64-isel.lisp` `selcmp`; `src/amd64-encode.lisp` `enc-note-ctx`,
`ctx-operand`. Tests: sbcl-e2e (check-contexts: every report decoded against
the instruction bytes), sbcl-encode (code identical with and without marks).
Scope: syntax everywhere; reported by the amd64 encoder only.

**E2. `:frame-ready` (qbcl #31).**
What: the encoder reports, per `lisp` function, the offset right after the
prologue's `popq 8(%rbp)`.
Why: from that pc on the frame has its return address in place, so SBCL's
debugger (backtraces, `:fun-end` breakpoints that replace the return address)
may treat the frame as complete. A missing report means "not known".
Where: `src/amd64-encode.lisp` `enc-prologue`; documented at the `target`
struct (`src/target.lisp`). Tests: sbcl-e2e. Scope: amd64_sbcl only.

**E3. `call lisp F(...) ctx N`: `:call-return` (qbcl #11 S2).**
What: a non-tail Lisp call may carry a mark; the encoder reports the return
address of the machine call (before any receive sequence or cmov). A tail
call or a C call with `ctx` is refused.
Why: SBCL's debug info names each call's return address as a code location,
which the debugger uses to find the frame's live variables.
Where: `src/parse.lisp` `call-ctx`; `src/amd64-encode.lisp` `enc-call`.
Tests: sbcl-e2e (call return marks). Scope: amd64_sbcl only.

**E4. Debug points: `:debug-live` (qbcl #11 S3).**
What: for each `ctx N` point (E1, E3, or a target op declared `:ctx :before`
/ `:after`), the temps live there, each with its location (spill slot, else
register) at that point. Computed in three steps: `dbg-snapshot` right after
SSA (the temps live at the point: at most one version of each IL name),
`dbg-final-live` before spill (keeps those whose value, the temp or what gvn
replaced it with, is still live; when neither is, a temp holding the same
value through `copy` chains that is live there, below), `dbg-rega-note` in
rega (the location). A point whose mark ended up on more than one instruction
is not reported.
Same values through copies (qbcl #11, qbcl docs/debug-info-study.md 26.4
option 2, 27, 28): on the final instructions (after isel, so `dbgkeep` (B6)
and gcroots' `objbits` are plain copies) the candidates are the value itself,
then its copy sources nearest first, then, breadth first, the temps defined as
copies of those; the first one live at the point is reported, under the
recorded temp's name. Only copies between temps (not registers) that are
defined once and have the same width (w, l, s, d): such a temp holds its
source's value wherever it is live. The same applies to start points (E5).
Two names may then be reported at one location (as with gvn's replacement); a
client that writes there changes both. Nothing in the code changes.
Why: SBCL's debugger shows a frame's variables from a table written by the
compiler: at each code location, which variables are live and where. qbcl's
translator knows which variables SBCL would show; only qbe-cl's allocator
knows where their values are.
Where: `src/dbglive.lisp`; `src/gvn.lisp` (`fn-dbg-repl`); `src/rega.lisp`
`dbg-rega-note`; `src/amd64-encode.lisp` `enc-note-dbg`; the pipelines call
`dbg-snapshot` / `dbg-final-live` (amd64, arm64, rv64). Tests: sbcl-e2e (debug
points; gvn's replacement followed; `check-follow-copies`: a value reported
through a copy, either way and two deep, and not through a copy of another
width). Scope: the analysis is target-agnostic;
only the amd64 encoder reports.

**E5. Start points: `:debug-start` (qbcl #11).**
What: a target op declared `:ctx :start`, in the start block and marked,
reports the IL temps whose value is in one stack slot at every pc from the op
to the function's end (defined once by the IL, live at the op, with a spill
slot), and the other temps live there with the reason (`:versions`,
`:no-slot`, `:gone`, `:not-start`).
Why: SBCL has variables valid at every pc past a debug function's start,
without code locations (its environment-live variables, whose TN keeps one
location for the whole function). Not at the pcs of an `argcheck`'s `@bad`
block (A11): the prologue enters it before the start block runs, so no slot
is written there yet.
Where: `src/dbglive.lisp` (start points); `src/target-ops.lisp` (`:ctx
:start`); `src/parse.lisp` `parse-args` (an argument-less op with `ctx`);
`src/rega.lisp` `dbg-rega-note`; `src/amd64-encode.lisp` `enc-note-dbg`.
Tests: sbcl-e2e (start points). Scope: as E4.

**E6. Layout segments: `:boundary` target ops (qbcl #11 S5).**
What: a target op declared `:boundary t` starts a layout segment where the IL
puts it, first in a block. A segment runs from such a block (or the
function's first block) up to the next one. simplcfg never joins a segment's
first block to its only predecessor (upstream threads a `jmp` into a block
that only it reaches, which moves the block's code to its predecessor's
place), and rega puts each edge-move block at the end of its predecessor's
segment instead of the function's end. Everything else keeps the IL's block
order, as before. A function without such an op is laid out exactly as
upstream does.
Why: SBCL's debug info maps a pc to a debug function by position (each
debug function covers its start up to the next one's, and the same for the
elsewhere section: sb-di `compiled-debug-fun-from-pc`). qbcl puts several
SBCL lambdas (an XEP, the body, an optional entry, a function reached by a
tail local call) and their elsewhere code in one IL function; each part
must stay a contiguous range in that order. The client declares the
boundary ops (qbcl's `lamstart.K` / `elsstart.K`, which also report their
offset); qbe-cl only keeps the segments.
Where: `src/target-ops.lisp` (`:boundary`, `blk-boundary-p`); `src/gcm.lisp`
`simplcfg`; `src/rega.lisp` `ra-edge-blocks`, `ra-place-in-segments`.
Tests: target-ops (6: simplcfg keeps the block, the edge block ends the
loop's segment; controls without the property). Scope: the passes are
target-agnostic (arm64 and rv64 share simplcfg and rega); a target op is
declared for the targets that accept it.

**E7. Gaps before layout segments: `:gap` (qbcl #11 S5).**
What: a `:boundary` op (E6) may also be declared with `:gap`, a function of
the instruction giving a number of bytes N >= 0. The encoder leaves N bytes
free right before the segment the op starts: the segment's code is encoded
N bytes further on, as if other code stood there, so jumps into and out of
the segment span the gap (and are relaxed with it), and the block before the
segment never falls through into it (a `jmp` is written instead). The gap is
one-byte NOPs (on `arm64_sbcl` `nop`s, N being a multiple of 4), reported as a `:segment-gap` pseudo-fixup (offset of its first
byte, addend N). What goes into the gap is the client's business. N = 0
encodes exactly as the op without `:gap` (no report, the fall-through kept).
Why: SBCL puts the code of all the functions of a code object first and one
*elsewhere* section after it, holding each function's error and slow-path
code in function order (stock `generate-code`, codegen.lisp); sb-di finds a
pc's debug function by that order (`compiled-debug-fun-from-pc`: once a pc
is past the first debug function's elsewhere pc, it searches the elsewhere
pcs). qbcl encodes each function of a code object separately; to interleave
them that way, function i's elsewhere segment must be encoded at the
distance from its main code it will have in the object (the other functions'
main code and the elsewhere code before its own). qbcl computes the gap,
re-encodes until the sizes are stable, and copies the two parts of each
function to their places.
Where: `src/target-ops.lisp` (`:gap`, `blk-segment-gap`, `blk-fallthrough`,
the refusal in `target-op-check`); `src/target.lisp` (`segment-gaps`, set on
the four amd64 targets in `src/amd64-targ.lisp`); `src/amd64-encode.lisp`
`enc-fn`, `plan-term`, the `:gap` item in `relax-items` / `emit-items`;
`src/amd64-emit.lisp` `be-emit-fn` (`.skip N, 0x90`), `be-emit-jmp`.
Tests: target-ops (7: a gap of 0 encodes as the control; the gap, its report,
the jump over it, the segment's code unchanged), amd64-sbcl-encode (two
functions with gaps of 0, 3 and 300 bytes, byte-exact against `as` on the
text emitter's `.skip`), sbcl-refusals (an op with a `:gap` declared for
every target: refused on arm64*, rv64 and wasm, accepted on the amd64 ones).
Scope: the property and its meaning are target-agnostic; the amd64 emitter
and encoder implement it; the other targets refuse it until they do.

**E8. Slot reports: `dbgslot` and `:debug-slot` (qbcl #11).**
What: `dbgslot %s, N` asks where %s, a fixed-size `alloc` of the start block,
is in the function's frame; the encoder reports `(:offset pc :symbol nil
:kind :debug-slot :addend (N location))`, N the IL's integer key and
LOCATION as E4 writes it (`(:frame :l disp fp)`), valid for the whole
function (a fixed slot). The op has no code. It reads the slot's address as an
ordinary operand, so the slot escapes: promote does not turn it into a temp
and coalesce neither drops its stores nor shares it with another slot. What
the slot holds, and from which pc on, is the IL's business (its own stores).
Why: SBCL's closure-save (qbcl docs/debug-info-study.md 30, 31): with
`store-closure-debug-pointer` > 1 a closure's XEP stores the closure pointer
in one stack slot before its debug function's start, and the debug functions
of the XEP and its body name that slot; sb-di reads the closure there for a
frame's name. The IL stores the pointer into a slot of its own and the
client names the reported place. The same report fits other values kept in a
slot the IL manages (a non-local-exit function's volatile slots, A9).
Where: `src/dbglive.lisp` ("Slot reports", `dbg-slot-of`, `dbg-slot-key`);
`src/amd64-sbcl-ops.lisp` (`dbgslot`: its isel puts the slot itself in the
operand, no `lea`); `src/amd64-encode.lisp` `enc-note-dbg-slot`. Tests:
sbcl-e2e (`check-debug-slots`: two slots reported apart and each stored; the
same function without the ops loses the stores to promote; a second report
of one slot changes no byte; a parameter as the slot and a non-constant key
refused). Scope: the meaning is target-agnostic; declared for amd64_sbcl
only (as B6 `dbgkeep`), which alone reports debug information today.

### F. Loading qbe-cl into SBCL itself

**F1. IR nodes are structs, not CLOS classes (qbcl decision 9 (A), 12).**
What: `module`, `typ`, `fn`, `blk`, `ins`, `phi` are `defstruct`s printing
as `#<QBE:INS {...}>`.
Why: qbe-cl must load into an SBCL that has no CLOS yet, early in SBCL's own
build (`make-target-2`). No generic dispatch was ever written on them.
Where: `src/ir.lisp`. Tests: every test. Scope: all targets.

**F2. UIOP is optional (qbcl decision 9 (A)).**
What: `:qbe-cl-uiop` is on `*features*` when UIOP is present. Without it,
`getenv` falls back to the implementation's, and the driver functions that
run `cc` signal an error.
Why: the same early-build load point has no ASDF.
Where: `src/packages.lisp`, `src/driver.lisp`, `src/gcroots.lisp`
`qbe-getenv`. Tests: none in CI, which loads through ASDF; qbcl loads qbe-cl
without ASDF. Scope: all targets.

### G. Fixes found while compiling SBCL, valid for every target

These are not extensions: they bring qbe-cl closer to upstream or fix a bug
that SBCL's code happened to hit first.

- `UNDEF` is upstream's `con[0]`, the integer `0xdeaddead`, not a separate
  constant kind that isel, the emitter and the encoder rejected (`*undef*`,
  `src/ir.lisp`).
- gvn folds float constants on their bits (`con-single` / `con-double`), not on
  `con-value`, which could be the integer a cast interned first; `extsb` of a
  constant sign-extends from bit 7 (`src/gvn.lisp`).
- amd64 isel treats `Km` as `Kl` in `fixarg`, so a constant address past 32 bits
  gets a register; a constant past imm32 copied into a slot is two `movl`
  (as emit.c); a float `sub` whose result takes the second operand's register
  goes through xmm15 (`src/amd64-isel.lisp`, `src/amd64-emit.lisp`).
- Integer uses of a constant read its bits (`con-rawbits`), not `con-value`: a
  float and an integer of equal bits are one `con`. `stored d_1000.3125` was
  `movq $imm64, mem`, which `as` rejects (`noimm`, `addcon`, `isconbits`, ...).
- amd64 float `neg` is `xorps`/`xorpd` with a sign mask from the pool, as
  emit.c; the text emitter refused it and the encoder negated a general
  register.
- Constant folding runs with the float traps masked (0/0 is a NaN, not a Lisp
  error), a conversion out of the integer's range folds to what `cvttsd2si`
  gives, and an ordered/unordered compare asks for a NaN (`src/gvn.lisp`).
  Tests for these three: `test/e2e.lisp` (float-bits), `test/encode.lisp`.
- Thread-local symbols on `amd64_sysv` (`%fs:sym@tpoff`; `test/amd64-tls.lisp`).
- The amd64 encoder gained `cmp $imm, mem` and `imul` from a spill slot
  (`src/amd64-encode.lisp`).
- print: an op known only by an alias prints the alias, so `-d` dumps parse
  again (`*alias-print-names*`, `src/ops.lisp`).
- Tests and CI write scratch files under `TMPDIR`.
- spill ranks every register above every temp when it limits what stays in
  registers (`tcmp0-lt`, `src/spill.lisp`). A temp's cost is an integer here,
  not spill.c's wrapping `uint`, and deep loop nests made it a bignum above the
  registers' `most-positive-fixnum`; `sp-limit` then tried to spill a register
  ("cannot spill register", qbcl #11). Test: `test/spill.lisp`.
