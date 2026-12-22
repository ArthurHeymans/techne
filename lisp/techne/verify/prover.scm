(define (numbered prefix i) (string-append prefix (number->string i)))
(define (binder i) (numbered "_x" i))
(define-record-type obligation
  (make-goal name vars statement proof proc replay assumptions theory refute)
  obligation?
  (name goal-name) (vars goal-vars) (statement goal-statement)
  (proof goal-proof) (proc goal-proc) (replay goal-replay)
  (assumptions goal-assumptions) (theory goal-theory) (refute goal-refute))

;; Each syntactic call receives an independent, universally quantified
;; result. The evaluator prunes replies outside the callee's postcondition.
(define (scalar-goal proc spec visit)
  (let* ((params (contract-parameters spec)) (vars (map binder (iota (length params))))
         (cell? (eq? (contract-kind spec) 'cell)) (answers '()))
    (define (summary callee)
      (visit callee)
      (let* ((s (integer-contract callee)) (a (numbered "_a" (length answers))))
        (set! answers (cons a answers))
        (string-append "(invoke " (numeric-expression (contract-before s) summary) " "
                       (numeric-expression (contract-after s) summary) " " a ")")))
    (define (replay try)
      (let ((budget 64))
        (let loop ((vs vars) (args '()))
          (and (positive? budget)
               (if (pair? vs) (any (lambda (v) (loop (cdr vs) (cons v args))) '(0 1 -1 2))
                   (let ((xs (reverse args)))
                     (set! budget (- budget 1))
                     (try xs (if cell? (cons (box (car xs)) (cdr xs)) xs))))))))
    (let* ((fields (append (list contract-before contract-body contract-after)
                           (if cell? (list contract-exception) '())))
           (terms (map (lambda (get) (numeric-expression (get spec) summary)) fields))
           (names (append vars answers))
           (signature (if (null? names) "" (string-append " (" (string-join names " ") " : Int)")))
           (predicate (if cell? (string-append "CellValid " (car vars) " " (lean-list (cdr vars)))
                           (string-append "Valid " (lean-list vars))))
           (statement (string-append signature " : " predicate " " (string-join terms " "))))
      (make-goal (contract-name spec) (map cons vars params) statement arithmetic-proof proc replay
                 (if cell? '(exclusive-cell) '()) #f #f))))

(define (obligations roots)
  (let ((seen '()) (out '()))
    (define (visit proc)
      (unless (memq proc seen)
        (set! seen (cons proc seen))
        (let* ((spec (procedure-contract proc))
               (goal (case (contract-kind spec)
                       ((integer cell) (scalar-goal proc spec visit))
                       ((scan) (scan-goal proc spec))
                       (else (error "Unknown contract" spec)))))
          (set! out (cons goal out)))))
    (for-each visit roots)
    (reverse out)))

(define arithmetic-proof
  " := by
  simp only [List.map_cons, List.map_nil, List.cons_append, List.nil_append, Nat.reduceEqDiff,
             Nat.reduceAdd, beq_self_eq_true, Nat.reduceBEq, ite_true, ite_false, Bool.false_eq_true,
             ↓Valid, ↓CellValid, ↓holds, ↓evaluate, ↓env, ↓truth, ↓Core.eval, ↓Core.args, sem,
             ↓Core.wp_bind, ↓Core.wp_ret, ↓Core.wp_choose, ↓Core.wp_stop, ↓wp_read, ↓wp_write,
             raiseError, bin, compareAll, chain, negate, invoke, List.lookup] <;>
    simp [chain, bin, negate, Core.wp_bind, Core.wp_choose, Core.wp_ret, Core.wp_stop] <;>
    (repeat' (first | (intro) | apply And.intro)) <;>
    (first | omega | grind)
")

(define-record-type replay
  (make-replay inputs message)
  replay?
  (inputs replay-inputs) (message replay-message))

(define (report-replay goal replay)
  (let ((bindings (map cons (map cdr (goal-vars goal)) (replay-inputs replay))))
    (write (list 'counterexample (goal-name goal) bindings (replay-message replay)) (current-error-port))
    (newline (current-error-port))))

;; A tactic failure alone proves nothing. Report a counterexample only if
;; the actual contracted procedure fails on a concrete, admissible input.
(define (witness goal)
  (define proc (goal-proc goal))
  ((goal-replay goal)
   (lambda (input args)
     (guard (e ((integer-contract-violation? proc e)
                (make-replay input (error-object-message e)))
               (#t #f))
       (apply proc args) #f))))

(define (diagnose goals out)
  (for-each (lambda (goal i)
              (let ((prefix (string-append "'" (numbered "checked" i) "' ")))
                (when (any (lambda (line) (and (string-prefix? prefix line) (string-contains line "sorryAx")))
                           (string-split out "\n"))
                  (write (list 'unproved (goal-name goal)) (current-error-port))
                  (newline (current-error-port))
                  (cond ((witness goal) => (lambda (w) (report-replay goal w)))))))
            goals (iota (length goals))))

(define (binary-digest path)
  (call-with-port (open-binary-input-file path)
    (lambda (port)
      (let loop ((chunks '()))
        (let ((chunk (read-bytevector 65536 port)))
          (if (eof-object? chunk)
              (hex-encode (sha-256 (apply bytevector-append (reverse chunks))))
              (loop (cons chunk chunks))))))))

(define (discharge goals cache)
  (when (null? goals) (error "No integer contracts loaded"))
  (let* ((lean (lean-executable))
         (digest (and cache (binary-digest lean)))
         (core (string-append (core-source) (file->string (path-join (%lisp-directory) "techne/verify/Core.lean"))
                              (apply string-append
                                (map (lambda (file) (file->string (path-join (%lisp-directory) "techne/verify" file)))
                                     (delete-duplicates (filter-map goal-theory goals))))
                              lean-version-guard "set_option linter.unusedSimpArgs false\n")))
    (define (key goal) (hex-encode (sha-256 (string-append lean "\n" digest "\n" core (goal-statement goal) (goal-proof goal)))))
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
    (define (check-batch batch)
      (define ids (map (lambda (i) (numbered "checked" i)) (iota (length batch))))
      (define (render id goal)
        (write (list 'checking id (goal-name goal) (goal-vars goal))) (newline)
        (string-append "theorem " id (goal-statement goal) (goal-proof goal) "#print axioms " id "\n"))
      (check-lean-batch lean (apply string-append core (map render ids batch)) ids
                        (lambda (out) (diagnose batch out))))
    (let ((assumptions (delete-duplicates (append-map goal-assumptions goals))))
      (when (pair? assumptions) (write (cons (quote assumes) assumptions)) (newline)))
    (when cache (make-directory cache))
    (let ((todo (remove hit? goals)))
      (for-each
        (lambda (goal)
          (let ((replay (and (goal-refute goal) (witness goal))))
            (when replay
              ;; Preserve the observed failure even if Lean cannot establish
              ;; the negation. Only a checked proof earns the refuted label.
              (report-replay goal replay)
              (guard (e (#t (write (list 'unproved (goal-name goal)) (current-error-port))
                            (newline (current-error-port)) (raise e)))
                ((goal-refute goal) lean core (replay-inputs replay)))
              (error "Lean refuted the scan contract" (goal-name goal)))))
        todo)
      ;; Bound aggregate simplification work without changing the prover
      ;; deadline. A large individual obligation always runs in full.
      (let loop ((rest todo) (batch '()) (size 0))
        (cond ((null? rest) (unless (null? batch) (check-batch (reverse batch))))
              ((and (pair? batch) (> (+ size (string-length (goal-statement (car rest)))) 2400))
               (check-batch (reverse batch)) (loop rest '() 0))
              (else (loop (cdr rest) (cons (car rest) batch) (+ size (string-length (goal-statement (car rest))))))))
      ;; Never publish a caller if any of its dependencies failed.
      (when (and cache (pair? todo))
        (unless (string=? digest (binary-digest lean)) (error "Lean executable changed during verification"))
        (for-each publish todo))
      (list 'proved (length todo) 'cached (- (length goals) (length todo))))))

(define (verification-obligations proc)
  "Return the Lean goals for PROC and its dependencies.
Each entry contains the definition name, input bindings and statement."
  (unless (procedure-contract proc) (error "No declared contract" proc))
  (map (lambda (g) (list (goal-name g) (goal-vars g) (goal-statement g)))
       (obligations (list proc))))

(define (verify-procedures roots #:cache [cache #f])
  "Check ROOTS and their captured callees, optionally using trusted CACHE.
Return (proved N cached M) on success. A failure raises an error."
  (for-each (lambda (p) (unless (procedure-contract p) (error "No declared contract" p))) roots)
  (discharge (obligations roots) cache))

(define (verify proc #:cache [cache #f])
  "Prove the contract of PROC, optionally using trusted CACHE.
This checks the given procedure, not future bindings of its name."
  (verify-procedures (list proc) #:cache cache))
