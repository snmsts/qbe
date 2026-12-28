;;;; amd64-win.lisp --- the amd64_win target: assembler dialect, the Win64 rules
;;;; that distinguish it from SysV, and (given an x86_64 Windows cc) end-to-end
;;;; native execution.
;;;;
;;;; usage:  ros -Q run -- --script test/amd64-win.lisp
;;;;
;;;; test/winabi.lisp already pins the ABI lowering down against
;;;; `qbe -t amd64_win -dA` (180/180 functions), and
;;;; test/amd64-win-corpus-e2e.lisp runs the corpus.  What neither of them
;;;; covers is what this file is for:
;;;;
;;;;   1. the assembler dialect -- bare `L` local labels, no ELF symbol-size
;;;;      footer, no GNU-stack note, no `@plt`.  Each check has a SysV twin so
;;;;      the ELF side cannot be refactored away with it.
;;;;   2. the Win64 vararg prologue -- the argument registers are spilled into
;;;;      the CALLER's shadow space, before the frame is even pushed.
;;;;   3. extern symbol addresses through a COFF `.refptr` COMDAT.  QBE itself
;;;;      dies here for amd64_win; the corpus therefore cannot measure it, and
;;;;      neither can the -dA oracle (it dumps a pass that runs before isel).
;;;;   4. that the aggregate rules -- 8 bytes in a register, anything else
;;;;      copied and passed by pointer -- agree with a real C compiler, and that
;;;;      the result runs.
;;;;
;;;; 1-3 are textual and run on any host.  4 needs an x86_64 Windows cc (set
;;;; AMD64_CC; on an ARM64 host both it and its output go through the OS's x64
;;;; emulation) and self-skips without one.
(require :asdf)
(require :sb-posix)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(defpackage #:qbe-amd64-win (:use #:cl)) (in-package #:qbe-amd64-win)

(defvar *pass* 0) (defvar *fail* 0) (defvar *skip* 0)

(defun ok (name &rest args)
  (incf *pass*) (format t "~&  ok   ~a~@[ => ~a~]~%" name (car args)))
(defun bad (name fmt &rest args)
  (incf *fail*) (format t "~&  FAIL ~a: ~?~%" name fmt args))

(defun win-asm (src)
  (qbe:be-emit-module (qbe:parse-string src) qbe:*amd64-win-target*))
(defun sysv-asm (src)
  (qbe:be-emit-module (qbe:parse-string src) qbe:*amd64-sysv-target*))

;;; --------------------------------------------------------------- fixtures
(defparameter *loop-sum* "
export function w $loopsum() {
@start
	jmp @loop
@loop
	%i =w phi @start 0, @body %i1
	%s =w phi @start 0, @body %s1
	%c =w csltw %i, 10
	jnz %c, @body, @end
@body
	%s1 =w add %s, %i
	%i1 =w add %i, 1
	jmp @loop
@end
	ret %s
}
")

;; three integer args: RCX/RDX/R8 on Windows, RDI/RSI/RDX on SysV -- the same
;; function is a boundary test for both conventions.
(defparameter *addmul* "
export function w $addmul(w %a, w %b, w %c) {
@start
	%t =w add %a, %b
	%r =w mul %t, %c
	ret %r
}
")

;; the fp constants must survive GVN, so they have to meet a non-constant
;; operand -- hence the double parameter and the C driver.
(defparameter *fp-pool* "
export function w $scale(d %x) {
@start
	%a =d mul %x, d_10.0
	%b =d add %a, d_2.5
	%i =w dtosi %b
	ret %i
}
")

(defparameter *extern-ref* "
export function l $get_addr() {
@start
	%p =l copy extern $myglobal
	ret %p
}
export function w $get_val() {
@start
	%p =l copy extern $myglobal
	%v =w loadw %p
	ret %v
}
")

(defparameter *extern-thread* "
export function l $get_tls() {
@start
	%p =l copy thread $tlsvar
	ret %p
}
")

(defparameter *vararg-callee* "
export function w $sumn(w %n, ...) {
@start
	%ap =l alloc8 32
	vastart %ap
	%s =w copy 0
	%i =w copy 0
	jmp @loop
@loop
	%c =w csltw %i, %n
	jnz %c, @body, @end
@body
	%v =w vaarg %ap
	%s =w add %s, %v
	%i =w add %i, 1
	jmp @loop
@end
	ret %s
}
")

(defparameter *vararg-call* "
data $fmt = { b \"got %d and %d\", b 10, b 0 }

export function w $prints() {
@start
	call $printf(l $fmt, ..., w 42, w 7)
	ret 0
}
")

;; The Win64 aggregate rule, both sizes of it.  An 8-byte struct travels in
;; RCX by value; a 16-byte one is copied by the caller and RCX holds a pointer
;; to the copy.  Same IL either way -- the ABI pass decides -- so agreeing with
;; the C compiler on both is the whole test.
(defparameter *structs* "
type :one = { l }
type :two = { l, l }

export function l $take1(:one %s) {
@start
	%a =l load %s
	ret %a
}

export function l $take2(:two %s) {
@start
	%a =l load %s
	%p =l add %s, 8
	%b =l load %p
	%r =l add %a, %b
	ret %r
}

export function l $call2(l %x, l %y) {
@start
	%s =l alloc8 16
	storel %x, %s
	%p =l add %s, 8
	storel %y, %p
	%r =l call $ctake2(:two %s)
	ret %r
}
")

;;; ============================================ 1. assembler dialect (any host)
(format t "~&--- 1. assembler dialect ---~%")

(let ((win (win-asm *loop-sum*)) (elf (sysv-asm *loop-sum*)))
  ;; T_amd64_win.asloc is bare "L"
  (if (and (search "Lbb" win) (not (search ".Lbb" win)))
      (ok "bare `L` local labels")
      (bad "bare `L` local labels" "not in:~%~a" win))
  (if (search ".Lbb" elf) (ok "sysv still uses `.Lbb`")
      (bad "sysv still uses `.Lbb`" "not in:~%~a" elf))
  ;; amd64_winabi_emitfn calls no elf_emitfnfin, and pe_emitfin adds no note
  (if (or (search ".type" win) (search ".size" win))
      (bad "no .type/.size footer" "still present in:~%~a" win)
      (ok "no .type/.size footer"))
  (if (search ".note.GNU-stack" win)
      (bad "no .note.GNU-stack" "still present in:~%~a" win)
      (ok "no .note.GNU-stack"))
  (if (and (search ".type" elf) (search ".note.GNU-stack" elf))
      (ok "sysv still emits the ELF footer + note")
      (bad "sysv still emits the ELF footer + note" "not in:~%~a" elf))
  ;; and the loop header alignment the SysV emitter adds is absent
  (if (search ".p2align 4" win)
      (bad "no loop-header .p2align" "still present in:~%~a" win)
      (ok "no loop-header .p2align"))
  (if (search ".p2align 4" elf) (ok "sysv still aligns loop headers")
      (bad "sysv still aligns loop headers" "not in:~%~a" elf)))

;; the fp-const pool label follows asloc too, so it is `Lfp0` here
(let ((win (win-asm *fp-pool*)) (elf (sysv-asm *fp-pool*)))
  (if (and (search "\"Lfp0\"" win) (not (search ".Lfp0" win)))
      (ok "fp pool labelled Lfp0")
      (bad "fp pool labelled Lfp0" "not in:~%~a" win))
  (if (search ".Lfp0" elf) (ok "sysv fp pool still .Lfp0")
      (bad "sysv fp pool still .Lfp0" "not in:~%~a" elf)))

;; `@plt` is an ELF decoration; COFF resolves a direct callq (and synthesises
;; an import thunk if the target turns out to be imported).
(let ((src "
export function w $c() {
@start
	%r =w call extern $extfn()
	ret %r
}
"))
  (let ((win (win-asm src)) (elf (sysv-asm src)))
    (if (search "@plt" win)
        (bad "no @plt on COFF" "still present in:~%~a" win)
        (ok "no @plt on COFF"))
    (if (search "@plt" elf) (ok "sysv still emits @plt")
        (bad "sysv still emits @plt" "not in:~%~a" elf))))

;;; ============================================== 2. Win64 vararg prologue
(format t "~&--- 2. Win64 vararg prologue ---~%")

(let* ((win (win-asm *vararg-callee*))
       (spill (search "movq %rcx, 0x8(%rsp)" win))
       (push  (search "pushq %rbp" win)))
  (cond
    ((not spill) (bad "vararg spills rcx-r9 to shadow space" "not in:~%~a" win))
    ((not (search "movq %r9, 0x20(%rsp)" win))
     (bad "vararg spills rcx-r9 to shadow space" "r9 missing in:~%~a" win))
    (t (ok "vararg spills rcx-r9 to shadow space")))
  ;; it has to happen before the frame is pushed: the shadow space belongs to
  ;; the caller and is addressed off the incoming rsp.
  (if (and spill push (< spill push))
      (ok "the spill precedes pushq %rbp")
      (bad "the spill precedes pushq %rbp" "wrong order in:~%~a" win))
  ;; no 176-byte SysV register-save area, so no movaps of the xmm half
  (if (search "movaps" win)
      (bad "no 176-byte SysV save area" "still present in:~%~a" win)
      (ok "no 176-byte SysV save area")))

(let ((elf (sysv-asm *vararg-callee*)))
  (if (and (search "movaps %xmm0" elf) (search "-176(%rbp)" elf))
      (ok "sysv still builds the 176-byte save area")
      (bad "sysv still builds the 176-byte save area" "not in:~%~a" elf)))

;; the caller side must lower, not raise
(handler-case (progn (win-asm *vararg-call*) (ok "win lowers variadic calls"))
  (error (e) (bad "win lowers variadic calls" "~a" e)))

;;; ==================================== 3. extern addresses via COFF .refptr
(format t "~&--- 3. extern symbol addresses ---~%")

(let ((win (win-asm *extern-ref*)))
  (if (search "movq .refptr.myglobal(%rip)" win)
      (ok "extern goes through .refptr")
      (bad "extern goes through .refptr" "not in:~%~a" win))
  ;; ... and the COMDAT that holds the address is defined in this object.  The
  ;; x86 PE assembler spells the COMDAT as a separate `.linkonce`, unlike the
  ;; aarch64 one (see emit-refptrs).
  (if (and (search ".section	.rdata$.refptr.myglobal,\"dr\"" win)
           (search ".linkonce	discard" win)
           (search ".quad	myglobal" win))
      (ok "the .refptr COMDAT is defined")
      (bad "the .refptr COMDAT is defined" "not in:~%~a" win))
  ;; one COMDAT even though two functions reference it
  (let ((n (loop with i = 0 with c = 0
                 for p = (search ".refptr.myglobal:" win :start2 i)
                 while p do (incf c) (setf i (1+ p)) finally (return c))))
    (if (= n 1) (ok "defined once for two references")
        (bad "defined once for two references" "found ~d definitions" n))))

;; SysV must still take the GOT, not the COMDAT.
(let ((elf (sysv-asm *extern-ref*)))
  (if (and (search "@gotpcrel(%rip)" elf) (not (search ".refptr" elf)))
      (ok "sysv extern still uses the GOT")
      (bad "sysv extern still uses the GOT" "not in:~%~a" elf)))

;; TLS has no Win64 lowering in QBE and none here; it must refuse rather than
;; emit something that mislinks.
(handler-case (progn (win-asm *extern-thread*)
                     (bad "win refuses thread-local data" "emitted silently"))
  (error (e)
    (if (search "thread" (string-downcase (princ-to-string e)))
        (ok "win refuses thread-local data")
        (bad "win refuses thread-local data" "unexpected error: ~a" e))))

;;; ================================ 4. native execution (x86_64 Windows cc)
(format t "~&--- 4. native execution ---~%")

(defun triple-of (cc)
  (ignore-errors
   (string-trim '(#\Newline #\Return #\Space)
                (uiop:run-program (list cc "-dumpmachine") :output :string))))

(defun amd64-windows-cc-p (triple)
  (and triple (search "x86_64" triple)
       (or (search "windows" triple) (search "mingw" triple))))

(defun find-amd64-cc ()
  "AMD64_CC if it is an x86_64 Windows cc, else `cc`, else MSYS2's UCRT64 gcc.
A mingw gcc loads libisl/libmpc from its own bin directory, so it cannot even
start unless that directory is on PATH -- it exits 1 with no message at all."
  (dolist (cand (remove nil (list (uiop:getenv "AMD64_CC") "cc"
                                  "C:/msys64/ucrt64/bin/gcc.exe")))
    (when (amd64-windows-cc-p (triple-of cand))
      (let ((dir (directory-namestring (or (ignore-errors (truename cand)) cand))))
        (when (and (plusp (length dir)) (not (search dir (uiop:getenv "PATH"))))
          (sb-posix:putenv (format nil "PATH=~a;~a"
                                   (substitute #\\ #\/ dir) (uiop:getenv "PATH")))))
      (return cand))))

(defvar *cc* nil)

(defun tmp (name) (uiop:tmpize-pathname (merge-pathnames name (uiop:temporary-directory))))

(defun build (asm &optional driver)
  "Assemble ASM (+ optional C DRIVER) with *cc*; return the executable path."
  (let ((sf (tmp "qbe-x64win.s")) (exe (tmp "qbe-x64win.exe"))
        (args '()))
    (with-open-file (s sf :direction :output :if-exists :supersede) (write-string asm s))
    (setf args (list *cc* (uiop:native-namestring sf)))
    (when driver
      (let ((cf (tmp "qbe-x64win.c")))
        (with-open-file (s cf :direction :output :if-exists :supersede)
          (write-string driver s))
        (setf args (append args (list (uiop:native-namestring cf))))))
    (uiop:run-program (append args (list "-o" (uiop:native-namestring exe)))
                      :error-output :string)
    exe))

(defun run-out (exe)
  (string-trim '(#\Newline #\Return #\Space)
               (uiop:run-program (list (uiop:native-namestring exe)) :output :string
                                 :ignore-error-status t :external-format :latin-1)))

(defun check (name src expect &key driver)
  (handler-case
      (let ((got (run-out (build (win-asm src) driver))))
        (if (equal got expect) (ok name got) (bad name "got ~s want ~s" got expect)))
    (error (e) (bad name "~a" e))))

(setf *cc* (find-amd64-cc))
(cond
  ((not *cc*)
   (incf *skip* 6)
   (format t "~&  skip (no x86_64 Windows cc; set AMD64_CC)~%"))
  (t
   ;; (2+3)*4 = 20, through RCX/RDX/R8
   (check "addmul (Win64 arg registers across a C boundary)" *addmul* "20"
          :driver "#include <stdio.h>
int addmul(int, int, int);
int main(void) { printf(\"%d\\n\", addmul(2, 3, 4)); return 0; }
")
   ;; 4.0 * 10.0 + 2.5 = 42.5 -> 42, both constants read from the Lfp pool
   (check "fp pool (.rodata constants, double arg)" *fp-pool* "42"
          :driver "#include <stdio.h>
int scale(double);
int main(void) { printf(\"%d\\n\", scale(4.0)); return 0; }
")
   ;; the aggregate rule both ways: 8 bytes by value in RCX, 16 by pointer.
   ;; call2 also exercises the CALLER side of the by-pointer case.
   (check "aggregates (8 bytes in a register, 16 by pointer)" *structs*
          "7 30 300"
          :driver "#include <stdio.h>
struct one { long long a; };
struct two { long long a, b; };
long long take1(struct one);
long long take2(struct two);
long long call2(long long, long long);
long long ctake2(struct two s) { return s.a * 100 + s.b; }
int main(void) {
  struct one o = {7};
  struct two t = {10, 20};
  printf(\"%lld %lld %lld\\n\", take1(o), take2(t), call2(2, 100));
  return 0;
}
")
   ;; sumn(9, 1..9) needs more slots than the four argument registers, so it
   ;; walks off the shadow space and into the incoming stack arguments -- the
   ;; check that the two halves are contiguous.
   (check "variadic callee (incl. walking past the shadow space)" *vararg-callee*
          "60 0 45"
          :driver "#include <stdio.h>
int sumn(int, ...);
int main(void) {
  printf(\"%d %d %d\\n\", sumn(3,10,20,30), sumn(0), sumn(9,1,2,3,4,5,6,7,8,9));
  return 0;
}
")
   ;; printf has to find 42 and 7 where we put them
   (check "variadic call (ints reach printf)" *vararg-call* "got 42 and 7"
          :driver "int prints(void);
int main(void) { return prints(); }
")
   ;; the payoff: the .refptr has to land on the very address the C side sees
   (check "extern via .refptr resolves to the C address" *extern-ref*
          "same 1234"
          :driver "#include <stdio.h>
int myglobal = 1234;
void *get_addr(void);
int get_val(void);
int main(void) {
  void *ours = get_addr(), *theirs = (void *)&myglobal;
  printf(\"%s %d\\n\", ours == theirs ? \"same\" : \"DIFFERENT\", get_val());
  return 0;
}
")))

;;; ============================ 4b. the JIT encoder follows the target (any host)
(format t "~&--- 4b. JIT encoder (enc-fn / enc-stash) ---~%")

;;; rb_writable keeps %cap in a callee-saved register across the call, which on
;;; amd64_win is rsi -- callee-saved there, caller-saved on SysV.
(defparameter *keep-across-call* "
function l $readable(l %rb) {
@start
	%p =l add %rb, 64
	%w =l loadl %p
	ret %w
}
export function l $writable(l %rb) {
@start
	%capp =l add %rb, 8
	%cap =l loadl %capp
	%n =l call $readable(l %rb)
	%room =l sub %cap, %n
	ret %room
}
")

(defun encode-all (src target)
  "enc-fn every function of SRC for TARGET, then the fp pool -> (values codes fixups pool-symbols)."
  (let ((qbe::*target* target) (codes '()) (fixups '()))
    (qbe::reset-stash)
    (dolist (fn (qbe:module-funcs (qbe:parse-string src)))
      (qbe:be-backend-pipeline fn)
      (multiple-value-bind (bytes syms fx) (qbe::enc-fn fn)
        (declare (ignore syms))
        (push bytes codes) (setf fixups (append fixups fx))))
    (multiple-value-bind (bytes syms) (qbe::enc-stash)
      (declare (ignore bytes))
      (values (nreverse codes) fixups (mapcar #'car syms)))))

(let ((win (car (last (encode-all *keep-across-call* qbe:*amd64-win-target*))))
      (elf (car (last (encode-all *keep-across-call* qbe:*amd64-sysv-target*))))
      (tail (coerce '(#x5e #xc9 #xc3) '(vector (unsigned-byte 8)))))   ; pop rsi / leave / ret
  (if (and (search "pushq %rsi" (win-asm *keep-across-call*)) (search tail win))
      (ok "win: enc-fn saves rsi like the asm path")
      (bad "win: enc-fn saves rsi like the asm path" "epilogue ~x" (coerce (subseq win (max 0 (- (length win) 6))) 'list)))
  (if (search tail elf)
      (bad "sysv: rsi is not callee-saved" "rsi popped in ~x" (coerce elf 'list))
      (ok "sysv: rsi is not callee-saved")))

(dolist (tg (list qbe:*amd64-win-target* qbe:*amd64-sysv-target* qbe::*amd64-apple-target*))
  (multiple-value-bind (codes fixups pool) (encode-all *fp-pool* tg)
    (declare (ignore codes))
    (let* ((name (qbe::target-name tg))
           (refs (remove-duplicates (loop for f in fixups for s = (getf f :symbol)
                                          when (search "fp" s) collect s)
                                    :test #'string=)))
      (if (and refs (subsetp refs pool :test #'string=))
          (ok (format nil "~a: the fp pool is named as the code refers to it" name) refs)
          (bad (format nil "~a: the fp pool is named as the code refers to it" name)
               "code refers to ~s, pool defines ~s" refs pool)))))

;;; A sub / div whose result lands in its right operand's register (the return value is
;;; in xmm0, where %x arrives): the copy of the left operand into the result must not
;;; overwrite the right one first. enc-fn did, and computed y/y; the text path does it
;;; through xmm15. Each function encoded on its own against `as` of the text path, then
;;; the text path run.
(defparameter *reversed-fp*
  '(("rdivd" "export function d $rdivd(d %x, d %y) { @s %r =d div %y, %x ret %r }")
    ("rsubd" "export function d $rsubd(d %x, d %y) { @s %r =d sub %y, %x ret %r }")
    ("rdivs" "export function s $rdivs(s %x, s %y) { @s %r =s div %y, %x ret %r }")
    ("rsubs" "export function s $rsubs(s %x, s %y) { @s %r =s sub %y, %x ret %r }")))

(defun text-bytes (asm)
  "ASM assembled by *cc*: its .text section's bytes."
  (let ((sf (tmp "qbe-x64win-enc.s")) (of (tmp "qbe-x64win-enc.o")) (bf (tmp "qbe-x64win-enc.bin")))
    (with-open-file (s sf :direction :output :if-exists :supersede) (write-string asm s))
    (uiop:run-program (list *cc* "-c" (uiop:native-namestring sf) "-o" (uiop:native-namestring of))
                      :error-output :string)
    (uiop:run-program (list "objcopy" "--only-section=.text" "-O" "binary"
                            (uiop:native-namestring of) (uiop:native-namestring bf))
                      :error-output :string)
    (with-open-file (s bf :element-type '(unsigned-byte 8))
      (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v))))

(cond
  ((not *cc*) (incf *skip* 5) (format t "~&  skip reversed sub/div (no x86_64 Windows cc)~%"))
  (t
   (loop for (name src) in *reversed-fp*
         do (handler-case
                (let* ((enc (first (encode-all src qbe:*amd64-win-target*)))
                       (as (text-bytes (win-asm src)))
                       (as (subseq as 0 (min (length as) (length enc)))))
                  (if (equalp enc as)
                      (ok (format nil "win: enc-fn ~a = as" name))
                      (bad (format nil "win: enc-fn ~a = as" name) "enc ~x~%   as ~x"
                           (coerce enc 'list) (coerce as 'list))))
              (error (e) (bad (format nil "win: enc-fn ~a = as" name) "~a" e))))
   (check "reversed sub/div (y/x, y-x with x in the result register)"
          (format nil "~{~a~%~}" (mapcar #'second *reversed-fp*))
          "3.000000 4.000000 3.000000 4.000000"
          :driver "#include <stdio.h>
double rdivd(double, double); double rsubd(double, double);
float rdivs(float, float); float rsubs(float, float);
int main(void) {
  printf(\"%f %f %f %f\\n\", rdivd(2.0, 6.0), rsubd(2.0, 6.0), rdivs(2.0f, 6.0f), rsubs(2.0f, 6.0f));
  return 0;
}
")))

;;; A float that waits in a stack slot and gets a constant on one path (a phi of 0.15 and %x, live
;;; across a call): the copy of the constant into the slot is mem <- mem, which x86 has no move
;;; for. The text path goes through xmm15; enc-fcopy had no case for it and stopped with
;;; "enc: TODO fcopy". Encoded against `as` of the text path, then the text path run.
(defparameter *const-to-slot* "
export function s $pick(s %x, w %c) {
@start
	jnz %c, @a, @b
@a
	jmp @m
@b
	jmp @m
@m
	%q =s phi @a s_0.15, @b %x
	%r =s call $id(s %x)
	%s =s add %r, %q
	ret %s
}
")

(cond
  ((not *cc*) (incf *skip* 2) (format t "~&  skip float constant into a slot (no x86_64 Windows cc)~%"))
  (t
   (handler-case
       (let* ((enc (first (encode-all *const-to-slot* qbe:*amd64-win-target*)))
              (as (text-bytes (win-asm *const-to-slot*)))
              (as (subseq as 0 (min (length as) (length enc)))))
         (if (equalp enc as)
             (ok "win: enc-fn copies a float constant into a slot = as")
             (bad "win: enc-fn copies a float constant into a slot = as" "enc ~x~%   as ~x"
                  (coerce enc 'list) (coerce as 'list))))
     (error (e) (bad "win: enc-fn copies a float constant into a slot = as" "~a" e)))
   (check "a float constant into a slot (phi of 0.15 and %x across a call)" *const-to-slot*
          "2.150000 4.000000"
          :driver "#include <stdio.h>
float pick(float, int);
float id(float x) { return x; }
int main(void) { printf(\"%f %f\\n\", pick(2.0f, 1), pick(2.0f, 0)); return 0; }
")))

;;; Win64 makes xmm6-xmm15 callee-save; QBE's register model (winabi.c) does not, and takes xmm15
;;; as its scratch. A caller in C saw them changed. Two functions that touch them: $acc keeps ten
;;; floats in registers through a loop (xmm6 and up), $pick goes through xmm15. A helper in
;;; assembly fills xmm6-xmm15 with 6.0 .. 15.0, calls one of them and writes back what is left
;;; there. Each also encoded against `as` of the text path.
(defparameter *acc*
  (with-output-to-string (s)
    (format s "export function s $acc(s %x, w %n) {~%@start~%	jmp @loop~%@loop~%	%i =w phi @start 0, @loop %i1~%")
    (dotimes (k 10) (format s "	%a~d =s phi @start s_0, @loop %b~d~%" k k))
    (dotimes (k 10) (format s "	%t~d =s mul %x, s_~d~%	%b~d =s add %a~d, %t~d~%" k (1+ k) k k k))
    (format s "	%i1 =w add %i, 1~%	%c =w csltw %i1, %n~%	jnz %c, @loop, @end~%@end~%	%s0 =s copy %b0~%")
    (loop for k from 1 below 10 do (format s "	%s~d =s add %s~d, %b~d~%" k (1- k) k))
    (format s "	ret %s9~%}~%"))
  "Ten floats that live through a loop together: more than xmm0-xmm5 hold.")


(defparameter *xmm-keeper* "#include <stdio.h>
float acc(float, int); float pick(float, int);
float id(float x) { return x; }
float tag[10] = {6, 7, 8, 9, 10, 11, 12, 13, 14, 15};
/* keep(f, x, n, out): xmm6-15 <- tag, f(x, n), out <- xmm6-15; its own caller's are kept. */
float keep(float (*)(float, int), float, int, float *);
__asm__(\".text\\n.globl keep\\nkeep:\\n\"
        \"  pushq %rbx\\n  subq $208, %rsp\\n  movq %r9, %rbx\\n\"
        \"  movups %xmm6, 32(%rsp)\\n  movups %xmm7, 48(%rsp)\\n  movups %xmm8, 64(%rsp)\\n\"
        \"  movups %xmm9, 80(%rsp)\\n  movups %xmm10, 96(%rsp)\\n  movups %xmm11, 112(%rsp)\\n\"
        \"  movups %xmm12, 128(%rsp)\\n  movups %xmm13, 144(%rsp)\\n  movups %xmm14, 160(%rsp)\\n\"
        \"  movups %xmm15, 176(%rsp)\\n  leaq tag(%rip), %rax\\n\"
        \"  movss 0(%rax), %xmm6\\n  movss 4(%rax), %xmm7\\n  movss 8(%rax), %xmm8\\n\"
        \"  movss 12(%rax), %xmm9\\n  movss 16(%rax), %xmm10\\n  movss 20(%rax), %xmm11\\n\"
        \"  movss 24(%rax), %xmm12\\n  movss 28(%rax), %xmm13\\n  movss 32(%rax), %xmm14\\n\"
        \"  movss 36(%rax), %xmm15\\n\"
        \"  movq %rcx, %rax\\n  movaps %xmm1, %xmm0\\n  movl %r8d, %edx\\n  callq *%rax\\n\"
        \"  movss %xmm6, 0(%rbx)\\n  movss %xmm7, 4(%rbx)\\n  movss %xmm8, 8(%rbx)\\n\"
        \"  movss %xmm9, 12(%rbx)\\n  movss %xmm10, 16(%rbx)\\n  movss %xmm11, 20(%rbx)\\n\"
        \"  movss %xmm12, 24(%rbx)\\n  movss %xmm13, 28(%rbx)\\n  movss %xmm14, 32(%rbx)\\n\"
        \"  movss %xmm15, 36(%rbx)\\n\"
        \"  movups 32(%rsp), %xmm6\\n  movups 48(%rsp), %xmm7\\n  movups 64(%rsp), %xmm8\\n\"
        \"  movups 80(%rsp), %xmm9\\n  movups 96(%rsp), %xmm10\\n  movups 112(%rsp), %xmm11\\n\"
        \"  movups 128(%rsp), %xmm12\\n  movups 144(%rsp), %xmm13\\n  movups 160(%rsp), %xmm14\\n\"
        \"  movups 176(%rsp), %xmm15\\n  addq $208, %rsp\\n  popq %rbx\\n  ret\\n\");
static void show(const char *name, float r, const float *out) {
  int k, kept = 0;
  for (k = 0; k < 10; k++) if (out[k] == tag[k]) kept++;
  printf(\"%s %g kept %d;\", name, r, kept);
}
int main(void) {
  float out[10];
  float r = keep(acc, 1.0f, 2, out); show(\"acc\", r, out);
  r = keep(pick, 2.0f, 1, out); show(\"pick\", r, out);
  printf(\"\\n\");
  return 0;
}
")

(cond
  ((not *cc*) (incf *skip* 3) (format t "~&  skip xmm6-xmm15 kept (no x86_64 Windows cc)~%"))
  (t
   (let ((asm (win-asm *acc*)))
     (if (search ", %xmm6
" asm)
         (ok "win: $acc keeps floats in xmm6 and up (so the test below means something)")
         (bad "win: $acc keeps floats in xmm6 and up (so the test below means something)" "~a" asm)))
   (handler-case
       (multiple-value-bind (codes fixups) (encode-all *acc* qbe:*amd64-win-target*)
         (let* ((enc (copy-seq (first codes)))
                (as (text-bytes (win-asm *acc*)))
                (as (subseq as 0 (min (length as) (length enc)))))
           ;; the constants it reads: `as` writes their place in .rodata where enc-fn leaves a fixup
           (dolist (f fixups)
             (loop for p from (getf f :offset) repeat 4 when (< p (length as)) do (setf (aref enc p) 0 (aref as p) 0)))
         (if (equalp enc as)
             (ok "win: enc-fn saves xmm6 and up = as")
             (bad "win: enc-fn saves xmm6 and up = as" "enc ~x~%   as ~x" (coerce enc 'list) (coerce as 'list)))))
     (error (e) (bad "win: enc-fn saves xmm6 and up = as" "~a" e)))
   (check "xmm6-xmm15 kept for a caller in C (Win64 callee-save)"
          (concatenate 'string *acc* *const-to-slot*)
          "acc 110 kept 10;pick 2.15 kept 10;"
          :driver *xmm-keeper*)))

;;; A loop header: the SysV emitter pads it to 16 (.p2align 4), amd64_winabi_emitfn does not, and
;;; enc-fn padded it on every target. Encoded against `as` of the text path.
(cond
  ((not *cc*) (incf *skip*) (format t "~&  skip loop header (no x86_64 Windows cc)~%"))
  (t
   (handler-case
       (let* ((enc (first (encode-all *loop-sum* qbe:*amd64-win-target*)))
              (as (text-bytes (win-asm *loop-sum*)))
              (as (subseq as 0 (min (length as) (length enc)))))
         (if (equalp enc as)
             (ok "win: enc-fn leaves a loop header unaligned = as")
             (bad "win: enc-fn leaves a loop header unaligned = as" "enc ~x~%   as ~x"
                  (coerce enc 'list) (coerce as 'list))))
     (error (e) (bad "win: enc-fn leaves a loop header unaligned = as" "~a" e)))))

;;; A flag that waits in a stack slot and is tested there: `cmpl $0, -68(%rbp)` (cmp $imm, mem).
;;; enc-cmp had no case for an immediate against memory and stopped with "enc: TODO cmp". The
;;; function is daw_01-cl's device-thread loop (rtkit's rt language), cut down to what still makes
;;; the register allocator leave the flag in its slot. Encoded against `as` of the text path
;;; (the calls' and constants' fixups set aside).
(defparameter *flag-in-slot* "
export function $flag_in_slot(l %ctx, l %out, w %frames) {
@start
	%t1 =l add %ctx, 192
	%t2 =l loadl %t1
	%rb3 =l copy %t2
	%t4 =l add %ctx, 256
	%cmd5 =l copy %t4
@while6
@do7
	%t11 =l call $rb_read(l %rb3, l %cmd5, l 32)
	call $engine_apply(l %ctx)
	%t12 =l add %ctx, 232
	%t13 =l add %ctx, 232
	%t14 =l loadl %t13
	%t15 =l add %t14, 1
	call $rt_store_u64(l %t12, l %t15)
@done8
	%k46 =l copy 0
	%t17 =l extsw %frames
	%frl18 =l copy %t17
	%t22 =l add %ctx, 216
	%t23 =w loadw %t22
	%sr24 =w copy %t23
	%t25 =l add %ctx, 48
	%t26 =w loadw %t25
	%t27 =l extuw %t26
	%t28 =l mul %t27, 4
	%stride29 =l copy %t28
	%t30 =l add %ctx, 240
	%t31 =l loadl %t30
	%ml32 =l copy %t31
	%t33 =l add %ml32, %stride29
	%mr34 =l copy %t33
	%t35 =l add %mr34, %stride29
	%tl36 =l copy %t35
	%t37 =l add %tl36, %stride29
	%tr38 =l copy %t37
	%t39 =l add %ctx, 208
	%t40 =l loadl %t39
	%ps41 =l copy %t40
@while47
	%t50 =w csltl %k46, 32
	jnz %t50, @do48, @done49
@do48
	%t51 =l mul %k46, 96
	%t52 =l add %ps41, %t51
	%p53 =l copy %t52
@then54
	call $zero(l %ml32, w %frames)
	call $zero(l %mr34, w %frames)
	%t61 =l add %p53, 72
	%t62 =l loadl %t61
	%mix63 =l copy %t62
@then64
	%t68 =w loadw %mix63
	%t69 =l extsw %t68
	%n59270 =l copy %t69
	%ti71 =l copy 0
@while72
	%t75 =w csltl %ti71, %n59270
	jnz %t75, @do73, @done74
@do73
	%t76 =l add %mix63, 32
	%t77 =l mul %ti71, 56
	%t78 =l add %t76, %t77
	%trk79 =l copy %t78
@then80
	%t88 =l add %trk79, 48
	%t89 =l loadl %t88
	%t90 =l add %trk79, 40
	%t91 =w loadw %t90
	%t92 =l add %tr38, %stride29
	call $devices_run(l %t89, w %t91, l %tl36, l %tr38, w %frames, w %sr24, l %t92, l %stride29)
@else81
@fi82
	%t95 =l add %ti71, 1
	%ti71 =l copy %t95
	jmp @while72
@done74
@else65
@fi66
@then96
	%t103 =l add %ctx, 320
	%t104 =l loadl %t103
	call $scope_write(l %t104, l %ml32, l %mr34, w %frames)
@else97
@fi98
@then105
@else106
@fi107
	%t110 =l add %p53, 32
	%t111 =l loadl %t110
	%t112 =l add %t111, %frl18
	%pos113 =l copy %t112
	%t114 =l add %p53, 72
	%t115 =l loadl %t114
	%mix116 =l copy %t115
	%t122 =w cnel %mix116, 0
	jnz %t122, @and121, @else119
@and121
@and123
	%t127 =l add %mix116, 16
	%t128 =l loadl %t127
	%t129 =w cugel %pos113, %t128
	jnz %t129, @then118, @else119
@then118
	%t130 =l add %p53, 4
	storew 0, %t130
@else119
@fi120
@else55
@fi56
	%t132 =l add %k46, 1
	%k46 =l copy %t132
	jmp @while47
@done49
@then133
@else134
@fi135
	ret
}
")

(cond
  ((not *cc*) (incf *skip*) (format t "~&  skip a flag in a slot (no x86_64 Windows cc)~%"))
  (t
   (let ((asm (win-asm *flag-in-slot*)))
     (if (search "cmpl $0, -" asm)
         (ok "win: the flag is compared in its slot (so the test below means something)")
         (bad "win: the flag is compared in its slot (so the test below means something)" "~a" asm)))
   (handler-case
       (multiple-value-bind (codes fixups) (encode-all *flag-in-slot* qbe:*amd64-win-target*)
         (let* ((enc (copy-seq (first codes)))
                (as (text-bytes (win-asm *flag-in-slot*)))
                (as (subseq as 0 (min (length as) (length enc)))))
           (dolist (f fixups)
             (loop for p from (getf f :offset) repeat 4 when (< p (length as)) do (setf (aref enc p) 0 (aref as p) 0)))
           (if (equalp enc as)
               (ok "win: enc-fn compares an immediate with a slot = as")
               (bad "win: enc-fn compares an immediate with a slot = as" "enc ~x~%   as ~x"
                    (coerce enc 'list) (coerce as 'list)))))
     (error (e) (bad "win: enc-fn compares an immediate with a slot = as" "~a" e)))))

;;; Arguments past the fourth come on the stack. winabi.c copies such a parameter as Kl whatever
;;; its class, so a float landed in an integer register and was used there (`movss %edx, %xmm0`,
;;; which x86 has no encoding for). $seven reads its fifth to seventh; $callseven passes seven
;;; floats to C. Run, and the callee encoded against `as` of the text path.
(defparameter *seven-floats* "
export function s $seven(s %a, s %b, s %c, s %d, s %e, s %f, s %g) {
@start
	%t =s mul %e, s_100
	%u =s mul %f, s_10
	%v =s add %t, %u
	%w =s add %v, %g
	ret %w
}
export function s $callseven() {
@start
	%r =s call $c7(s s_1, s s_2, s s_3, s s_4, s s_5, s s_6, s s_7)
	ret %r
}
")

(cond
  ((not *cc*) (incf *skip* 2) (format t "~&  skip floats on the stack (no x86_64 Windows cc)~%"))
  (t
   (handler-case
       (multiple-value-bind (codes fixups) (encode-all *seven-floats* qbe:*amd64-win-target*)
         (let* ((enc (copy-seq (first codes)))
                (as (text-bytes (win-asm *seven-floats*)))
                (as (subseq as 0 (min (length as) (length enc)))))
           (dolist (f fixups)
             (loop for p from (getf f :offset) repeat 4 when (< p (length as)) do (setf (aref enc p) 0 (aref as p) 0)))
           (if (equalp enc as)
               (ok "win: enc-fn reads float parameters from the stack = as")
               (bad "win: enc-fn reads float parameters from the stack = as" "enc ~x~%   as ~x"
                    (coerce enc 'list) (coerce as 'list)))))
     (error (e) (bad "win: enc-fn reads float parameters from the stack = as" "~a" e)))
   (check "float parameters and arguments past the fourth (on the stack)" *seven-floats*
          "567 567"
          :driver "#include <stdio.h>
float seven(float, float, float, float, float, float, float);
float callseven(void);
float c7(float a, float b, float c, float d, float e, float f, float g) { return e * 100 + f * 10 + g; }
int main(void) { printf(\"%g %g\\n\", seven(1, 2, 3, 4, 5, 6, 7), callseven()); return 0; }
")))

;;; ------------------------------------------------------------------ verdict
(format t "~&=== amd64_win (dialect + Win64 rules + native e2e) ===~%  ~
          ~d passed, ~d failed, ~d skipped~%" *pass* *fail* *skip*)
(sb-ext:exit :code (if (zerop *fail*) 0 1))
