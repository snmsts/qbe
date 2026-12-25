;;;; amd64-ops.lisp --- target ops for every amd64 target (target-ops.lisp)
;;;;
;;;; Not upstream QBE.  Loaded with the amd64 backend, before amd64-sbcl-ops.

(in-package #:qbe)

;;; `%h =l umulh %a, %b` / `smulh`: the high half of the unsigned / signed full
;;; product (qbcl #20).  Pure.  The one-operand mul/imul (isel-internal :xumul /
;;; :xsmul) takes RAX and leaves the product in RDX:RAX, so isel pins the first
;;; argument to RAX and takes the result from RDX; RAX is overwritten.
(define-target-op :umulh
  :il-name "umulh" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result (:w :l) :args (:same :same) :effect :pure :commutes t
  :fixed-regs ((:arg0 . +rax+) (:result . +rdx+)) :clobbers (+rax+)
  :lower :xumul)

(define-target-op :smulh
  :il-name "smulh" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result (:w :l) :args (:same :same) :effect :pure :commutes t
  :fixed-regs ((:arg0 . +rax+) (:result . +rdx+)) :clobbers (+rax+)
  :lower :xsmul)

;;; `%i =l msb %x`: the index of the highest set bit of %x (BSR), for qbcl #37's
;;; integer-length (SBCL's FIXNUM-LEN and POSITIVE-FIXNUM-LEN are a BSR).  %x
;;; must not be 0: BSR then leaves its destination as it was, an undefined
;;; value here, so the IL tests for 0 first.  Pure: moving it past that test
;;; computes a value no path uses.  The argument is a register or memory (a
;;; constant is copied to a temp first).
(define-target-op :msb
  :il-name "msb" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l) :effect :pure
  :isel (lambda (i fn)
          (let ((a (ins-arg0 i)))
            (if (and (tmp-p a) (not (rslot a)))
                (sel-emit i fn)
                (let ((tm (newtmp "isel" :l fn)))
                  (emit :msb :l (ins-to i) tm nil)
                  (emit :copy :l tm a nil)
                  (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))))))
  :emit "bsrq %L0, %="
  :encode (lambda (e i) (sse-op e nil #xbd (ins-to i) (ins-arg0 i) 1)))

;;; `%n =l ctz %x`: the number of trailing zero bits of %x, 64 when %x is 0
;;; (qbcl #41: SBCL's COUNT-TRAILING-ZEROS, x86-64/arith.lisp: mov res, 64;
;;; tzcnt res, arg).  TZCNT gives 64 for 0; on a CPU without BMI1 the same
;;; bytes are BSF, which leaves its destination alone for 0, so the 64
;;; stays: right on both, as stock's, and only if the destination is not
;;; %x's register.  isel pins the destination to RDX, loaded with 64 first
;;; (RDX live from there to the copy out, so %x is never in it), then the
;;; isel-internal xtzcnt (tzcnt %x into RDX), then the copy out of RDX
;;; (which rega usually coalesces).  Pure.
(define-target-op :xtzcnt
  :il-name "xtzcnt" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result nil :args (:l) :effect :writes-state
  :emit (lambda (i e)
          (es-out e "~Ctzcntq %~a, %rdx~%" (tab-char) (regtoa (reg-id (ins-arg0 i)) +slong+)))
  :encode (lambda (e i) (sse-op e #xf3 #xbc (rg +rdx+) (ins-arg0 i) 1)))

(define-target-op :ctz
  :il-name "ctz" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l) :effect :pure
  :isel (lambda (i fn)
          (let ((a (ins-arg0 i)) (rdx (rg +rdx+)))
            ;; isel emits backwards: the copy out, the tzcnt, the 64, then
            ;; (a constant or a fast local's address) %x's temp
            (emit :copy :l (ins-to i) rdx nil)
            (if (and (tmp-p a) (not (rslot a)))
                (progn (emit :xtzcnt :l nil a nil)
                       (emit :copy :l rdx (getcon 64 fn) nil))
                (let ((tm (newtmp "isel" :l fn)))
                  (emit :xtzcnt :l nil tm nil)
                  (emit :copy :l rdx (getcon 64 fn) nil)
                  (emit :copy :l tm a nil)
                  (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))))))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: ctz reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: ctz reached the encoder (isel lowers it)")))

;;; `%q =l udiv2 (%hi, %lo, %d)`, `%r =l asmval %q, 1`: the unsigned 128-bit
;;; %hi:%lo divided by %d, the quotient and (the second result, RDX) the
;;; remainder -- one `div` (qbcl #41: SBCL's BIGNUM-FLOOR, mov rdx, hi; mov
;;; rax, lo; div divisor).  The quotient must fit a word (%hi < %d), as the
;;; instruction needs (else #DE), and as SBCL's callers guarantee.  isel puts
;;; %hi in RDX and %lo in RAX, divides with the isel-internal xdiv and copies
;;; the quotient out of RAX.  RDX is used after the div: by asmval's copy of
;;; the remainder, or, without one, by a use this isel marks (sel-divrem's
;;; way of keeping RDX's load before the div).  asmval is an amd64_sbcl op, so
;;; the remainder is there only.
(define-target-op :udiv2
  :il-name "udiv2" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l :l :l) :list-args t :effect :writes-state :second-result 3
  :isel (lambda (i fn)
          (let* ((hi (ins-arg0 i)) (lo (ins-arg1 i)) (d (first (ins-xargs i)))
                 (dt (if (and (tmp-p d) (not (rslot d))) d (newtmp "isel" :l fn))))
            ;; backwards: the quotient out of RAX, RDX's use, the div, RAX and
            ;; RDX loaded, the divisor's temp
            (emit :copy :l (ins-to i) (rg +rax+) nil)
            (unless *second-result-copied* (emit :copy :l nil (rg +rdx+) nil))
            (emit :xdiv :l nil dt nil)
            (emit :copy :l (rg +rax+) lo nil)
            (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))
            (emit :copy :l (rg +rdx+) hi nil)
            (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))
            (unless (eq dt d)
              (emit :copy :l dt d nil)
              (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: udiv2 reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: udiv2 reached the encoder (isel lowers it)")))

;;; `%r =l rotr %x, %n`: %x rotated right by %n (mod 64) -- ror (qbcl #41,
;;; decision 268: SBCL's ROTATE-RIGHT-WORD).  A constant count is the
;;; immediate; another is RCX, as isel does for the shifts (sel-shift: the
;;; count copied into RCX before, RCX marked used after).  Pure.
(define-target-op :rotr
  :il-name "rotr" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l :l) :effect :pure
  :isel (lambda (i fn)
          (if (con-p (ins-arg1 i))
              (sel-emit i fn)
              (let ((amt (ins-arg1 i)) (ic (copy-ins i)))
                (setf (ins-arg1 ic) (rg +rcx+))
                (emit :copy :w nil (rg +rcx+) nil)
                (emiti ic)
                (emit :copy :w (rg +rcx+) amt nil)
                (setf (ins-arg0 ic) (fixarg (ins-arg0 ic) :copy :l fn)))))
  :emit "-rorq %B1, %="
  :encode (lambda (e i) (enc-shift e i 1)))

;;; `%r =l bswap %x`: %x's bytes reversed -- bswap (qbcl #41, decision 268:
;;; SBCL's REVERSE-BITS-64 starts with one).  Two-address: the copy into
;;; the result first.  Pure.
(define-target-op :bswap
  :il-name "bswap" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l) :effect :pure
  :emit "-bswapq %="
  :encode (lambda (e i)
            (enc-copy e (ins-to i) (ins-arg0 i) :l)
            (let ((dr (rhw (ins-to i))))
              (maybe-rex e 1 0 0 (ash dr -3))
              (e8 e #x0F) (e8 e (+ #xC8 (logand dr 7))))))

;;; `%r =l shrd (%lo, %hi, N)`: the low word of %hi:%lo shifted right by the
;;; constant N, 1..63 -- (lo >> N) | (hi << (64 - N)), shrd (qbcl #41,
;;; decision 268: SBCL's ASH-RIGHT-TWO-WORDS, ASH-RIGHT-C/S128=>SIGNED).  A
;;; count that is not constant is refused (shrd by CL with the result in
;;; %hi's register has no one-instruction form; the IL shifts instead).  isel
;;; lowers it to the isel-internal xshrd: to, %lo, %hi, N in its xargs.  Its
;;; emitter is stock's: shrd into the result after copying %lo there, or,
;;; when the result is %hi's register, shld by 64 - N into it.  Pure in
;;; value, but declared :writes-state as udiv2 is: a list op's xargs are
;;; the xarg instructions before it, and a pure one could be dropped or
;;; moved by gcm without them (an unused shrd left them: "an xarg not
;;; followed by the list op it belongs to").  xshrd, after isel, is pure.
(define-target-op :xshrd
  :il-name "xshrd" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l :l) :effect :pure
  :emit (lambda (i e)
          (let* ((to (ins-to i)) (lo (ins-arg0 i)) (hi (ins-arg1 i))
                 (n (con-rawbits (first (ins-xargs i))))
                 (s (es-stream e)))
            (flet ((r (x) (regtoa (reg-id x) +slong+)))
              (cond ((and (ref= to hi) (not (ref= to lo)))
                     (format s "~Cshldq $~d, %~a, %~a~%" (tab-char) (- 64 n) (r lo) (r to)))
                    (t (be-emitcopy to lo :l e)
                       (format s "~Cshrdq $~d, %~a, %~a~%" (tab-char) n (r hi) (r to)))))))
  :encode (lambda (e i)
            (let* ((to (ins-to i)) (lo (ins-arg0 i)) (hi (ins-arg1 i))
                   (n (con-rawbits (first (ins-xargs i)))))
              (multiple-value-bind (src op cnt)
                  (if (and (ref= to hi) (not (ref= to lo)))
                      (values lo #xA4 (- 64 n))
                      (progn (enc-copy e to lo :l) (values hi #xAC n)))
                (let ((dr (rhw to)) (sr (rhw src)))
                  (maybe-rex e 1 (ash sr -3) 0 (ash dr -3))
                  (e8 e #x0F) (e8 e op) (e8 e (modrm 3 sr dr)) (e8 e cnt))))))

(define-target-op :shrd
  :il-name "shrd" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l :l :l) :list-args t :effect :writes-state
  :isel (lambda (i fn)
          (let ((n (first (ins-xargs i))))
            (unless (and (con-bits-p n) (<= 1 (con-rawbits n) 63))
              (error "qbe: shrd needs a constant count 1..63, not ~s" n))
            ;; backwards: the xshrd, then (a constant or a fast local's
            ;; address) %hi's temp -- shrd's source must be a register;
            ;; %lo is copied into the result, anything a copy takes
            (let* ((hi (ins-arg1 i))
                   (ht (if (and (tmp-p hi) (not (rslot hi))) hi (newtmp "isel" :l fn)))
                   (ic (make-ins :op :xshrd :cls :l :to (ins-to i) :arg0 (ins-arg0 i) :arg1 ht
                                 :xargs (list n))))
              (emiti ic)
              (setf (ins-arg0 ic) (fixarg (ins-arg0 ic) :copy :l fn))
              (unless (eq ht hi)
                (emit :copy :l ht hi nil)
                (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))))))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: shrd reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: shrd reached the encoder (isel lowers it)")))

;;; `xregdef` (isel-internal, qbcl #41): writes its result register and emits
;;; nothing.  An instruction that writes hard registers it does not read
;;; (cpuid's EBX, EDX) is preceded by one per register and followed by a copy
;;; out of each (or a use): rega then holds the register busy from the
;;; xregdef to the copy out, so no value is kept in it across the
;;; instruction.  (rega counts the registers of an operand as no use, and a
;;; write as a definition only through an instruction's result.  After the
;;; instruction instead, they let a parameter that arrived in RDX stay there
;;; across cpuid.)
(define-target-op :xregdef
  :il-name "xregdef" :targets ("amd64_sbcl") :result :l :args () :effect :writes-state
  :emit (lambda (i e) (declare (ignore i e)))
  :encode (lambda (e i) (declare (ignore e i))))

(define-target-op :xcpuid
  :il-name "xcpuid" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :emit "cpuid"
  :encode (lambda (e i) (declare (ignore i)) (e8 e #x0F) (e8 e #xA2)))

(define-target-op :xcpuidtsc
  :il-name "xcpuidtsc" :targets ("amd64_sbcl") :result nil :args () :effect :writes-state
  :emit (lambda (i e) (declare (ignore i)) (es-out e "~Ccpuid~%~Crdtsc~%" (tab-char) (tab-char)))
  :encode (lambda (e i) (declare (ignore i)) (e8 e #x0F) (e8 e #xA2) (e8 e #x0F) (e8 e #x31)))

(defun sel-regs-written (outs inputs)
  "Emit (backwards: call it right after emitting the instruction) an xregdef
of each register of OUTS the instruction writes but does not read (not in
INPUTS, whose copies into them come before it and define them)."
  (dolist (r outs) (unless (member r inputs) (emit :xregdef :l (rg r) nil nil))))

;;; `%lo =l rdtsc`, `%hi =l asmval %lo, 1`: the time-stamp counter, after a
;;; cpuid with leaf 0 (qbcl #41: SBCL's %READ-CYCLE-COUNTER, x86-64/system.lisp:
;;; xor eax, eax; cpuid; rdtsc; the low half from RAX, the high from RDX).
;;; RBX and RCX are written too (cpuid).  amd64_sbcl only.
(define-target-op :rdtsc
  :il-name "rdtsc" :targets ("amd64_sbcl") :result :l :args () :effect :writes-state
  :second-result 3
  :isel (lambda (i fn)
          ;; backwards: the copies out (asmval's of RDX, sel-asmval's), uses
          ;; of the other written registers, the instruction, the xregdefs
          ;; of the written ones it does not read, RAX's 0
          (emit :copy :l (ins-to i) (rg +rax+) nil)
          (unless *second-result-copied* (emit :copy :l nil (rg +rdx+) nil))
          (emit :copy :l nil (rg +rbx+) nil)
          (emit :copy :l nil (rg +rcx+) nil)
          (emit :xcpuidtsc :l nil nil nil)
          (sel-regs-written (list +rax+ +rbx+ +rcx+ +rdx+) (list +rax+))
          (emit :copy :l (rg +rax+) (getcon 0 fn) nil))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: rdtsc reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: rdtsc reached the encoder (isel lowers it)")))

;;; `%a =l cpuid (%f, %s)`, `%b / %c / %d =l asmval %a, 1 / 2 / 3`: cpuid with
;;; leaf %f, subleaf %s; EAX's result, then EBX's, ECX's, EDX's (qbcl #41:
;;; SBCL's %CPU-IDENTIFICATION, x86-64/system.lisp: mov eax, f; mov ecx, s;
;;; cpuid).  amd64_sbcl only.
(define-target-op :cpuid
  :il-name "cpuid" :targets ("amd64_sbcl") :result :l :args (:l :l) :list-args t :effect :writes-state
  :second-result (10 2 3)
  :isel (lambda (i fn)
          ;; backwards: the copy out of RAX, uses of the written registers
          ;; asmval copies not (sel-asmval's copies come after), cpuid, the
          ;; xregdefs of EBX and EDX, the inputs
          (emit :copy :l (ins-to i) (rg +rax+) nil)
          (dolist (r (list +rbx+ +rcx+ +rdx+))
            (unless (member r *second-result-copied*) (emit :copy :l nil (rg r) nil)))
          (emit :xcpuid :l nil nil nil)
          (sel-regs-written (list +rax+ +rbx+ +rcx+ +rdx+) (list +rax+ +rcx+))
          (emit :copy :l (rg +rcx+) (ins-arg1 i) nil)
          (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))
          (emit :copy :l (rg +rax+) (ins-arg0 i) nil)
          (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))
  :emit (lambda (i e) (declare (ignore i e)) (error "qbe: cpuid reached the emitter (isel lowers it)"))
  :encode (lambda (e i) (declare (ignore e i)) (error "qbe: cpuid reached the encoder (isel lowers it)")))

;;; `%n =l popcnt %x`: the number of set bits of %x -- popcnt (qbcl #41: SBCL's
;;; logcount VOPs, assembly/x86-64/arith.lisp, which test the CPU's popcnt bit
;;; first and call the LOGCOUNT routine without it).  Stock clears the result
;;; register first (xor) when it is not %x's: some CPUs take popcnt's
;;; destination for an input.  isel puts a constant %x in a temp.  Pure.
(define-target-op :popcnt
  :il-name "popcnt" :targets ("amd64_sysv" "amd64_apple" "amd64_win" "amd64_sbcl")
  :result :l :args (:l) :effect :pure
  :isel (lambda (i fn)
          (let ((a (ins-arg0 i)))
            (if (and (tmp-p a) (not (rslot a)))
                (sel-emit i fn)
                (let ((tm (newtmp "isel" :l fn)))
                  (emit :popcnt :l (ins-to i) tm nil)
                  (emit :copy :l tm a nil)
                  (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn))))))
  :emit (lambda (i e)
          (let ((to (ins-to i)) (a (ins-arg0 i)) (s (es-stream e)))
            (unless (ref= to a)
              (format s "~Cxorl %~a, %~a~%" (tab-char) (regtoa (reg-id to) +sword+) (regtoa (reg-id to) +sword+)))
            (format s "~Cpopcntq %~a, %~a~%" (tab-char) (regtoa (reg-id a) +slong+) (regtoa (reg-id to) +slong+))))
  :encode (lambda (e i)
            (let ((to (ins-to i)) (a (ins-arg0 i)))
              (unless (ref= to a)
                (let ((dr (rhw to)))
                  (maybe-rex e 0 (ash dr -3) 0 (ash dr -3))
                  (e8 e #x31) (e8 e (modrm 3 dr dr))))
              (sse-op e #xf3 #xb8 to a 1))))

;;; ---------------------------------------------------------------- saves
;;; Not upstream (qbcl #41, decision 280): a target op declared :saves-live
;;; carries in (ins-saves i) the registers rega found holding values right
;;; after it.  Its emitter and encoder put these around their own code: the
;;; GPRs pushed (in increasing id order) and popped back, the XMMs in a block
;;; below them (sub rsp, 16 n; movdqu each; ... movdqu back; add rsp).  The op
;;; may then clobber every register; nothing else in the op addresses memory
;;; through RSP (an amd64_sbcl frame's slots are RBP-relative).
(defun saves-split (i)
  (let ((regs (ins-saves i)))
    (values (remove-if (lambda (r) (>= r +xmm0+)) regs)
            (remove-if-not (lambda (r) (>= r +xmm0+)) regs))))

(defun enc-rsp-adjust (e sub n)
  "sub / add rsp, N (N > 0)."
  (e8 e #x48)
  (if (<= n 127)
      (progn (e8 e #x83) (e8 e (modrm 3 (if sub 5 0) 4)) (e8 e n))
      (progn (e8 e #x81) (e8 e (modrm 3 (if sub 5 0) 4)) (e32 e n))))

(defun enc-xmm-rsp (e op r disp)
  "movdqu (OP #x7f: store, #x6f: load) between XMM register R and [rsp+DISP]."
  (let ((hw (rhw (rg r))))
    (e8 e #xf3)
    (when (>= hw 8) (e8 e #x44))
    (e8 e #x0f) (e8 e op) (e8 e (modrm 2 (logand hw 7) 4)) (e8 e #x24) (e32 e disp)))

(defun enc-saves (e i)
  (multiple-value-bind (g x) (saves-split i)
    (dolist (r g)
      (let ((hw (rhw (rg r))))
        (when (>= hw 8) (e8 e #x41))
        (e8 e (+ #x50 (logand hw 7)))))
    (when x
      (enc-rsp-adjust e t (* 16 (length x)))
      (loop for r in x for j from 0 do (enc-xmm-rsp e #x7f r (* 16 j))))))

(defun enc-saves-trash (e i)
  "Measurement / test only: with QBE_SAVES_TRASH set, overwrite every GPR and
XMM but the global ones and the op's result right after the op, before the
restores -- what a routine that does clobber every register would leave.
A value live across the op that the saves missed then shows as wrong."
  (when (sb-ext:posix-getenv "QBE_SAVES_TRASH")
    (let ((to (and (reg-p (ins-to i)) (reg-id (ins-to i)))))
      (loop for r from +rax+ to +r15+
            unless (or (eql r to) (logbitp r (tg-rglob)))
              do (let ((hw (rhw (rg r))))      ; mov r64, imm32 (sign-extended)
                   (e8 e (if (>= hw 8) #x49 #x48)) (e8 e #xc7) (e8 e (modrm 3 0 (logand hw 7)))
                   (e32 e #x0badbad0)))
      (loop for r from +xmm0+ below +xmm15+
            unless (eql r to)
              do (let ((hw (rhw (rg r))))      ; pcmpeqd xmm, xmm: all ones
                   (e8 e #x66)
                   (when (>= hw 8) (e8 e #x45))
                   (e8 e #x0f) (e8 e #x76) (e8 e (modrm 3 (logand hw 7) (logand hw 7))))))))

(defun enc-restores (e i)
  (enc-saves-trash e i)
  (multiple-value-bind (g x) (saves-split i)
    (when x
      (loop for r in x for j from 0 do (enc-xmm-rsp e #x6f r (* 16 j)))
      (enc-rsp-adjust e nil (* 16 (length x))))
    (dolist (r (reverse g))
      (let ((hw (rhw (rg r))))
        (when (>= hw 8) (e8 e #x41))
        (e8 e (+ #x58 (logand hw 7)))))))

(defun emit-saves (i e)
  (let ((s (es-stream e)))
    (multiple-value-bind (g x) (saves-split i)
      (dolist (r g) (format s "~Cpushq %~a~%" (tab-char) (regtoa r +slong+)))
      (when x
        (format s "~Csubq $~d, %rsp~%" (tab-char) (* 16 (length x)))
        (loop for r in x for j from 0 do (format s "~Cmovdqu %~a, ~d(%rsp)~%" (tab-char) (regtoa r +slong+) (* 16 j)))))))

(defun emit-restores (i e)
  (let ((s (es-stream e)))
    (multiple-value-bind (g x) (saves-split i)
      (when x
        (loop for r in x for j from 0 do (format s "~Cmovdqu ~d(%rsp), %~a~%" (tab-char) (* 16 j) (regtoa r +slong+)))
        (format s "~Caddq $~d, %rsp~%" (tab-char) (* 16 (length x))))
      (dolist (r (reverse g)) (format s "~Cpopq %~a~%" (tab-char) (regtoa r +slong+))))))
