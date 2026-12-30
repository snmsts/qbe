;;;; ir.lisp --- IR data model
;;;;
;;;; DESIGN.md §4: the structural graph nodes (module, typ, fn, blk, ins, phi)
;;;; and the leaf value objects (tmp, con) are all structs.  The nodes were
;;;; CLOS classes; no generic dispatch was ever written on them, and as structs
;;;; qbe-cl loads into an SBCL that has no CLOS yet (early in SBCL's own
;;;; make-target-2, qbcl decision 9 (A)).  Slots that had no initform are NIL
;;;; when not given, where an unbound-slot error used to be.
;;;;
;;;; Operands ("Ref" in QBE) are represented directly as Lisp values, not as
;;;; tagged array indices:
;;;;   NIL      -> R (no operand)
;;;;   tmp      -> RTmp
;;;;   con      -> RCon
;;;;   typ      -> RType
;;;;   integer  -> RInt   (blit size, dbgloc line/col)

(in-package #:qbe)

;;; The nodes print as the CLOS objects did, #<QBE:INS {1001...}>, not with
;;; the default structure printer: that prints every slot, and the graph is
;;; cyclic (tmp def -> ins to -> tmp), so it does not terminate.  In an SBCL
;;; that has no CLOS yet, :print-object methods are deferred until PCL boots
;;; (qbcl decision 12); callers that print qbe-cl objects in that window bound
;;; *print-level* / *print-length*.
(defun print-node (node stream)
  (print-unreadable-object (node stream :type t :identity t)))

(defstruct (module (:constructor make-module) (:copier nil) (:predicate nil)
                (:print-object print-node))
  (funcs nil)                         ; functions, in source order
  (types (make-hash-table :test 'equal)) ; aggregate type name -> typ
  (data  nil))                        ; data definitions, in source order

;;; A `data $name = [align N] { items }` definition (parse.c Dat).  Each item is
;;; a list: (:int size value) | (:str "quoted") | (:ref size name off) | (:zero n).
(defstruct (dat (:constructor make-dat))
  name export thread (align 8) items)

(defstruct (typ (:constructor make-typ) (:copier nil) (:predicate nil)
                (:print-object print-node))
  (name    nil)
  ;; aggregate layout (parse.c parsetyp), needed by the amd64 SysV classifier.
  (isdark  nil)                       ; opaque (size only)
  (isunion nil)
  (align   -1)                        ; log2 alignment
  (size    0)
  (nunion  0)
  ;; fields: vector of NUNION variants; each variant a vector of (ftype . len)
  ;; where ftype is :b/:h/:w/:l/:s/:d/:pad/:typ and len is a byte count (or the
  ;; referenced typ object for :typ).
  (fields  nil))

(defstruct (fn (:constructor make-fn) (:copier nil) (:predicate nil)
                (:print-object print-node))
  (name     nil)
  (export   nil)
  ;; Return class: one of :w :l :s :d :sb :ub :sh :uh :c, or :0 for void.
  (retclass :0)
  (rettyp   nil)                      ; typ when retclass :c
  (vararg   nil)
  ;; Calling convention: :sysv (the target's C ABI) or :lisp (SBCL's Lisp
  ;; convention, `lisp function`, amd64_sbcl only -- see amd64-sbcl.lisp).
  (conv     :sysv)
  ;; :lisp only: number of incoming stack arguments (they live below rbp).
  (lispstk  0)
  ;; :lisp only: N when the function has `moreargs N` (qbcl #17): the
  ;; prologue moves the arguments past the N-th below the frame.
  (lispmore nil)
  ;; :lisp only, not upstream (qbcl #33, decision (d1b)): `lisp framearea K N
  ;; function ...` -- the incoming stack-argument area is K words (at least
  ;; what comes in and what tail calls send out; more is an error), and the N
  ;; words below it are reserved: a frame area at a fixed offset from rbp,
  ;; rbp-8(1+K+N) .. rbp-8(2+K), the same in every function that declares the
  ;; same K and N.  A tail call keeps rbp, so the area survives a tail call
  ;; between such functions (amd64-sbcl.lisp lisp-argarea).
  (lispframek nil)
  (lispframen 0)
  ;; :lisp only, not upstream (qbcl #41): `lisp unboxed function` returns its
  ;; values raw in SBCL's fixed-call registers (UNBOXED-RETURN, KNOWN-RETURN:
  ;; leave; ret, no count, CF untouched) -- amd64-sbcl.lisp sel-ret-lisp
  (lispunboxed nil)
  ;; :lisp only, not upstream (qbcl #41): `lisp fixed function` takes its
  ;; parameters by class in SBCL's fixed-call registers (FIXED-ARGS, a
  ;; SPECIALIZED-XEP's entry), no count.  T from the parser; sel-par-lisp
  ;; then sets it to the vector of each parameter's register
  ;; (lisp-arg-passing-location reads it for `holdargs`)
  (lispfixed nil)
  ;; arm64_sbcl (qbcl #41): bytes at the bottom of the number-stack frame for
  ;; C calls' stack arguments; sp does not move within a function
  (outarea 0)
  ;; not upstream (qbcl #11, docs/debug-info-study.md 17.6 option 1): (MIN
  ;; . MAX) when the start block ends in `argcheck MIN, MAX, @bad, @ok` (MAX
  ;; NIL: no upper bound): the incoming argument count is checked on entry,
  ;; before the frame is set up (target-ops.lisp, the refusal; amd64-sbcl.lisp
  ;; lisp-argcheck-entry)
  (argcheck nil)
  ;; not upstream (qbcl #11, docs/debug-info-study.md 19.4 / 20.5 option 3):
  ;; (N . COUNT-P) when the function is declared `lisp holdargs N [count]
  ;; function ...`: its first N parameters (and, with `count`, the incoming
  ;; argument count) each keep one home through the entry's range
  ;; (backend.lisp argholds-plan; SBCL-EXTENSIONS.md A12)
  (argholds nil)
  ;; what argholds-plan decided: (:homes ((KEY HOME MOVED) ...) :held MASK
  ;; :blocks (block ...)), KEY a parameter index or :count, HOME a reg or
  ;; slot-ref, MOVED true for a home the start block stores the value into
  (argholds-plan nil)
  (blocks   nil)                      ; blocks in order
  (start    nil)
  ;; temp registry: adjustable vector, id -> tmp (fill-pointer = ntmp).
  (tmp      nil)
  ;; constant intern table: con-key -> con (shared with parse; getcon interns).
  (cons     nil)
  (ncon     0)
  ;; analysis (filled by cfg.lisp)
  (rpo      nil)                      ; vector: rpo-id -> blk
  (nblk     0)
  ;; backend (spill/rega): stack-slot bytes, used-register mask, RMem table
  (slot     0)
  (oslot 0)                           ; not upstream (qbcl #41, P7): object spill slots, in 4-byte units (target-banks)
  (reg      0)
  (mem      nil)
  (salign   0)
  (dynalloc nil)
  (retr     nil)                      ; hidden struct-return pointer (abi)
  (regs?    nil)                      ; materialize-regs done?
  ;; not upstream (qbcl #11 S3): the function's debug points (dbglive.lisp),
  ;; (namespace . mark) -> dbg-point, or NIL when it has none; and the temps
  ;; gvn replaced by another value, temp id -> the ref now in its place
  (dbg      nil)
  (dbg-repl nil))

(defun fn-ntmp (fn) (fill-pointer (fn-tmp fn)))

(defun lisp-fn-p (fn)
  "Not upstream: is FN a `lisp function` (fn-conv :lisp, SBCL's convention)?
Read by target-independent passes too (cfg, gvn, spill), so defined here."
  (eq (fn-conv fn) :lisp))

(defstruct (blk (:constructor make-blk) (:copier nil) (:predicate nil)
                (:print-object print-node))
  (name     nil)
  (phis     nil)                      ; list of phi, in order
  (ins      nil)                      ; list of ins, in order
  ;; Terminator: jmp-type is a keyword (:jmp :jnz :hlt or a :ret* form).
  (jmp-type nil)
  (jmp-arg  nil)
  (s1       nil)                      ; successor blks
  (s2       nil)
  (link     nil)                      ; next block in layout order
  ;; analysis (filled by cfg.lisp)
  (id       -1)                       ; reverse-postorder index
  (preds    nil)
  (idom     nil)
  (doms     nil)                      ; immediate-dominated children
  (fron     nil)                      ; dominance frontier
  ;; GCM: dominator-tree depth + loop weight (cfg.c filldepth/fillloop).
  (depth    -1)
  (loop     1)
  ;; liveness (filled by fill-live, ssa.lisp): temp-id bitsets + counts.
  (in       nil)
  (out      nil)
  (gen      nil)
  (nlive    nil)
  (visit    0))                       ; scratch for phiins

;;; (:copier nil): copy-ins is gcm.lisp's (it copies field by field).
(defstruct (ins (:constructor make-ins) (:copier nil) (:predicate nil)
                (:print-object print-node))
  (op   nil)                          ; opcode keyword
  (cls  :w)
  (to   nil)
  (arg0 nil)
  (arg1 nil)
  ;; not upstream (qbcl #31): a context mark, `... ctx N` in the IL (parse.lisp).
  ;; An integer the producer gives meaning to.  It stays on the instruction
  ;; through every pass (copy-ins, rega) and isel moves it onto the machine
  ;; instruction that can trap (the SSE op, never a two-address copy); the
  ;; amd64 encoder reports that instruction's start offset and its final
  ;; operand locations as an :ins-context pseudo-fixup.  Other targets ignore it.
  (ctx  nil)
  ;; not upstream (qbcl #27 option (c)): the values of a declared list op
  ;; (target-ops.lisp :list-args) past its first two, in order.  Before isel
  ;; they travel as `xarg` pseudo instructions right before the op, so every
  ;; mid-end pass sees ordinary uses; isel moves them here.  From then on
  ;; liveness, fill-cost, spill and rega treat each one as a use at the op
  ;; (in a register at the op, like arg0/arg1), and the op's emitter and
  ;; encoder read their final registers here.  NIL for every other ins.
  (xargs nil)
  ;; not upstream (qbcl #41, decision 280): for a target op declared
  ;; :saves-live, the registers (ids) holding values live across it, which its
  ;; emitter and encoder save before it and restore after it (rega fills it).
  ;; The op itself may then clobber every register.  NIL otherwise.
  (saves nil))

(defstruct (phi (:constructor make-phi) (:copier nil) (:predicate nil)
                (:print-object print-node))
  (to    nil)
  (cls   nil)
  (args  nil)                         ; list of (blk . ref)
  (visit 0))                          ; scratch for copy.c width analysis

(defstruct (tmp (:constructor make-tmp (name &optional id)))
  name
  (id 0)
  ;; usage/analysis info, filled by fill-use / phiins / renblk (ssa.lisp)
  (cls   :w)
  (def   nil)                ; defining ins, or NIL
  (bid   -1)                 ; defining block id
  (ndef  0)
  (nuse  0)
  (use   nil)               ; list of use-rec
  (phi   nil)               ; phi-class union-find parent (temp id), or NIL
  (width 0)                 ; copy.c width lattice: 0=WFull, 1..6=W{s,u}{b,h,w}
  (gcmbid -1)               ; GCM target block rpo id (-1 = NOBID)
  (visit nil)               ; SSA-rename tag / GCM visited flag; rega: reg or -1
  ;; backend (spill/rega): spill cost, stack slot, and register hint
  (cost 0)                  ; spill cost (fillcost); UINT_MAX-ish for regs
  (slot -1)                 ; assigned stack slot, -1 = unset
  (hint-r -1)               ; preferred register, -1 = none
  (hint-w 0)                ; hint weight (loop level of last set)
  (hint-m 0)                ; bitmask of registers to avoid
  (alias nil)               ; alias analysis (alias.c); filled by fill-alias
  ;; not upstream (class o, gcroots.lisp): the temp held a Lisp object (class `o`) before
  ;; gcroots lowered it to `l` (gcroots.lisp).  Kept across fill-use.
  (boxed nil)
  ;; not upstream (qbcl #41, P7): on a target with register banks, for a word
  ;; that points into objects (gcroots.lisp): the temps holding them.  Where
  ;; the word is live they must be in registers.
  (bases nil))

(defstruct (use-rec (:constructor make-use-rec (type bid payload)))
  type                       ; :phi :ins :jmp
  bid
  payload)                   ; the phi or ins, or NIL for :jmp

;;; Backend value refs introduced by ABI lowering / isel (mirrors QBE's
;;; RTmp-with-id<Tmp0, RCall, RSlot).  printref renders reg as "R<id>",
;;; call-ref as a 4-hex mask, slot-ref as "S<n>".
(defstruct (reg (:constructor make-reg (id name &optional (cls :l))))
  id                         ; QBE register id (RAX=1 .. XMM15=32)
  name                       ; asm mnemonic (for emit)
  cls)
(defstruct (call-ref (:constructor make-call-ref (val &optional con ctx)))
  val      ; RCall bitmask
  con      ; not upstream: an `abs` con the mask cannot hold (amd64_sbcl's
           ; `lispretasm abs $name`, whose displacement is fixed at load time)
  ctx)     ; not upstream: the `ctx N` of the tail call this return makes
(defstruct (slot-ref (:constructor make-slot-ref (n))) n)      ; RSlot

;;; RMem: an amd64 addressing mode `[offset + base + scale*index]` (Addr in
;;; all.h), introduced by isel's seladdr.  offset is a con (or NIL = CUndef),
;;; base/index are refs (tmp/reg/slot-ref, or NIL = R), scale an integer.
;;; The struct is itself used as the operand (like con/tmp/reg), so QBE's
;;; `fn->mem` index array is unnecessary.
(defstruct (mem (:constructor make-mem (&key offset base index (scale 1))))
  offset base index (scale 1))

;;; kind: :bits | :addr | :undef
;;;   :bits -> value is an integer (flt NIL) or float; flt is NIL/1/2 (s/d).
;;;   :addr -> symname string, symtype a list of (:ext :thr :abs), off integer.
;;; symtype :abs (not upstream; IL `abs $name`, qbcl fasl step 3): not an
;;; address but a 32-bit integer fixed at load time -- the symbol's value plus
;;; off.  Only a target whose target-abs-cons is set takes it (amd64_sbcl):
;;; its isel keeps it as an imm32 / disp32 operand and its encoder leaves a
;;; 4-byte field with an :abs32 fixup.  Other targets reject it in isel.
(defstruct (con (:constructor make-con))
  kind
  value
  (flt nil)
  symname
  (symtype nil)
  (off 0)
  (idx nil))     ; interning order (QBE con index); for rcmp ordering

(defun abscon-p (r)
  "Is R an `abs` constant (con symtype :abs, see con)?"
  (and (con-p r) (eq (con-kind r) :addr) (member :abs (con-symtype r)) t))

(defun thrcon-p (r)
  "Is R a thread-local symbol (con symtype :thr)?"
  (and (con-p r) (eq (con-kind r) :addr) (member :thr (con-symtype r)) t))

;;; UNDEF, the value of a temp read where no definition reaches (ssa.c's
;;; getstk) or of a load from a slot never stored (load.c).  As upstream
;;; (parse.c: con[0] = CBits 0xdeaddead): an ordinary integer constant with
;;; con index 0, so every pass and both emitters take it like any constant.
;;; It was a :undef con here, which isel, the emitter and the encoder reject
;;; (qbcl P5 self-build measure: enc: TODO copy rcx <- UNDEF in %FILE-ERROR).
;;; The :undef kind stays for what it also means upstream (CUndef): no
;;; constant offset in an address.
(defvar *undef* (make-con :kind :bits :value #xdeaddead :idx 0)
  "The singleton UNDEF ref (upstream con[0]).")
