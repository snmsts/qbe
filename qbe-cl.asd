;;;; qbe-cl.asd --- QBE compiler backend, reimplemented in Common Lisp
;;;;
;;;; M0: IR data model (structs) + ops table + IL parser + IL printer.
;;;; Correctness oracle: real QBE `-dP` dump (see test/harness.lisp).

(asdf:defsystem "qbe-cl"
  :description "QBE backend reimplemented in idiomatic Common Lisp (M0: parse+print)."
  :license "MIT"
  :depends-on ("uiop")
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "ops")
                             (:file "ir")
                             (:file "target")
                             (:file "target-ops")
                             (:file "parse")
                             (:file "print")
                             (:file "cfg")
                             (:file "ssa")
                             (:file "mem")
                             (:file "gvn")
                             (:file "gcm")
                             (:file "load")
                             (:file "ifopt")
                             (:file "gcroots")
                             (:file "amd64")
                             (:file "amd64-abi")
                             (:file "amd64-sbcl")
                             (:file "amd64-isel")
                             (:file "backend")
                             (:file "dbglive")
                             (:file "spill")
                             (:file "rega")
                             (:file "amd64-emit")
                             (:file "amd64-winabi")
                             (:file "amd64-targ")
                             (:file "amd64-encode")
                             (:file "amd64-ops")
                             (:file "amd64-vec")
                             (:file "amd64-sbcl-ops")
                             (:file "arm64")
                             (:file "arm64-abi")
                             (:file "arm64-isel")
                             (:file "arm64-emit")
                             (:file "arm64-encode")
                             (:file "arm64-targ")
                             (:file "arm64-ops")
                             (:file "arm64-vec")
                             (:file "arm64-sbcl")
                             (:file "rv64-abi")
                             (:file "rv64-isel")
                             (:file "rv64-emit")
                             (:file "rv64-targ")
                             (:file "wasm")
                             (:file "driver")))))

(asdf:defsystem "qbe-cl/test"
  :description "M0 diff harness: parse->print vs real QBE -dP."
  :depends-on ("qbe-cl" "uiop")
  :serial t
  :components ((:module "test"
                :components ((:file "harness")))))
