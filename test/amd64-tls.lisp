;;;; amd64-tls.lisp --- thread-local symbols on ELF (local-exec): text against bytes, and a run
;;;;
;;;; Before, a `thread $x` operand was written as a plain `x(%rip)` on ELF: the
;;;; initial image, shared by all threads.  Now, as amd64/emit.c: %fs:x@tpoff, and
;;;; %fs:0 plus an offset for the address.  (1) the encoder's bytes and
;;;; relocations are what `as` makes of the text; (2) with cc, two threads see
;;;; their own copies.

(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defparameter *tls-il* "
export thread data $tv = align 8 { l 40, l 2, b \"abcdefgh\", d d_1.5 }
export function l $sum(l %i) {
@start
  %o8 =l add thread $tv, 8
  %o24 =l add thread $tv, 24
  %a =l loadl thread $tv
  %b =l loadl %o8
  %p =l add thread $tv, 16
  %q =l add %p, %i
  %c =l loadub %q
  %d =d loadd %o24
  %e =l dtosi %d
  %w =w loadsw %o8
  %x =l extsw %w
  %s =l add %a, %b
  %s =l add %s, %c
  %s =l add %s, %e
  %s =l add %s, %x
  ret %s
}
export function $set(l %v, d %d) {
@start
  %o8 =l add thread $tv, 8
  %o16 =l add thread $tv, 16
  %o18 =l add thread $tv, 18
  %o24 =l add thread $tv, 24
  storel %v, thread $tv
  storel 7, %o8
  %b =w copy 65
  storeb %b, %o16
  %h =l shr %v, 3
  storeh %h, %o18
  stored %d, %o24
  ret
}
export function l $addr() {
@start
  ret thread $tv
}
")

(defun tls-fail (fmt &rest args) (format t "FAIL ~?~%" fmt args) (uiop:quit 1))

(dolist (target (list *amd64-sysv-target* *amd64-sbcl-target*))
  (let ((*target* target))
    (uiop:with-temporary-file (:pathname sf :type "s")
      (let ((o (concatenate 'string (namestring sf) ".o")) (bin (concatenate 'string (namestring sf) ".bin")))
        (with-open-file (s sf :direction :output :if-exists :supersede)
          (write-string (be-emit-module (parse-string *tls-il*) target) s))
        (uiop:run-program (list "as" "-o" o (namestring sf)))
        (uiop:run-program (list "objcopy" "-O" "binary" "--only-section=.text" o bin))
        (let ((as (with-open-file (s bin :element-type '(unsigned-byte 8))
                    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v)))
              (relocs (with-input-from-string (s (uiop:run-program (list "objdump" "-r" "-j" ".text" o) :output :string))
                        (loop for l = (read-line s nil) while l count (search "R_X86_64_TPOFF32" l))))
              (at 0) (n 0))
          (setf *tmp-counter* 0)
          (reset-stash)
          (dolist (fn (module-funcs (parse-string *tls-il*)))
            (be-backend-pipeline fn)
            (multiple-value-bind (code syms fixups) (enc-fn fn)
              (declare (ignore syms))
              (setf at (* 16 (ceiling at 16)))
              (unless (equalp code (subseq as at (+ at (length code)))) (tls-fail "~a: bytes of ~a" (target-name target) (fn-name fn)))
              (incf n (count :tpoff32 fixups :key (lambda (f) (getf f :kind))))
              (incf at (length code))))
          (unless (= n relocs) (tls-fail "~a: ~d TPOFF32, as ~d" (target-name target) n relocs))
          (format t "ok   ~a: bytes as `as`'s, ~d TPOFF32~%" (target-name target) n)
          (when (eq target *amd64-sysv-target*)
            (let ((c (concatenate 'string (namestring sf) ".c")) (exe (concatenate 'string (namestring sf) ".exe")))
              (with-open-file (s c :direction :output :if-exists :supersede)
                (write-string "#include <pthread.h>
#include <stdio.h>
extern __thread long tv[4]; long sum(long), addr(void); void set(long, double);
static void *th(void *a) { if (addr() != (long)tv || sum(1) != 40 + 2 + 98 + 1 + 2) return (void*)1; set(1000, 9.5);
  return (void*)(long)!(tv[0] == 1000 && tv[1] == 7 && sum(0) == 1000 + 7 + 65 + 9 + 7 && ((short*)tv)[9] == 125); }
int main(void) { void *r; pthread_t t; set(5, 2.5); pthread_create(&t, 0, th, 0); pthread_join(t, &r);
  return r || sum(0) != 5 + 7 + 65 + 2 + 7 || addr() != (long)tv; }
" s))
              (uiop:run-program (list "cc" "-o" exe c o "-lpthread") :error-output t)
              (if (zerop (nth-value 2 (uiop:run-program exe :ignore-error-status t)))
                  (format t "ok   two threads, two copies~%")
                  (tls-fail "the run")))))
        (dolist (x '(".o" ".bin" ".c" ".exe")) (uiop:delete-file-if-exists (concatenate 'string (namestring sf) x)))))))
(format t "amd64-tls: all passed~%")
