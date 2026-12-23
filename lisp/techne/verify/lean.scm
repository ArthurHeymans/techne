;;; Shared transport and proof policy for the offline Lean checks.
(import (techne) (techne path) (techne trusted-process))
(provide lean-executable check-lean-batch lean-version-guard)

(define lean-version-guard "\n#guard Lean.versionString == \"4.34.1\"\n"
  "The Lean command that checks the pinned toolchain version.")

(define (run-lean lean text diagnose)
  (call-with-process lean '("--stdin" "-DwarningAsError=true")
    (lambda (p)
      (let* ((expired #f)
             (watch (spawn (lambda () (sleep 60000) (set! expired #t) (process-kill p))))
             (stdout (spawn (lambda () (process-read-all p 'stdout))))
             (stderr (spawn (lambda () (process-read-all p 'stderr)))))
        (dynamic-wind
          (lambda () #f)
          (lambda ()
            (process-write p text)
            (process-close-input p)
            (let* ((code (process-wait p)) (out (task-join stdout)) (err (task-join stderr)))
              (when expired (error "Lean timed out"))
              (unless (and (eqv? code 0) (zero? (process-dropped p)))
                (display out (current-error-port)) (display err (current-error-port))
                (diagnose out)
                (error "Lean did not establish the contracts"))
              (remove (lambda (s) (string=? s "")) (string-split out "\n"))))
          (lambda () (task-kill watch)))))))

(define (check-report id line)
  (let* ((prefix (string-append "'" id "' depends on axioms: ["))
         (axioms (and (string-prefix? prefix line) (string-suffix? "]" line)
                      (string-split (substring line (string-length prefix) (- (string-length line) 1)) ", "))))
    (unless (or (string=? line (string-append "'" id "' does not depend on any axioms"))
                (and axioms (every (lambda (a) (member a '("propext" "Classical.choice" "Quot.sound"))) axioms)))
      (error "Unexpected Lean axiom report" id line))))

;; Match the caller's toolchain, not just its pathname. A Nix wrapper also
;; embeds the store path of the underlying executable and toolchain.
(define (lean-executable)
  "Return the absolute path to Lean from TECHNE_LEAN or PATH."
  (let* ((configured (get-environment-variable "TECHNE_LEAN"))
         (name (if (or (not configured) (string=? configured "")) "lean" configured))
         (candidate (if (string-contains name "/")
                        (and (executable-file? name) name)
                        (any (lambda (dir)
                               (and (path-absolute? dir)
                                    (let ((file (path-join dir name))) (and (executable-file? file) file))))
                             (string-split (or (get-environment-variable "PATH") "") ":")))))
    (unless candidate (error "Lean 4.34.1 is required; set TECHNE_LEAN or PATH"))
    ;; elan links lean to itself and dispatches on the name it is run as.
    (let ((real (file-truename candidate)))
      (if (string=? (path-file-name real) (path-file-name candidate)) real
          (path-join (file-truename (path-directory candidate)) (path-file-name candidate))))))

(define (check-lean-batch lean text ids diagnose)
  "Run LEAN on TEXT and check one axiom report per theorem in IDS.
On failure, call DIAGNOSE with the output before raising an error."
  (let ((reports (run-lean lean text diagnose)))
    (unless (= (length reports) (length ids)) (error "Incomplete Lean report" reports))
    (for-each check-report ids reports)))
