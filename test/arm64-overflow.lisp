;;;; arm64-overflow.lisp --- a jump on the flags of the add / sub / neg before it, on arm64 (qbcl #41, P7f)
;;;;
;;;; usage:  ros -Q run -- --script test/arm64-overflow.lisp
;;;;
;;;; Not upstream QBE.  The IL and the C of test/amd64-overflow.lisp, against C
;;;; under qemu-aarch64 (skipped without the cross toolchain); the text for
;;;; adds / subs / negs with b.vs, b.cs or b.cc and no left-over test; the
;;;; encoder against `as`.  A product keeps its compare.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defun value-of (name)
  "The value of the DEFPARAMETER NAME of amd64-overflow.lisp."
  (with-open-file (s (merge-pathnames "amd64-overflow.lisp" *load-pathname*))
    (let ((*package* *package*))
      (loop for f = (read s) when (and (consp f) (eq (first f) 'defparameter) (eq (second f) name)) return (eval (third f))))))
(defun have (prog) (zerop (nth-value 2 (uiop:run-program (list "sh" "-c" (format nil "command -v ~a" prog)) :ignore-error-status t))))
(defun put (path text)
  (with-open-file (o path :direction :output :if-exists :supersede) (write-string text o)))
(defun octets (path)
  (with-open-file (s path :element-type '(unsigned-byte 8))
    (let ((v (make-array (file-length s) :element-type '(unsigned-byte 8)))) (read-sequence v s) v)))

;;; as qbcl writes a tagged sum: a mkobj between the add and its tests
(defparameter *tagged* "
export function l $t_ov(l %x, l %y) {
@s
  %w =l add %x, %y
  %r =i mkobj %w
  %a =l xor %x, %r
  %b =l xor %y, %r
  %c =l and %a, %b
  %o =w csltl %c, 0
  jnz %o, @ov, @ok
@ok
  %z =l objbits %r
  ret %z
@ov
  ret 7777
}
")

(let* ((ok t) (*target* *arm64-elf-target*) (module (value-of '*module*))
       (dir (merge-pathnames (format nil "qbe-a64ovf-~d/" (random 1000000 (make-random-state t))) (uiop:temporary-directory)))
       (cc "aarch64-linux-gnu-gcc") (asm (a64-be-emit-module (parse-string module) *target*)))
  (ensure-directories-exist dir)
  (labels ((file (n) (namestring (merge-pathnames n dir)))
           (check-text (name text jumps)
             (let* ((a (search (format nil "~a:" name) text)) (all (subseq text a (search ".text" text :start2 a)))
                    (j (some (lambda (j) (search (format nil "~Cb~a~C" (tab-char) j (tab-char)) all)) jumps))
                    (b (subseq all 0 j)))
               (unless (and j (or (search "adds" b) (search "subs" b) (search "negs" b))
                            (notany (lambda (x) (search x b)) '("eor" "cmp" "cset")))
                 (format t "~&no flag jump (or a test left) in ~a:~%~a" name all)
                 (setf ok nil)))))
    (loop for (name . jumps) in '(("add_ov" "vs" "vc") ("sub_ov" "vs" "vc") ("add_ov_k" "vs" "vc") ("ksub_ov" "vs" "vc")
                                  ("bigsub_ov" "vs" "vc") ("add_ov_sw" "vs" "vc") ("dbl_ov" "vs" "vc") ("neg_ov" "vs" "vc")
                                  ("uadd_ov" "cs" "cc") ("uadd_ov_k" "cs" "cc") ("usub_ov" "cs" "cc") ("uksub_ov" "cs" "cc"))
          do (check-text name asm jumps))
    (let ((tg (copy-target *arm64-elf-target*)))
      ;; with objects by place (the target of arm64-banks.lisp, less its boxed registers' list)
      (let ((boxed (reduce #'logior (loop for n in '(10 11 12 13 14 15 18 19 20 21 22) collect (ash 1 (+ +a64-r0+ n)))))
            (gp (loop for r from +a64-r0+ below (+ +a64-r0+ +a64-ngpr+) sum (ash 1 r)))
            (fp (loop for r from +a64-v0+ below (+ +a64-v0+ +a64-nfpr+) sum (ash 1 r))))
        (setf (target-banks tg) (vector (logandc2 gp boxed) fp boxed)
              (target-boxed-scratch tg) +a64-r18+ (target-store-tmp tg) -1)
        (let ((*target* tg)) (check-text "t_ov" (a64-be-emit-module (parse-string *tagged*) tg) '("vs" "vc")))))
    (if (not (and (have cc) (have "qemu-aarch64")))
        (format t "~&native: skipped (no ~a or qemu-aarch64)~%" cc)
        (let ((pass 0) (bad '()))
          (put (file "m.s") asm) (put (file "d.c") (value-of '*driver*))
          (uiop:run-program (list cc "-O1" "-static" (file "m.s") (file "d.c") "-o" (file "t")) :output t :error-output t)
          (multiple-value-bind (out err code)
              (uiop:run-program (list "qemu-aarch64" (file "t")) :output :string :error-output :string :ignore-error-status t)
            (format t "~&native: ~a~a" out err)
            (unless (zerop code) (setf ok nil)))
          ;; the text and the code from a function each: writing the text turns branches around
          (loop for fn in (module-funcs (parse-string module)) for again in (module-funcs (parse-string module))
                do (handler-case
                       (progn
                         (a64-backend-pipeline fn) (a64-backend-pipeline again)
                         (put (file "f.s") (with-output-to-string (s) (a64-be-emit-fn fn s)))
                         (uiop:run-program (list "aarch64-linux-gnu-as" (file "f.s") "-o" (file "f.o")) :error-output t)
                         (uiop:run-program (list "aarch64-linux-gnu-objcopy" "--only-section=.text" "-O" "binary" (file "f.o") (file "f.bin")))
                         (let* ((mine (aenc-fn again)) (as (octets (file "f.bin"))))
                           (if (and (>= (length as) (length mine)) (equalp mine (subseq as 0 (length mine)))
                                    (every #'zerop (subseq as (length mine))))
                               (incf pass) (push (fn-name fn) bad))))
                     (error (c) (push (format nil "~a: ~a" (fn-name fn) c) bad))))
          (format t "~&encoder vs as: ~d byte-exact~@[, differ: ~{~a~^, ~}~]~%" pass bad)
          (when bad (setf ok nil)))))
  (format t "~&arm64 overflow: ~:[FAIL~;all passed~]~%" ok)
  (uiop:quit (if ok 0 1)))
