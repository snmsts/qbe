;;;; amd64-encode.lisp --- M3b: machine-code encoder (bytes + fixups).
;;;;
;;;; Sibling of amd64-emit.lisp: consumes the SAME backend-pipelined IR, but
;;;; emits x86-64 *machine code* + a relocation list instead of AT&T text -- the
;;;; "as-less" JIT path that feeds solder's bytes+fixups loader directly.
;;;;
;;;; Verified byte-exact against `as` by test/encode.lisp (curated cases) AND by
;;;; test/encode-corpus.lisp (EVERY function in test/corpus -- 180/180 identical).
;;;; Reloc kinds needed (readelf -r on emit.c output): PLT32 / PC32 / R_X86_64_64,
;;;; all solder-supported.
;;;;
;;;; STATUS: covers the scalar int+float subset end-to-end.
;;;;   int ALU: reg/imm mov/add/sub/and/or/xor; shl/shr/sar; imul; neg; div/rem
;;;;     (cltd/cqto + idiv/div); cmp + setcc/movzx; movslq/movl (ext*).
;;;;   frames (push rbp / sub rsp / callee-save) + epilogue; calls (E8+PLT32, FF/2).
;;;;   control flow: real jmp/jcc with `as`-matching branch relaxation
;;;;     (short<->near to a fixpoint) and `.p2align 4` NOP fill at loop headers.
;;;;   memory: loads/stores (all widths, sign/zero-ext) + lea over a general
;;;;     ModRM+SIB+disp operand (reg base, index*scale, frame slots, RIP-relative
;;;;     globals -> PC32).  cmov (xsel).
;;;;   floats/SSE: movss/movsd, add/sub/mul/div, cvt* int<->float & s<->d, ucomi
;;;;     compares, movd/movq cast; float const loads via RIP.
;;;;   data (enc-data / enc-stash): a `dat` -> octets + symbols + ABS64 ptr relocs;
;;;;     the fp-const pool -> a rodata blob of size-aligned `<asloc>fpN` -- so the JIT's
;;;;     RIP-relative loads (globals + float consts) resolve at run time.
;;;;   misc: cmov (xsel), test, xchg (swap), byte/half ext, div/rem, salloc
;;;;     (dynalloc frame), varargs (176B reg-save area), wide-immediate
;;;;     materialization (movl / movq $imm32 / movabs).  Aggregates + blit fall
;;;;     out of the mem-operand path.  The whole test/corpus encodes byte-exact.
;;;;   Every unhandled form signals "enc: TODO ..." so the next gap is obvious.
;;;;   Next (rare): 4-byte data refs (needs solder ABS32); thread-local data.

(in-package #:qbe)

;;; forward references: the dispatch/helpers below call these, which are defined
;;; later in the file (loaded top-to-bottom).  Declared so `load` doesn't warn.
(declaim (ftype function enc-call enc-fcopy enc-store-imm alu-imm-hw hwid))

;;; qbe register id (1..16) -> hardware number (0..15); XMM0..15 (17..32) map to
;;; SSE hw 0..15 (same ModRM/REX numbering).
(defparameter *reg-hw*
  #(nil 0 1 2 6 7 8 9 10 11 3 12 13 14 15 5 4))
(defun rhw (ref)
  (let ((id (reg-id ref))) (if (>= id +xmm0+) (- id +xmm0+) (aref *reg-hw* id))))

;;; ---- encoder state -------------------------------------------------------
(defstruct (enc (:conc-name enc-))
  (buf (make-array 64 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
  (fixups '())        ; reversed list of FIXUP plists (:offset :symbol :kind :addend)
  es)                 ; emit-state (frame layout: fp/fsz/nclob) for slot resolution

(defun e8 (e b)  (vector-push-extend (logand b #xff) (enc-buf e)))
(defun e16 (e v) (e8 e v) (e8 e (ash v -8)))
(defun e32 (e v) (dotimes (k 4) (e8 e (ldb (byte 8 (* 8 k)) v))))
(defun here (e)  (fill-pointer (enc-buf e)))

;;; ---- 4-byte fields fixed at load time (qbcl fasl step 3) -----------------
;;; An `abs $name` constant (ir.lisp con) is a 32-bit integer known only at load
;;; time.  Wherever the encoder writes one -- an immediate or a displacement --
;;; it takes the instruction form with a 4-byte field (never imm8 / disp8),
;;; leaves the field 0 and records
;;;   (:offset field :symbol name :kind :abs32 :addend off)
;;; as `as` does with a RELA R_X86_64_32S / R_X86_64_32 (which of the two
;;; depends only on the operand size; both are :abs32 here).  The consumer
;;; (qbcl) writes the value in the field.
;;; A thread-local symbol on ELF takes the same field, relative to %fs, with a
;;; :tpoff32 fixup (R_X86_64_TPOFF32).
(defun enc-note-fixup (e offset symbol kind addend)
  "Record a fixup or pseudo-fixup at byte OFFSET of E's buffer (a function's
chunk: emit-items moves it to the function's offsets).  The public way for a
target op's encoder to report one (target-ops.lisp)."
  (push (list :offset offset :symbol symbol :kind kind :addend addend) (enc-fixups e)))

(defun enc-abs32 (e x)
  "Write a 4-byte field at (here E): X an integer or a :bits con is written as
it is (its low 32 bits); X an `abs` con leaves 0 and records an :abs32 fixup
for it.  The public entry for a target op's encoder."
  (cond ((integerp x) (e32 e x))
        ((abscon-p x)
         (enc-note-fixup e (here e) (con-symname x) :abs32 (con-off x))
         (e32 e 0))
        ((and (con-p x) (eq (con-kind x) :bits)) (e32 e (con-rawbits x)))
        (t (error "enc-abs32: not an integer or an abs constant: ~s" x))))

;;; ---- primitive x86-64 encoding ------------------------------------------
(defun modrm (mod reg rm)
  (logior (ash mod 6) (ash (logand reg 7) 3) (logand rm 7)))

(defun maybe-rex (e w r x b)
  "Emit a REX prefix iff any of W/R/X/B is set (W = 64-bit operand)."
  (let ((rex (logior (ash w 3) (ash r 2) (ash x 1) b)))
    (unless (zerop rex) (e8 e (logior #x40 rex)))))

(defun wbit (cls) (if (kwide cls) 1 0))

(defun rr (e opcode reg-ref rm-ref cls)
  "One-byte-opcode /r form: REX? OPCODE ModRM(11, reg=reg-ref, rm=rm-ref)."
  (let ((w (wbit cls)) (rn (rhw reg-ref)) (mn (rhw rm-ref)))
    (maybe-rex e w (ash rn -3) 0 (ash mn -3))
    (e8 e opcode)
    (e8 e (modrm 3 rn mn))))

(defun rr2 (e op0 op1 reg-ref rm-ref cls)
  "Two-byte-opcode /r form (e.g. 0F AF): reg=reg-ref, rm=rm-ref."
  (let ((w (wbit cls)) (rn (rhw reg-ref)) (mn (rhw rm-ref)))
    (maybe-rex e w (ash rn -3) 0 (ash mn -3))
    (e8 e op0) (e8 e op1)
    (e8 e (modrm 3 rn mn))))

;;; ---- operand-level helpers ----------------------------------------------
(defun con-bits-p (r) (and (con-p r) (eq (con-kind r) :bits)))

(defun enc-mov-imm (e imm dst)
  "movl $imm32, %dst  (B8+rd id32; zero-extends -- emit.c's copy path for :l too)."
  (let ((dr (rhw dst)))
    (maybe-rex e 0 0 0 (ash dr -3))
    (e8 e (logior #xb8 (logand dr 7)))
    (e32 e imm)))

(defun enc-movq-imm32 (e imm dst)      ; movq $imm32, %dst (REX.W C7 /0 id, sign-ext)
  (let ((dr (rhw dst)))
    (maybe-rex e 1 0 0 (ash dr -3))
    (e8 e #xc7) (e8 e (modrm 3 0 dr)) (e32 e imm)))

(defun enc-movabs (e imm dst)          ; movabs $imm64, %dst (REX.W B8+rd io)
  (let ((dr (rhw dst)))
    (maybe-rex e 1 0 0 (ash dr -3))
    (e8 e (logior #xb8 (logand dr 7)))
    (dotimes (k 8) (e8 e (ldb (byte 8 (* 8 k)) imm)))))

(defun enc-load-imm (e v dst cls)
  "Materialize integer constant V into %dst (be-emit-copyins): movl for :w and for
   :l in [0,2^32); else movq $imm32 (sign-ext) or movabs for a full 64-bit value."
  (cond ((and (eq cls :l) (not (<= 0 v #xffffffff)))
         (if (typep v '(signed-byte 32)) (enc-movq-imm32 e v dst) (enc-movabs e v dst)))
        (t (enc-mov-imm e v dst))))     ; movl (zero-extends); covers :w and small :l

;;; ---- memory operands: ModRM + SIB + disp (mirrors emit-addr / be-slot) -----
(defun sib (scale index base)
  (logior (ash (ecase scale (1 0) (2 1) (4 2) (8 3)) 6)
          (ash (logand index 7) 3) (logand base 7)))

(defun resolve-mem (ref es)
  "Decode a memory r/m operand -> (values disp base-hw index-hw scale rip? sym-con).
   Mirrors emit-addr/be-slot: a slot base folds into a frame-relative disp.
   SYM-CON is the operand's symbol whatever the form: RIP-relative only for a
   plain symbol with neither base nor index, an absolute disp32 otherwise."
  (cond
    ((slot-ref-p ref) (values (be-slot ref es) (aref *reg-hw* (es-fp es)) nil 1 nil nil))
    ((reg-p ref)      (values 0 (rhw ref) nil 1 nil nil))          ; (%reg)
    ((con-p ref) (if (eq (con-kind ref) :addr)
                     (values (con-off ref) nil nil 1 (rip-con-p ref) ref) ; sym(%rip)
                     (values (con-rawbits ref) nil nil 1 nil nil)))  ; absolute disp32
    ((mem-p ref)
     (let ((disp 0) (base nil) (index (mem-index ref)) (sym nil) (off (mem-offset ref)))
       (cond ((slot-ref-p (mem-base ref))
              (incf disp (be-slot (mem-base ref) es)) (setf base (aref *reg-hw* (es-fp es))))
             ((reg-p (mem-base ref)) (setf base (rhw (mem-base ref)))))
       (when off (ecase (con-kind off)
                   (:undef) (:bits (incf disp (con-rawbits off)))
                   (:addr (setf sym off) (incf disp (con-off off)))))
       (let ((rip (and sym (null base) (null index) (rip-con-p sym))))
         (values disp base (and index (rhw index)) (mem-scale ref) rip sym))))
    (t (error "enc: bad mem operand ~s" ref))))

(defun enc-rm-mem (e reg-hw rm-ref w opcodes &key prefix rex8 (tail 0) (disp-add 0))
  "Emit `prefix? REX? opcodes ModRM/SIB/disp` for reg field REG-HW over a memory
   r/m operand.  RIP-relative operands record a PC32 fixup (disp32 left 0); TAIL
   is the count of instruction bytes that follow the disp (e.g. a trailing imm),
   which the RIP addend must skip.  DISP-ADD is added to the displacement (the
   high half of a two-movl store, `4+slot`).  Any other operand with a symbol
   (an `abs` constant, or a plain symbol beside a base or index register) takes
   a disp32, left 0, with an :abs32 fixup -- as `as` gives R_X86_64_32S; the
   symbol was dropped here before (qbcl docs/fasl-path-design.md 1.5)."
  (multiple-value-bind (disp base index scale rip sym) (resolve-mem rm-ref (enc-es e))
   (incf disp disp-add)
    (when (and (thrcon-p sym) (not rip)) (e8 e #x64)) ; %fs:
    (when prefix (e8 e prefix))
    (let ((rexr (ash reg-hw -3)) (rexx (if index (ash index -3) 0))
          (rexb (if base (ash base -3) 0)))
      (if (and rex8 (<= 4 reg-hw 7) (zerop (logior w rexr rexx rexb)))
          (e8 e #x40)                                   ; force REX to reach spl/bpl/sil/dil
          (maybe-rex e w rexr rexx rexb)))
    (dolist (op opcodes) (e8 e op))
    (cond
      (rip (e8 e (modrm 0 reg-hw 5))
           (let ((pos (here e))) (e32 e 0)
             (push (list :offset pos :symbol (con-symname sym) :kind :pc32 :addend (- disp 4 tail))
                   (enc-fixups e))))
      ((null base)                                      ; index-only: SIB base=101 + disp32
       (e8 e (modrm 0 reg-hw 4)) (e8 e (sib scale (or index 4) 5))
       (if sym (enc-sym-disp32 e sym disp) (e32 e disp)))
      (t (let* ((b7 (logand base 7))
                (md (cond (sym 2)                     ; a symbol: always the 4-byte field
                          ((and (zerop disp) (/= b7 5)) 0) ((<= -128 disp 127) 1) (t 2))))
           (cond (index (e8 e (modrm md reg-hw 4)) (e8 e (sib scale (logand index 7) b7)))
                 ((= b7 4) (e8 e (modrm md reg-hw 4)) (e8 e (sib 1 4 b7)))  ; rsp/r12 base
                 (t (e8 e (modrm md reg-hw b7))))
           (case md
             (1 (e8 e (logand disp #xff)))
             (2 (if sym (enc-sym-disp32 e sym disp) (e32 e disp)))))))))

(defun enc-sym-disp32 (e sym disp)
  "The disp32 field of a non-RIP memory operand with symbol SYM: 0 and an
:abs32 fixup whose addend is the whole displacement DISP (SYM's offset plus
any slot or DISP-ADD part)."
  (enc-note-fixup e (here e) (con-symname sym) (if (thrcon-p sym) :tpoff32 :abs32) disp)
  (e32 e 0))

(defun enc-thr-addr (e to c)
  "movq %fs:0, %to; leaq sym@tpoff(%to), %to (see thr-addr-con)"
  (let* ((hw (rhw to)) (hi (ash hw -3)) (lo (logand hw 7)))
    (e8 e #x64) (maybe-rex e 1 hi 0 0) (e8 e #x8b) (e8 e (modrm 0 hw 4)) (e8 e (sib 1 4 5)) (e32 e 0)
    (maybe-rex e 1 hi 0 hi) (e8 e #x8d) (e8 e (modrm 2 hw lo)) (when (= lo 4) (e8 e (sib 1 4 4)))
    (enc-sym-disp32 e c (con-off c))))

(defun mem-operand-p (r) (or (mem-p r) (slot-ref-p r)))

(defun enc-copy (e to a0 cls)
  (unless (or (null to) (null a0) (ref= to a0))
    (cond
      ((and (reg-p to) (con-bits-p a0)) (enc-load-imm e (con-rawbits a0) to cls))
      ((and (reg-p to) (thrcon-p a0) (tg-elf)) (enc-thr-addr e to a0))
      ;; an `abs` constant: movq $s (C7 /0, sign-extended) or movl $s (B8+r),
      ;; the forms `as` gives `mov%k $s, %reg`, both with a 4-byte field
      ((and (reg-p to) (abscon-p a0))
       (let ((dr (rhw to)))
         (if (kwide cls)
             (progn (maybe-rex e 1 0 0 (ash dr -3)) (e8 e #xc7) (e8 e (modrm 3 0 dr)))
             (progn (maybe-rex e 0 0 0 (ash dr -3)) (e8 e (logior #xb8 (logand dr 7)))))
         (enc-abs32 e a0)))
      ((and (mem-operand-p to) (abscon-p a0))
       (enc-store-imm e (if (kwide cls) :storel :storew) a0 to))
      ((and (reg-p to) (con-p a0) (eq (con-kind a0) :addr))          ; lea sym(%rip), %to
       (enc-rm-mem e (rhw to) a0 (wbit cls) '(#x8d)))
      ((and (reg-p to) (reg-p a0))          (rr e #x89 a0 to cls))
      ((and (reg-p to) (mem-operand-p a0))  (enc-rm-mem e (rhw to) a0 (wbit cls) '(#x8b)))  ; load
      ((and (mem-operand-p to) (reg-p a0))  (enc-rm-mem e (rhw a0) to (wbit cls) '(#x89)))  ; store
      ;; a 64-bit constant outside imm32 into a slot: two movl, as emit.c
      ;; does ("movl %0, %=" / "movl %0>>32, 4+%=").  movq $imm32 would
      ;; sign-extend the low half and drop the high one (qbcl #31, ansi-test
      ;; MACROLET.22A: T's address 0x5200000fff1f stored as 0xfff1f).
      ((and (mem-operand-p to) (con-bits-p a0) (eq cls :l)
            (not (<= (- (expt 2 31)) (con-rawbits a0) (1- (expt 2 31)))))
       (let ((v (con-rawbits a0)))
         (enc-rm-mem e 0 to 0 '(#xc7) :tail 4) (e32 e (ldb (byte 32 0) v))
         (enc-rm-mem e 0 to 0 '(#xc7) :tail 4 :disp-add 4) (e32 e (ldb (byte 32 32) v))))
      ((and (mem-operand-p to) (con-bits-p a0))                    ; movl/q $imm, slot
       (enc-store-imm e (if (kwide cls) :storel :storew) (con-rawbits a0) to))
      ((and (mem-operand-p to) (mem-operand-p a0))                 ; mem<-mem: bounce via xmm15
       (let ((x15 (rg (+ +xmm0+ 15))) (fc (if (kwide cls) :d :s)))
         (enc-fcopy e x15 a0 fc) (enc-fcopy e to x15 fc)))
      (t (error "enc: TODO copy ~s <- ~s" to a0)))))

;;; ---- floats / SSE (scalar single/double) ---------------------------------
(defun fcls-p (cls) (member cls '(:s :d)))
(defun fpfx (cls) (if (eq cls :d) #xf2 #xf3))          ; scalar sd / ss mandatory prefix

(defun sse-rr (e prefix op reg-ref rm-ref &optional (w 0))
  "prefix? REX? 0F op ModRM(11, reg=reg-ref, rm=rm-ref) -- reg/rm are xmm or gpr."
  (when prefix (e8 e prefix))
  (let ((rn (rhw reg-ref)) (mn (rhw rm-ref)))
    (maybe-rex e w (ash rn -3) 0 (ash mn -3))
    (e8 e #x0f) (e8 e op) (e8 e (modrm 3 rn mn))))

(defun sse-op (e prefix op reg-ref rm-ref &optional (w 0))
  "SSE /r with a register OR memory r/m operand."
  (if (mem-operand-p rm-ref)
      (enc-rm-mem e (rhw reg-ref) rm-ref w (list #x0f op) :prefix prefix)
      (sse-rr e prefix op reg-ref rm-ref w)))

(defun enc-vcopy (e to a0)
  "Not upstream (qbcl #41): a copy of class v, a whole XMM register.  As SBCL
(x86-64 macros.lisp move, float.lisp load/store-complex-double): movapd
between registers, movupd to and from memory (66 0F 28 / 10 / 11), memory to
memory through xmm15."
  (unless (or (null to) (null a0) (ref= to a0))
    (cond
      ((and (reg-p to) (reg-p a0)) (sse-rr e #x66 #x28 to a0))
      ((and (reg-p to) (mem-operand-p a0)) (enc-rm-mem e (rhw to) a0 0 (list #x0f #x10) :prefix #x66))
      ((and (mem-operand-p to) (reg-p a0)) (enc-rm-mem e (rhw a0) to 0 (list #x0f #x11) :prefix #x66))
      ((and (mem-operand-p to) (mem-operand-p a0))
       (let ((x15 (rg (+ +xmm0+ 15)))) (enc-vcopy e x15 a0) (enc-vcopy e to x15)))
      (t (error "enc: copy of class v ~s <- ~s" to a0)))))

(defun enc-zero-lanes-p (e)
  "fn-zero-lanes-p of the function E encodes (amd64-emit.lisp)."
  (and (enc-es e) (es-zero-lanes (enc-es e))))

(defun enc-fcopy (e to a0 cls)
  "Float copy/load/store: movss/movsd (F3/F2 0F 10 load-form, 0F 11 store-form)."
  (when (eq cls :v) (return-from enc-fcopy (enc-vcopy e to a0)))   ; qbcl #41
  (unless (or (null to) (null a0) (ref= to a0))
    (let ((pfx (fpfx cls)))
      (cond
        ;; not upstream (qbcl #41, decision 247): between registers the whole
        ;; register, movaps / movapd (0F 28, 66 0F 28) as SBCL's float moves,
        ;; so the lanes above a single or a double stay 0 (movss / movsd would
        ;; keep the destination's)
        ((and (reg-p to) (reg-p a0))
         (if (enc-zero-lanes-p e)
             (sse-rr e (if (eq cls :s) nil #x66) #x28 to a0)
             (sse-rr e pfx #x10 to a0)))                           ; movss / movsd, as upstream
        ((and (reg-p to) (or (mem-operand-p a0) (con-p a0)))       ; load (incl .Lfp rip)
         (enc-rm-mem e (rhw to) a0 0 (list #x0f #x10) :prefix pfx))
        ((and (mem-operand-p to) (reg-p a0))                       ; store
         (enc-rm-mem e (rhw a0) to 0 (list #x0f #x11) :prefix pfx))
        ;; not upstream (qbcl #41, run221): memory (a pool constant, a slot)
        ;; into a slot: through xmm15, as the text emitter (be-emit-copyins)
        ((and (mem-operand-p to) (or (mem-operand-p a0) (con-p a0)))
         (let ((x15 (rg (+ +xmm0+ 15)))) (enc-fcopy e x15 a0 cls) (enc-fcopy e to x15 cls)))
        (t (error "enc: TODO fcopy ~s <- ~s" to a0))))))

;;; ---- context marks (not upstream, qbcl #31; ir.lisp ins-ctx) --------------
;;; An instruction with a ctx mark reports, as an :ins-context pseudo-fixup,
;;; where its SSE instruction starts (the PC a SIMD floating-point exception
;;; faults at) and where each operand is at that moment, in Intel order (the
;;; ModRM reg operand, then the r/m operand):
;;;   (:offset start :symbol nil :kind :ins-context :addend (ctx operand...))
;;; with each operand one of
;;;   (:xmm cls n)          xmm register n
;;;   (:gpr cls n)          general register, hardware number n
;;;   (:frame cls disp fp)  memory at disp(fp) -- a stack slot; fp is the frame
;;;                         register's hardware number (rbp, or rsp in a
;;;                         frameless SysV function)
;;;   (:const cls bits)     a floating-point constant from the pool (RIP-relative)
;;;   (:mem cls)            any other memory operand
;;; CLS is the operand's class (:w :l :s :d).  The pseudo-fixup goes through the
;;; chunk relocation like any fixup (emit-items), so OFFSET is the function's.
;;; It is not a relocation: a consumer that does not know it must drop it.
(defun fp-pool-con-bits (c)
  "The bits of the fp-pool entry that isel's rip-relative con C names (fixarg [A]),
or NIL if C names something else."
  (let* ((name (con-symname c)) (pre (format nil "\"~afp" (tg-asloc))))
    (when (and (stringp name) (> (length name) (length pre))
               (string= pre name :end2 (length pre)))
      (let ((n (parse-integer name :start (length pre) :end (1- (length name)) :junk-allowed t)))
        (and n (< n (fill-pointer *stash*)) (car (aref *stash* n)))))))

(defun ctx-operand (ref cls es)
  (cond
    ((xmm-ref-p ref) (list :xmm cls (rhw ref)))
    ((reg-p ref) (list :gpr cls (rhw ref)))
    ((slot-ref-p ref) (list :frame cls (be-slot ref es) (aref *reg-hw* (es-fp es))))
    ((and (mem-p ref) (null (mem-base ref)) (null (mem-index ref))
          (mem-offset ref) (eq (con-kind (mem-offset ref)) :addr)
          (fp-pool-con-bits (mem-offset ref)))
     (list :const cls (ldb (byte (cond ((eq cls :v) 128) ((kwide cls) 64) (t 32)) 0)
                           (fp-pool-con-bits (mem-offset ref)))))
    ((and (mem-p ref) (slot-ref-p (mem-base ref)) (null (mem-index ref))
          (or (null (mem-offset ref)) (member (con-kind (mem-offset ref)) '(:undef :bits))))
     (list :frame cls (+ (be-slot (mem-base ref) es)
                         (if (and (mem-offset ref) (eq (con-kind (mem-offset ref)) :bits))
                             (con-rawbits (mem-offset ref)) 0))
           (aref *reg-hw* (es-fp es))))
    (t (list :mem cls))))

;;; ---- debug points (not upstream, qbcl #11 S3; dbglive.lisp) ---------------
;;; A debug point is reported once, where it is -- a :before point where its
;;; instruction starts, an :after point (a call) at the return address -- as
;;;   (:offset pc :symbol nil :kind :debug-live
;;;    :addend (namespace mark ((name location) ...)))
;;; NAMESPACE :loc or :float and MARK its ctx (dbglive.lisp dbg-key), NAME
;;; each temp's IL name (the SSA version's, `x.N`, for a temp the IL defines
;;; more than once) and LOCATION where its value is there, as ctx-operand
;;; writes it ((:gpr cls n), (:xmm cls n), (:frame cls disp fp)).  A point
;;; whose mark is on more than one instruction is not reported.  Like
;;; :ins-context it is no relocation: a consumer that does not know it drops it.
;;; A start point (dbglive.lisp) is reported where its op is, as
;;;   (:offset pc :symbol nil :kind :debug-start
;;;    :addend (mark ((name location) ...) ((name reason) ...)))
;;; each NAME's value being at its LOCATION (a frame slot) at every pc from PC
;;; to the function's end; the second list has the temps live there that are
;;; not, with dbglive.lisp's reason.
(defun enc-note-dbg (e i kind)
  (multiple-value-bind (what addend)
      (dbg-report (es-fn (enc-es e)) i kind (lambda (loc cls) (ctx-operand loc cls (enc-es e))))
    (when what (enc-note-fixup e (here e) nil what addend))))

;;; Not upstream (qbcl #11, backend.lisp argholds-plan): at `holdready`, where
;;; every held value is in its home,
;;;   (:offset pc :symbol nil :kind :arg-homes
;;;    :addend ((key location moved) ...))
;;; KEY a parameter index or :count, LOCATION as ctx-operand writes it, MOVED
;;; true for a home the function stored the value into (its register is
;;; written in the entry's range), NIL for where the caller passed it.  No
;;; relocation.
(defun enc-note-arg-homes (e)
  (let* ((es (enc-es e)) (p (fn-argholds-plan (es-fn es))))
    (push (list :offset (here e) :symbol nil :kind :arg-homes
                :addend (loop for (k home moved) in (getf p :homes)
                              collect (list k (ctx-operand home :l es) moved)))
          (enc-fixups e))))

;;; Not upstream (qbcl #11, dbglive.lisp "Slot reports"): at `dbgslot %s, N`,
;;;   (:offset pc :symbol nil :kind :debug-slot :addend (N location))
;;; LOCATION as ctx-operand writes it, (:frame :l disp fp): where the slot is
;;; in the function's frame, for the whole function (a fixed slot).  PC is the
;;; op's place, which says nothing about the slot.  No relocation.
(defun enc-note-dbg-slot (e i)
  (push (list :offset (here e) :symbol nil :kind :debug-slot
              :addend (list (dbg-slot-key (ins-arg1 i)) (ctx-operand (ins-arg0 i) :l (enc-es e))))
        (enc-fixups e)))

(defun enc-note-ctx (e i reg-ref reg-cls rm-ref rm-cls)
  "Report I's context mark, if any, for the instruction about to be encoded at
(here E), whose operands are REG-REF and RM-REF."
  (when (ins-ctx i)
    (push (list :offset (here e) :symbol nil :kind :ins-context
                :addend (list (ins-ctx i)
                              (ctx-operand reg-ref reg-cls (enc-es e))
                              (ctx-operand rm-ref rm-cls (enc-es e))))
          (enc-fixups e))))

(defun enc-fbin (e i op commutative)
  "addss/subss/mulss/divss and the sd forms: copy arg0->to, then op %arg1,%to.
For sub/div with to = arg1 (and arg0 another register) the copy would
overwrite arg1 first: arg1 goes to xmm15 before it, as be-emit-div does
(the emitter's text was right and these bytes computed arg0 op arg0; found by
qbcl P3, (- (/ x y) ...) on single-floats gave x/x).
The instruction is left as it is (the operands are local): encoding the same
function again, or emitting its text after, sees what isel and rega made."
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (cls (ins-cls i)))
    (when (and commutative (ref= a1 to)) (rotatef a0 a1))
    (when (and (not commutative) (ref= a1 to) (not (ref= a0 to)))
      (let ((x15 (rg (+ +xmm0+ 15))))
        (enc-fcopy e x15 to cls)
        (setf a1 x15)))
    (enc-fcopy e to a0 cls)
    ;; after the two-address copy: the context is the op's, not the copy's
    (enc-note-ctx e i to cls a1 cls)
    (sse-op e (fpfx cls) op to a1)))

(defun enc-fconv (e i)
  "int<->float and float<->float conversions (omap cvt* family)."
  (let ((cls (ins-cls i)) (to (ins-to i)) (a0 (ins-arg0 i)))
    ;; not upstream (qbcl #41, decision 247): as SBCL's conversion VOPs, the
    ;; destination is zeroed first (xorps / xorpd: cvt* keep its upper lanes)
    ;; unless it is the source; a cvtsd2ss in place clears the double's
    ;; upper half after (shufps $252).  The context is the cvt's.
    (when (and (enc-zero-lanes-p e) (fconv-zero-first-p i)) (sse-rr e (if (eq cls :s) nil #x66) #x57 to to))
    (enc-note-ctx e i to cls a0 (ecase (ins-op i)
                                  (:swtof :w) (:sltof :l) ((:stosi :exts) :s) ((:dtosi :truncd) :d)))
    (enc-fconv-op e i)
    (when (and (enc-zero-lanes-p e) (fconv-shuf-after-p i)) (sse-rr e nil #xc6 to to) (e8 e 252))))

(defun enc-fconv-op (e i)
  (let ((cls (ins-cls i)) (to (ins-to i)) (a0 (ins-arg0 i)))
    (ecase (ins-op i)
      (:swtof  (sse-op e (fpfx cls) #x2a to a0 0))          ; cvtsi2s*  (32-bit src)
      (:sltof  (sse-op e (fpfx cls) #x2a to a0 1))          ; cvtsi2s*  (64-bit src)
      (:stosi  (sse-op e #xf3 #x2c to a0 (wbit cls)))       ; cvttss2si
      (:dtosi  (sse-op e #xf2 #x2c to a0 (wbit cls)))       ; cvttsd2si
      (:exts   (sse-op e #xf3 #x5a to a0 0))                ; cvtss2sd
      (:truncd (sse-op e #xf2 #x5a to a0 0)))))             ; cvtsd2ss

(defun enc-cast (e i)
  "cast: reinterpret bits via movq between a gpr and an xmm.  QBE's omap always
   moves the full 64-bit union (%D0/%L=), so REX.W is always set even for w/s."
  (let ((cls (ins-cls i)) (to (ins-to i)) (a0 (ins-arg0 i)))
    (if (fcls-p cls)
        ;; movq gpr->xmm (reg=xmm to, rm=gpr a0); movd for a single where the
        ;; lanes above it must be 0 (qbcl #41)
        (sse-rr e #x66 #x6e to a0 (if (and (eq cls :s) (enc-zero-lanes-p e)) 0 1))
        (sse-rr e #x66 #x7e a0 to 1))))   ; movq xmm->gpr  (reg=xmm a0, rm=gpr to)

;;; group-1 ALU: op -> (values reg-opcode  imm-/digit  commutative)
(defun alu-codes (op)
  (ecase op
    (:add (values #x01 0 t)) (:or  (values #x09 1 t)) (:and (values #x21 4 t))
    (:sub (values #x29 5 nil)) (:xor (values #x31 6 t))))

(defun enc-alu-imm (e digit imm dst cls)
  "op $imm, %dst  ->  83 /digit ib (imm8), the accumulator short form (op %rAX,
   imm32, opcode (digit<<3)|5, no ModRM -- what `as` picks for rAX), or 81 /digit.
   IMM is an integer, or an `abs` con: then always the imm32 forms (enc-abs32)."
  (let ((w (wbit cls)) (dr (rhw dst)))
    (maybe-rex e w 0 0 (ash dr -3))
    (cond ((and (integerp imm) (<= -128 imm 127))
           (e8 e #x83) (e8 e (modrm 3 digit dr)) (e8 e (logand imm #xff)))
          ((zerop dr) (e8 e (logior (ash digit 3) 5)) (enc-abs32 e imm))   ; op %rAX, imm32
          (t (e8 e #x81) (e8 e (modrm 3 digit dr)) (enc-abs32 e imm)))))

(defun enc-alu (e i)
  (multiple-value-bind (rop dig commutative) (alu-codes (ins-op i))
    (when (and commutative (ref= (ins-arg1 i) (ins-to i)))
      (rotatef (ins-arg0 i) (ins-arg1 i)))
    (enc-copy e (ins-to i) (ins-arg0 i) (ins-cls i))
    (let ((a1 (ins-arg1 i)))
      (cond ((reg-p a1)      (rr e rop a1 (ins-to i) (ins-cls i)))
            ((con-bits-p a1) (enc-alu-imm e dig (con-rawbits a1) (ins-to i) (ins-cls i)))
            ((abscon-p a1)   (enc-alu-imm e dig a1 (ins-to i) (ins-cls i)))
            ((mem-operand-p a1)                              ; op mem, %to  (r,r/m form = rop+2)
             (enc-rm-mem e (rhw (ins-to i)) a1 (wbit (ins-cls i)) (list (+ rop 2))))
            (t (error "enc: TODO alu ~s arg1 ~s" (ins-op i) a1))))))

;;; sub (be-emit-sub): when the result reg IS the subtrahend (to==arg1, arg0!=to)
;;; a plain `copy arg0; sub arg1` would clobber arg1 -- emit `neg %to; add %arg0,%to`.
(defun enc-sub (e i)
  (if (and (ref= (ins-to i) (ins-arg1 i)) (not (ref= (ins-arg0 i) (ins-to i))))
      (let ((w (wbit (ins-cls i))) (dr (rhw (ins-to i))) (a0 (ins-arg0 i)))
        (maybe-rex e w 0 0 (ash dr -3)) (e8 e #xf7) (e8 e (modrm 3 3 dr))   ; neg %to
        (cond ((reg-p a0)          (rr e #x01 a0 (ins-to i) (ins-cls i)))   ; add %arg0, %to
              ((con-bits-p a0)     (enc-alu-imm e 0 (con-rawbits a0) (ins-to i) (ins-cls i)))
              ((abscon-p a0)       (enc-alu-imm e 0 a0 (ins-to i) (ins-cls i)))
              ((mem-operand-p a0)  (enc-rm-mem e dr a0 w '(#x03)))
              (t (error "enc: TODO sub arg0 ~s" a0))))
      (enc-alu e i)))

;;; shifts (by imm8: C1 /digit ib; by cl: D3 /digit).  digit: shl4 shr5 sar7.
(defun enc-shift (e i digit)
  (enc-copy e (ins-to i) (ins-arg0 i) (ins-cls i))
  (let ((w (wbit (ins-cls i))) (dr (rhw (ins-to i))) (a1 (ins-arg1 i)))
    (maybe-rex e w 0 0 (ash dr -3))
    (cond ((and (con-bits-p a1) (= (con-rawbits a1) 1))    ; shift by 1: the short D1 /digit
           (e8 e #xD1) (e8 e (modrm 3 digit dr)))
          ((con-bits-p a1)
           (e8 e #xC1) (e8 e (modrm 3 digit dr)) (e8 e (logand (con-rawbits a1) #xff)))
          ((reg-p a1) (e8 e #xD3) (e8 e (modrm 3 digit dr)))     ; shift by %cl
          (t (error "enc: TODO shift arg1 ~s" a1)))))

;;; imul: reg form 0F AF /r (reg=dst); imm form 6B/69 /r (reg=dst, rm=src).
(defun enc-imul-imm (e dst src imm cls)
  (let ((w (wbit cls)) (dr (rhw dst)) (sr (rhw src)))
    (maybe-rex e w (ash dr -3) 0 (ash sr -3))
    (cond ((<= -128 imm 127) (e8 e #x6B) (e8 e (modrm 3 dr sr)) (e8 e (logand imm #xff)))
          (t (e8 e #x69) (e8 e (modrm 3 dr sr)) (e32 e imm)))))

(defun enc-mul (e i)
  (when (con-p (ins-arg1 i)) (rotatef (ins-arg0 i) (ins-arg1 i)))
  (if (and (member (ins-cls i) '(:w :l)) (con-bits-p (ins-arg0 i)) (reg-p (ins-arg1 i)))
      (enc-imul-imm e (ins-to i) (ins-arg1 i) (con-rawbits (ins-arg0 i)) (ins-cls i))
      (progn
        (when (ref= (ins-arg1 i) (ins-to i)) (rotatef (ins-arg0 i) (ins-arg1 i)))
        (enc-copy e (ins-to i) (ins-arg0 i) (ins-cls i))
        (let ((a1 (ins-arg1 i)))
          (cond ((reg-p a1) (rr2 e #x0F #xAF (ins-to i) a1 (ins-cls i)))   ; reg=dst, rm=src
                ;; a spill slot or other memory source: imul mem, %to (as the
                ;; text emitter's "+imul%k %1, %=" does)
                ((mem-operand-p a1)
                 (enc-rm-mem e (rhw (ins-to i)) a1 (wbit (ins-cls i)) '(#x0F #xAF)))
                (t (error "enc: TODO imul arg1 ~s" a1)))))))

;;; neg (F7 /3), after copying arg0 into to.
(defun enc-unary-digit (e i opcode digit)
  (enc-copy e (ins-to i) (ins-arg0 i) (ins-cls i))
  (let ((w (wbit (ins-cls i))) (dr (rhw (ins-to i))))
    (maybe-rex e w 0 0 (ash dr -3))
    (e8 e opcode) (e8 e (modrm 3 digit dr))))

;;; cmp (omap "cmp%k %0, %1"): reg/reg -> 39 /r (reg=arg0, rm=arg1); an immediate
;;; operand -> 81|83 /7 ib/id over the register; a folded memory operand -> 39/3B.
(defun enc-cmp (e i &optional signaling)
  (let ((a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (cls (ins-cls i)))
    (cond
      ((fcls-p cls)                                         ; ucomiss/ucomisd %0, %1
       (enc-note-ctx e i a1 cls a0 cls)                     ; (comiss/comisd: 0F 2F, qbcl #41)
       (sse-op e (if (eq cls :d) #x66 nil) (if signaling #x2f #x2e) a1 a0 0))
      ((and (reg-p a0) (reg-p a1))      (rr e #x39 a0 a1 cls))
      ((and (con-bits-p a0) (reg-p a1)) (enc-alu-imm e 7 (con-rawbits a0) a1 cls))
      ((and (reg-p a0) (con-bits-p a1)) (enc-alu-imm e 7 (con-rawbits a1) a0 cls))
      ((and (abscon-p a0) (reg-p a1)) (enc-alu-imm e 7 a0 a1 cls))
      ((and (reg-p a0) (abscon-p a1)) (enc-alu-imm e 7 a1 a0 cls))
      ((and (reg-p a0) (mem-operand-p a1)) (enc-rm-mem e (rhw a0) a1 (wbit cls) '(#x39)))
      ((and (mem-operand-p a0) (reg-p a1)) (enc-rm-mem e (rhw a1) a0 (wbit cls) '(#x3b)))
      ;; cmp $imm, mem (83 /7 ib, 81 /7 id): a spilled operand compared with
      ;; a constant (qbcl P3: char= against #\Nul with 16 arguments)
      ((and (con-bits-p a0) (mem-operand-p a1))
       (let ((imm (con-rawbits a0)))
         (if (<= -128 imm 127)
             (progn (enc-rm-mem e 7 a1 (wbit cls) '(#x83) :tail 1) (e8 e (logand imm #xff)))
             (progn (enc-rm-mem e 7 a1 (wbit cls) '(#x81) :tail 4) (e32 e imm)))))
      ((and (abscon-p a0) (mem-operand-p a1))              ; cmp $s, mem: 81 /7 + field
       (enc-rm-mem e 7 a1 (wbit cls) '(#x81) :tail 4) (enc-abs32 e a0))
      (t (error "enc: TODO cmp ~s ~s" a0 a1)))))

;;; condition-suffix -> setcc/jcc opcode low nibble.
(defparameter *cc-nibble*
  '(("o" . 0) ("no" . 1) ("b" . 2) ("c" . 2) ("ae" . 3) ("nb" . 3)
    ("e" . 4) ("z" . 4) ("ne" . 5) ("nz" . 5) ("be" . 6) ("a" . 7)
    ("s" . 8) ("ns" . 9) ("p" . #xA) ("np" . #xB)
    ("l" . #xC) ("ge" . #xD) ("le" . #xE) ("g" . #xF)))
(defun cc-nibble (suf)
  (or (cdr (assoc suf *cc-nibble* :test #'string=))
      (error "enc: unknown cc suffix ~s" suf)))

;;; flag op: setcc %B= ; movzb%k %B=, %=  (emit.c flag-op path).  The byte target
;;; needs a forced REX to reach spl/bpl/sil/dil (else the field names ah/ch/dh/bh).
(defun enc-flag (e i)
  (let* ((c   (gethash (ins-op i) *flag-op-code*))
         (nib (cc-nibble (aref (aref *cc-suffix* c) 0)))
         (dr  (rhw (ins-to i))))
    (if (<= 4 dr 7) (e8 e #x40) (maybe-rex e 0 0 0 (ash dr -3)))    ; setcc %B= (0F 90+cc /0)
    (e8 e #x0F) (e8 e (+ #x90 nib)) (e8 e (modrm 3 0 dr))
    (let ((w (wbit (ins-cls i))))                                   ; movzb%k %B=, %=
      (if (and (zerop w) (<= 4 dr 7)) (e8 e #x40)
          (maybe-rex e w (ash dr -3) 0 (ash dr -3))))
    (e8 e #x0F) (e8 e #xB6) (e8 e (modrm 3 dr dr))))

;;; movslq %arg0, %to   (REX.W 63 /r, reg=to, rm=arg0).
(defun enc-movslq (e i)
  (let ((dr (rhw (ins-to i))) (sr (rhw (ins-arg0 i))))
    (maybe-rex e 1 (ash dr -3) 0 (ash sr -3))
    (e8 e #x63) (e8 e (modrm 3 dr sr))))

;;; ---- integer division: sign-extend + (i)div (rax:rdx implicit) -----------
(defun enc-sign (e i)                        ; cltd (99) / cqto (REX.W 99)
  (when (kwide (ins-cls i)) (e8 e #x48)) (e8 e #x99))

(defun enc-xdiv (e i digit)                  ; div%k /6 or idiv%k /7 over arg0
  (let ((a0 (ins-arg0 i)) (w (wbit (ins-cls i))))
    (if (mem-operand-p a0)
        (enc-rm-mem e digit a0 w '(#xf7))
        (progn (maybe-rex e w 0 0 (ash (rhw a0) -3))
               (e8 e #xf7) (e8 e (modrm 3 digit (rhw a0)))))))

;;; ---- loads / stores / addr (omap mov* + lea over a memory operand) --------
(defun enc-load (e i)
  "Load a memory operand into a register (mirrors omap load*)."
  (let ((cls (ins-cls i)) (dst (rhw (ins-to i))) (src (ins-arg0 i)))
    (ecase (ins-op i)
      (:load   (cond ((fcls-p cls)                                    ; movss/movsd
                      (enc-rm-mem e dst src 0 (list #x0f #x10) :prefix (fpfx cls)))
                     ((eq cls :v)                                     ; movupd (qbcl #41)
                      (enc-rm-mem e dst src 0 (list #x0f #x10) :prefix #x66))
                     ;; an integer class into an xmm register: sysv.c selret's
                     ;; loadl of a returned structure's SSE eightbyte
                     ((and (eq cls :l) (xmm-ref-p (ins-to i)))        ; movq m64, %xmm
                      (enc-rm-mem e dst src 0 '(#x0f #x7e) :prefix #xf3))
                     (t (enc-rm-mem e dst src (wbit cls) '(#x8b)))))   ; mov%k
      (:loaduw (enc-rm-mem e dst src 0 '(#x8b)))                       ; movl (zero-ext)
      (:loadsw (if (kwide cls) (enc-rm-mem e dst src 1 '(#x63))        ; movslq
                   (enc-rm-mem e dst src 0 '(#x8b))))                  ; movl
      (:loadsh (enc-rm-mem e dst src (wbit cls) '(#x0f #xbf)))         ; movsw%k
      (:loaduh (enc-rm-mem e dst src (wbit cls) '(#x0f #xb7)))         ; movzw%k
      (:loadsb (enc-rm-mem e dst src (wbit cls) '(#x0f #xbe)))         ; movsb%k
      (:loadub (enc-rm-mem e dst src (wbit cls) '(#x0f #xb6))))))      ; movzb%k

(defun enc-store-imm (e op imm mem)
  "Store an immediate into a memory operand: movb/w/l/q $imm, mem (C6/C7 /0).
IMM is an integer, or an `abs` con for movl/movq (a 4-byte field, enc-abs32)."
  (when (abscon-p imm)
    (ecase op
      (:storew (enc-rm-mem e 0 mem 0 '(#xc7) :tail 4) (enc-abs32 e imm))
      (:storel (enc-rm-mem e 0 mem 1 '(#xc7) :tail 4) (enc-abs32 e imm)))
    (return-from enc-store-imm))
  (ecase op
    (:storeb (enc-rm-mem e 0 mem 0 '(#xc6) :tail 1) (e8 e (logand imm #xff)))
    (:storeh (enc-rm-mem e 0 mem 0 '(#xc7) :prefix #x66 :tail 2) (e16 e imm))
    (:storew (enc-rm-mem e 0 mem 0 '(#xc7) :tail 4) (e32 e imm))
    (:storel                                                      ; imm32 sign-ext to 64
     ;; never truncate silently (qbcl #31): isel/emit must have taken a wider
     ;; constant through a register or two movl
     (unless (<= (- (expt 2 31)) (norm-i64 imm) (1- (expt 2 31)))
       (error "enc: storel of ~x does not fit imm32" imm))
     (enc-rm-mem e 0 mem 1 '(#xc7) :tail 4) (e32 e imm))))

(defun xmm-ref-p (r) (and (reg-p r) (>= (reg-id r) +xmm0+)))

(defun enc-store (e i)
  "Store a register (or immediate) into a memory operand (mirrors omap store*).
   An xmm source stored as a raw int word uses the SSE movq/movd store."
  (let ((a0 (ins-arg0 i)) (mem (ins-arg1 i)) (op (ins-op i)))
    (cond
      ((con-bits-p a0) (enc-store-imm e op (con-rawbits a0) mem))
      ((abscon-p a0) (enc-store-imm e op a0 mem))     ; storel/storew only (isel)
      ((and (xmm-ref-p a0) (member op '(:storel :storew)))
       (if (eq op :storel)
           (enc-rm-mem e (rhw a0) mem 0 '(#x0f #xd6) :prefix #x66)        ; movq %xmm, m64
           (enc-rm-mem e (rhw a0) mem 0 '(#x0f #x7e) :prefix #x66)))      ; movd %xmm, m32
      (t (let ((val (rhw a0)))
           (ecase op
             (:storel (enc-rm-mem e val mem 1 '(#x89)))                    ; movq
             (:storew (enc-rm-mem e val mem 0 '(#x89)))                    ; movl
             (:storeh (enc-rm-mem e val mem 0 '(#x89) :prefix #x66))       ; movw
             (:storeb (enc-rm-mem e val mem 0 '(#x88) :rex8 t))            ; movb
             (:stores (enc-rm-mem e val mem 0 '(#x0f #x11) :prefix #xf3))  ; movss
             (:stored (enc-rm-mem e val mem 0 '(#x0f #x11) :prefix #xf2))  ; movsd
             ;; not upstream (qbcl #41): class v, as SBCL's complex-double
             ;; stack slots (unaligned)
             (:storev (enc-rm-mem e val mem 0 '(#x0f #x11) :prefix #x66))))))))  ; movupd

;;; cmov (be-emit-xsel): cmov%cc %src, %dst = 0F 40+cc /r (reg=dst, rm=src),
;;; the src being a register or a folded memory operand.
(defun enc-xsel (e i)
  (let* ((c (position (ins-op i) *xsel-ops*)) (cls (ins-cls i)) (to (ins-to i)))
    (flet ((cmov (suf src)
             (let ((nib (cc-nibble suf)))
               (if (mem-operand-p src)
                   (enc-rm-mem e (rhw to) src (wbit cls) (list #x0f (+ #x40 nib)))
                   (rr2 e #x0f (+ #x40 nib) to src cls)))))
      (if (ref= to (ins-arg1 i))
          (cmov (aref (aref *cc-suffix* c) 0) (ins-arg0 i))
          (progn (unless (ref= to (ins-arg0 i)) (enc-copy e to (ins-arg0 i) cls))
                 (cmov (aref (aref *cc-suffix* c) 1) (ins-arg1 i)))))))

;;; test (omap "test%k %0, %1"): 85 /r; an immediate -> A9 id (rAX) or F7 /0 id.
(defun enc-test-imm (e imm dst cls)
  "IMM is an integer or an `abs` con (enc-abs32); the field is always 4 bytes."
  (let ((w (wbit cls)) (dr (rhw dst)))
    (maybe-rex e w 0 0 (ash dr -3))
    (cond ((zerop dr) (e8 e #xa9) (enc-abs32 e imm))                    ; test %rAX, imm32
          (t (e8 e #xf7) (e8 e (modrm 3 0 dr)) (enc-abs32 e imm)))))    ; test /0
(defun enc-test-byte (e imm dst)
  "test imm8, DST (A8 ib, F6 /0 ib), DST a register or memory."
  (if (reg-p dst)
      (let ((dr (rhw dst)))
        (cond ((zerop dr) (e8 e #xa8))
              (t (if (<= 4 dr 7) (e8 e #x40) (maybe-rex e 0 0 0 (ash dr -3))) ; spl/bpl/sil/dil
                 (e8 e #xf6) (e8 e (modrm 3 0 dr)))))
      (enc-rm-mem e 0 dst 0 '(#xf6) :tail 1))
  (e8 e imm))
(defun enc-test (e i)
  (let ((a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (cls (test-imm-class i)))
    (when (eq cls :b)
      (when (con-p a1) (rotatef a0 a1))
      (return-from enc-test (enc-test-byte e (con-rawbits a0) a1)))
    (cond
      ((and (reg-p a0) (reg-p a1))         (rr e #x85 a0 a1 cls))
      ((and (con-bits-p a1) (reg-p a0))    (enc-test-imm e (con-rawbits a1) a0 cls))
      ((and (con-bits-p a0) (reg-p a1))    (enc-test-imm e (con-rawbits a0) a1 cls))
      ((and (abscon-p a1) (reg-p a0))      (enc-test-imm e a1 a0 cls))
      ((and (abscon-p a0) (reg-p a1))      (enc-test-imm e a0 a1 cls))
      ((and (reg-p a0) (mem-operand-p a1)) (enc-rm-mem e (rhw a0) a1 (wbit cls) '(#x85)))
      ((and (mem-operand-p a0) (reg-p a1)) (enc-rm-mem e (rhw a1) a0 (wbit cls) '(#x85)))
      ;; test imm32, mem (F7 /0 id): an and tested against 0 whose operand
      ;; was spilled (amd64-isel AND-TESTED-AGAINST-ZERO, qbcl #41)
      ((and (con-bits-p a0) (mem-operand-p a1))
       (enc-rm-mem e 0 a1 (wbit cls) '(#xf7) :tail 4) (enc-abs32 e (con-rawbits a0)))
      ((and (con-bits-p a1) (mem-operand-p a0))
       (enc-rm-mem e 0 a0 (wbit cls) '(#xf7) :tail 4) (enc-abs32 e (con-rawbits a1)))
      (t (error "enc: TODO test ~s ~s" a0 a1)))))

;;; swap (be-emit-swap): xchg%k %0, %1 (87 /r) for ints; xmm15 bounce for floats.
(defun enc-swap (e i)
  (let ((cls (ins-cls i)))
    (if (or (fcls-p cls) (eq cls :v))     ; :v: enc-vcopy (qbcl #41)
        (let ((x15 (rg (+ +xmm0+ 15))))
          (enc-fcopy e x15 (ins-arg0 i) cls)
          (enc-fcopy e (ins-arg0 i) (ins-arg1 i) cls)
          (enc-fcopy e (ins-arg1 i) x15 cls))
        (let ((a (ins-arg0 i)) (b (ins-arg1 i)))
          ;; `as` takes the one-byte form 90+r when either side is the
          ;; accumulator -- except xchg %eax,%eax, whose 90 would be a nop.
          (if (and (reg-p a) (reg-p b) (or (= (rhw a) 0) (= (rhw b) 0))
                   (not (and (= (rhw a) 0) (= (rhw b) 0))))
              (let ((other (if (= (rhw a) 0) (rhw b) (rhw a))))
                (maybe-rex e (wbit cls) 0 0 (ash other -3))
                (e8 e (logior #x90 (logand other 7))))
              (rr e #x87 a b cls))))))

;;; byte/half extends (movsx/movzx reg or mem source); BYTE forces REX to reach a
;;; low-byte source (sil/dil/spl/bpl).  Same opcodes as the byte/half loads.
(defun enc-ext2 (e i op0 op1 &key byte)
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (cls (ins-cls i)))
    (if (mem-operand-p a0)
        (enc-rm-mem e (rhw to) a0 (wbit cls) (list op0 op1))
        (let ((rn (rhw to)) (mn (rhw a0)) (w (wbit cls)))
          (if (and byte (<= 4 mn 7) (zerop (logior w (ash rn -3) (ash mn -3))))
              (e8 e #x40) (maybe-rex e w (ash rn -3) 0 (ash mn -3)))
          (e8 e op0) (e8 e op1) (e8 e (modrm 3 rn mn))))))

;;; salloc (dynamic stack alloc): subq %arg0, %rsp; movq %rsp, %to.
(defun enc-salloc (e i)
  (let ((a0 (ins-arg0 i)))
    (if (con-bits-p a0)
        (alu-imm-hw e 5 (con-rawbits a0) (hwid +rsp+) 1)     ; subq $imm, %rsp
        (rr e #x29 a0 (rg +rsp+) :l)))                     ; subq %arg0, %rsp
  (when (ins-to i) (enc-copy e (ins-to i) (rg +rsp+) :l)))

;;; ---- instruction dispatch (mirrors be-emitins) ---------------------------
(defun enc-ins (e i)
  (let ((op (ins-op i)))
    ;; qbcl #11 S3: a debug point as the instruction starts
    (when (and (ins-ctx i) (not (eq op :call))) (enc-note-dbg e i :before))
    (cond
      ;; keepalive: gcroots.lisp; hold: backend.lisp (qbcl #11)
      ((member op '(:nop :keepalive :hold)))
      ((eq op :holdready) (enc-note-arg-homes e))   ; qbcl #11 (backend.lisp)
      ((target-op op)                   ; target-ops.lisp
       (when (ins-saves i) (enc-saves e i)) ; qbcl #41 decision 280 (amd64-ops.lisp)
       (funcall (target-op-encode (target-op op)) e i)
       (when (target-op-saves-live (target-op op)) (enc-restores e i)))
      ((eq op :call) (enc-call e i))
      ((and (fcls-p (ins-cls i)) (member op '(:add :sub :mul :div)))
       (enc-fbin e i (ecase op (:add #x58) (:sub #x5c) (:mul #x59) (:div #x5e))
                 (member op '(:add :mul))))
      ((member op '(:swtof :sltof :stosi :dtosi :exts :truncd)) (enc-fconv e i))
      ((eq op :cast) (enc-cast e i))
      ((eq op :copy) (if (or (fcls-p (ins-cls i)) (eq (ins-cls i) :v))   ; :v: enc-vcopy
                         (enc-fcopy e (ins-to i) (ins-arg0 i) (ins-cls i))
                         (enc-copy e (ins-to i) (ins-arg0 i) (ins-cls i))))
      ((eq op :sub) (enc-sub e i))
      ((member op '(:add :or :and :xor)) (enc-alu e i))
      ((eq op :shl) (enc-shift e i 4))
      ((eq op :shr) (enc-shift e i 5))
      ((eq op :sar) (enc-shift e i 7))
      ((eq op :mul) (enc-mul e i))
      ((and (eq op :neg) (fcls-p (ins-cls i)))                   ; xorps / xorpd mask, %to
       (enc-fcopy e (ins-to i) (ins-arg0 i) (ins-cls i))
       (sse-op e (if (eq (ins-cls i) :s) nil #x66) #x57 (ins-to i)
               (make-mem :offset (make-con :kind :addr :symtype nil :off 0
                                           :symname (format nil "\"~afp~d\"" (tg-asloc)
                                                            (neg-mask (ins-cls i))))
                         :base nil :index nil :scale 0)))
      ((eq op :neg) (enc-unary-digit e i #xF7 3))
      ((eq op :xcmp) (enc-cmp e i))
      ((eq op :xscmp) (enc-cmp e i t))
      ((eq op :extsw) (enc-movslq e i))
      ((eq op :extuw) (rr e #x89 (ins-arg0 i) (ins-to i) :w))    ; movl zero-extends
      ((eq op :extsb) (enc-ext2 e i #x0f #xbe :byte t))          ; movsb%k
      ((eq op :extub) (enc-ext2 e i #x0f #xb6 :byte t))          ; movzb%k
      ((eq op :extsh) (enc-ext2 e i #x0f #xbf))                  ; movsw%k
      ((eq op :extuh) (enc-ext2 e i #x0f #xb7))                  ; movzw%k
      ((member op '(:load :loaduw :loadsw :loadsh :loaduh :loadsb :loadub)) (enc-load e i))
      ((member op '(:storel :storew :storeh :storeb :stores :stored :storev)) (enc-store e i))   ; :storev: qbcl #41
      ((and (eq op :addr) (thr-addr-con i)) (enc-thr-addr e (ins-to i) (ins-arg0 i)))
      ((eq op :addr) (enc-rm-mem e (rhw (ins-to i)) (ins-arg0 i) (wbit (ins-cls i)) '(#x8d)))
      ((eq op :sign) (enc-sign e i))
      ((eq op :xdiv) (enc-xdiv e i 6))
      ((eq op :xidiv) (enc-xdiv e i 7))
      ((eq op :xumul) (enc-xdiv e i 4))                          ; mul%k  F7 /4
      ((eq op :xsmul) (enc-xdiv e i 5))                          ; imul%k F7 /5
      ((eq op :xtest) (enc-test e i))
      ((eq op :swap) (enc-swap e i))
      ((eq op :salloc) (enc-salloc e i))
      ((find op *xsel-ops*) (enc-xsel e i))
      ((gethash op *flag-op-code*) (enc-flag e i))
      (t (error "enc: TODO op ~s (cls ~s)" op (ins-cls i))))))

;;; *mv-receive-text* (amd64-emit.lisp) as `as` encodes it: fixed registers
;;; and short jumps, so the bytes never vary.
(defparameter *mv-receive-bytes*
  (coerce '(#x72 #x0b  #x48 #x89 #xe3  #x57  #xb9 #x02 #x00 #x00 #x00  #xeb #x19
            #x83 #xf9 #x06  #x7f #x08  #x89 #xc8  #xc1 #xe0 #x02  #x48 #x29 #xc4
            #x48 #x89 #x7b #xf8  #x48 #x89 #x73 #xf0  #x48 #x89 #x53 #xe8)
          '(vector (unsigned-byte 8))))

;;; ---- calls (be-emit-call) ------------------------------------------------
;;; callq sym -> E8 rel32 (field 0) + a PLT32 fixup; solder patches it, resolving
;;; internal symbols directly and externs through a stub.  Reg call = FF /2.
;; not upstream (qbcl #37 D9 (b)): a function of (e symbol-name) that writes
;; the call to that symbol itself and returns true, or returns NIL to leave
;; it to the plain `call rel32` below.  qbcl's amd64_sbcl uses it for C
;; calls through SBCL's alien linkage table (stock's `mov ebx, fixup;
;; add rbx, [table]; call rbx`): every register is caller-save on that
;; target, so RBX is free at the call.
(defvar *call-symbol-encoder* nil)

;; not upstream (qbcl #41): the same for a call through a register that is not
;; a Lisp call, a function of (e register).  qbcl's amd64_sbcl calls a C
;; function pointer as SBCL does, through RBX.
(defvar *call-register-encoder* nil)

(defun enc-call (e i)
  (when (nlx-entry-call-p i) (return-from enc-call))   ; emits nothing (be-emit-call)
  (when (asmcall-p i)                    ; call *disp32(%r12) [; setcc %al; movzbl %al,%eax]
    (let ((cc (asmcall-cc (call-ref-val (ins-arg1 i)))))
      (when (ins-ctx i) (enc-note-fixup e (here e) nil :call-site (ins-ctx i)))
      (e8 e #x41) (e8 e #xff) (e8 e (modrm 2 2 4)) (e8 e #x24)
      (enc-abs32 e (ins-arg0 i))        ; an integer, or `abs $name` (qbcl fasl step 3)
      ;; not upstream (qbcl #11 S3): a marked routine call reports its return
      ;; address and debug point, as a marked Lisp call does (below)
      (when (ins-ctx i)
        (enc-note-fixup e (here e) nil :call-return (ins-ctx i))
        (enc-note-dbg e i :after))
      (when cc
        (e8 e #x0f) (e8 e (+ #x90 cc)) (e8 e #xc0)
        (e8 e #x0f) (e8 e #xb6) (e8 e #xc0)))
    (return-from enc-call))
  (let ((a0 (ins-arg0 i)))
    ;; a Lisp call hands the callee its frame only now (be-emit-call)
    (when (lisp-call-ins-p i)
      (rr-hw e #x89 (hwid +lisp-newfp-reg+) (hwid +rbp+) 1))      ; movq %r11, %rbp
    ;; a marked Lisp call reports its call instruction too, where SBCL's
    ;; stepper stops (2.7.0): rbp is the callee's already
    (when (ins-ctx i) (enc-note-fixup e (here e) nil :call-site (ins-ctx i)))
    (cond
      ((and (con-p a0) *call-symbol-encoder* (con-symname a0)
            (funcall *call-symbol-encoder* e (con-symname a0))))
      ((con-p a0)
       (e8 e #xe8)
       (let ((pos (here e)))
         (e32 e 0)
         (push (list :offset pos :symbol (con-symname a0) :kind :plt32 :addend -4)
               (enc-fixups e))))
      ((and (reg-p a0) *call-register-encoder* (not (lisp-call-ins-p i))
            (lisp-target-p)
            (funcall *call-register-encoder* e a0)))
      ((reg-p a0)
       (maybe-rex e 0 0 0 (ash (rhw a0) -3))
       (e8 e #xff) (e8 e (modrm 3 2 (rhw a0))))
      (t (error "enc: invalid call argument ~s" a0)))
    ;; not upstream (qbcl #11 S2): a marked Lisp call reports its return
    ;; address -- right after the call instruction, before the receive
    ;; sequence or the cmov -- as a :call-return pseudo-fixup whose addend is
    ;; its context mark (parse.lisp call-ctx).  It writes no byte.
    (when (ins-ctx i)
      (enc-note-fixup e (here e) nil :call-return (ins-ctx i))
      (enc-note-dbg e i :after))          ; qbcl #11 S3 (dbglive.lisp)
    ;; the receive sequence after an unknown-values call (be-emit-call)
    (when (and (call-ref-p (ins-arg1 i)) (lisp-mask-mvrecv-p (call-ref-val (ins-arg1 i))))
      (loop for byte across *mv-receive-bytes* do (e8 e byte))
      (return-from enc-call))
    ;; cmovcq %rbx, %rsp after a Lisp call (be-emit-call): REX.W 0F 42 /r
    (when (and (lisp-call-ins-p i) (not (lisp-mask-unboxed-p (call-ref-val (ins-arg1 i)))))
      (let ((reg (hwid +rsp+)) (rm (hwid +rbx+)))
        (maybe-rex e 1 (ash reg -3) 0 (ash rm -3))
        (e8 e #x0f) (e8 e #x42) (e8 e (modrm 3 (logand reg 7) (logand rm 7)))))))

;;; ---- register-number-level prims for frame code --------------------------
(defun hwid (id) (aref *reg-hw* id))

(defun rr-hw (e opcode reg rm w)
  (maybe-rex e w (ash reg -3) 0 (ash rm -3))
  (e8 e opcode) (e8 e (modrm 3 reg rm)))

(defun alu-imm-hw (e digit imm dr w)
  (maybe-rex e w 0 0 (ash dr -3))
  (cond ((<= -128 imm 127) (e8 e #x83) (e8 e (modrm 3 digit dr)) (e8 e (logand imm #xff)))
        (t (e8 e #x81) (e8 e (modrm 3 digit dr)) (e32 e imm))))

(defun enc-push (e hw) (when (>= hw 8) (e8 e #x41)) (e8 e (logior #x50 (logand hw 7))))
(defun enc-pop  (e hw) (when (>= hw 8) (e8 e #x41)) (e8 e (logior #x58 (logand hw 7))))

(defun rbp-mem (off) (make-mem :base (rg +rbp+) :offset (make-con :kind :bits :value off)))

(defun enc-from-glob (e to glob)
  "movq %glob, %to (be-emitins `movq %r13, %=`)."
  (unless (reg-p to) (error "enc: thread/nil into ~s" to))
  (rr-hw e #x89 (hwid glob) (rhw to) 1))

(defun enc-to-glob (e src glob)
  "movq src, %glob (be-emitins `movq %L0, %r13`).  A constant is encoded the
way `as` encodes `movq $imm, %reg` -- C7 /0 imm32, or movabs past 32 bits --
not through enc-copy, which would pick the shorter movl."
  (cond
    ((reg-p src) (rr-hw e #x89 (rhw src) (hwid glob) 1))
    ((abscon-p src)                     ; movq $s, %glob: C7 /0 + a 4-byte field
     (let ((hw (hwid glob)))
       (maybe-rex e 1 0 0 (ash hw -3)) (e8 e #xc7) (e8 e (modrm 3 0 hw)) (enc-abs32 e src)))
    ((con-bits-p src)
     (let ((v (con-rawbits src)) (hw (hwid glob)))
       (if (<= (- (ash 1 31)) (norm-i64 v) (1- (ash 1 31)))
           (progn (maybe-rex e 1 0 0 (ash hw -3)) (e8 e #xc7) (e8 e (modrm 3 0 hw))
                  (e32 e (logand v #xffffffff)))
           (progn (maybe-rex e 1 0 0 (ash hw -3)) (e8 e (logior #xb8 (logand hw 7)))
                  (dotimes (k 8) (e8 e (ldb (byte 8 (* 8 k)) v)))))))
    (t (error "enc: setthread/setnil from ~s" src))))

;;; ---- p2align NOP fill -----------------------------------------------------
;;; gas's amd64 code-alignment NOP table (verified byte-exact via `.nops N` and
;;; against a real loop's `.p2align 4`): greedy single NOP up to 11 bytes, then
;;; chain 11-byte fills + the remainder.
(defparameter *nop-patt*
  #(#()
    #(#x90)
    #(#x66 #x90)
    #(#x0F #x1F #x00)
    #(#x0F #x1F #x40 #x00)
    #(#x0F #x1F #x44 #x00 #x00)
    #(#x66 #x0F #x1F #x44 #x00 #x00)
    #(#x0F #x1F #x80 #x00 #x00 #x00 #x00)
    #(#x0F #x1F #x84 #x00 #x00 #x00 #x00 #x00)
    #(#x66 #x0F #x1F #x84 #x00 #x00 #x00 #x00 #x00)
    #(#x66 #x2E #x0F #x1F #x84 #x00 #x00 #x00 #x00 #x00)
    #(#x66 #x66 #x2E #x0F #x1F #x84 #x00 #x00 #x00 #x00 #x00)))

(defun emit-nop-fill (e n)
  (loop while (> n 0) for k = (min n 11)
        do (loop for b across (aref *nop-patt* k) do (e8 e b)) (decf n k)))

;;; ---- span-dependent items (jumps + aligns) relaxed to a fixpoint ----------
;;; A function body is a list of ITEMs in layout order; jumps start optimistic
;;; (short, 2 B) and grow to near only when the displacement overflows int8, so
;;; the result matches `as`'s jump relaxation byte-for-byte.
(defstruct (item (:conc-name it-))
  kind                 ; :bytes :label :align :jmp :jcc :lea :gap
  bytes fix            ; :bytes -> octet vector + local fixup plists
  id                   ; :label -> block id
  target nib           ; :jmp/:jcc/:lea -> target block id (+ jcc opcode low nibble,
                       ;   or :lea's destination register number)
                       ; :gap -> its size, fixed (not upstream, qbcl #11 S5)
  (size 0) (off 0))

(defun chunk-item (es thunk)
  "Encode THUNK into a fresh enc (carrying ES for slot resolution); wrap its bytes
   + chunk-local fixups as a :bytes item."
  (let ((e (make-enc :es es)))
    (funcall thunk e)
    (make-item :kind :bytes :bytes (copy-seq (enc-buf e))
               :fix (nreverse (enc-fixups e)))))

;;; epilogue (mirrors be-emit-epilogue): pop callee-saves, leave/add, ret.
(defun enc-epilogue (e es &optional retref)
  (let ((fn (es-fn es)))
    ;; Lisp convention (be-emit-epilogue): no callee-saves; CF from the mask
    (when (and (lisp-fn-p fn) retref (keywordp (call-ref-con retref)))
      ;; qbcl #41 decision 295: an inline terminator (amd64-sbcl.lisp)
      (loop for byte across (fifth (inline-terminator-of (call-ref-con retref))) do (e8 e byte))
      (return-from enc-epilogue))
    (when (and (lisp-fn-p fn) retref (lisp-mask-asmjmp-p (call-ref-val retref)))
      (e8 e #x41) (e8 e #xff) (e8 e (modrm 2 4 4)) (e8 e #x24)    ; jmpq *disp32(%r12)
      (enc-abs32 e (or (call-ref-con retref) (asmjmp-disp (call-ref-val retref))))
      (return-from enc-epilogue))
    (when (and (lisp-fn-p fn) retref (lisp-mask-tail-p (call-ref-val retref)))
      (enc-rm-mem e 6 (rbp-mem 8) 0 '(#xff))                     ; pushq 8(%rbp)
      (when (call-ref-ctx retref) (enc-note-fixup e (here e) nil :call-site (call-ref-ctx retref)))
      (maybe-rex e 0 0 0 1) (e8 e #xff) (e8 e (modrm 3 4 (logand (hwid +r11+) 7))) ; jmpq *%r11
      (return-from enc-epilogue))
    (when (lisp-fn-p fn)
      (ecase (if retref (lisp-mask-cf (call-ref-val retref)) 0)
        (0 (e8 e #xc9) (e8 e #xf8))                               ; leave; clc
        (3 (e8 e #xc9))                                           ; leave (qbcl #41, unboxed)
        (1 (enc-rm-mem e (hwid +rbx+) (rbp-mem 16) 1 '(#x8d))      ; leaq 16(%rbp), %rbx
           (e8 e #xc9) (e8 e #xf9))                               ; leave; stc
        (2 (enc-rm-mem e (hwid +rbx+) (rbp-mem 16) 1 '(#x8d))      ; leaq 16(%rbp), %rbx
           (enc-rm-mem e (hwid +r11+) (make-mem :base (rg +rcx+)
                                                :offset (make-con :kind :bits :value -2))
                       1 '(#x8d))                                 ; leaq -2(%rcx), %r11
           (maybe-rex e 1 0 0 1) (e8 e #xf7) (e8 e (modrm 3 3 (logand (hwid +r11+) 7))) ; negq %r11
           (e8 e #xc9)))                                          ; leave
      (e8 e #xc3)                                                 ; ret
      (return-from enc-epilogue))
    (when (fn-dynalloc fn)                        ; rsp moved by salloc: restore it first
      (rr-hw e #x89 (hwid +rbp+) (hwid +rsp+) 1)  ; movq %rbp, %rsp
      (alu-imm-hw e 5 (+ (es-fsz es) (* (es-nclob es) 8)) (hwid +rsp+) 1))  ; subq $..,%rsp
    (loop with rclob = (tg-rclob)         ; the target's set (amd64_sbcl differs)
          for k from (1- (length rclob)) downto 0
          for rc = (aref rclob k)
          when (logbitp rc (fn-reg fn))
            do (enc-pop e (hwid rc)))
    (loop for x in (es-xsave es) for j from 0                  ; movups o(%rbp), %xmmN
          do (enc-rm-mem e (- x +xmm0+) (rbp-mem (be-xsave-offset es j)) 0 '(#x0f #x10)))
    (cond ((= (es-fp es) +rbp+) (e8 e #xc9))                       ; leave
          ((> (es-fsz es) 0) (alu-imm-hw e 0 (es-fsz es) (hwid +rsp+) 1)))  ; addq $fsz,%rsp
    (e8 e #xc3)))                                                  ; ret

;;; plan a block's terminator -> (values list-of-items next-lbl?), mirroring
;;; be-emit-jmp exactly (successor rotate, cc-suffix selection, fallthrough).
(defun plan-term (b es)
  (case (blk-jmp-type b)
    (:hlt  (values (list (make-item :kind :bytes :bytes #(#x0f #x0b))) t))
    (:ret0 (values (list (chunk-item es (lambda (e) (enc-epilogue e es (blk-jmp-arg b))))) t))
    ((:jmp :nlx :argcheck)              ; :nlx, :argcheck: s2 is reached otherwise
     (if (eq (blk-s1 b) (blk-fallthrough b))
         (values nil nil)
         (values (list (make-item :kind :jmp :target (blk-id (blk-s1 b)))) t)))
    (t (let ((c (gethash (blk-jmp-type b) *jf-jump-code*)) s1 s2 n)
         (let ((d (target-jump (blk-jmp-type b)))) ; declared (target-ops.lisp)
           (when d
             (return-from plan-term
               (values (list (make-item :kind :bytes :bytes (target-jump-bytes d))) t))))
         (unless c (error "enc: unhandled jump ~s" (blk-jmp-type b)))
         (cond ((eq (blk-fallthrough b) (blk-s2 b))
                (setf s1 (blk-s2 b) s2 (blk-s1 b) n 0))    ; rotatef: fallthrough is s2
               ;; not upstream (qbcl #41, worklog 283): neither falls through
               ;; and s1 is a loop's back edge (s2 is not): the jcc takes it,
               ;; so an iteration runs one branch and the jmp is the exit's
               ((and (lisp-target-p)
                     (not (eq (blk-fallthrough b) (blk-s1 b)))
                     (<= (blk-id (blk-s1 b)) (blk-id b))
                     (> (blk-id (blk-s2 b)) (blk-id b)))
                (setf s1 (blk-s2 b) s2 (blk-s1 b) n 0))
               (t (setf s1 (blk-s1 b) s2 (blk-s2 b) n 1)))
         (let* ((nib (cc-nibble (aref (aref *cc-suffix* c) n)))
                (jcc (make-item :kind :jcc :nib nib :target (blk-id s2))))
           (if (eq s1 (blk-fallthrough b))
               (values (list jcc) nil)
               (values (list jcc (make-item :kind :jmp :target (blk-id s1))) t)))))))

(defun relax-items (items)
  "Assign each item a size+offset to a fixpoint; return a blk-id -> offset table.
Not upstream (qbcl #41, worklog 283): the order of gas's relax_segment, so the
jumps come out as `as` makes them: one walk per pass, a jump's distance taken
from the label's place this pass when the walk has passed it (backward), and
from its place last pass plus this pass's growth so far when not (forward);
jumps only grow.  (Taking every distance from one table after the walk made a
backward jmp long that `as` leaves short once alignment padding moved.)"
  (dolist (it items)
    (setf (it-size it) (ecase (it-kind it)
                         (:bytes (length (it-bytes it)))
                         (:gap (it-target it))
                         ((:label :align) 0)
                         (:lea 7)                     ; REX.W 8D modrm disp32
                         ((:jmp :jcc) 2))))          ; optimistic short
  (let ((old (make-hash-table)) (labels (make-hash-table)) (pos 0)
        (region (make-hash-table)) (r 0))
    ;; pass 0: the offsets with every jump short and the padding they give;
    ;; REGION numbers the stretches between alignments (gas's frag->region)
    (dolist (it items)
      (when (eq (it-kind it) :align)
        (incf r)
        (setf (it-size it) (logand (- pos) 15)))
      (setf (it-off it) pos)
      (when (eq (it-kind it) :label) (setf (gethash (it-id it) old) pos (gethash (it-id it) region) r))
      (when (member (it-kind it) '(:jmp :jcc)) (setf (gethash it region) r))
      (incf pos (it-size it)))
    (dotimes (pass 100 (error "enc: jump relaxation did not converge"))
      (let ((pos 0) (changed nil) (seen (make-hash-table)) (frag 0))
        (clrhash labels)
        (dolist (it items)
          (let ((stretch (- pos (it-off it))) (old-off (it-off it)) (old-size (it-size it)))
            (setf (it-off it) pos)
            (case (it-kind it)
              (:align
               (let ((pad (logand (- pos) 15)))          ; bytes to next 16-boundary
                 (unless (= pad (it-size it)) (setf (it-size it) pad changed t))))
              (:label (setf (gethash (it-id it) labels) pos (gethash (it-id it) seen) t))
              ((:jmp :jcc)
               (let* ((tg (it-target it))
                      (target (cond ((gethash tg seen) (gethash tg labels))
                                    ;; gas relax_frag: a label not reached
                                    ;; yet moves by STRETCH unless an
                                    ;; alignment lies between (it may absorb it)
                                    ((or (zerop stretch) (< stretch 0)
                                         (= (gethash tg region) (gethash it region)))
                                     (+ (gethash tg old) stretch))
                                    ;; ... and a target the stretch has passed
                                    ;; is taken as the next frag's place
                                    ((< (gethash tg old) frag) (+ old-off old-size stretch))
                                    (t (gethash tg old))))
                      (disp (- target (+ pos (it-size it)))))
                 (when (and (= (it-size it) 2) (not (<= -128 disp 127)))
                   (setf (it-size it) (if (eq (it-kind it) :jmp) 5 6) changed t)))))
            (incf pos (it-size it))
            ;; a jump or an alignment ends a gas frag
            (when (member (it-kind it) '(:jmp :jcc :align)) (setf frag pos))))
        (rotatef old labels)
        (unless changed
          ;; sizes settled: OLD (this pass's labels) is the final table
          (return old))))))

(defun emit-items (fn items)
  "Relax ITEMS, then emit final bytes -> (values code symbols fixups)."
  (let ((labels (relax-items items)) (e (make-enc)))
    (dolist (it items)
      (ecase (it-kind it)
        (:label)
        (:align (emit-nop-fill e (it-size it)))
        ;; a gap before a layout segment (qbcl #11 S5): one-byte NOPs, the
        ;; client's to fill; reported where it starts
        (:gap (push (list :offset (here e) :symbol nil :kind :segment-gap :addend (it-size it))
                    (enc-fixups e))
              (dotimes (k (it-size it)) (e8 e #x90)))
        (:bytes (let ((base (here e)))
                  (loop for b across (it-bytes it) do (e8 e b))
                  (dolist (fx (it-fix it))
                    (push (list :offset (+ base (getf fx :offset)) :symbol (getf fx :symbol)
                                :kind (getf fx :kind) :addend (getf fx :addend))
                          (enc-fixups e)))))
        (:lea (let ((tgt (gethash (it-target it) labels)) (r (it-nib it)))
                ;; leaq L(%rip), %r: a block's address (blkaddr, qbcl #18)
                (e8 e (if (>= r 8) #x4c #x48)) (e8 e #x8d) (e8 e (modrm 0 (logand r 7) 5))
                (e32 e (- tgt (+ (here e) 4)))))
        (:jmp (let ((tgt (gethash (it-target it) labels)))
                (cond ((= (it-size it) 2) (e8 e #xeb) (e8 e (logand (- tgt (+ (here e) 1)) #xff)))
                      (t (e8 e #xe9) (e32 e (- tgt (+ (here e) 4)))))))
        (:jcc (let ((tgt (gethash (it-target it) labels)))
                (cond ((= (it-size it) 2)
                       (e8 e (+ #x70 (it-nib it))) (e8 e (logand (- tgt (+ (here e) 1)) #xff)))
                      (t (e8 e #x0f) (e8 e (+ #x80 (it-nib it))) (e32 e (- tgt (+ (here e) 4)))))))))
    (values (coerce (enc-buf e) '(simple-array (unsigned-byte 8) (*)))
            (list (cons (fn-name fn) 0))
            (nreverse (enc-fixups e)))))

;;; ---- function level (mirrors be-emit-fn / be-emit-epilogue) --------------
(defun enc-vararg-save (e)
  "amd64 SysV vararg register-save area at -176(%rbp): the six integer arg regs
   (movq) then xmm0..7 (movaps), so va_start can spill them."
  (flet ((rbpm (o) (make-mem :base (rg +rbp+) :offset (make-con :kind :bits :value o))))
    (let ((o -176))
      (dolist (rid (list +rdi+ +rsi+ +rdx+ +rcx+ +r8+ +r9+))
        (enc-rm-mem e (hwid rid) (rbpm o) 1 '(#x89))       ; movq %reg, o(%rbp)
        (incf o 8))
      (dotimes (n 8)
        (enc-rm-mem e n (rbpm o) 0 '(#x0f #x29))           ; movaps %xmmN, o(%rbp)
        (incf o 16)))))

(defun enc-prologue (e es &optional (part :all))
  "PART :all, or for a Lisp function with `argcheck` (qbcl #11) :head (up to
the check's compares; the jump to @bad is an item of enc-fn's) or :tail."
  (let ((fn (es-fn es)))
    (unless (lisp-fn-p fn)                                ; no endbr64 in a Lisp function
      (e8 e #xf3) (e8 e #x0f) (e8 e #x1e) (e8 e #xfa))    ; endbr64 (be-emit-fn)
    (when (lisp-fn-p fn)                                  ; Lisp frame (be-emit-fn)
      (unless (eq part :tail)
        (enc-rm-mem e 0 (rbp-mem 8) 0 '(#x8f))            ; popq 8(%rbp)
        ;; not upstream (qbcl #31, target2-study decision 7): where the Lisp
        ;; prologue has stored the return address in the frame -- right after
        ;; the popq, on every path (the `&more` prologue comes after it).  A
        ;; debugger that replaces the return address (SBCL's :fun-end
        ;; breakpoints) must start from here.  Reported as a :frame-ready
        ;; pseudo-fixup; it writes no byte.
        (enc-note-fixup e (here e) nil :frame-ready nil))
      ;; not upstream (qbcl #11): `argcheck`'s compares, before rsp moves
      ;; (amd64-sbcl.lisp); where they start is reported as :arg-check (a
      ;; restart that runs the check again starts there)
      (when (eq part :head)
        (enc-note-fixup e (here e) nil :arg-check (fn-argcheck fn))
        (loop for x across (lisp-argcheck-bytes (fn-argcheck fn)) do (e8 e x))
        (return-from enc-prologue))
      (if (fn-lispmore fn)                                ; `&more` (qbcl #17): sets rsp itself
          (loop for x across (lisp-more-prologue-bytes (es-fsz es) (fn-lispmore fn)) do (e8 e x))
          (enc-rm-mem e (hwid +rsp+) (rbp-mem (- (es-fsz es))) 1 '(#x8d)))  ; leaq -fsz(%rbp), %rsp
      (return-from enc-prologue))
    (when (= (es-fp es) +rbp+)
      (enc-push e (hwid +rbp+))                           ; pushq %rbp
      (rr-hw e #x89 (hwid +rsp+) (hwid +rbp+) 1))         ; movq %rsp, %rbp
    (when (> (es-fsz es) 0)
      (alu-imm-hw e 5 (es-fsz es) (hwid +rsp+) 1))        ; subq $fsz, %rsp
    (when (fn-vararg fn) (enc-vararg-save e))             ; spill arg regs (va_start)
    (loop for x in (es-xsave es) for j from 0             ; movups %xmmN, o(%rbp)
          do (enc-rm-mem e (- x +xmm0+) (rbp-mem (be-xsave-offset es j)) 0 '(#x0f #x11)))
    (loop for rc across (tg-rclob)                         ; callee-save pushes
          when (logbitp rc (fn-reg fn))
            do (enc-push e (hwid rc)) (incf (es-nclob es)))))

(defun enc-fn (fn)
  "Encode a backend-pipelined FN to (values code-bytes symbols fixups)."
  (let* ((leaf (notany (lambda (b) (some (lambda (i) (eq (ins-op i) :call)) (blk-ins b)))
                       (fn-blocks fn)))
         (es (make-es :fn fn :leaf leaf :zero-lanes (fn-zero-lanes-p fn)))
         (items '()) (lbl nil))
    ;; a non-leaf, vararg, or dynalloc function needs the rbp frame (be-emit-fn)
    (setf (es-fp es) (if (and leaf (not (fn-vararg fn)) (not (fn-dynalloc fn)) (not (be-win-xsave fn))
                              (not (lisp-fn-p fn)))       ; a Lisp frame always has rbp
                         +rsp+ +rbp+))
    (be-framesz es)                                       ; -> es-fsz (reuse emit.c logic)
    (let ((bad (lisp-argcheck-target fn)))
      (if bad
          ;; not upstream (qbcl #11): popq, the check's compares, its jump to
          ;; @bad (relaxed with the others), the rest of the prologue
          (multiple-value-bind (steps cc) (lisp-argcheck-plan (fn-argcheck fn))
            (declare (ignore steps))
            (push (chunk-item es (lambda (e) (enc-prologue e es :head))) items)
            (when cc (push (make-item :kind :jcc :nib (cc-nibble cc) :target (blk-id bad)) items))
            (push (chunk-item es (lambda (e) (enc-prologue e es :tail))) items))
          (push (chunk-item es (lambda (e) (enc-prologue e es))) items)))
    ;; body, layout order.  A block gets a label when the prior block didn't fall
    ;; through into it or it has >1 preds; a loop header (some pred id >= its own)
    ;; additionally gets a `.p2align 4`.  (Mirrors be-emit-fn's label placement.)
    (loop with entries = (nlx-targets fn)
          for b = (fn-start fn) then (blk-link b) while b do
      ;; not upstream (qbcl #11 S5): the gap a layout segment asks for
      ;; (blk-segment-gap), before the block's alignment and label; the block
      ;; before it jumps (blk-fallthrough), so LBL is set
      (let ((gap (blk-segment-gap b)))
        (when (plusp gap) (push (make-item :kind :gap :target gap) items)))
      ;; not upstream (qbcl #41, worklog 283): only where the block before
      ;; does not fall through (LBL), so the padding is never executed -- a
      ;; loop body falling into its 16-aligned header ran up to 15 bytes of
      ;; NOPs every iteration
      ;; (amd64_sbcl only; upstream aligns every one, but none on Win64)
      (when (and (or lbl (and (not (lisp-target-p)) (> (length (blk-preds b)) 1)))
                 (not (tg-windows))
                 (some (lambda (p) (>= (blk-id p) (blk-id b))) (blk-preds b)))
        (push (make-item :kind :align) items))
      (push (make-item :kind :label :id (blk-id b)) items)
      ;; a blkaddr's lea names a label, so it is an item of its own, resolved
      ;; with the jumps; the instructions around it are chunks as usual
      (let ((run '()))
        (flet ((flush ()
                 (let ((ins (reverse run)))
                   (push (chunk-item es (lambda (e) (dolist (i ins) (enc-ins e i)))) items))
                 (setf run '())))
          (dolist (i (blk-ins b))
            (if (eq (ins-op i) :blkaddr)
                (progn
                  (unless (reg-p (ins-to i)) (error "enc: blkaddr into ~s" (ins-to i)))
                  (flush)
                  (push (make-item :kind :lea :target (blk-id (nlx-target b))
                                   :nib (rhw (ins-to i)))
                        items))
                (push i run)))
          (flush)))
      (multiple-value-bind (titems next-lbl) (plan-term b es)
        (dolist (it titems) (push it items))
        (setf lbl next-lbl)))
    ;; measurement only (qbcl #41): QBE_PAD_FN=N puts N int3 bytes after the
    ;; function's last block (never reached), to move the code that follows
    ;; without changing any instruction -- a placement experiment
    (let ((pad (let ((v (sb-ext:posix-getenv "QBE_PAD_FN"))) (and v (parse-integer v :junk-allowed t)))))
      (when (and pad (plusp pad))
        (push (chunk-item es (lambda (e) (dotimes (k pad) (e8 e #xcc)))) items)))
    (emit-items fn (nreverse items))))

;;; ---- data sections (mirrors be-emit-data / emit-fin) ----------------------
;;; The as-less analogue of emitting `.data`/`.rodata`: a `dat` (or the fp-const
;;; pool) becomes bytes + defined symbols + relocations, ready for a solder obj.
(defun make-octets () (make-array 16 :element-type '(unsigned-byte 8)
                                     :adjustable t :fill-pointer 0))
(defun push-int (buf value size)
  (dotimes (k size) (vector-push-extend (ldb (byte 8 (* 8 k)) value) buf)))

(defun unescape-str (s)
  "S is a GAS `.ascii` literal including its surrounding quotes; return its octets.
Escapes as gas reads them: \b \f \n \r \t, one to three octal digits, \x and hex
digits (the last two count), and any other character for itself."
  (let ((out (make-octets)) (n (1- (length s))) (i 1))     ; without the quotes
    (flet ((digits (radix max)
             (let ((v 0))
               (loop repeat max
                     for d = (and (< i n) (digit-char-p (char s i) radix))
                     while d do (setf v (+ (* v radix) d)) (incf i))
               (vector-push-extend (logand v 255) out))))
      (loop while (< i n) do
        (let ((c (char s i)))
          (incf i)
          (cond ((char/= c #\\)
                 (loop for b across (sb-ext:string-to-octets (string c) :external-format :utf-8)
                       do (vector-push-extend b out)))
                ((digit-char-p (char s i) 8) (digits 8 3))
                (t (let ((e (char s i)))
                     (incf i)
                     (case e
                       (#\x (digits 16 n))
                       (t (vector-push-extend
                           (case e (#\b 8) (#\f 12) (#\n 10) (#\r 13) (#\t 9) (t (char-code e)))
                           out)))))))))
    out))

(defun enc-data (d)
  "Encode a `dat` -> (values octets symbols fixups writable) for a solder obj.
   `:ref` pointer items become ABS64 relocations to the referenced symbol."
  (let ((buf (make-octets)) (fixups '()))
    (dolist (it (dat-items d))
      (ecase (first it)
        (:int  (destructuring-bind (size value) (rest it) (push-int buf value size)))
        (:zero (dotimes (k (second it)) (vector-push-extend 0 buf)))
        (:str  (loop for b across (unescape-str (second it)) do (vector-push-extend b buf)))
        (:ref  (destructuring-bind (size name off) (rest it)
                 (unless (= size 8) (error "enc-data: TODO ~d-byte ref" size))
                 (push (list :offset (fill-pointer buf) :symbol name :kind :abs64 :addend off)
                       fixups)
                 (push-int buf 0 8)))))
    (when (dat-thread d) (error "enc-data: TODO thread-local ~a" (dat-name d)))
    (values (coerce buf '(simple-array (unsigned-byte 8) (*)))
            (list (cons (dat-name d) 0)) (nreverse fixups) t)))

(defun enc-stash ()
  "Encode the fp-constant pool (*stash*) -> (values octets symbols) for a rodata
   obj.  Each entry lands size-aligned under the same quoted `<asloc>fpN` name that
   isel's rip-relative operands reference (`.LfpN` on sysv, `LfpN` on win / apple)."
  (let ((buf (make-octets)) (syms '()))
    (dotimes (i (fill-pointer *stash*))
      (destructuring-bind (bits . size) (aref *stash* i)
        (loop until (zerop (mod (fill-pointer buf) size)) do (vector-push-extend 0 buf))
        (push (cons (format nil "\"~afp~d\"" (tg-asloc) i) (fill-pointer buf)) syms)
        ;; a negative 16-byte entry is a 64-bit sign mask (neg-mask): the rest 0
        (push-int buf (if (minusp bits) (ldb (byte 64 0) bits) bits) size)))
    (values (coerce buf '(simple-array (unsigned-byte 8) (*))) (nreverse syms))))
