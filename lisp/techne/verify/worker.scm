;;; techne verify: load trusted files, collect their contracts, and check one
;;; Lean batch. No user identifiers, strings or source text enter Lean.
(import (techne) (techne path) (techne crypto) (techne verify) (techne trusted-process) (srfi 1))

(define (numbered prefix i) (string-append prefix (number->string i)))
(define (binder i) (numbered "_x" i))
(define (val text) (string-append "(val " text ")"))
(define (bind name term body) (string-append "(Contract.bind " term " (fun " name " => " body "))"))
(define (branch c y n) (string-append "(branch " c " " y " " n ")"))
(define (binary op a b) (string-append "(binary " op " " a " " b ")"))
(define ops '((+ . "(· + ·)") (- . "(· - ·)") (* . "(· * ·)") (min . "min") (max . "max")
              (< . "(· < ·)") (<= . "(· ≤ ·)") (= . "(· = ·)") (> . "(· > ·)") (>= . "(· ≥ ·)")))

;; Bind arguments once, in evaluation order. Comparisons must share the
;; middle argument even when it is a call with a non-unique postcondition.
(define (lower term env visit fresh)
  (define (emit x) (lower x env visit fresh))
  (define (with-values xs k)
    (let ((vars (map (lambda (_) (fresh)) xs)))
      (fold-right bind (k vars) vars (map emit xs))))
  (match term
    [(? exact-integer? n) (val (string-append "(" (number->string n) " : Int)"))]
    [#t (val "True")]
    [#f (val "False")]
    [(list 'local i) (val (cdr (assv i env)))]
    [(list 'if c y n) (branch (emit c) (emit y) (emit n))]
    [(list 'let bs body)
     (let ((vars (map (lambda (b) (cons (car b) (numbered "_l" (car b)))) bs)))
       (fold-right bind (lower body (append vars env) visit fresh) (map cdr vars) (map (lambda (b) (emit (cadr b))) bs)))]
    [(list 'not x) (branch (emit x) (val "False") (val "True"))]
    [(cons 'and xs) (fold-right (lambda (x k) (branch (emit x) k (val "False"))) (val "True") xs)]
    [(cons 'or xs) (fold-right (lambda (x k) (branch (emit x) (val "True") k)) (val "False") xs)]
    [(cons 'invoke (cons callee xs))
     (visit callee)
     (with-values xs
       (lambda (vars)
         (let* ((spec (integer-contract callee)) (n (length vars))
                (scope (map cons (iota n) vars)) (after (cons (cons n "_r") scope)))
           (string-append "(invoke " (lower (contract-before spec) scope visit fresh)
                          " (fun _r => " (lower (contract-after spec) after visit fresh) "))"))))]
    [(cons (and op (or '< '<= '= '> '>=)) xs)
     (with-values xs
       (lambda (vs)
         (let ((op (cdr (assq op ops))))
           (let loop ((vs vs))
             (let ((pair (binary op (val (car vs)) (val (cadr vs)))))
               (if (null? (cddr vs)) pair (binary "And" pair (loop (cdr vs)))))))))]
    [(list '- x) (binary "(· - ·)" (val "(0 : Int)") (emit x))]
    [(cons op xs)
     (if (null? xs) (val (if (eq? op '*) "(1 : Int)" "(0 : Int)"))
         (fold (lambda (x acc) (binary (cdr (assq op ops)) acc (emit x))) (emit (car xs)) (cdr xs)))]))

;; Return a topological list. A caller depends on each callee's *statement*,
;; not its implementation. Check the latter independently, even on cache hits.
(define (obligations roots)
  (let ((seen '()) (out '()))
    (define (visit proc)
      (unless (memq proc seen)
        (set! seen (cons proc seen))
        (let* ((spec (integer-contract proc)) (params (contract-parameters spec))
               (counter 0) (fresh (lambda () (set! counter (+ 1 counter)) (numbered "_a" counter)))
               (n (length params)) (ids (iota n)) (vars (map binder ids))
               (env (map cons ids vars)) (after (cons (cons n "_r") env))
               (signature (if (zero? n) "" (string-append " (" (string-join vars " ") " : Int)")))
               (goal (string-append signature " : Valid " (lower (contract-before spec) env visit fresh)
                                    " " (lower (contract-body spec) env visit fresh)
                                    " (fun _r => " (lower (contract-after spec) after visit fresh) ")")))
          (set! out (cons (list (contract-name spec) (map cons vars params) goal proc) out)))))
    (for-each visit roots)
    (reverse out)))

(define proof
  " := by\n  simp [Valid, invoke, branch, binary, Contract.bind, val] <;> (repeat' (first | (intro) | apply And.intro)) <;> (first | omega | grind)\n")

;; A tactic failure alone proves nothing. Report a counterexample only if
;; the actual contracted procedure fails on a concrete, admissible input.
(define (witness goal)
  (match goal
    [(list name vars _ proc)
     (let ((budget 64))
       (define (try args)
         (set! budget (- budget 1))
         (guard (e ((integer-contract-violation? proc e)
                    (list 'counterexample name (map cons (map cdr vars) args) (error-object-message e)))
                   (#t #f))
           (apply proc args) #f))
       (let loop ((vs vars) (args '()))
         (and (positive? budget)
              (if (null? vs) (try (reverse args))
                  (any (lambda (v) (loop (cdr vs) (cons v args))) '(0 1 -1 2))))))]))

(define (run-lean lean text goals)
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
                (for-each (lambda (goal i)
                            (let ((prefix (string-append "'" (numbered "checked" i) "' ")))
                              (when (any (lambda (line) (and (string-prefix? prefix line) (string-contains line "sorryAx")))
                                         (string-split out "\n"))
                                (write (list 'unproved (car goal)) (current-error-port))
                                (newline (current-error-port))
                                (cond ((witness goal) => (lambda (w) (write w (current-error-port)) (newline (current-error-port))))))))
                          goals (iota (length goals)))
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
  (let* ((configured (get-environment-variable "TECHNE_LEAN"))
         (name (if (or (not configured) (string=? configured "")) "lean" configured))
         (candidate (if (string-contains name "/")
                        (and (executable-file? name) name)
                        (any (lambda (dir)
                               (and (path-absolute? dir)
                                    (let ((file (path-join dir name))) (and (executable-file? file) file))))
                             (string-split (or (get-environment-variable "PATH") "") ":")))))
    (unless candidate (error "Lean 4.34.1 is required; set TECHNE_LEAN or PATH"))
    (file-truename candidate)))

(define (binary-digest path)
  (call-with-port (open-binary-input-file path)
    (lambda (port)
      (let loop ((chunks '()))
        (let ((chunk (read-bytevector 65536 port)))
          (if (eof-object? chunk)
              (hex-encode (sha-256 (apply bytevector-append (reverse chunks))))
              (loop (cons chunk chunks))))))))

(define (verify goals cache)
  (when (null? goals) (error "No integer contracts loaded"))
  (let* ((lean (lean-executable))
         (digest (and cache (binary-digest lean)))
         (core (string-append (file->string (path-join (%lisp-directory) "techne/verify/Core.lean"))
                              "\n#guard Lean.versionString == \"4.34.1\"\nset_option linter.unusedSimpArgs false\n")))
    (define (key goal) (hex-encode (sha-256 (string-append lean "\n" digest "\n" core (caddr goal) proof))))
    (define (receipt goal) (path-join cache (key goal)))
    (define (hit? goal) (and cache (file-exists? (receipt goal)) (string=? (file->string (receipt goal)) (key goal))))
    (define (publish goal)
      (let ((tmp (path-join cache (string-append ".stage-" (hex-encode (random-bytes 16))))))
        (dynamic-wind
          (lambda () #f)
          (lambda ()
            (call-with-output-file tmp (lambda (p) (display (key goal) p)))
            ;; Another checker may have published the same result first.
            (guard (e ((hit? goal) #t)) (rename-file tmp (receipt goal))))
          (lambda () (when (file-exists? tmp) (delete-file tmp))))))
    (when cache (make-directory cache))
    (let* ((todo (remove hit? goals)) (ids (map (lambda (i) (numbered "checked" i)) (iota (length todo)))))
      (unless (null? todo)
        (let* ((parts (map (lambda (id goal)
                             (write (list 'checking id (car goal) (cadr goal))) (newline)
                             (string-append "theorem " id (caddr goal) proof "#print axioms " id "\n")) ids todo))
               (reports (run-lean lean (apply string-append core parts) todo)))
          (unless (= (length reports) (length todo)) (error "Incomplete Lean report" reports))
          (for-each check-report ids reports)
          (when cache
            (unless (string=? digest (binary-digest lean)) (error "Lean executable changed during verification"))
            (for-each publish todo))))
      (write (list 'proved (length todo) 'cached (- (length goals) (length todo)))) (newline))))

(define (main cache files)
  (let ((roots (collect-integer-contracts
                 (lambda ()
                   (for-each (lambda (file) (eval `(require ,file) (environment '(techne)))) files)))))
    (verify (obligations roots) (and (not (string=? cache "")) cache))))
(main (cadr (command-line)) (cddr (command-line)))
