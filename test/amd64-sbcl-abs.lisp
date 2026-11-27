;;;; amd64-sbcl-abs.lisp --- `abs $name` constants (qbcl fasl step 3), vs `as`
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-sbcl-abs.lisp
;;;;
;;;; An `abs $name` constant is a 32-bit integer fixed at load time (ir.lisp
;;;; con).  On amd64_sbcl the encoder writes it as a 4-byte field, left 0, with
;;;; an (:offset :symbol :kind :abs32 :addend) fixup.  Each case here is checked
;;;; against `as` on BOTH the .text bytes and the relocation list (readelf -rW:
;;;; offset, symbol, addend; R_X86_64_32S and R_X86_64_32 are both :abs32, which
;;;; of the two `as` picks depends only on the operand size).  The bytes alone
;;;; cannot see a dropped symbol, since `as` leaves the field 0 too (qbcl
;;;; docs/fasl-path-design.md 1.5).
;;;;   1. IL functions with every form isel keeps as a field: ALU / cmp / test
;;;;      immediates, copy, store values, displacements (base, index, both),
;;;;      a frame slot as the base, the asm-routine call and the `lispretasm`
;;;;      jump; and the forms isel
;;;;      puts in a register first (load/store address, byte store, mul).
;;;;   2. Encoder entries IL does not reach: cmp $s, mem; pushq $s through the
;;;;      public enc-abs32; an absolute s(,%rbx,1); store-imm over base+index+
;;;;      disp (two fields); movq $s, %r13; and the plain-symbol operands that
;;;;      used to lose their symbol ($foo(%rbx), $foo+8(,%rdi,1)).
;;;;   3. Every other target refuses `abs` in isel with a clear error.
;;;;   4. The IL printer writes `abs $s` and it parses back to the same con.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

;;; A test-only target op `tasmcall abs $routine, %x` that isel turns into an
;;; assembly-routine call (amd64-sbcl.lisp asmcall-mask), the way qbcl's
;;; generic arithmetic does: its displacement is the abs con itself.
(register-target-op :test-asmcall
  :il-name "tasmcall" :targets '("amd64_sbcl") :result :l :args '(:l :l)
  :effect :barrier
  :isel (lambda (i fn)
          (emit :copy :l (ins-to i) (rg +rdi+) nil)
          (emit :call :l nil (ins-arg0 i) (make-call-ref (asmcall-mask 1)))
          (emit :copy :l (rg +rdi+) (ins-arg1 i) nil)
          (setf (ins-arg0 (car *emitted*)) (fixarg (ins-arg0 (car *emitted*)) :copy :l fn)))
  :emit (lambda (i e) (declare (ignore e)) (error "tasmcall reached emit: ~s" i))
  :encode (lambda (e i) (declare (ignore e)) (error "tasmcall reached the encoder: ~s" i)))

(defparameter *abs-module* "
export function l $addl(l %x) {
@s
  %r =l add %x, abs $s
  ret %r
}
export function l $addoff(l %x) {
@s
  %a =l add abs $s, 8
  %r =l add %x, %a
  ret %r
}
export function l $subl(l %x, l %y) {
@s
  %t =l add %x, %y
  %r =l sub %t, abs $s
  ret %r
}
export function l $subrev(l %x) {
@s
  %r =l sub abs $s, %x
  ret %r
}
export function w $andw(w %x) {
@s
  %r =w and %x, abs $s
  ret %r
}
export function l $orl(l %x, l %y) {
@s
  %t =l add %x, %y
  %r =l or %t, abs $s
  ret %r
}
export function w $xorw(w %x, w %y) {
@s
  %t =w add %x, %y
  %r =w xor %t, abs $s
  ret %r
}
export function w $cmpl(l %x) {
@s
  %c =w ceql %x, abs $s
  jnz %c, @a, @b
@a
  ret 1
@b
  ret 2
}
export function w $cmpw(w %x) {
@s
  %c =w csltw abs $s, %x
  ret %c
}
export function w $testl(l %x) {
@s
  %t =l and %x, abs $s
  jnz %t, @a, @b
@a
  ret 1
@b
  ret 2
}
export function l $copyl() {
@s
  ret abs $s
}
export function w $copyw() {
@s
  %r =w copy abs $s
  ret %r
}
export function $stores(l %p) {
@s
  storel abs $s, %p
  %q =l add %p, 8
  storew abs $t, %q
  ret
}
export function l $disp(l %p, l %i) {
@s
  %a =l add %p, abs $s
  %v =l load %a
  %m =l mul %i, 8
  %b =l add %m, abs $t
  %w =l load %b
  %c =l add %p, %m
  %d =l add %c, abs $u
  %e =l add %d, 16
  %y =l load %e
  %z =l add %v, %w
  %z2 =l add %z, %y
  ret %z2
}
export function $stdisp(l %p, l %i, l %x) {
@s
  %a =l add %p, abs $s
  storel %x, %a
  %m =l mul %i, 4
  %c =l add %p, %m
  %d =l add %c, abs $t
  %e =l add %d, 8
  storew %x, %e
  ret
}
export function l $slotdisp(l %i, l %x) {
@s
  %p =l alloc8 32
  %a =l add %p, abs $s
  storel %x, %a
  %b =l add %p, 8
  %c =l add %b, abs $t
  %v =l load %c
  ret %v
}
export function l $inreg(l %p, l %x) {
@s
  %v =l load abs $s
  storel %x, abs $t
  storeb abs $u, %p
  %m =l mul %x, abs $w
  %r =l add %v, %m
  ret %r
}
export lisp function l $asmc(l %x) {
@s
  %r =l tasmcall abs $routine, %x
  ret %r
}
export lisp function $retasm(l %x) {
@s
  lispsetreg 4, %x
  lispretasm abs $mvret
  ret
}
")

;;; ------------------------------------------------------------- the oracle
(defvar *dir*
  (let ((d (namestring (merge-pathnames (format nil "qbe-cl-abs-~d/" (sb-unix:unix-getpid)) (uiop:temporary-directory)))))
    (ensure-directories-exist d) d))

(defun read-octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8))))
      (read-sequence v s) v)))

(defun split-ws (line)
  (let ((out '()) (cur '()))
    (loop for ch across line do
      (if (member ch '(#\Space #\Tab))
          (when cur (push (coerce (nreverse cur) 'string) out) (setf cur '()))
          (push ch cur)))
    (when cur (push (coerce (nreverse cur) 'string) out))
    (nreverse out)))

(defun parse-relocs (text)
  "readelf -rW lines -> ((offset type symbol addend) ...)."
  (let ((out '()))
    (with-input-from-string (s text)
      (loop for line = (read-line s nil) while line do
        (let ((f (split-ws line)))
          (when (and (>= (length f) 5) (search "R_X86_64_" (third f)))
            ;; offset info type value name [+|- addend]
            (let* ((off (parse-integer (first f) :radix 16))
                   (type (third f)) (name (fifth f))
                   (addend (if (>= (length f) 7)
                               (* (if (string= (sixth f) "-") -1 1)
                                  (parse-integer (seventh f) :radix 16))
                               0)))
              (push (list off type name addend) out))))))
    (sort (nreverse out) #'< :key #'first)))

(defun as-image (asm tag)
  "Assemble ASM: (values .text-bytes relocations)."
  (let ((sf (format nil "~a~a.s" *dir* tag)) (of (format nil "~a~a.o" *dir* tag))
        (bf (format nil "~a~a.bin" *dir* tag)))
    (with-open-file (o sf :direction :output :if-exists :supersede)
      (write-string asm o)
      (format o "~%.section .note.GNU-stack,\"\",@progbits~%"))
    (uiop:run-program (list "as" sf "-o" of) :error-output :string)
    (uiop:run-program (list "objcopy" "--only-section=.text" "-O" "binary" of bf))
    (values (read-octets bf)
            (parse-relocs (uiop:run-program (list "readelf" "-rW" of) :output :string)))))

(defun reloc-kind (type)
  (cond ((member type '("R_X86_64_32S" "R_X86_64_32") :test #'string=) :abs32)
        ((string= type "R_X86_64_PC32") :pc32)
        ((string= type "R_X86_64_PLT32") :plt32)
        (t (intern type :keyword))))

(defun our-relocs (fixups)
  (sort (loop for f in fixups
              when (member (getf f :kind) '(:abs32 :pc32 :plt32))
                collect (list (getf f :offset) (getf f :kind) (getf f :symbol) (getf f :addend)))
        #'< :key #'first))

(defvar *pass* 0)
(defvar *fails* '())
(defvar *types* '() "(label . as relocation types) for the log")

(defun check (label bytes fixups asm &key (want-abs 1))
  "Compare BYTES/FIXUPS with `as` on ASM.  WANT-ABS: the least number of
:abs32 fixups the case must have (so a case cannot pass by losing them all)."
  (handler-case
      (multiple-value-bind (ab ar) (as-image asm (remove-if-not #'alphanumericp label))
        (let ((theirs (mapcar (lambda (r) (list (first r) (reloc-kind (second r)) (third r) (fourth r))) ar))
              (ours (our-relocs fixups)))
          (push (cons label (mapcar #'second ar)) *types*)
          (cond ((not (equalp ab bytes))
                 (push (format nil "~a: bytes differ~%    ours ~{~2,'0x~^ ~}~%    as   ~{~2,'0x~^ ~}"
                               label (coerce bytes 'list) (coerce ab 'list))
                       *fails*))
                ((not (equal ours theirs))
                 (push (format nil "~a: relocations differ~%    ours ~s~%    as   ~s" label ours theirs)
                       *fails*))
                ((< (count :abs32 ours :key #'second) want-abs)
                 (push (format nil "~a: expected at least ~d :abs32 fixups, got ~s" label want-abs ours)
                       *fails*))
                (t (incf *pass*)
                   (format t "~&  ok   ~a  ~{~a~^ ~}~%" label
                           (mapcar (lambda (r) (format nil "~a@~d" (second r) (first r))) ar))))))
    (error (c) (push (format nil "~a: ERR ~a" label c) *fails*))))

;;; ------------------------------------------------------- 1. IL functions
(defparameter *want-abs*
  '(("addl" . 1) ("addoff" . 1) ("subl" . 1) ("subrev" . 1) ("andw" . 1) ("orl" . 1)
    ("xorw" . 1) ("cmpl" . 1) ("cmpw" . 1) ("testl" . 1) ("copyl" . 1) ("copyw" . 1)
    ("stores" . 2) ("disp" . 3) ("stdisp" . 2) ("slotdisp" . 2) ("inreg" . 4) ("asmc" . 1) ("retasm" . 1)))

(format t "~&--- IL on amd64_sbcl~%")
(let ((*target* *amd64-sbcl-target*))
  (dolist (fn (module-funcs (parse-string *abs-module*)))
    (let ((name (fn-name fn)))
      (handler-case
          (progn
            (be-backend-pipeline fn)
            (multiple-value-bind (code syms fixups) (enc-fn fn)
              (declare (ignore syms))
              (reset-stash)
              (check name code fixups
                     (with-output-to-string (s) (be-emit-fn fn s 0))
                     :want-abs (or (cdr (assoc name *want-abs* :test #'string=)) 1))))
        (error (c) (push (format nil "~a: ERR ~a" name c) *fails*))))))

;;; ------------------------------------------------ 2. encoder entries
(format t "~&--- encoder entries~%")
(defun abs-con (name &optional (off 0)) (make-con :kind :addr :symname name :symtype (list :abs) :off off))
(defun sym-con (name &optional (off 0)) (make-con :kind :addr :symname name :off off))

(defun direct (label as-text thunk &key (want-abs 1))
  (let ((e (make-enc :es nil)))
    (funcall thunk e)
    (check label (coerce (enc-buf e) '(simple-array (unsigned-byte 8) (*)))
           (reverse (enc-fixups e)) (format nil "	.text~%	~a~%" as-text)
           :want-abs want-abs)))

(direct "cmpl $s, 4(%rax)" "cmpl $s, 4(%rax)"
        (lambda (e) (enc-ins e (make-ins :op :xcmp :cls :w :arg0 (abs-con "s")
                                         :arg1 (make-mem :base (rg +rax+) :offset (make-con :kind :bits :value 4))))))
(direct "cmpq $s+8, -16(%rbp,%rcx,8)" "cmpq $s+8, -16(%rbp,%rcx,8)"
        (lambda (e) (enc-ins e (make-ins :op :xcmp :cls :l :arg0 (abs-con "s" 8)
                                         :arg1 (make-mem :base (rg +rbp+) :index (rg +rcx+) :scale 8
                                                         :offset (make-con :kind :bits :value -16))))))
(direct "pushq $s (enc-abs32)" "pushq $s"
        (lambda (e) (e8 e #x68) (enc-abs32 e (abs-con "s"))))
(direct "pushq $1234 (enc-abs32, integer)" "pushq $1234"
        (lambda (e) (e8 e #x68) (enc-abs32 e 1234)) :want-abs 0)
(direct "movq s(,%rbx,1), %rax" "movq s(,%rbx,1), %rax"
        (lambda (e) (enc-rm-mem e (rhw (rg +rax+))
                                (make-mem :offset (abs-con "s") :index (rg +rbx+) :scale 1) 1 '(#x8b))))
(direct "movq s, %rax (absolute)" "movq s, %rax"
        (lambda (e) (enc-rm-mem e (rhw (rg +rax+)) (abs-con "s") 1 '(#x8b))))
(direct "movq $s, t+8(%rax,%rcx,4)" "movq $s, t+8(%rax,%rcx,4)"
        (lambda (e) (enc-ins e (make-ins :op :storel :cls :w :arg0 (abs-con "s")
                                         :arg1 (make-mem :base (rg +rax+) :index (rg +rcx+) :scale 4
                                                         :offset (abs-con "t" 8)))))
        :want-abs 2)
(direct "movl $s, (%r12)" "movl $s, (%r12)"
        (lambda (e) (enc-ins e (make-ins :op :storew :cls :w :arg0 (abs-con "s")
                                         :arg1 (make-mem :base (rg +r12+))))))
(direct "testq $s, %rcx" "testq $s, %rcx"
        (lambda (e) (enc-ins e (make-ins :op :xtest :cls :l :arg0 (rg +rcx+) :arg1 (abs-con "s")))))
;; test imm, mem: an and tested against 0 whose operand was spilled (qbcl
;; run188: 52 components fell back on "enc: TODO test")
(direct "testq $3, -16(%rbp)" "testq $3, -16(%rbp)"
        (lambda (e) (enc-ins e (make-ins :op :xtest :cls :l :arg0 (make-con :kind :bits :value 3)
                                         :arg1 (make-mem :base (rg +rbp+) :offset (make-con :kind :bits :value -16)))))
        :want-abs 0)
(direct "testl $15, 8(%r12)" "testl $15, 8(%r12)"
        (lambda (e) (enc-ins e (make-ins :op :xtest :cls :w :arg0 (make-mem :base (rg +r12+) :offset (make-con :kind :bits :value 8))
                                         :arg1 (make-con :kind :bits :value 15))))
        :want-abs 0)
(direct "testl $s, %eax" "testl $s, %eax"
        (lambda (e) (enc-ins e (make-ins :op :xtest :cls :w :arg0 (abs-con "s") :arg1 (rg +rax+)))))
(direct "addq $s, %rax" "addq $s, %rax"
        (lambda (e) (enc-ins e (make-ins :op :add :cls :l :to (rg +rax+) :arg0 (rg +rax+) :arg1 (abs-con "s")))))
(direct "subq $s, %r9" "subq $s, %r9"
        (lambda (e) (enc-ins e (make-ins :op :sub :cls :l :to (rg +r9+) :arg0 (rg +r9+) :arg1 (abs-con "s")))))
(direct "movq $s, %rax" "movq $s, %rax"
        (lambda (e) (enc-ins e (make-ins :op :copy :cls :l :to (rg +rax+) :arg0 (abs-con "s")))))
(direct "movq $s, %r13 (setthread)" "movq $s, %r13"
        (lambda (e) (enc-to-glob e (abs-con "s") +r13+)))
;; plain symbols beside a base or index register: the symbol used to be
;; dropped (and with a base, the field shrunk); now as `as` -- R_X86_64_32S
(direct "movq foo(%rbx), %rax (plain symbol)" "movq foo(%rbx), %rax"
        (lambda (e) (enc-rm-mem e (rhw (rg +rax+))
                                (make-mem :offset (sym-con "foo") :base (rg +rbx+)) 1 '(#x8b))))
(direct "movq foo+8(,%rdi,1), %rax (plain symbol)" "movq foo+8(,%rdi,1), %rax"
        (lambda (e) (enc-rm-mem e (rhw (rg +rax+))
                                (make-mem :offset (sym-con "foo" 8) :index (rg +rdi+) :scale 1) 1 '(#x8b))))
(direct "movq foo(,%rdi,1), %rax (plain symbol)" "movq foo(,%rdi,1), %rax"
        (lambda (e) (enc-rm-mem e (rhw (rg +rax+))
                                (make-mem :offset (sym-con "foo") :index (rg +rdi+) :scale 1) 1 '(#x8b))))
(direct "movq foo(%rip), %rax (plain symbol, unchanged)" "movq foo(%rip), %rax"
        (lambda (e) (enc-rm-mem e (rhw (rg +rax+)) (sym-con "foo") 1 '(#x8b))) :want-abs 0)

;;; ------------------------------------------- 3. the other targets refuse
(format t "~&--- other targets~%")
(defparameter *refuse-il* "
export function l $f(l %x) {
@s
  %r =l add %x, abs $s
  ret %r
}
")
(flet ((refuses (label thunk)
         (handler-case (progn (funcall thunk)
                              (push (format nil "~a: abs was not refused" label) *fails*))
           (error (c)
             (let ((m (princ-to-string c)))
               (if (search "abs" m)
                   (progn (incf *pass*) (format t "~&  ok   ~a refuses: ~a~%" label m))
                   (push (format nil "~a: refused, but not clearly: ~a" label m) *fails*)))))))
  (dolist (tg (list *amd64-sysv-target* *amd64-apple-target* *amd64-win-target*))
    (let ((tg tg))
      (refuses (target-name tg) (lambda () (be-emit-module (parse-string *refuse-il*) tg)))))
  (dolist (tg (list *arm64-apple-target* *arm64-elf-target* *arm64-win-target*))
    (let ((tg tg))
      (refuses (target-name tg) (lambda () (a64-be-emit-module (parse-string *refuse-il*) tg)))))
  (refuses "rv64" (lambda () (rv64-emit-module (parse-string *refuse-il*) *rv64-target*)))
  (refuses "wasm" (lambda () (wa-emit-module (parse-string *refuse-il*)))))

;;; -------------------------------------------- 4. print / parse round trip
(format t "~&--- printer~%")
(let* ((fn (first (module-funcs (parse-string *refuse-il*))))
       (c (ins-arg1 (find :add (blk-ins (fn-start fn)) :key #'ins-op)))
       (text (with-output-to-string (s) (print-con (abs-con "s" 8) s)))
       (back (ins-arg1 (find :add (blk-ins (fn-start (first (module-funcs
               (parse-string (format nil "function l $g(l %x) {~%@s~%  %r =l add %x, ~a~%  ret %r~%}~%"
                                     (with-output-to-string (s) (print-con c s))))))))
                           :key #'ins-op))))
  (if (and (string= text "abs $s+8") (search "abs $s" (print-fn-to-string fn))
           (abscon-p back) (string= (con-symname back) "s") (zerop (con-off back)))
      (progn (incf *pass*) (format t "~&  ok   print/parse: ~a~%" text))
      (push (format nil "print/parse: ~s ~s" text back) *fails*)))

(format t "~&as relocation types: ~{~a~^; ~}~%"
        (loop for (l . ts) in (reverse *types*) when ts collect (format nil "~a ~{~a~^,~}" l ts)))
(format t "~&~a  (~d pass, ~d fail)~%"
        (if (null *fails*) "=== abs: ALL MATCH as (bytes + relocations) ===" "=== SOME DIFFER ===")
        *pass* (length *fails*))
(dolist (x (reverse *fails*)) (format t "  FAIL ~a~%" x))
(when (null *fails*) (uiop:delete-directory-tree (pathname *dir*) :validate t))  ; kept on failure
(uiop:quit (if (null *fails*) 0 1))
