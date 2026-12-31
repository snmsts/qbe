;;;; packages.lisp

;;; :qbe-cl-uiop is on *features* when UIOP is in the image as qbe-cl is
;;; compiled and loaded.  UIOP pushes no feature of its own, so qbe-cl looks
;;; for the package.  Under ASDF it is always there (qbe-cl.asd depends on
;;; "uiop").  Without it -- qbe-cl loaded with plain LOAD into an SBCL that has
;;; no ASDF, e.g. early in SBCL's own make-target-2 (qbcl decision 9 (A)) --
;;; getenv falls back to the implementation's (gcroots.lisp), and the driver
;;; functions that run cc and the built program (driver.lisp) signal an error.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (if (find-package "UIOP")
      (pushnew :qbe-cl-uiop *features*)
      (setf *features* (remove :qbe-cl-uiop *features*))))

;;; :qbe-cl-not-sbcl is on *features* when the Lisp is not SBCL.  What qbe-cl
;;; needs beyond the standard is at the head of ops.lisp, which tests this
;;; feature and not sbcl itself: SBCL's own build, which compiles qbe-cl too,
;;; forbids #+sbcl (qbcl #41, P6e e3) and does not load this file.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (if (string= (lisp-implementation-type) "SBCL")
      (setf *features* (remove :qbe-cl-not-sbcl *features*))
      (pushnew :qbe-cl-not-sbcl *features*))
  #+dotcl (require "dotcl-float"))

(defpackage #:qbe
  (:use #:cl)
  (:documentation "QBE IL: data model, parser, printer.")
  (:export
   ;; ir
   #:module #:module-funcs #:module-types
   ;; constructors of the structure nodes (structs, not CLOS: DESIGN.md §4)
   #:make-module #:make-typ #:make-fn #:make-blk #:make-ins #:make-phi
   #:fn #:fn-name #:fn-export #:fn-retclass #:fn-rettyp #:fn-vararg #:fn-blocks #:fn-start
   #:blk #:blk-name #:blk-phis #:blk-ins #:blk-jmp-type #:blk-jmp-arg #:blk-s1 #:blk-s2 #:blk-link
   #:blk-id #:blk-preds #:blk-idom #:blk-doms #:blk-fron #:fn-rpo #:fn-nblk
   #:blk-depth #:blk-loop
   #:phi #:phi-to #:phi-cls #:phi-args
   #:ins #:ins-op #:ins-cls #:ins-to #:ins-arg0 #:ins-arg1
   #:typ #:typ-name
   #:tmp #:make-tmp #:tmp-name #:tmp-p
   #:con #:make-con #:con-kind #:con-value #:con-flt #:con-symname #:con-symtype #:con-off #:con-p
   ;; ops
   #:*op-names* #:op-keyword #:classchar-op-p
   ;; parse / print
   #:parse-string #:parse-file
   #:print-fn #:print-fn-to-string
   ;; cfg / dominators (M2/A1)
   #:fill-cfg #:fill-rpo #:fill-preds #:fill-dom #:fill-fron #:sdom #:dom
   #:fill-depth #:fill-loop #:lca #:simplcfg #:gcm #:ifconvert
   ;; ssa construction (M2/A2+A3)
   #:fn-tmp #:fn-ntmp #:blk-in #:blk-out #:blk-gen
   #:fill-use #:fill-live #:phiins #:renblk #:ssa #:*tmp-counter*
   ;; memory opt (M2/A4)
   #:promote
   ;; gvn (M2/C3)
   #:gvn #:normins #:getcon #:isconbits
   ;; load elimination + alias analysis (C1) + slot coalescing (C2)
   #:fill-alias #:loadopt #:coalesce
   ;; amd64 abi lowering (M3/B1)
   #:amd64-abi #:amd64-isel #:simpl #:reg #:reg-p #:reg-id #:call-ref #:call-ref-p #:slot-ref-p
   ;; amd64 Win64 abi lowering (winabi.c) + the amd64_win target instance
   #:amd64-winabi-abi #:amd64-winabi-retregs #:amd64-winabi-argregs
   #:*amd64-sysv-target* #:*amd64-apple-target* #:*amd64-win-target*
   #:*amd64-sbcl-target*
   ;; backend (M4): register materialization, liveness, spill costs
   #:materialize-regs #:be-fill-live #:fill-cost #:ref-tid #:tid-ref #:+tmp0+
   #:spill #:rega #:simpljmp #:be-emit-module #:be-backend-pipeline #:be-emit-fn
   ;; `abs $name` constants (qbcl fasl step 3): the predicate, and the public
   ;; entries for a target op's encoder -- write a 4-byte field fixed at load
   ;; time, record a (pseudo-)fixup (amd64-encode.lisp)
   #:abscon-p #:enc-abs32 #:enc-note-fixup
   ;; amd64 codegen (M1) + driver
   #:emit-fn #:emit-module #:module-asm-string
   #:build-exe #:compile-and-run
   ;; arm64 naive codegen (G1 walking skeleton) + driver
   #:a64-emit-fn #:a64-emit-module #:a64-module-asm-string #:a64-compile-and-run
   ;; arm64 abi (G2)
   #:a64-apple-extsb #:arm64-abi #:arm64-retregs #:arm64-argregs
   ;; arm64 isel + target instance (G3)
   #:arm64-isel #:*arm64-apple-target* #:*arm64-elf-target* #:*arm64-win-target*
   #:arm64-logimm
   ;; arm64 emit + backend driver (G4)
   #:a64-be-emit-fn #:a64-emit-fin #:a64-backend-pipeline #:a64-be-emit-module
   ;; arm64 machine-code encoder (G6)
   #:aenc-fn
   ;; rv64 (RISC-V 64, LP64D/ELF)
   #:elimsb #:rv64-abi #:rv64-isel #:rv64-retregs #:rv64-argregs
   #:rv64-emit-fn #:rv64-emit-fin #:rv64-backend-pipeline #:rv64-emit-module
   #:*rv64-target*
   ;; wasm (wasm64, LLVM .s) -- W1 naive walking skeleton
   #:wa-emit-module #:wa-emit-fn))
