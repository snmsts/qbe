;;;; test/amd64-lea.lisp --- amd64_sbcl: an add into another register is one
;;;; lea (ADDS-BY-LEA, amd64-emit.lisp), unless something reads its flags.
(require :asdf)
(push (truename (merge-pathnames "../" (directory-namestring *load-pathname*))) asdf:*central-registry*)
(handler-bind ((warning #'muffle-warning))
  (asdf:load-system "qbe-cl" :verbose nil))
(in-package #:qbe)

(defvar *failed* 0)
(defun check (what ok) (unless ok (incf *failed*) (format t "FAIL ~a~%" what)))

(defun ops (text &optional (target *amd64-sbcl-target*))
  (let ((*target* target))
    (setf *tmp-counter* 0)
    (let ((fn (first (module-funcs (parse-string text)))))
      (be-backend-pipeline fn)
      (loop for b in (fn-blocks fn) append (mapcar #'ins-op (blk-ins b))))))

(defun fun (body) (format nil "function l $f(l %a, l %b) {~%@s~%~a~%}" body))

(let ((o (ops (fun "	%s =l add %a, 8
	%t =l xor %s, %a
	ret %t"))))
  (check "constant: lea" (and (member :addr o) (not (member :add o)))))
(let ((o (ops (fun "	%s =l add %a, %b
	%t =l xor %s, %a
	%u =l xor %t, %b
	ret %u"))))
  (check "two registers: lea" (and (member :addr o) (not (member :add o)))))
(let ((o (ops (fun "	%s =l add %a, 4294967296
	%t =l xor %s, %a
	ret %t"))))
  (check "a constant past 32 bits: add" (member :add o)))

(defun fake (jmp &rest ops)
  "Whether the first of OPS, an add rax := rcx + 8, becomes a lea before the others and JMP."
  (let* ((b (make-blk :id 0 :name "s" :jmp-type jmp))
         (fn (make-fn :name "f" :blocks (list b))))
    (setf (blk-ins b)
          (cons (make-ins :op :add :cls :l :to (rg +rax+) :arg0 (rg +rcx+)
                          :arg1 (make-con :kind :bits :value 8))
                (mapcar (lambda (op) (make-ins :op op :cls :l :to (rg +rdx+) :arg0 (rg +rdx+)
                                                :arg1 (rg +rsi+)))
                        ops)))
    (adds-by-lea fn)
    (eq (ins-op (first (blk-ins b))) :addr)))
(check "overflow jump reads the flags: add" (not (fake :jfio)))
(check "through a copy: add" (not (fake :jfiult :copy)))
(check "a flag read: add" (not (fake :jmp :flagieq)))
(check "a select reads them: add" (not (fake :jmp :xselieq)))
(check "a compare between: lea" (fake :jfieq :xcmp))
(check "a plain jump: lea" (fake :jmp))

(format t "amd64-lea: ~:[~d failed~;ok~]~%" (zerop *failed*) *failed*)
(sb-ext:exit :code (if (zerop *failed*) 0 1) :abort t)
