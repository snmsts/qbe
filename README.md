# qbe-cl

A reimplementation of the [QBE](https://c9x.me/compile/) compiler backend in
idiomatic Common Lisp.

QBE is not the source being translated — it is the **specification and the
differential oracle**. qbe-cl reads QBE IL (textual SSA), runs the mid-end
optimizations and target lowering, and emits assembly (or machine code
directly).

Two separate claims are made here, and they are tested differently. **Fidelity**
— that a pass reproduces what upstream QBE does — is checked by diffing against
the real `qbe`'s `-d` debug dumps over QBE's own test corpus (77 files, 180
functions). Every pass through instruction selection matches byte for byte;
register allocation deliberately does not (see below). **Correctness** — that
the emitted code computes the right thing — is checked by assembling, linking
and running the corpus programs natively, which is what "the backend is done"
means here. The two claims are kept apart on purpose: a pass can be correct
without being byte-identical, and the tables below say which is which.

The full chain **C → `minic` → QBE IL → qbe-cl → native executable** runs, on
`amd64_sysv` and `arm64_apple`, for the four C programs QBE ships as `minic`
samples (collatz, euler9, prime, queen).

## Targets

| Target | Host | Status |
|---|---|---|
| `amd64_sysv` | x86-64 Linux | corpus 47/47 native, `minic` programs 4/4 |
| `amd64_apple` | x86-64 macOS (incl. Rosetta 2 on Apple Silicon) | corpus 52/0/0 native (the 47 driver programs + 5 self-contained ones, incl. `tls.ssa`) |
| `arm64` | Linux ARM64 (runs in a linux/arm64 container, native on Apple Silicon) | corpus 51/0/1 native, incl. `tls.ssa` and the AAPCS64 va_list |
| `arm64_apple` | Apple Silicon | corpus 45/0/2 native, `minic` programs 4/4 |
| `arm64_win` | Windows on ARM64 | corpus 45/0/2 native. No TLS. Frames large enough to need a `__chkstk` probe are **refused, not miscompiled** |
| `amd64_win` | Windows x64 (incl. ARM64 emulation) | corpus 45/0/3 native. No TLS |
| `rv64` | RISC-V 64 Linux (runs in a linux/riscv64 container through qemu) | corpus 51/0/1 native, incl. `tls.ssa` (tprel) and the LP64D two-field float ABI |

Corpus scores are *passed / failed / skipped* over the 47 corpus files that
carry a C driver. Every skip is the corpus's own `# skip` marker for something
outside this backend — POSIX signals, pthreads, or an architecture the program
cannot run on — so these are ceilings, not partial scores.

Upstream QBE targets `amd64_sysv`, `amd64_apple`, `amd64_win`, `arm64`,
`arm64_apple` and `rv64`. qbe-cl implements all six. (`amd64_apple` is the
SysV ABI under a mach-o dialect — `_` prefixes, `L` locals, `__TEXT` literal
sections, `@tlvp` TLS — so it shares every pass with `amd64_sysv` and differs
only in the target record and the emitter's dialect branches; see
`test/amd64-apple.lisp`. `arm64` is AAPCS64 under the ELF dialect, and adds
the two things Apple's variant never needed: `elimsb` as abi0 and the real
4-field va_list over a 192-byte register save area; see `test/arm64-elf.lisp`.
`rv64` is the LP64D calling convention — small aggregates flattened onto up to
two registers by field class, floats overflowing into GPRs as raw bits, a
64-byte vararg register save area — with `lla`/`lga` symbol addressing and
tprel TLS; its ABI and isel dumps match upstream structurally over the whole
corpus, byte-exactly for isel; see `test/rv64.lisp` and
`test/rv64-corpus-e2e.lisp`.)

`arm64_win` is the exception in the other direction: **upstream has no Windows
on ARM64 target at all**, so no fidelity claim is made for it — there is nothing
to be faithful to. Its assembler dialect and its vararg rules are pinned
textually with clang as the oracle instead, and its correctness rests on the
corpus running natively (`test/arm64-win.lisp`,
`test/arm64-win-corpus-e2e.lisp`).

There is also a **wasm64 backend** (`src/wasm.lisp`, no upstream counterpart,
so like `arm64_win` it is execution-verified with clang as the ABI reference).
It goes straight from the parsed IL — wasm has no registers to allocate, so
every temp is a typed local; control flow (wasm has no goto) runs through a
universal dispatcher (`loop` + `br_table`), with a real stackifier as a later
stage.  It emits LLVM wasm assembly that `clang --target=wasm64` assembles and
`wasm-ld -mwasm64` links, and implements the wasm C ABI: singleton-unwrap
aggregate classification, sret, clang's naturally-aligned vararg buffer,
call_indirect through the table, and the promoted `main`.  Verified two ways:
`test/wasm-smoke.lisp` runs 19 checks under node (memory64), and
`test/wasm-corpus-e2e.lisp` runs the corpus **46/0/6** against C drivers
compiled by emscripten (`-sMEMORY64` — the one shipped 64-bit-wasm libc; the
wasi-sdk sysroots are wasm32-only).  Every skip is structural: TLS, and five
register-machine-isms (reading the return address, expecting SIGSEGV, taking
an extern C function's address, unprototyped calls, an i32/i64 prototype
mismatch) that a checked-signature stack machine cannot express.

There is also an **`amd64_sbcl` target** (`src/amd64-sbcl.lisp`, no upstream
counterpart). It is `amd64_sysv` plus SBCL's x86-64 Lisp-to-Lisp calling
convention, and it exists to let qbe-cl generate code for SBCL
(the qbcl project; its repository is not public yet). `arm64_sbcl`
(`src/arm64-sbcl.lisp`) is the same for SBCL's arm64 convention; what follows
describes `amd64_sbcl`.

**If you do not work on SBCL, skip the rest of this section.** None of it acts
on the other targets: on them the output for ordinary QBE IL is what it would
be without it, and they refuse the Lisp forms with an error. Everything added
for SBCL -- these targets, and the target-agnostic mechanisms beside it (declared target ops,
Lisp objects and `gcroots`, the float-trap rules, `ctx` marks and the
encoder's reports) -- is catalogued in
[`SBCL-EXTENSIONS.md`](SBCL-EXTENSIONS.md): what each is, why SBCL needs it,
where it lives and which tests guard it. It is opt-in per definition and per
call site:
- `lisp function l $f(...)` defines a function with the Lisp convention.
- `call lisp $f(...)` calls one.
- Unmarked functions and calls stay SysV.

Targets other than `amd64_sbcl` and `arm64_sbcl` refuse the `lisp` mark rather
than lower it as an ordinary function.

The convention is SBCL's, unchanged, so SBCL's C runtime, debugger and
conservative GC keep working:
- Arguments go in RDI/RSI/RDX, the fixnum count in RCX, and the function
  object (`env`) in RAX.
- The caller builds the callee's frame, and stack arguments live below the
  callee's rbp.
- rbp is always kept.
- There are no callee-saved registers.
- R12 and R13 are reserved. The IL reads them as `%t =l thread` (R13, the
  thread base) and `%n =l nil` (R12, NIL). It writes them with `setthread`
  and `setnil`, so that a SysV function can enter Lisp from C.
- `%h =l umulh %a, %b` and `smulh` give the high half of the unsigned / signed
  full product (amd64 only so far). Overflow and carry checks need no new ops:
  `test/amd64-mulh.lisp` writes them in plain IL and checks them against the C
  compiler's `__builtin_*_overflow`.
- `%sp =l getsp` and `setsp %sp` read and write rsp, for stack switching and
  stack scrubbing. A function that writes rsp keeps an rbp frame, the same way
  one that uses `salloc` does.

Values and the argument count:
- A call's extra results are read with `%v =l lispval %r, 1|2` (RSI/RDX) and
  `%n =l lispcount %r` (RCX), where `%r` is the call's own result.
- The incoming count is read with `%n =l lispargc`.
- A return sets values 1 and 2 with `lispsetval 1|2, %v`, and the count (a
  fixnum) with `lispsetcount %n`.
- Without `lispsetcount` the return is single-valued: RCX = fixnum 1.
- CF tells SBCL code that reads it whether the return is single (0) or
  multiple (1). It is set statically, or from RCX when the count is only
  known at run time.
- Values from the fourth on travel through the thread structure, as in
  SBCL's `:tls-based-mv-return`. The IL does that itself, through `thread`.

Tail calls: `%r =l call lisp tail $f(...)` followed by `ret %r` reuses the
frame. It writes the stack arguments into its own argument area, which is sized
for the larger of incoming and outgoing. It re-pushes the return address and
jumps, the way SBCL does.

A frame area kept across tail calls (qbcl #33): `lisp framearea K N function
l $f(...)` gives `$f` an incoming stack-argument area of exactly K words, with
N reserved words below it, at rbp-8(1+K+N) up to rbp-8(2+K) (read it from
`getfp`). The area is the same in every function that declares the same K and
N. Since a tail call keeps rbp, the area survives tail calls between such
functions, the way SBCL keeps a variable's stack slot for the functions of its
tail set. K must cover every stack argument a function receives or passes in a
tail call, otherwise qbe-cl refuses the function.

Non-local exits (qbcl #18): `%pc =l blkaddr @L` is the address of `L`, an
entry an unwinder jumps or calls into with rbp set to the frame, and `%fp =l
getfp` reads rbp for the unwind block. `blkaddr` ends its block with an edge to
`L` that control never takes but the analyses see, and `L` starts by clobbering
every register, so everything `L` uses is reloaded from the frame. `L` must be
reached only that way, and only in `lisp` functions. A cleanup entry that the
unwinder calls ends in `nlxreturn`, a bare `ret`. The unwinder itself is not
part of qbe-cl.

Values fixed at load time (qbcl fasl step 3): `abs $name` is a constant that
is not an address but a 32-bit integer, the symbol's value, known only when
the code is loaded (SBCL's `:abs32` fixups: a layout, a TLS index, an
assembly routine's cell). `amd64_sbcl` takes it as the immediate of
`add`/`sub`/`and`/`or`/`xor`, a comparison or `test`, `copy`, the value of a
`storel`/`storew`, a memory displacement beside any base and index register,
the displacement of `lispretasm`, and an operand of a declared target op;
elsewhere it is loaded into a register first. The encoder always gives it a
4-byte field, left 0, and records an `(:offset :symbol :kind :abs32
:addend)` fixup; the text emitter writes `$name` / `name(%reg)`, which `as`
relocates with `R_X86_64_32S` or `R_X86_64_32`. A target op's encoder writes
such a field with `enc-abs32` and records a pseudo-fixup with
`enc-note-fixup`. The other targets refuse `abs` in isel (`target-abs-cons`).
`test/amd64-sbcl-abs.lisp` checks every form against `as`, bytes and
relocations both.

`&more` arguments (qbcl #17): `%ctx =l moreargs N` in the start block of a
`lisp` function with N fixed arguments; the prologue moves the arguments past
the N-th below the frame, argument N+i at `[%ctx-8i]`.

The entry's argument count (qbcl #11): `argcheck MIN, MAX, @bad, @ok` (or
`argcheck MIN, @bad, @ok`, no upper bound) ends the start block of a `lisp`
function. The prologue checks the count right after `popq 8(%rbp)`, before rsp
moves and before any register is written, as SBCL's XEP does; a count outside
MIN..MAX goes to `@bad` with the count, the arguments (registers and stack),
the function object and rsp as the caller left them, otherwise control goes on
to `@ok`. `@bad` is reached only that way, has no phis, holds only target ops
without operands or result (a trap and its markers) and ends in `hlt`. The
encoder reports where the check starts (`:arg-check`). The other targets refuse
it.

The arguments' homes (qbcl #11): `lisp holdargs N [count] function ...` keeps
each of the first N parameters, and with `count` the argument count, in one
home from the entry until the entry's range ends (the start block and what it
reaches before a block holding a target op declared `:range-end`, `argcheck`'s
`@bad` left out). The home is where the caller passed the value (RDI/RSI/RDX, the incoming
stack slot, RCX), unless the range's own code writes that register (a
definition, or a call): then the start block first stores the register into a
slot of its own, and that slot is the home. The allocator gives a held
register to no temp in the range, and a check after allocation refuses the
function if anything there writes a home. The encoder reports every home
(`:arg-homes`). No block outside the range may enter it or one of its exits.
The other targets refuse it.

The encoder handles Lisp frames too: `test/amd64-sbcl-encode.lisp`
checks that the encoded bytes of every function in the e2e module match
what `as` makes of the text emitter's output, and that the encoder's fixups
are `as`'s relocations.
`test/amd64-sbcl-e2e.lisp` enters compiled Lisp functions through an assembly
stub that builds the frame the way SBCL's `call_into_lisp` does, and checks
these:
- results, the returned count, CF, and that R12/R13 survive
- stack arguments
- values live across calls
- recursion
- calls through a register with `env`
- thread-base loads and stores through `thread`, and comparisons against `nil`
- three values returned and received, with an unrelated instruction between
  the call and `lispval`
- the incoming argument count
- tail calls: ten million mutual tail calls in constant stack, more and fewer
  stack arguments out than in, through a register with `env`
- CF for constant and run-time counts (one, several, zero)
- jumping into a function's entry with junk in every register, and calling a
  cleanup entry that reads the unwind block above its return address
- `argcheck` in each compare form: the right counts run on, a wrong count traps
  with RCX, RDI/RSI/RDX, RAX, the stack arguments and rsp as the caller left them
- `holdargs`: under register pressure, a trap inside the entry's range sees RCX,
  RDI/RSI/RDX and the stack arguments as the caller left them; where the range
  calls, the values are at the slots the encoder reports
- a C call from Lisp code, with SysV stack alignment
- a walk of the rbp chain through Lisp frames

`amd64` and `arm64` each also have an **assembler-less machine-code encoder**
(`src/{amd64,arm64}-encode.lisp`), producing bytes plus relocations rather than
assembly text. Each is diffed against the host `as` over every corpus function
— byte-identical on amd64, and on arm64 modulo two expected differences that
are counted separately (ops the encoder does not cover yet, and local `bl`s that
`as` resolves but the encoder leaves as a relocation). On Apple Silicon the
emitted bytes are also mapped executable and called, in `test/arm64-jit-smoke.lisp`.

## How it is verified

**Fidelity — per-pass byte-exactness** against `qbe -d…`. The mid-end passes
are target-independent and shared; the numbers below are over all 180 corpus
functions.

| Pass | Oracle | Result |
|---|---|---|
| parse → print | `-dP` | 180/180, 77/77 files |
| dominators / SSA construction | `-dN` | 180/180 |
| slot promotion (mem2reg) | `-dM` | 180/180 |
| load elimination | `-dM` | 180/180 |
| slot coalescing | `-dM` | 180/180 |
| GVN / GCM / simplcfg | `-dG`, `-dC` | 180/180 |
| ABI lowering | `-dA` | 180/180 × `amd64_sysv`, `arm64_apple`, `amd64_win` — structs, stack args, varargs, `env` |
| instruction selection | `-dI` | 180/180 × `amd64_sysv`, `arm64_apple` |
| liveness / spill costs | `-dL`, `-dS` | 180/180 |
| spilling | `-dS` | 180/180 |
| register allocation | `-dR` | 154/180 structural (see below) |

Register allocation is the one pass that does not reach parity: it picks
different registers than QBE for some functions. Nothing suggests those
allocations are wrong — every end-to-end test below passes — but that is
behavioural evidence, not the byte-exact parity the other rows report. CI gates
this row on the 154 baseline rather than on equality.

**Correctness — native execution**, which is what "the backend is done"
actually means:

- hand-written programs (`test/e2e.lisp`) — arithmetic, division, shifts, loops,
  phis, calls, callee-save, SIB addressing, float constants, float→uint, struct
  by value and by return, varargs.
- QBE's own corpus programs (`test/*corpus-e2e.lisp`) — compiled, linked against
  the embedded C driver, run, and checked on exit code and stdout.
- real C programs (`test/*minic-e2e.lisp`) — collatz, euler9, prime, queen,
  compiled by QBE's sample C compiler `minic`, run through this backend, and
  compared against the output of a C compiler on the same source.

## Running the tests

SBCL via [Roswell](https://roswell.github.io/). Golden dumps are checked in, so
**the full regression runs without a `qbe` binary**.

```sh
ci/run-tests.sh linux      # shared golden/unit + amd64 native exec + as-diff
ci/run-tests.sh macos      # arm64_apple native exec + as-diff (Apple Silicon)
                           # + amd64_apple native exec (Rosetta 2)
                           # + arm64 ELF native exec (linux/arm64 container)
ci/run-tests.sh windows    # shared golden/unit + arm64_win / amd64_win native exec
```

Each test is also a self-contained script that exits 0 on success:

```sh
ros -Q run -- --script test/run.lisp             # parse/print       (-dP)
ros -Q run -- --script test/ssa.lisp             # SSA construction  (-dN)
ros -Q run -- --script test/gvn.lisp             # GVN               (-dG)
ros -Q run -- --script test/abi.lisp             # SysV ABI lowering (-dA)
ros -Q run -- --script test/winabi.lisp          # Win64 ABI lowering
ros -Q run -- --script test/isel.lisp            # instruction selection
ros -Q run -- --script test/corpus-e2e.lisp      # corpus programs, natively
ros -Q run -- --script test/minic-e2e.lisp       # real C programs, natively
```

Regenerating goldens, or diffing a new `.ssa`, needs the real QBE:

```sh
git clone git://c9x.me/qbe.git && cd qbe && make
export QBE_BIN=$PWD/qbe
```

The checked-in goldens are upstream QBE's dumps, on Linux, of any commit from
v1.3 (c081897) to 180d2eb (2026-10-13): recaptured with each, all 16 golden
directories come out the same. Capture them on Linux: the `-dM`, `-dR` and
`-dS` dumps of a few files (load3, queen, spill1, _chacha20) depend on the
order `qsort` leaves equal elements in, which differs between glibc and
Windows' C runtime, and qbe-cl follows glibc's.

### Before a push

There is no hosted CI: each host's group is run by hand from a clean checkout.
Every line ends in `N passed, 0 failed` and exit status 0.

- **Linux x86-64**: `ci/run-tests.sh linux` (SBCL under Roswell, `cc`, `as`,
  `objcopy`; the arm64 natives need `aarch64-linux-gnu-gcc` and `qemu-aarch64`,
  and skip without them).
- **Windows**: in an MSYS2 shell, `ci/run-tests.sh windows`. On x64 the
  `amd64_win` programs run natively with UCRT64's gcc; set
  `AMD64_CC=/path/to/x86_64-w64-mingw32-gcc` if it is not found. On ARM64 use a
  CLANGARM64 shell, whose `cc` also runs the `arm64_win` programs.
- **Windows from Linux**, a stand-in for the above, with mingw-w64 and wine:
  `AMD64_CC=$PWD/ci/mingw-wine-cc`, then `test/amd64-win.lisp` and
  `test/amd64-win-corpus-e2e.lisp`.
- **macOS, Apple Silicon**: `ci/run-tests.sh macos`, with the Xcode command
  line tools and Rosetta 2; docker for the arm64, rv64 and wasm containers.

A test that lacks a tool says `skip` and passes, so read the log
(`${TMPDIR:-/tmp}/ci-NAME.log`) for `skip` before calling a host done.

## Using it as a library

`qbe:parse-string` / `qbe:parse-file` give a module and
`qbe:be-emit-module` (amd64), `qbe:a64-be-emit-module` (arm64) and
`qbe::rv64-emit-module` (rv64) its assembly. The structure nodes are
structs: build them with the exported `qbe:make-module`, `make-fn`, `make-blk`,
`make-ins`, `make-phi` and `make-typ`. (`make-instance` on them worked while they
were CLOS classes and does not any more; the accessors are the same.)

The Lisp is SBCL in all of the above.  [dotcl](https://github.com/dotcl/dotcl)
loads `src/` as it is, too, and gives the same assembly and machine code over the
corpus; what qbe-cl needs beyond the standard is at the head of `src/ops.lisp`,
and nowhere else.  A Lisp that is neither gets standard code there, which has no
infinities or NaNs: folding a constant to one is an error.

## Design

- **Structs for structure, data tables for opcodes.** `module` / `fn` / `blk` /
  `phi` / `ins` / `typ` are structs; the ~80 opcodes are keywords plus a
  property table derived from `ops.h`, not a class hierarchy. (They began as
  CLOS classes. No generic dispatch was ever written on them, and as structs
  qbe-cl loads into an SBCL that has no CLOS yet, early in SBCL's own build;
  see DESIGN.md §4.1.)
- **Refs are real object references.** A temporary is a `tmp`, a constant a
  `con`, an addressing mode a `mem`. Liveness and interference still go through
  each temp's stable id as a bitset, the way QBE does.
- **Faithful port where there is an oracle, rewritten where there is not.** The
  hard passes — isel, spill, rega, ABI lowering, load elimination — are ported
  closely enough to match the `-d` dumps byte for byte. Everything else is
  written the way Common Lisp wants to be written.

```
src/
  packages.lisp ops.lisp ir.lisp        ; op table + IR model
  target.lisp                           ; the per-target protocol
  parse.lisp print.lisp                 ; IL text <-> IR  (byte-exact vs -dP)
  cfg.lisp ssa.lisp mem.lisp            ; rpo/dom/frontier, SSA, promotion
  gvn.lisp gcm.lisp ifopt.lisp          ; GVN + GCM + if-conversion
  load.lisp                             ; alias analysis, loadopt, coalescing
  backend.lisp spill.lisp rega.lisp     ; shared backend: liveness, spill, rega
  amd64.lisp amd64-abi.lisp             ; x86-64 register model, SysV ABI
  amd64-winabi.lisp                     ;   Microsoft x64 ABI
  amd64-isel.lisp amd64-emit.lisp       ;   selection, asm output
  amd64-encode.lisp amd64-targ.lisp     ;   machine code, target instances
  arm64.lisp arm64-abi.lisp             ; AArch64 register model, AAPCS64/Apple
  arm64-isel.lisp arm64-emit.lisp       ;   selection, asm output
  arm64-encode.lisp arm64-targ.lisp     ;   machine code, target instances
  rv64-*.lisp                           ; RISC-V 64: ABI, selection, asm output
  wasm.lisp                             ; wasm64, straight from the IL (not upstream)
  target-ops.lisp                       ; declared target ops, abi1 refusals (not upstream)
  gcroots.lisp dbglive.lisp             ; Lisp objects; debug points (not upstream)
  amd64-sbcl.lisp amd64-sbcl-ops.lisp   ; amd64_sbcl: SBCL's Lisp convention (not upstream)
  arm64-sbcl.lisp                       ; arm64_sbcl: the same on arm64 (not upstream)
  amd64-ops.lisp arm64-ops.lisp         ; umulh/smulh and other one-instruction ops (not upstream)
  amd64-vec.lisp arm64-vec.lisp         ; class v, a 128-bit SIMD register (not upstream)
  driver.lisp
test/
  corpus/  minic/                       ; QBE test/*.ssa + minic-generated IL (MIT)
  golden*/                              ; per-pass -d goldens, per target
  *.lisp                                ; the diff oracles and e2e runners
```

Longer notes: [`DESIGN.md`](DESIGN.md) for the overall design and milestone
history, [`SBCL-EXTENSIONS.md`](SBCL-EXTENSIONS.md) for what was added for
SBCL and why, [`src/AMD64-WIN-PORT.md`](src/AMD64-WIN-PORT.md) for the Win64 port
(correspondence table with `amd64/winabi.c`, pitfalls, open items).

## Known gaps

None of these affect the correctness of what is generated today.

- **Register selection parity** (154/180) — benign, see above. Closing it would
  need a trace of the real QBE's allocator.
- **TLS** — unimplemented on the Windows targets, where upstream QBE also
  `die`s. It is implemented on `amd64_sysv` (`%fs:sym@tpoff`, see
  `test/amd64-tls.lisp`), `amd64_apple` (the mach-o `@tlvp` descriptor-call
  sequence), `arm64` (local-exec `tpidr_el0` + `:tprel_*`) and `rv64` (tprel).
- **`extern` data through the GOT** on `amd64_sysv` — no corpus program uses
  it. (On both Windows targets `extern` addresses do work, through a COFF
  `.refptr` COMDAT, and on `amd64_apple` through `@gotpcrel`, checked against
  the C compiler natively.)
- **Large frames** on the Windows targets — a frame that reaches a guard page
  needs a `__chkstk` probe, which is a frame-layout change, not a prologue
  tweak. `arm64_win` refuses such frames rather than emitting code that faults.
- **The machine-code encoders on Windows**: the amd64 one follows `amd64_win`'s
  callee-saved set and names (checked against `as` in `test/amd64-win.lisp`);
  the arm64 one has not been checked for `arm64_win`.

License: MIT, the same as QBE.
