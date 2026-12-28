;;;; arm64-encode.lisp --- G6: AArch64 machine-code encoder (bytes + fixups).
;;;;
;;;; The "as-less" JIT path for arm64_apple: emits AArch64 machine code + a
;;;; relocation list instead of text asm, feeding solder's bytes+fixups loader.
;;;; Verified byte-exact against Apple `as` over the same functions the text
;;;; emitter (arm64-emit.lisp) produces (test/arm64-encode.lisp).
;;;;
;;;; AArch64 is fixed-width (every instruction is one little-endian 32-bit word),
;;;; so there is no ModRM/REX/length variability; each encoder just packs the
;;;; instruction's bitfields.  Branch targets are still span-dependent but every
;;;; branch is one word, so "relaxation" only resolves label offsets (no growth).
;;;;
;;;; This mirrors arm64-emit.lisp instruction-for-instruction; that text path is
;;;; the byte-exact oracle for this one.

(in-package #:qbe)

;;; ------------------------------------------------------------------ buffer
(defstruct (aenc (:conc-name aenc-))
  (buf (make-array 64 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
  (fixups '())          ; reversed list of fixup plists (:offset :symbol :kind :addend)
  es)                   ; emit-state for slot resolution (shares ae/framelayout)

(defun aw (e word)
  "Append one 32-bit AArch64 instruction WORD (little-endian)."
  (let ((w (logand word #xffffffff)))
    (dotimes (k 4) (vector-push-extend (ldb (byte 8 (* 8 k)) w) (aenc-buf e)))))

(defun ahere (e) (fill-pointer (aenc-buf e)))

;;; ------------------------------------------------------------------ registers
;;; AArch64 register field encoding: x0..x30 = 0..30, and 31 means either SP or
;;; XZR/WZR depending on the instruction slot.  Our register ids: R0=1..LR=31
;;; map to hw 0..30; SP(id 32) and V0(id 33)..V30 map to fp hw 0..30.
(defun a64-hw (r)
  "Hardware register number (0..31) for a register id or reg object R."
  (let ((id (if (reg-p r) (reg-id r) r)))
    (cond
      ((= id +a64-sp+) 31)                       ; SP / XZR slot
      ((<= +a64-r0+ id +a64-lr+) (- id +a64-r0+))
      ((<= +a64-v0+ id (+ +a64-v0+ 30)) (- id +a64-v0+))
      ((= id +a64-v31+) 31)
      (t (error "arm64 enc: bad register id ~d" id)))))

(defun a64-rhw (ref) (a64-hw (reg-id ref)))

;;; ------------------------------------------------------------------ common forms
(defun a64-sf (cls) (if (kwide cls) 1 0))       ; 64-bit operand size bit

;;; Add/sub (shifted register): sf|op|S|01011|shift(2)|0|Rm|imm6|Rn|Rd.  When SP
;;; is Rn or Rd, AArch64 requires the extended-register form instead (as does
;;; `as`): sf|op|S|01011|00|1|Rm|option(3)|imm3|Rn|Rd, option = UXTX(011)/UXTW.
(defun a64-addsub-reg (e op cls rd rn rm &optional (setflags 0))
  (if (or (= (reg-id rn) +a64-sp+) (and (= setflags 0) (= (reg-id rd) +a64-sp+)))
      (let ((option (if (kwide cls) #b011 #b010)))    ; UXTX (64) / UXTW (32)
        (aw e (logior (ash (a64-sf cls) 31) (ash op 30) (ash setflags 29)
                      (ash #b01011001 21) (ash (a64-hw rm) 16) (ash option 13)
                      (ash (a64-hw rn) 5) (a64-hw rd))))
      (aw e (logior (ash (a64-sf cls) 31) (ash op 30) (ash setflags 29)
                    (ash #b01011 24) (ash (a64-hw rm) 16) (ash (a64-hw rn) 5) (a64-hw rd)))))

;;; Add/sub (immediate): sf|op|S|100010|sh|imm12|Rn|Rd
(defun a64-addsub-imm (e op cls rd rn imm12 &optional (setflags 0) (sh 0))
  (unless (<= 0 imm12 #xfff) (error "arm64 enc: an add/sub immediate ~d" imm12))
  (aw e (logior (ash (a64-sf cls) 31) (ash op 30) (ash setflags 29)
                (ash #b100010 23) (ash sh 22) (ash imm12 10)
                (ash (a64-hw rn) 5) (a64-hw rd))))

(defun a64-addsub-con (e op cls rd rn n &optional (setflags 0))
  "The same for the constant N, 12 bits or 12 bits shifted by 12 (a64-imm)."
  (if (or (< n 4096) (/= 0 (logand n #xfff)))
      (a64-addsub-imm e op cls rd rn n setflags)
      (a64-addsub-imm e op cls rd rn (ash n -12) setflags 1)))

;;; Logical (shifted register): sf|opc(2)|01010|shift(2)|N|Rm|imm6|Rn|Rd
(defun a64-logic-reg (e opc cls rd rn rm)
  (aw e (logior (ash (a64-sf cls) 31) (ash opc 29) (ash #b01010 24)
                (ash (a64-hw rm) 16) (ash (a64-hw rn) 5) (a64-hw rd))))

;;; Data-processing (2 source): sf|0|0|11010110|Rm|opcode(6)|Rn|Rd  (div, lsl/lsr/asr var)
(defun a64-dp2 (e cls rd rn rm opcode6)
  (aw e (logior (ash (a64-sf cls) 31) (ash #b0011010110 21)
                (ash (a64-hw rm) 16) (ash opcode6 10) (ash (a64-hw rn) 5) (a64-hw rd))))

;;; Data-processing (3 source): sf|00|11011|op31(3)|Rm|o0|Ra|Rn|Rd  (madd/msub/mul)
(defun a64-dp3 (e cls rd rn rm ra op31 o0)
  (aw e (logior (ash (a64-sf cls) 31) (ash #b11011 24) (ash op31 21)
                (ash (a64-hw rm) 16) (ash o0 15) (ash (a64-hw ra) 10)
                (ash (a64-hw rn) 5) (a64-hw rd))))

;;; ------------------------------------------------------------------ mov immediate
;;; movz/movn/movk: sf|opc(2)|100101|hw(2)|imm16|Rd
(defun a64-movzknq (e opc cls rd imm16 shift-hw)
  (aw e (logior (ash (a64-sf cls) 31) (ash opc 29) (ash #b100101 23)
                (ash shift-hw 21) (ash (logand imm16 #xffff) 5) (a64-hw rd))))

;;; Single-lane MOVZ/MOVN check: is VAL (WIDTH bits) covered by one 16-bit lane
;;; (movz), or its complement (movn)?  Returns (values kind lane shift) or NIL.
;;; This is `as`'s `mov #imm` alias precedence: a single-lane movz/movn wins over
;;; the logical-immediate ORR form.
(defun a64-movwide-lane (val width)
  (let ((uval (logand val (1- (ash 1 width)))))
    (dolist (shift (if (= width 64) '(0 16 32 48) '(0 16)) nil)
      (when (= uval (logand (ash (logand (ash uval (- shift)) #xffff) shift)
                            (1- (ash 1 width))))
        (return-from a64-movwide-lane (values :z (logand (ash uval (- shift)) #xffff) shift))))
    (let ((cval (logand (lognot uval) (1- (ash 1 width)))))
      (dolist (shift (if (= width 64) '(0 16 32 48) '(0 16)) nil)
        (when (= cval (logand (ash (logand (ash cval (- shift)) #xffff) shift)
                              (1- (ash 1 width))))
          (return-from a64-movwide-lane
            (values :n (logand (ash cval (- shift)) #xffff) shift)))))))

(defun a64-enc-loadcon-bits (e c rd cls)
  "arm64/emit.c loadcon (CBits path): materialize integer const C into RD.
The `mov #imm` alias picks (in `as`'s order) MOVZ/MOVN single-lane, then the
logical-immediate ORR, then MOVZ+MOVK lanes."
  (let* ((w (kwide cls)) (n (con-rawbits c)) (width (if w 64 32)))
    (unless w (setf n (s32* n)))
    (cond
      ;; MOVN whole-value shortcut (emit.c: (n | 0xffff) == -1)
      ((= (logior n #xffff) -1)
       (a64-movzknq e #b00 cls rd (logand (lognot n) #xffff) 0))  ; movn rd,#~n16
      ((multiple-value-bind (kind lane shift) (a64-movwide-lane n width)
         (when kind
           (a64-movzknq e (if (eq kind :z) #b10 #b00) cls rd lane (floor shift 16))
           t)))
      ((arm64-logimm n cls)
       (a64-log-imm-mov e rd n cls))                              ; orr rd,xzr,#imm (mov alias)
      (t
       ;; movz low, then movk the nonzero 16-bit lanes (matches emit.c's loop)
       (a64-movzknq e #b10 cls rd (logand n #xffff) 0)            ; movz rd,#n16
       (let ((sh 16) (nn (ash n -16)))
         (loop while (/= nn 0) do
           (when (or (and (not w) (= sh 32)) (= sh 64)) (return))
           (a64-movzknq e #b11 cls rd (logand nn #xffff) (floor sh 16))  ; movk
           (setf nn (ash nn -16)) (incf sh 16)))))))

;;; Logical immediate mov (orr Rd, XZR, #imm) — for constants arm64-logimm accepts.
(defun a64-log-imm-mov (e rd n cls)
  (multiple-value-bind (nbit immr imms) (a64-logimm-fields n cls)
    (aw e (logior (ash (a64-sf cls) 31) (ash #b01100100 23) (ash nbit 22)
                  (ash immr 16) (ash imms 10) (ash 31 5) (a64-hw rd)))))

;;; The N:immr:imms bitmask-immediate encoding (shared by logical-immediate ops
;;; and the ORR-based mov).  Inverse of the ARM ARM DecodeBitMasks: find the
;;; element size (a power of two whose lane repeats across 64 bits), the number
;;; of set bits (a contiguous run after rotation), and the rotation.
(defun a64-logimm-fields (n cls)
  (let* ((width (if (kwide cls) 64 32))
         (val (logand n (1- (ash 1 width)))))
    (when (or (= val 0) (= val (1- (ash 1 width))))
      (error "arm64 enc: 0 / all-ones not a logical immediate"))
    ;; find the smallest element size whose lane repeats
    (let ((size width))
      (loop for sz = (ash size -1) then (ash sz -1)
            while (>= sz 2)
            do (let ((mask (1- (ash 1 sz))))
                 (if (= (logand val mask) (logand (ash val (- sz)) mask))
                     (setf size sz val (logand val mask))
                     (return))))
      ;; val now holds one element of `size` bits; it must be a rotated run of 1s
      (let ((esize size))
        ;; rotate so the run is right-aligned (trailing 1s, no gap in the middle)
        (let ((rot 0) (x val))
          ;; bring a 0-1 boundary to bit 0: rotate until bit0=1 and bit(top)=0
          (loop while (or (zerop (logand x 1)) (/= 0 (logand x (ash 1 (1- esize)))))
                do (setf x (logior (ash x -1) (ash (logand x 1) (1- esize))))
                   (incf rot)
                   (when (> rot esize) (error "arm64 enc: not a logical immediate")))
          (let ((ones (logcount x)))
            (unless (= x (1- (ash 1 ones))) (error "arm64 enc: not a logical immediate"))
            ;; immr = (esize - rot) mod esize.  imms packs the element size in its
            ;; high bits as NOT(2*esize-1) (per ARM DecodeBitMasks: len = log2 esize
            ;; recovered from the leading 0 of NOT(N:imms)) and (ones-1) in the low
            ;; `log2 esize` bits.
            (let* ((immr (mod (- esize rot) esize))
                   (imms (logior (logand (lognot (1- (* 2 esize))) #x3f) (1- ones)))
                   (nbit (if (= esize 64) 1 0)))
              (values nbit immr (logand imms #x3f)))))))))

;;; ------------------------------------------------------------------ ldp/stp
;;; Load/store pair, pre-index (stp x29,x30,[sp,#imm]!) and post-index
;;; (ldp x29,x30,[sp],#imm).  opc=10 for 64-bit; imm7 is scaled by 8.
;;;   pre-index:  opc|101|0|011|0|imm7|Rt2|Rn|Rt
;;;   post-index: opc|101|0|001|0|imm7|Rt2|Rn|Rt
(defun a64-ldstp (e load pre imm rt rt2 rn)
  (let ((imm7 (logand (ash imm -3) #x7f)))
    (aw e (logior (ash #b10 30) (ash #b101 27)
                  (ash (if pre #b011 #b001) 23) (ash load 22)
                  (ash imm7 15) (ash (a64-hw rt2) 10) (ash (a64-hw rn) 5) (a64-hw rt)))))

;;; hint #imm (NOP-space): 11010101 00000011 0010 imm7 11111  -> hint#34 = bti-ish
(defun a64-hint (e imm)
  (aw e (logior #xd503201f (ash (logand imm #x7f) 5))))

;;; ret {Xn}: 1101011 0 0 10 11111 000000 Rn 00000  (Rn defaults x30)
(defun a64-ret (e &optional (rn +a64-lr+))
  (aw e (logior #xd65f0000 (ash (a64-hw rn) 5))))

;;; unconditional branch (imm26, PC-relative *4): 000101 imm26 -> patched by reloc
(defun a64-b (e) (aw e #x14000000))
;;; b.cond (imm19): 0101010 0 imm19 0 cond
(defun a64-bcond (e cond) (aw e (logior #x54000000 (logand cond #xf))))
;;; bl (imm26): 100101 imm26
(defun a64-bl (e) (aw e #x94000000))
;;; blr Xn: 1101011 0 0 01 11111 000000 Rn 00000
(defun a64-blr (e rn) (aw e (logior #xd63f0000 (ash (a64-hw rn) 5))))

;;; ------------------------------------------------------------------ load/store
;;; Load/store, unsigned 12-bit scaled offset: size(2)|111|V|01|opc(2)|imm12|Rn|Rt
;;; size: b=00 h=01 w=10 x=11.  opc: str=00 ldr(zext)=01 ldrs->64=10 ldrs->32=11.
(defun a64-ldst-uimm (e size opc rt rn off)
  (let ((imm12 (ash off (- size))))    ; scaled by access size
    (unless (and (= (ash imm12 size) off) (<= 0 imm12 4095))
      (error "arm64 enc: ldst offset ~d not encodable (needs fixarg)" off))
    (aw e (logior (ash size 30) (ash #b111 27) (ash #b01 24) (ash opc 22)
                  (ash imm12 10) (ash (a64-hw rn) 5) (a64-hw rt)))))

;;; resolve a %M operand ref (reg base [Xn] or RSlot [x29,#off]) -> (values rn off).
(defun a64-mem-base-off (e r)
  (cond
    ((reg-p r) (values r 0))
    ((slot-ref-p r) (values (a64rg (a64-slot-base r (aenc-es e))) (a64-slot r (aenc-es e))))
    (t (error "arm64 enc: unhandled %M ref ~s" r))))

(defparameter *a64-ld-size/opc*
  ;; op -> (size opc dst-cls).  dst-cls picks the Rt operand width for the encoding.
  '((:loadsb 0 #b10) (:loadub 0 #b01) (:loadsh 1 #b10) (:loaduh 1 #b01)
    (:loaduw 2 #b01)))

;;; Not upstream (qbcl #41, P7): base + offset or base + index
;;; (sa-fold-addresses).  size|111|V|01|opc|imm12|Rn|Rt as above;
;;; size|111|V|00|opc|0|simm9|00|Rn|Rt (ldur/stur), which `as` picks when the
;;; scaled form does not fit; size|111|V|00|opc|1|Rm|011|0|10|Rn|Rt.
(defun a64-ldst-mem (e bytes fp opc rt m)
  (let ((size (1- (integer-length bytes))) (rn (mem-base m)) (v (if fp 1 0)))
    (if (mem-index m)
        (aw e (logior (ash size 30) (ash #b111 27) (ash v 26) (ash opc 22) (ash 1 21)
                      (ash (a64-hw (mem-index m)) 16) (ash #b011010 10) (ash (a64-hw rn) 5) (a64-hw rt)))
        (let ((off (con-value (mem-offset m))))
          (cond ((not (a64-disp-p off bytes)) (error "arm64 enc: offset ~d not encodable" off))
                ((and (>= off 0) (zerop (mod off bytes)))
                 (if fp (a64-ldst-uimm-v e size opc rt rn off) (a64-ldst-uimm e size opc rt rn off)))
                (t (aw e (logior (ash size 30) (ash #b111 27) (ash v 26) (ash opc 22)
                                 (ash (ldb (byte 9 0) off) 12) (ash (a64-hw rn) 5) (a64-hw rt)))))))))
(defun a64-disp-p (off bytes)
  "Does a load or store of BYTES hold the offset OFF (scaled, or 9 bits signed)?"
  (or (<= -256 off 255) (and (>= off 0) (zerop (mod off bytes)) (<= (floor off bytes) 4095))))

(defun aenc-load (e i)
  (let* ((op (ins-op i)) (to (ins-to i)) (cls (ins-cls i)))
    (when (mem-p (ins-arg0 i))          ; not upstream
      (return-from aenc-load
        (a64-ldst-mem e (loadsz i) (member cls '(:s :d))
                      (case op
                        ((:loadsb :loadsh :loadsw) (cond ((kwide cls) #b10) ((eq op :loadsw) #b01) (t #b11)))
                        (t #b01))
                      to (ins-arg0 i))))
    (multiple-value-bind (rn off) (a64-mem-base-off e (ins-arg0 i))
      (case op
        (:load (if (member cls '(:s :d))
                   (a64-ldst-uimm-v e (if (eq cls :d) 3 2) #b01 to rn off)   ; ldr d/s
                   (a64-ldst-uimm e (if (kwide cls) 3 2) #b01 to rn off)))    ; ldr x/w
        (:loadsw (if (kwide cls)
                     (a64-ldst-uimm e 2 #b10 to rn off)                ; ldrsw ->x
                     (a64-ldst-uimm e 2 #b01 to rn off)))              ; ldr w
        (t (destructuring-bind (size opc) (cdr (assoc op *a64-ld-size/opc*))
             ;; ldrsb/ldrsh sign-extend to the result class: opc 10 -> x, 11 -> w
             (when (and (member op '(:loadsb :loadsh)) (not (kwide cls)))
               (setf opc #b11))
             (a64-ldst-uimm e size opc to rn off)))))))

(defparameter *a64-st-size*
  '((:storeb . 0) (:storeh . 1) (:storew . 2) (:storel . 3) (:stores . 2) (:stored . 3)))

(defun aenc-store (e i)
  (let* ((op (ins-op i)) (size (cdr (assoc op *a64-st-size*))))
    ;; not upstream (its typecheck refuses such IL): `storel` of a d temp would
    ;; store the general register of the same number
    (let ((v (ins-arg0 i)))
      (when (and (reg-p v) (not (eq (>= (reg-id v) +a64-v0+) (and (member op '(:stores :stored)) t))))
        (error "arm64 enc: ~(~a~) of ~a" op (if (>= (reg-id v) +a64-v0+) "a float register" "a general register"))))
    (when (mem-p (ins-arg1 i))          ; not upstream
      (return-from aenc-store
        (a64-ldst-mem e (ash 1 size) (member op '(:stores :stored)) #b00 (ins-arg0 i) (ins-arg1 i))))
    (multiple-value-bind (rn off) (a64-mem-base-off e (ins-arg1 i))
      ;; fp stores (stores/stored) set V=1
      (if (member op '(:stores :stored))
          (a64-ldst-uimm-v e size #b00 (ins-arg0 i) rn off)
          (a64-ldst-uimm e size #b00 (ins-arg0 i) rn off)))))

;;; fp variant (V=1) of the unsigned-offset load/store.
(defun a64-ldst-uimm-v (e size opc rt rn off)
  (let ((imm12 (ash off (- size))))
    (unless (and (= (ash imm12 size) off) (<= 0 imm12 4095))
      (error "arm64 enc: fp ldst offset ~d not encodable" off))
    (aw e (logior (ash size 30) (ash #b111 27) (ash 1 26) (ash #b01 24) (ash opc 22)
                  (ash imm12 10) (ash (a64-hw rn) 5) (a64-hw rt)))))

;;; ------------------------------------------------------------------ ext (bitfield)
;;; sxtb/sxth/sxtw = SBFM, uxtb/uxth = UBFM aliases.  sf|opc|100110|N|immr|imms|Rn|Rd
(defun a64-bfm (e opc cls rd rn immr imms nbit)
  (aw e (logior (ash (a64-sf cls) 31) (ash opc 29) (ash #b100110 23) (ash nbit 22)
                (ash immr 16) (ash imms 10) (ash (a64-hw rn) 5) (a64-hw rd))))

(defun aenc-ext (e i)
  (let ((op (ins-op i)) (to (ins-to i)) (a0 (ins-arg0 i)) (cls (ins-cls i)))
    (ecase op
      ;; sxtb %=,%W0 : SBFM with sf/N following the *result* width; source is Kw
      (:extsb (a64-bfm e #b00 cls to a0 0 7  (a64-sf cls)))
      (:extsh (a64-bfm e #b00 cls to a0 0 15 (a64-sf cls)))
      (:extsw (a64-bfm e #b00 :l to a0 0 31 1))                 ; sxtw ->x
      (:extub (a64-bfm e #b10 :w to a0 0 7  0))                 ; uxtb %W=,%W0
      (:extuh (a64-bfm e #b10 :w to a0 0 15 0))                 ; uxth %W=,%W0
      (:extuw (a64-logic-reg e #b01 :w to (a64rg +a64-sp+) a0)))))  ; mov %W=,%W0

;;; ------------------------------------------------------------------ cmp / cset
;;; cmp = SUBS Rd=XZR; cmn = ADDS Rd=XZR.  Register and immediate forms.
(defun aenc-acmp (e i op)   ; op 0 = cmp(subs), used with acmn -> op differs
  (let ((cls (ins-cls i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)))
    (if (con-p a1)
        (a64-addsub-con e op cls (a64rg +a64-sp+) a0 (con-rawbits a1) 1)   ; subs xzr,a0,#imm
        (a64-addsub-reg e op cls (a64rg +a64-sp+) a0 a1 1))))

;;; cset Rd, cond  == CSINC Rd, XZR, XZR, invert(cond)
;;; sf|0|0|11010100|Rm|cond|0|1|Rn|Rd
(defun aenc-cset (e i cc)
  (let ((cls (ins-cls i)) (rd (ins-to i)) (inv (logxor cc 1)))
    (aw e (logior (ash (a64-sf cls) 31) (ash #b0011010100 21)
                  (ash 31 16) (ash inv 12) (ash #b01 10) (ash 31 5) (a64-hw rd)))))

;;; ------------------------------------------------------------------ relocs
;;; A symbol reference records a fixup at the current word; the instruction's
;;; reloc field is left 0 (as `as` does — the linker/solder patches it).  Kinds
;;; map to mach-o ARM64_RELOC_{BRANCH26, PAGE21, PAGEOFF12}.
(defun a64-symname (c)
  "Assembler-visible name of a CAddr con: quoted names verbatim, else assym-prefixed."
  (let ((l (con-symname c)))
    (if (and (> (length l) 0) (char= (char l 0) #\")) l
        (concatenate 'string (target-assym *target*) l))))

(defun a64-reloc (e sym kind &optional (addend 0))
  (push (list :offset (ahere e) :symbol sym :kind kind :addend addend) (aenc-fixups e)))

(defun a64-adrp (e rd)
  ;; adrp Xd, #0 : 1|immlo(2)|10000|immhi(19)|Rd  (immlo/immhi left 0 for the reloc)
  (aw e (logior #x90000000 (a64-hw rd))))

(defun aenc-loadaddr (e c rd)
  "arm64/emit.c loadaddr (apple).  SGlo: adrp Xd,sym@page ; add Xd,Xd,sym@pageoff.
   :ext -> GOT (adrp @gotpage ; ldr [Xd,@gotpageoff]);
   :thr -> Apple TLS (adrp @tlvppage ; ldr [Xd,@tlvppageoff]).
   The load's second operand is patched by the PAGEOFF12 reloc, so it is a plain
   `ldr Xd,[Xd,#0]` (a64-ldst-uimm size=3 opc=01 off=0)."
  (let ((sym (a64-symname c)) (st (con-symtype c)))
    (cond
      ((member :thr st)
       (unless (tg-apple) (error "arm64 enc: elf TLS unsupported"))
       (unless (zerop (con-off c)) (error "arm64 enc: TLS addr addend unsupported"))
       (a64-reloc e sym :tlvppage21)   (a64-adrp e rd)
       (a64-reloc e sym :tlvppageoff12) (a64-ldst-uimm e 3 #b01 rd rd 0))
      ((member :ext st)
       (unless (tg-apple) (error "arm64 enc: elf GOT unsupported"))
       (unless (zerop (con-off c)) (error "arm64 enc: GOT addr addend unsupported"))
       (a64-reloc e sym :gotpage21)    (a64-adrp e rd)
       (a64-reloc e sym :gotpageoff12) (a64-ldst-uimm e 3 #b01 rd rd 0))
      ((lisp-target-p)                  ; not upstream: near (arm64-sbcl.lisp)
       (a64-reloc e sym :adr21 (con-off c)) (aw e (logior #x10000000 (a64-hw rd))))
      (t
       ;; SGlo: the byte oracle (`as`) folds the addend into @page/@pageoff; solder
       ;; folds it into S+A before the page split, so carry it on both fixups.
       (let ((off (con-off c)))
         (a64-reloc e sym :page21 off)    (a64-adrp e rd)
         (a64-reloc e sym :pageoff12 off) (a64-addsub-imm e 0 :l rd rd 0))))))

(defun aenc-call (e i)
  "arm64/emit.c Ocall: bl sym (CAddr, off 0) -> BRANCH26 fixup; else blr Xn."
  (when (sa-call-p i)                   ; not upstream: SBCL's Lisp call
    (return-from aenc-call (sa-encode (sa-call i) e)))
  (let ((a0 (ins-arg0 i)))
    (cond
      ((and (con-p a0) (eq (con-kind a0) :addr) (zerop (con-off a0))
            (not (member :thr (con-symtype a0))))
       (a64-reloc e (a64-symname a0) :branch26)
       (a64-bl e))                              ; bl #0 (imm26 patched by reloc)
      ((reg-p a0) (a64-blr e a0))               ; blr Xn (register indirect)
      (t (error "arm64 enc: invalid call argument ~s" a0)))))

;;; V31 is the fp swap scratch (arm64/emit.c %? for the Ka class).  Its id lives
;;; outside *arm64-regs* (isel never allocates it), so build a standalone reg
;;; object; a64-hw already special-cases +a64-v31+ -> hw 31.
(defparameter *a64-v31-reg* (make-reg +a64-v31+ "d31" :d))

;;; swap: mov ?, a0 ; mov a0, a1 ; mov a1, ?  (? = IP1 for int, V31 for fp).
(defun aenc-mov-reg (e rd rm cls fp)
  (if fp
      (a64-fmov-reg e rd rm cls)
      (if (or (= (reg-id rd) +a64-sp+) (= (reg-id rm) +a64-sp+))
          (a64-addsub-imm e 0 cls rd rm 0)
          (a64-logic-reg e #b01 cls rd (a64rg +a64-sp+) rm))))

(defun aenc-swap (e i)
  (let* ((cls (ins-cls i)) (fp (member cls '(:s :d)))
         (tmp (if fp *a64-v31-reg* (a64rg (a64-swap-scratch i))))
         (a0 (ins-arg0 i)) (a1 (ins-arg1 i)))
    (aenc-mov-reg e tmp a0 cls fp)
    (aenc-mov-reg e a0 a1 cls fp)
    (aenc-mov-reg e a1 tmp cls fp)))

;;; fmov Vd, Vn (scalar) : 0001111 0 ptype 1 00000 010000 Rn Rd
(defun a64-fmov-reg (e rd rn cls)
  (aw e (logior #x1e204000 (ash (if (eq cls :d) 1 0) 22)
                (ash (a64-hw rn) 5) (a64-hw rd))))

;;; fp data-processing 2-source: 00011110 ptype 1 Rm opcode(4) 10 Rn Rd
(defparameter *a64-fbin-opc*
  '((:mul . #b0000) (:div . #b0001) (:add . #b0010) (:sub . #b0011)))
(defun aenc-fbin (e i op)
  (let ((cls (ins-cls i)))
    (aw e (logior #x1e200800 (ash (if (eq cls :d) 1 0) 22)
                  (ash (a64-hw (ins-arg1 i)) 16) (ash (cdr (assoc op *a64-fbin-opc*)) 12)
                  (ash (a64-hw (ins-arg0 i)) 5) (a64-hw (ins-to i))))))

;;; fneg Vd, Vn : 00011110 ptype 1 00001 010000 Rn Rd
(defun aenc-fneg (e i)
  (let ((cls (ins-cls i)))
    (aw e (logior #x1e214000 (ash (if (eq cls :d) 1 0) 22)
                  (ash (a64-hw (ins-arg0 i)) 5) (a64-hw (ins-to i))))))

;;; ------------------------------------------------------------------ shifts / div
;;; Variable shifts (lslv/lsrv/asrv) and integer divide (sdiv/udiv) are all
;;; data-processing 2-source (a64-dp2).  The corpus only ever produces the
;;; register forms (no immediate shift / no immediate divisor).
(defparameter *a64-dp2-opc*
  '((:shl . #b001000) (:shr . #b001001) (:sar . #b001010)   ; lslv lsrv asrv
    (:udiv . #b000010) (:div . #b000011)))                  ; udiv sdiv
(defun aenc-shift-div (e i op)
  (when (con-p (ins-arg1 i))            ; not upstream (sa-sel-imm): ubfm, sbfm
    (let* ((cls (ins-cls i)) (w (if (kwide cls) 64 32)) (n (con-rawbits (ins-arg1 i))))
      (return-from aenc-shift-div
        (a64-bfm e (if (eq op :sar) #b00 #b10) cls (ins-to i) (ins-arg0 i)
                 (if (eq op :shl) (mod (- n) w) n) (if (eq op :shl) (- w 1 n) (1- w)) (a64-sf cls)))))
  (a64-dp2 e (ins-cls i) (ins-to i) (ins-arg0 i) (ins-arg1 i)
           (cdr (assoc op *a64-dp2-opc*))))

;;; rem/urem: (s|u)div %?, %0, %1 ; msub %=, %?, %1, %0   (%? = IP1 scratch, the
;;; integer temp arm64/emit.c uses for the two-instruction remainder sequence).
;;; msub is data-processing 3-source with op31=000, o0=1.
(defun aenc-rem (e i signed)
  (let ((cls (ins-cls i)) (to (ins-to i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i))
        (q (a64rg (a64-scratch))))
    (a64-dp2 e cls q a0 a1 (if signed #b000011 #b000010))    ; sdiv/udiv q, a0, a1
    (a64-dp3 e cls to q a1 a0 #b000 1)))                      ; msub to, q, a1, a0

;;; ------------------------------------------------------------------ fp compare
;;; fcmp/fcmpe Vn, Vm : 00011110 ptype 1 Rm 001000 Rn opc(00=fcmp,10=fcmpe).
;;; arm64/emit.c uses fcmpe (signalling); no destination register.
(defun aenc-afcmp (e i)
  (let ((cls (ins-cls i)))
    (aw e (logior #x1e202010 (ash (if (eq cls :d) 1 0) 22)
                  (ash (a64-hw (ins-arg1 i)) 16) (ash (a64-hw (ins-arg0 i)) 5)))))

;;; ------------------------------------------------------------------ fp convert
;;; fcvt Vd, Vn (precision change): 00011110 ptype 1 0001 opc(2) 10000 Rn Rd.
;;;   exts   (single->double): ptype=00 opc=01  -> fcvt d,s   (0x1e22c000)
;;;   truncd (double->single): ptype=01 opc=00  -> fcvt s,d   (0x1e624000)
(defun aenc-fcvt (e i to-double)
  (if to-double
      (aw e (logior #x1e22c000 (ash (a64-hw (ins-arg0 i)) 5) (a64-hw (ins-to i))))
      (aw e (logior #x1e624000 (ash (a64-hw (ins-arg0 i)) 5) (a64-hw (ins-to i))))))

;;; fp<->int conversion: sf|00|11110|ptype(2)|1|rmode(2)|opcode(3)|000000|Rn|Rd.
;;;   fcvtzs/fcvtzu (float->int): rmode=11 opcode=000(s)/001(u), Rd int, Rn fp.
;;;   scvtf/ucvtf   (int->float): rmode=00 opcode=010(s)/011(u), Rd fp,  Rn int.
;;;   fmov (bit cast):            rmode=00 opcode=110(->fp)/111(->int).
;;; INTCLS is the integer-side class (:w or :l) -> sf; FPD is T for double ptype.
(defun a64-fpint (e sf fpd rmode opcode3 rn rd)
  (aw e (logior (ash sf 31) (ash #b0011110 24) (ash (if fpd 1 0) 22) (ash 1 21)
                (ash rmode 19) (ash opcode3 16) (ash (a64-hw rn) 5) (a64-hw rd))))

(defun aenc-ftoi (e i signed fpd)
  "fcvtzs/fcvtzu %=, %{S,D}0 : result class (Kw/Kl) drives sf; source fp ptype."
  (a64-fpint e (a64-sf (ins-cls i)) fpd #b11 (if signed #b000 #b001)
             (ins-arg0 i) (ins-to i)))

(defun aenc-itof (e i signed srcwide)
  "scvtf/ucvtf %=, %{W,L}0 : source int class drives sf; result fp ptype from cls."
  (a64-fpint e (if srcwide 1 0) (eq (ins-cls i) :d) #b00 (if signed #b010 #b011)
             (ins-arg0 i) (ins-to i)))

(defun aenc-cast (e i)
  "fmov bit-reinterpret between int and fp registers of the same width.
   cls w: fmov Wd,Sn ; cls l: fmov Xd,Dn ; cls s: fmov Sd,Wn ; cls d: fmov Dd,Xn."
  (let ((cls (ins-cls i)) (a0 (ins-arg0 i)) (to (ins-to i)))
    (ecase cls
      (:w (a64-fpint e 0 nil #b00 #b110 a0 to))     ; fmov Wd, Sn  (fp->int)
      (:l (a64-fpint e 1 t   #b00 #b110 a0 to))     ; fmov Xd, Dn
      (:s (a64-fpint e 0 nil #b00 #b111 a0 to))     ; fmov Sd, Wn  (int->fp)
      (:d (a64-fpint e 1 t   #b00 #b111 a0 to)))))  ; fmov Dd, Xn

;;; ------------------------------------------------------------------ dispatch
;;; Every op the arm64 backend produces over the QBE corpus is encoded here:
;;; integer ALU/mov, loads/stores + slots, ext, cmp/cset, calls+relocs, floats,
;;; shifts, div/rem, fp compare/convert/cast, GOT/TLS addresses.  Mirrors
;;; arm64-emit.lisp op-for-op (that text path is the byte-exact oracle).
(defun aenc-ins (e i)
  (when (and (ins-ctx i) (not (eq (ins-op i) :call))) ; not upstream: a debug point
    (sa-note-dbg e i :before))
  (let ((op (ins-op i)) (cls (ins-cls i)))
    (cond
      ((member op '(:nop :keepalive :hold)))
      ((eq op :holdready) (sa-note-arg-homes e)) ; not upstream (backend.lisp)
      ((a64-vec-move-p i) (a64-vec-move e i)) ; not upstream (arm64-vec.lisp)
      ((sa-literal-load-p i)                                  ; not upstream
       (let ((c (ins-arg0 i)))
         (a64-reloc e (a64-symname c) :lit19 (con-off c))
         (aw e (logior (sa-literal-load i) (a64-hw (ins-to i))))))
      ((eq op :blkaddr) (sa-encode (sa-blkaddr i (ae-fn (aenc-es e))) e)) ; not upstream
      ((eq op :copy) (aenc-copy e i))
      ((and (member cls '(:s :d)) (member op '(:add :sub :mul :div)))
       (aenc-fbin e i op))
      ((eq op :neg) (if (member cls '(:s :d)) (aenc-fneg e i)
                        ;; sub rd, xzr, rm: not through a64-addsub-reg,
                        ;; which takes register 31 as sp
                        (aw e (logior (ash (a64-sf cls) 31) (ash #b1001011 24) (ash (a64-hw (ins-arg0 i)) 16)
                                      (ash 31 5) (a64-hw (ins-to i))))))
      ((member op '(:add :sub)) (aenc-addsub e i (if (eq op :sub) 1 0)))
      ((eq op :and) (aenc-logic e i #b00))
      ((eq op :or)  (aenc-logic e i #b01))
      ((eq op :xor) (aenc-logic e i #b10))
      ((eq op :mul) (a64-dp3 e cls (ins-to i) (ins-arg0 i) (ins-arg1 i) (a64rg +a64-sp+) #b000 0))
      ((member op '(:shl :shr :sar :div :udiv)) (aenc-shift-div e i op))
      ((eq op :rem) (aenc-rem e i t))
      ((eq op :urem) (aenc-rem e i nil))
      ((eq op :afcmp) (aenc-afcmp e i))
      ((eq op :exts) (aenc-fcvt e i t))        ; single -> double
      ((eq op :truncd) (aenc-fcvt e i nil))    ; double -> single
      ((eq op :cast) (aenc-cast e i))
      ((eq op :stosi) (aenc-ftoi e i t   nil)) ; signed <- single
      ((eq op :stoui) (aenc-ftoi e i nil nil)) ; unsigned <- single
      ((eq op :dtosi) (aenc-ftoi e i t   t))   ; signed <- double
      ((eq op :dtoui) (aenc-ftoi e i nil t))   ; unsigned <- double
      ((eq op :swtof) (aenc-itof e i t   nil)) ; single/double <- signed word
      ((eq op :uwtof) (aenc-itof e i nil nil)) ; single/double <- unsigned word
      ((eq op :sltof) (aenc-itof e i t   t))   ; single/double <- signed long
      ((eq op :ultof) (aenc-itof e i nil t))   ; single/double <- unsigned long
      ((member op '(:load :loadsw :loadsb :loadub :loadsh :loaduh :loaduw)) (aenc-load e i))
      ((member op '(:storeb :storeh :storew :storel :stores :stored)) (aenc-store e i))
      ((eq op :addr)                                          ; add Xd, x29, #slot
       (a64-addsub-imm e 0 :l (ins-to i) (a64rg (a64-slot-base (ins-arg0 i) (aenc-es e)))
                       (a64-slot (ins-arg0 i) (aenc-es e))))
      ((member op '(:extsb :extub :extsh :extuh :extsw :extuw)) (aenc-ext e i))
      ((eq op :swap) (aenc-swap e i))
      ((eq op :call) (aenc-call e i))
      ((eq op :acmp) (aenc-acmp e i 1))                       ; cmp -> subs
      ((eq op :acmn) (aenc-acmp e i 0))                       ; cmn -> adds
      ((position op *flag-ops*)
       (aenc-cset e i (a64-cc-code (aref *a64-omap-flags* (position op *flag-ops*)))))
      ((target-op-impl op :arm64)                             ; declared (target-ops.lisp)
       (funcall (target-impl-encode (target-op-impl op :arm64)) e i))
      (t (error "arm64 enc: TODO op ~s (cls ~s)" op cls)))))

(defun aenc-copy (e i)
  "arm64/emit.c Ocopy: mov reg (add imm 0 / orr xzr) or load-const."
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (cls (ins-cls i)))
    (cond
      ((and to a0 (ref= to a0)))
      ((null to))                       ; not upstream: only keeps A0's register
      ((slot-ref-p to)                                        ; copy into a slot -> store
       (let ((src (if (reg-p a0) a0
                      (let ((r (if (member cls '(:s :d)) *a64-v31-reg* (a64rg (a64-scratch)))))
                        (aenc-copy e (make-ins :op :copy :cls cls :to r :arg0 a0)) r))))
         (aenc-ins e (make-ins :op (aref #(:storew :storel :stores :stored) (cls-code cls))
                               :cls :w :arg0 src :arg1 to))))
      ((slot-ref-p a0) (aenc-ins e (make-ins :op :load :cls cls :to to :arg0 a0)))
      ((member cls '(:s :d))                                  ; fp copy: fmov Vd,Vn
       (if (reg-p a0) (a64-fmov-reg e to a0 cls)
           (error "arm64 enc: fp copy of non-reg (fp const pool later tranche)")))
      ((and (con-p a0) (eq (con-kind a0) :addr)) (aenc-loadaddr e a0 to))
      ((con-p a0) (a64-enc-loadcon-bits e a0 to cls))
      ((reg-p a0)
       ;; mov Xd, Xm  == orr Xd, XZR, Xm  (integer);  for SP source use add #0
       (if (or (= (reg-id to) +a64-sp+) (= (reg-id a0) +a64-sp+))
           (a64-addsub-imm e 0 cls to a0 0)
           (a64-logic-reg e #b01 cls to (a64rg +a64-sp+) a0)))   ; orr to,xzr,a0
      (t (error "arm64 enc: copy src ~s" a0)))))

(defun aenc-addsub (e i op)
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (cls (ins-cls i)))
    (if (con-p a1)
        (a64-addsub-con e op cls to a0 (con-rawbits a1)) ; the shifted form is not upstream (sa-sel-imm)
        (a64-addsub-reg e op cls to a0 a1))))

(defun aenc-logic (e i opc)
  (let ((to (ins-to i)) (a0 (ins-arg0 i)) (a1 (ins-arg1 i)) (cls (ins-cls i)))
    (if (con-p a1)
        (a64-enc-logic-imm e opc cls to a0 (con-rawbits a1))
        (a64-logic-reg e opc cls to a0 a1))))

(defun a64-enc-logic-imm (e opc cls rd rn imm)
  "Logical (immediate): sf|opc|100100|N|immr|imms|Rn|Rd."
  (multiple-value-bind (nbit immr imms) (a64-logimm-fields imm cls)
    (aw e (logior (ash (a64-sf cls) 31) (ash opc 29) (ash #b100100 23)
                  (ash nbit 22) (ash immr 16) (ash imms 10)
                  (ash (a64-hw rn) 5) (a64-hw rd)))))

;;; ------------------------------------------------------------------ prologue
(defvar *abrs* nil "Pending intra-function branches for the current aenc-fn.")

(defparameter *a64-cc-codes*
  '(("eq" . 0) ("ne" . 1) ("cs" . 2) ("cc" . 3) ("mi" . 4) ("pl" . 5)
    ("vs" . 6) ("vc" . 7) ("hi" . 8) ("ls" . 9) ("ge" . 10) ("lt" . 11)
    ("gt" . 12) ("le" . 13) ("al" . 14))
  "AArch64 condition-code field values.")
(defun a64-cc-code (s) (cdr (assoc s *a64-cc-codes* :test #'string=)))

;;; Materialize a 0..65535 frame delta into x16 (movz + optional movk<<16), then
;;; `sub sp, sp, x16` — the large-frame path shared by prologue/epilogue.
(defun a64-frame-sub-x16 (e amount subp)
  (a64-movzknq e #b10 :l (a64rg +a64-ip0+) (logand amount #xffff) 0)       ; mov x16,#lo
  (when (> amount 65535) (error "arm64 enc: frame > 65535"))
  (when (/= 0 (ash amount -16))
    (a64-movzknq e #b11 :l (a64rg +a64-ip0+) (ash amount -16) 1))          ; movk x16,#hi,lsl#16
  (a64-addsub-reg e (if subp 1 0) :l (a64rg +a64-sp+) (a64rg +a64-sp+) (a64rg +a64-ip0+)))

(defun aenc-prologue (e frame fn)
  (when (lisp-fn-p fn)                  ; not upstream (arm64-sbcl.lisp)
    (return-from aenc-prologue (sa-encode (sa-prologue fn) e)))
  ;; The text emitter grows the frame by tg-vararg-save and spills x0-x7 into it;
  ;; this encoder has no counterpart yet, and the epilogue below already frees
  ;; those bytes -- so refuse rather than emit an unbalanced frame.
  (when (and (fn-vararg fn) (plusp (tg-vararg-save)))
    (abi-unsupported "arm64 enc: variadic functions with a register save area"))
  (a64-hint e 34)
  (cond
    ((<= (+ frame 16) 512)
     (a64-ldstp e 0 t (- (+ frame 16)) (a64rg +a64-fp+) (a64rg +a64-lr+) (a64rg +a64-sp+)))
    ((<= frame 4095)
     (a64-addsub-imm e 1 :l (a64rg +a64-sp+) (a64rg +a64-sp+) frame)        ; sub sp,sp,#frame
     (a64-ldstp e 0 t -16 (a64rg +a64-fp+) (a64rg +a64-lr+) (a64rg +a64-sp+)))
    ((<= frame 65535)
     (a64-frame-sub-x16 e frame t)                                          ; sub sp,sp,x16
     (a64-ldstp e 0 t -16 (a64rg +a64-fp+) (a64rg +a64-lr+) (a64rg +a64-sp+)))
    (t (error "arm64 enc: frame > 65535 (unsupported)")))
  (a64-addsub-imm e 0 :l (a64rg +a64-fp+) (a64rg +a64-sp+) 0)     ; mov x29, sp
  ;; callee-clobbered register saves (str into top-of-frame slots)
  (let ((sc (floor (- frame (ae-padding (aenc-es e))) 4)))
    (loop for rc across *arm64-rclob*
          when (logbitp rc (fn-reg fn))
          do (decf sc 2)
             (aenc-ins e (make-ins
                           :op (if (>= rc +a64-v0+) :stored :storel) :cls :w
                           :to nil :arg0 (a64rg rc) :arg1 (make-slot-ref sc))))))

(defun aenc-epilogue (e frame fn)
  (let ((sc (floor (- frame (ae-padding (aenc-es e))) 4)))
    (loop for rc across *arm64-rclob*
          when (logbitp rc (fn-reg fn))
          do (decf sc 2)
             (aenc-ins e (make-ins
                           :op :load :cls (if (>= rc +a64-v0+) :d :l)
                           :to (a64rg rc) :arg0 (make-slot-ref sc) :arg1 nil))))
  (when (fn-dynalloc fn)                                            ; mov sp, x29
    (a64-addsub-imm e 0 :l (a64rg +a64-sp+) (a64rg +a64-fp+) 0))
  (let ((o (+ frame 16)))
    (when (fn-vararg fn) (incf o (tg-vararg-save)))
    (cond
      ((<= o 504) (a64-ldstp e 1 nil o (a64rg +a64-fp+) (a64rg +a64-lr+) (a64rg +a64-sp+)))
      (t (a64-ldstp e 1 nil 16 (a64rg +a64-fp+) (a64rg +a64-lr+) (a64rg +a64-sp+))  ; ldp [sp],16
         (if (<= (- o 16) 4095)
             (a64-addsub-imm e 0 :l (a64rg +a64-sp+) (a64rg +a64-sp+) (- o 16))     ; add sp,sp,#(o-16)
             (a64-frame-sub-x16 e (- o 16) nil)))))                                 ; add sp,sp,x16
  (a64-ret e))

;;; ------------------------------------------------------------------ fn driver
;;; AArch64 branches are one word, so there is no size relaxation: we lay out
;;; all instructions recording each block's byte offset, emit branches with a
;;; placeholder, then patch their PC-relative immediates once offsets are known.
;;; Terminator planning mirrors a64-emit-jmp (successor rotate, fallthrough).

(defstruct (abr (:conc-name abr-)) pos kind target)   ; pending intra-fn branch

(defun aenc-b-imm26 (word disp)   ; b / bl: imm26 = disp/4
  (logior (logand word #xfc000000) (logand (ash disp -2) #x3ffffff)))
(defun aenc-bcond-imm19 (word disp) ; b.cond: imm19 in [23:5]
  ;; not upstream: a function (with its gaps) can be longer than the field reaches
  (unless (typep disp '(signed-byte 21)) (error "arm64 enc: a conditional branch over ~d bytes" disp))
  (logior (logand word #xff00001f) (ash (logand (ash disp -2) #x7ffff) 5)))

(defun aenc-plan-term (e b fn frame)
  "Emit B's terminator, recording pending intra-fn branches in *abrs*."
  (case (blk-jmp-type b)
    (:hlt (aw e (logior #xd4200000 (ash 1000 5))) t)       ; brk #1000
    (:ret0 (if (lisp-fn-p fn) (sa-encode (sa-epilogue b fn) e) (aenc-epilogue e frame fn)) t)
    (:nlxret (sa-encode (sa-nlxret) e) t) ; not upstream, as :nlx and :argcheck
    ((:jmp :nlx :argcheck)              ; :nlx, :argcheck: s2 is reached otherwise
          (cond ((not (eq (blk-s1 b) (blk-fallthrough b)))
                 (push (make-abr :pos (ahere e) :kind :b :target (blk-id (blk-s1 b))) *abrs*)
                 (a64-b e) t)
                (t nil)))
    (t (let ((cc (a64-jmp-code (blk-jmp-type b))) (n 1) s1 s2)
         (when (< cc 0) (error "arm64 enc: unhandled jump ~s" (blk-jmp-type b)))
         (if (eq (blk-fallthrough b) (blk-s2 b))
             (setf s1 (blk-s2 b) s2 (blk-s1 b) n 0)
             (setf s1 (blk-s1 b) s2 (blk-s2 b) n 1))
         (push (make-abr :pos (ahere e) :kind :bcond :target (blk-id s2)) *abrs*)
         (a64-bcond e (a64-cc-code (aref (aref *a64-jf-cc* cc) n)))
         (cond ((not (eq s1 (blk-fallthrough b)))
                (push (make-abr :pos (ahere e) :kind :b :target (blk-id s1)) *abrs*)
                (a64-b e) t)
               (t nil))))))

(defun aenc-fn (fn)
  "Encode a backend-pipelined FN to (values code-bytes symbols fixups)."
  (let* ((e (make-aenc)) (ae (make-ae :fn fn)) (*abrs* nil)
         (labels (make-hash-table)))
    (setf (aenc-es e) ae)
    (a64-framelayout ae)
    (aenc-prologue e (ae-frame ae) fn)
    (loop for b = (fn-start fn) then (blk-link b) while b do
      ;; not upstream (qbcl #11 S5): the gap a layout segment asks for
      ;; (blk-segment-gap), as amd64-encode.lisp's
      (let ((gap (a64-segment-gap b)))
        (when (plusp gap)
          (push (list :offset (ahere e) :symbol nil :kind :segment-gap :addend gap) (aenc-fixups e))
          (loop repeat (/ gap 4) do (aw e #xd503201f))))
      (setf (gethash (blk-id b) labels) (ahere e))
      (dolist (i (blk-ins b)) (aenc-ins e i))
      (aenc-plan-term e b fn (ae-frame ae)))
    ;; patch intra-function branches now that every block offset is known
    (dolist (br *abrs*)
      (let* ((pos (abr-pos br)) (tgt (gethash (abr-target br) labels))
             (disp (- tgt pos))
             (word (logior (aref (aenc-buf e) pos)
                           (ash (aref (aenc-buf e) (+ pos 1)) 8)
                           (ash (aref (aenc-buf e) (+ pos 2)) 16)
                           (ash (aref (aenc-buf e) (+ pos 3)) 24)))
             (patched (ecase (abr-kind br)
                        (:b (aenc-b-imm26 word disp))
                        (:adr (logior word (ash (logand disp 3) 29) (ash (logand (ash disp -2) #x7ffff) 5)))
                        (:bcond (aenc-bcond-imm19 word disp)))))
        (dotimes (k 4) (setf (aref (aenc-buf e) (+ pos k)) (ldb (byte 8 (* 8 k)) patched)))))
    (values (coerce (aenc-buf e) '(simple-array (unsigned-byte 8) (*)))
            (list (cons (fn-name fn) 0))
            (nreverse (aenc-fixups e)))))

;;; ------------------------------------------------------------------ data / stash
;;; The bytes+fixups twin of a64-emit-data / a64-emit-fin, feeding solder instead
;;; of `as`.  Mirrors amd64 enc-data/enc-stash: one flat blob per definition (no
;;; mach-o literal sections -- solder just needs each symbol at a known offset and
;;; the fixups pointing into it).  `:ref` pointer items become ABS64 relocations.
(defun aenc-data (d)
  "Encode a `dat` -> (values octets symbols fixups writable) for a solder obj."
  (when (dat-thread d) (error "arm64 enc: thread-local data ~a (later)" (dat-name d)))
  (let ((buf (make-octets)) (fixups '()))
    (dolist (it (dat-items d))
      (ecase (first it)
        (:int  (destructuring-bind (size value) (rest it)
                 (push-int buf (if (= size 8) (norm-i64 value)
                                   (logand value (1- (ash 1 (* 8 size)))))
                           size)))
        (:zero (dotimes (k (second it)) (vector-push-extend 0 buf)))
        (:str  (loop for b across (unescape-str (second it)) do (vector-push-extend b buf)))
        (:ref  (destructuring-bind (size name off) (rest it)
                 (unless (= size 8) (error "arm64 enc: TODO ~d-byte data ref" size))
                 ;; prefix like a64-symname so solder normalizes uniformly (_name)
                 (push (list :offset (fill-pointer buf)
                             :symbol (concatenate 'string (target-assym *target*) name)
                             :kind :abs64 :addend off)
                       fixups)
                 (push-int buf 0 8)))))
    (values (coerce buf '(simple-array (unsigned-byte 8) (*)))
            (list (cons (dat-name d) 0)) (nreverse fixups) t)))

(defun aenc-stash ()
  "Encode the fp-constant pool (*stash*) -> (values octets symbols) for a rodata
obj.  Each entry lands size-aligned under the same quoted `LfpN` name that isel's
adrp/add pool operands reference (tg-asloc = \"L\" on arm64_apple)."
  (let ((buf (make-octets)) (syms '()))
    (dotimes (i (fill-pointer *stash*))
      (destructuring-bind (bits . size) (aref *stash* i)
        (loop until (zerop (mod (fill-pointer buf) size)) do (vector-push-extend 0 buf))
        (push (cons (format nil "\"~afp~d\"" (tg-asloc) i) (fill-pointer buf)) syms)
        (push-int buf bits size)))
    (values (coerce buf '(simple-array (unsigned-byte 8) (*))) (nreverse syms))))
