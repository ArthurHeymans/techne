;;; What CI checks, by name, to run here as it runs there.
;;;
;;; Usage, from the repository's root inside `nix develop`, with any
;;; techne (the one a build left in target/release, say):
;;;
;;;   techne run verify.scm [--list] [--dry-run] NAME...
;;;
;;; A NAME is a step or a tier (a list of steps); `fast` is what to run
;;; before handing a change off. They run in order, and the first that
;;; fails ends the run. Steps after `nextest` run the binaries it built.
;;; A step's environment is the caller's plus its own, which wins, except
;;; for a nightly fuzzer's seeds: PREFIX_START and PREFIX_SEEDS, as it
;;; prints them, reproduce a failure.

(import (techne) (srfi 1))

(define dry-run #f)

;; ----- Running things

(define (env name)
  (let ((v (get-environment-variable name)))
    (and v (not (string=? v "")) v)))

;; Run PROGRAM with ARGS, its output this process's own; ENVIRONMENT is
;; set besides what this has.
(define (run program args #:environment [environment '()] #:stdout [stdout 'inherit])
  (begin
    (display (string-append "+ "
                            (string-join (map (lambda (kv) (string-append (car kv) "=" (cdr kv))) environment))
                            (if (null? environment) "" " ")
                            (string-join (cons program args)) "\n"))
    (unless dry-run
      (let ((status (call-with-process program args process-wait
                      #:environment environment #:stdin 'null #:stdout stdout #:stderr 'inherit)))
        (unless (eqv? status 0)
          (raise (list 'failed program status)))))))

(define (cargo . args) (run "cargo" args))
;; Where cargo puts what it builds, as it does.
(define release (string-append (or (env "CARGO_TARGET_DIR") "target") "/release/"))
(define techne (string-append release "techne"))
(define (absolute path)
  (if (string-prefix? "/" path) path (string-append (file-truename ".") "/" path)))

;; Today's first seed for a nightly fuzzer running PER seeds a night: a
;; different range each night, the same all day. PREFIX_START, if set,
;; chooses another; either is said in the log, and in the summary of a
;; GitHub job.
(define (nightly-start prefix per)
  (let ((start (or (env (string-append prefix "_START"))
                   (number->string (* per (exact (floor (/ (current-second) 86400))))))))
    (say (string-append prefix " seeds from " start "\n"))
    start))

(define (say text)
  (display text)
  (let ((summary (env "GITHUB_STEP_SUMMARY")))
    (when (and summary (not dry-run))
      (let ((before (if (file-exists? summary) (file->string summary) "")))
        (call-with-output-file summary (lambda (port) (display before port) (display text port)))))))

;; ----- Steps

(define steps '())
(define-syntax define-step
  (syntax-rules ()
    ((_ name doc body ...)
     (set! steps (append steps (list (list 'name doc (lambda () body ...))))))))

(define-step fmt "rustfmt, checking only"
  (cargo "fmt" "--all" "--check"))

(define-step clippy "clippy over every target, warnings denied"
  (cargo "clippy" "--all-targets" "--release" "--" "-D" "warnings"))

;; Raw access outside the VM core must only decrease: with BASE, a pull
;; request's base branch, no ceiling above that branch's.
(define-step unsafe "the VM's unsafe budget, no higher than BASE's"
  (let* ((budget "crates/techne-vm/tests/unsafe-budget.txt")
         (base (and (env "BASE")
                    (begin (run "git" (list "fetch" "--depth=1" "origin" (env "BASE"))) #t)
                    ;; A base before the budget existed has nothing to
                    ;; compare with.
                    (not dry-run)
                    (eqv? 0 (call-with-process "git" (list "cat-file" "-e" (string-append "FETCH_HEAD:" budget))
                              process-wait #:stdout 'null #:stderr 'null))
                    ;; Absolute: the test runs in its crate's directory.
                    (let ((copy (absolute (string-append release "unsafe-base.txt"))))
                      (run "git" (list "show" (string-append "FETCH_HEAD:" budget)) #:stdout copy)
                      copy))))
    (run "cargo" '("test" "--release" "-p" "techne-vm" "--test" "unsafe_ratchet")
         #:environment (if base (list (cons "TECHNE_UNSAFE_BASE" base)) '()))))

(define-step doc "the Rust API's documentation: no broken links or markup"
  (run "cargo" '("doc" "--no-deps" "--release") #:environment '(("RUSTDOCFLAGS" . "-D warnings"))))

(define-step deny "the dependency graph: advisories, licenses, sources (deny.toml)"
  (cargo "deny" "check" "-D" "yanked"))

(define-step typos "spelling"
  (run "typos" '()))

(define-step elisp "the Emacs client compiles without warnings"
  (run "emacs" '("-Q" "--batch" "-L" "editors/emacs" "--eval" "(setq byte-compile-error-on-warn t)"
                 "-f" "batch-byte-compile" "editors/emacs/techne.el")))

;; nextest runs the tests of every test binary in parallel, not doctests.
(define-step nextest "Rust tests of the default crates, Scheme suites in the default mode"
  (run "cargo" '("nextest" "run" "--release" "--no-fail-fast") #:environment '(("TECHNE_TEST_MODES" . "default"))))

(define-step scheme "every workspace Scheme suite (packages, core, editor)"
  (run techne '("test" "--all")))

(define-step gc-stress "the vm Scheme suites, collecting on every allocation"
  (run techne '("test" "--all" "--environment" "vm" "--timeout" "300") #:environment '(("TECHNE_GC_STRESS" . "1"))))

(define-step check "package manifests, library docstrings, editor documentation"
  (run techne '("check" "--all")))

(define-step ert "the Emacs client against the server nextest built"
  (run "emacs" '("-Q" "--batch" "-L" "editors/emacs" "-l" "editors/emacs/techne-test.el"
                 "-f" "ert-run-tests-batch-and-exit")
       #:environment (list (cons "TECHNE_NODE" (absolute (string-append release "techne-node"))))))

(define-step doctest "Rust documentation examples"
  (cargo "test" "--release" "--doc"))

;; A world given what a VM bug would give it reaches nothing of another's.
(define-step hostile "worlds as a boundary between tenants"
  (cargo "test" "--release" "-p" "techne-vm" "--features" "hostile,counting-allocator" "--test" "hostile"))

;; The Scheme suites (own, R7RS, r7rs-benchmarks) in a mode other than the
;; default, which must give the same results. The VM test runner needs no
;; frontend: techne is built without one.
(define (suites mode)
  (run "cargo" '("test" "--release" "--no-fail-fast" "-p" "techne-vm" "--features" "counting-allocator" "--test" "suites")
       #:environment (list (cons "TECHNE_TEST_MODES" mode)))
  ;; The gc mode's VM suite runs in gc-stress.
  (unless (string=? mode "gc")
    (cargo "build" "--release" "-p" "techne-cli" "--no-default-features")
    (run techne '("test" "--all" "--environment" "vm" "--timeout" "120")
         #:environment (cdr (assoc mode '(("interp" ("TECHNE_JIT" . "0"))
                                          ("jit" ("TECHNE_JIT" . "1"))
                                          ("no-ir-interp" ("TECHNE_IR" . "0") ("TECHNE_JIT" . "0"))
                                          ("no-ir-jit" ("TECHNE_IR" . "0") ("TECHNE_JIT" . "1"))))))))

(define-step suites-interp "the suites interpreted" (suites "interp"))
(define-step suites-jit "the suites compiled" (suites "jit"))
(define-step suites-gc "the suites collecting often" (suites "gc"))
(define-step suites-no-ir-interp "the suites interpreted without the IR" (suites "no-ir-interp"))
(define-step suites-no-ir-jit "the suites compiled without the IR" (suites "no-ir-jit"))

;; Random keys for the editor (crates/techne-editor/examples/keyfuzz.rs):
;; an error no command raised, a violation in the editor's code, a crash,
;; a hang or a key over its instruction budget fails, with a short key
;; sequence reproducing it.
(define (keyfuzz fuzz-seeds fuzz-keys count-seeds count-keys)
  (cargo "build" "--release" "-p" "techne-editor" "--example" "keyfuzz")
  (run (string-append release "examples/keyfuzz") (list "fuzz" "--seeds" fuzz-seeds "--keys" fuzz-keys))
  (run (string-append release "examples/keyfuzz") (list "count" "--seeds" count-seeds "--keys" count-keys "--shrink")))

(define-step keyfuzz "random keys for the editor, fixed seeds"
  (keyfuzz "0-7" "300" "0-2" "150"))

;; Nightly: many more traces, from today's seeds (KEYFUZZ_START chooses
;; others); the failure printed is a `keyfuzz replay` command reproducing it.
(define-step keyfuzz-nightly "random keys for the editor, today's seeds"
  (let ((start (string->number (nightly-start "KEYFUZZ" 100))))
    (keyfuzz (string-append (number->string start) "-" (number->string (+ start 99))) "500"
             (string-append (number->string start) "-" (number->string (+ start 7))) "200")))

;; Nightly fuzzers, from today's seeds: reproduce a failure with
;; <PREFIX>_START=<seed> <PREFIX>_SEEDS=1.
(define (fuzzer prefix per . test)
  (let ((start (nightly-start prefix per))
        (seeds (or (env (string-append prefix "_SEEDS")) (number->string per))))
    (run "cargo" (append '("test" "--release" "-p" "techne-vm") test)
         #:environment (list (cons (string-append prefix "_START") start)
                             (cons (string-append prefix "_SEEDS") seeds)))))

(define-step fuzz "the JIT against the interpreter, today's programs"
  (fuzzer "TECHNE_FUZZ" 5000 "--features" "counting-allocator" "--test" "fuzz"))

(define-step host-api "the host API across worlds, today's seeds"
  (fuzzer "TECHNE_HOST_API" 2000 "--features" "counting-allocator" "--test" "host_api"))

(define-step hostile-fuzz "the hostile world's corruption fuzzer, today's seeds"
  (fuzzer "TECHNE_HOSTILE" 1000 "--features" "hostile,counting-allocator" "--test" "hostile" "corruption_fuzz"))

;; The VM's unsafe code under Miri (runtime/TECHNE-VM.md).
(define-step miri "the VM's unsafe code under Miri"
  (let ((tree '(("MIRIFLAGS" . "-Zmiri-permissive-provenance -Zmiri-tree-borrows"))))
    ;; Allocator metadata and values, under default Stacked Borrows.
    (run "cargo" '("miri" "test" "-p" "techne-vm" "--features" "counting-allocator" "--test" "counting")
         #:environment '(("MIRIFLAGS" . "") ("TECHNE_JIT" . "0")))
    (run "cargo" '("miri" "test" "-p" "techne-vm" "--lib" "value::tests")
         #:environment '(("MIRIFLAGS" . "") ("TECHNE_JIT" . "0")))
    (run "cargo" '("miri" "test" "-p" "techne-vm" "--test" "miri") #:environment tree)
    (run "cargo" '("miri" "test" "-p" "techne-vm" "--lib" "vm::tests") #:environment tree)
    (run "cargo" '("miri" "test" "-p" "techne-vm" "--lib" "api::tests") #:environment tree)))

;; Fail closed on new uses anywhere in the repository. Include untracked
;; sources locally. Exclude the macro, this driver, negative tests and the
;; protocol benchmark's generator (the protocol step verifies its output).
(define (contract-sources)
  (call-with-process "git" '("grep" "--untracked" "-lzF" "-e" "define-verified-integer" "-e" "define-verified-cell" "-e" "define-total" "-e" "define-theorem"
                             "--" "*.scm" "*.sld")
    (lambda (p)
      (let ((files (string-split (process-read-all p 'stdout) (string (integer->char 0)))))
        (unless (and (eqv? 0 (process-wait p)) (zero? (process-dropped p)))
          (error "Could not enumerate Scheme files"))
        (remove (lambda (path)
                  (member path '("" "verify.scm" "lisp/techne/verify.sld" "lisp/techne/verify/theory.scm"
                                 "lisp/tests/verify-tests.scm" "lisp/tests/theorem-tests.scm"
                                 "verify/lean/tests.scm" "verify/total/tests.scm"
                                 "verify/lean/cells.scm" "verify/protocol/static.scm")))
                files)))
    #:stderr 'inherit))

;; Optional locally: nix develop .#lean --command target/release/techne run verify.scm lean
(define-step lean "prove declarations and check modular verification (requires Lean 4)"
  (let ((files (contract-sources)))
    (when (null? files) (error "No verified sources found"))
    (for-each (lambda (file) (run techne (list "verify" file))) files))
  (run techne '("test" "-v" "verify/lean/tests.scm" "verify/lean/cells.scm" "verify/total/tests.scm")))

;; The lean step already proves the theorems about sort-by-key and the
;; editor's merge-spans. These independent checks run them and reject
;; incorrect versions of them.
(define-step spans "check sorting, interval merging and mutations of them"
  (run techne '("test" "-v" "verify/sorting/tests.scm" "verify/spans/tests.scm"))
  (run techne '("test" "lisp/editor/tests/orderless.scm")))

(define-step protocol "frozen protocol verification benchmark (requires Lean 4 and editor support)"
  (run techne (list "run" "verify/protocol/benchmark.scm" (absolute techne))))

;; The Kani proofs (`#[kani::proof]`) of every crate declaring cfg(kani):
;; each harness checked for every input its assumptions allow. Kani
;; brings its own toolchain (`cargo kani setup`).
(define-step kani "the Kani proofs, every harness"
  (for-each
   (lambda (crate)
     (cargo "kani" "-p" crate "--lib" "--jobs" "--output-format" "terse"))
   (filter (lambda (crate)
             (let ((manifest (string-append "crates/" crate "/Cargo.toml")))
               (and (file-exists? manifest) (string-contains (file->string manifest) "cfg(kani)"))))
           ;; Directories are listed with a slash after.
           (map (lambda (entry)
                  (if (string-suffix? "/" entry) (substring entry 0 (- (string-length entry) 1)) entry))
                (directory-list "crates")))))

;; ----- Tiers

(define tiers
  '((fast "before handing a change off" fmt clippy nextest scheme check)
    (lint "CI's lint job" fmt clippy unsafe doc deny typos elisp)
    (test "CI's test job" nextest scheme gc-stress check ert doctest hostile)
    (suites "CI's suites jobs; techne ends up built without a frontend"
            suites-interp suites-jit suites-gc suites-no-ir-interp suites-no-ir-jit)
    (nightly "the nightly fuzzers, Miri and Kani" fuzz host-api hostile-fuzz keyfuzz-nightly miri kani)))

;; ----- Command line

(define (list-names)
  (display "Steps:\n")
  (for-each (lambda (s) (display (string-append "  " (symbol->string (car s)) "\t" (cadr s) "\n"))) steps)
  (display "Tiers:\n")
  (for-each (lambda (t)
              (display (string-append "  " (symbol->string (car t)) "\t" (cadr t) ":\n    "
                                      (string-join (map symbol->string (cddr t))) "\n")))
            tiers))

(define (expand name)
  (cond ((assq name tiers) => (lambda (t) (append-map expand (cddr t))))
        ((assq name steps) => list)
        (else (display (string-append "verify: no step or tier " (symbol->string name) "; --list names them\n")
                       (current-error-port))
              (exit 2))))

(define (main args)
  (set! dry-run (and (member "--dry-run" args) #t))
  (let ((args (delete "--dry-run" args)))
    (cond ((or (null? args) (member (car args) '("-h" "--help" "--list")))
           (list-names)
           (exit (if (null? args) 2 0)))
          (else
         (for-each
          (lambda (step)
            (display (string-append "== " (symbol->string (car step)) "\n"))
            (guard (e ((and (pair? e) (eq? (car e) 'failed))
                       (display (string-append "verify: " (symbol->string (car step)) " failed\n") (current-error-port))
                       (exit 1)))
              ((caddr step))))
          (append-map (lambda (a) (expand (string->symbol a))) args))))))

(main (cdr (command-line)))
