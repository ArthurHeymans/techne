(define (numbered prefix i) (string-append prefix (number->string i)))
(define (binder i) (numbered "_x" i))
;; KIND is scalar for contracts, definition for a total procedure, or claim
;; for theorems and calls. REPLAY looks for a witness of a scalar goal.
(define-record-type obligation
  (make-goal name vars statement proof proc kind replay assumptions context)
  obligation?
  (name goal-name) (vars goal-vars) (statement goal-statement)
  (proof goal-proof) (proc goal-proc) (kind goal-kind) (replay goal-replay)
  (assumptions goal-assumptions) (context goal-context))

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
      (make-goal (contract-name spec) (map cons vars params) statement arithmetic-proof proc 'scalar replay
                 (if cell? '(exclusive-cell) '()) ""))))

(define (obligations roots)
  (let ((seen '()) (out '()))
    (define (visit proc)
      (unless (memq proc seen)
        (set! seen (cons proc seen))
        (let* ((spec (procedure-contract proc))
               (kind (contract-kind spec))
               (goal (case kind
                       ((integer cell) (scalar-goal proc spec visit))
                       ((total) (total-goal proc spec visit))
                       ((theorem) (theorem-goal proc spec visit))
                       (else (error "Unknown contract" spec))))
               (calls (and (memq kind '(total theorem)) (calls-goal proc spec visit))))
          (set! out (append (if (and calls (eq? kind 'total)) (list calls goal) (if calls (list goal calls) (list goal))) out)))))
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
  (make-replay name inputs message)
  replay?
  (name replay-name) (inputs replay-inputs) (message replay-message))

(define (report-replay proc replay)
  (let ((bindings (map cons (contract-parameters (procedure-contract proc)) (replay-inputs replay))))
    (write (list 'counterexample (replay-name replay) bindings (replay-message replay)) (current-error-port))
    (newline (current-error-port))))

;; A tactic failure alone proves nothing. Report a counterexample only if
;; the actual contracted procedure fails on a concrete, admissible input.
(define (witness goal)
  (define proc (goal-proc goal))
  ((goal-replay goal)
   (lambda (input args)
     (guard (e ((integer-contract-violation? proc e)
                (make-replay (goal-name goal) input (error-object-message e)))
               (#t #f))
       (apply proc args) #f))))

(define (diagnose goals out)
  (define lines (string-split out "\n"))
  (for-each (lambda (goal i)
              (let ((prefix (string-append "'" (numbered "checked" i) "' ")))
                ;; A rejected definition leaves its goal without a report.
                (unless (any (lambda (line) (and (string-prefix? prefix line) (not (string-contains line "sorryAx")))) lines)
                  (write (list 'unproved (goal-name goal)) (current-error-port))
                  (newline (current-error-port))
                  (unless (typed? goal)
                    (cond ((witness goal) => (lambda (w) (report-replay (goal-proc goal) w))))))))
            goals (iota (length goals))))
(define (definition? goal) (eq? (goal-kind goal) 'definition))
(define (claim? goal) (eq? (goal-kind goal) 'claim))
(define (typed? goal) (or (definition? goal) (claim? goal)))

(define (binary-digest path)
  (call-with-port (open-binary-input-file path)
    (lambda (port)
      (let loop ((chunks '()))
        (let ((chunk (read-bytevector 65536 port)))
          (if (eof-object? chunk)
              (hex-encode (sha-256 (apply bytevector-append (reverse chunks))))
              (loop (cons chunk chunks))))))))

(define (discharge goals cache)
  (when (null? goals) (error "No contracts, total procedures or theorems loaded"))
  (let* ((lean (lean-executable))
         (digest (and cache (binary-digest lean)))
         (pure (string-append lean-version-guard "set_option linter.all false\n"))
         (evaluator (string-append (core-source) (file->string (path-join (%lisp-directory) "techne/verify/Core.lean")) pure)))
    ;; Contracts are stated about an evaluator. The other goals need only
    ;; Lean's own functions and lists.
    (define (core goal) (if (typed? goal) pure evaluator))
    (define (key goal)
      (hex-encode (sha-256 (string-append lean "\n" digest "\n" (core goal) (goal-context goal) "\n" (goal-statement goal) (goal-proof goal)))))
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
    (define (goal-ids batch) (map (lambda (i) (numbered "checked" i)) (iota (length batch))))
    (define (announce id goal) (write (list 'checking id (goal-name goal) (goal-vars goal))) (newline))
    (define (check-batch batch)
      (define ids (goal-ids batch))
      (define (render id goal)
        (announce id goal)
        (string-append "namespace For" id "\n" (goal-context goal) "end For" id "\nopen For" id " in\n"
                       "theorem " id (goal-statement goal) (goal-proof goal) "#print axioms " id "\n"))
      (check-lean-batch lean (apply string-append (core (car batch)) (map render ids batch)) ids
                        (lambda (out) (diagnose batch out))))
    (let ((assumptions (delete-duplicates (append-map goal-assumptions goals))))
      (when (pair? assumptions) (write (cons (quote assumes) assumptions)) (newline)))
    (when cache (make-directory cache))
    ;; Bound aggregate simplification work without changing the prover
    ;; deadline. A large individual obligation always runs in full.
    (define (check-all goals)
      (define (size goal) (+ (string-length (goal-context goal)) (string-length (goal-statement goal))))
      (let loop ((rest goals) (batch '()) (total 0))
        (cond ((null? rest) (unless (null? batch) (check-batch (reverse batch))))
              ((and (pair? batch) (> (+ total (size (car rest))) 2400))
               (check-batch (reverse batch)) (loop rest '() 0))
              (else (loop (cdr rest) (cons (car rest) batch) (+ total (size (car rest))))))))
    ;; Definitions share the procedures they call. A cached goal's key still
    ;; covers all of them.
    (define (check-definitions goals)
      (unless (null? goals)
        (let* ((n (min 8 (length goals))) (batch (take goals n)) (rest (drop goals n)))
          (let ((ids (goal-ids batch)))
            (for-each announce ids batch)
            (check-lean-batch lean (string-append pure (definition-checks (map goal-proc batch) ids)) ids
                              (lambda (out) (diagnose batch out))))
          (check-definitions rest))))
    (define (check-samples goals)
      (unless (null? goals)
        (let* ((n (min 8 (length goals))) (batch (take goals n)) (rest (drop goals n)))
          (check-lean-batch lean (string-append pure (execution-checks (map goal-proc batch))) '()
            (lambda (_) (display "Lean and Techne disagree on a sample\n" (current-error-port))))
          (check-samples rest))))
    (let*-values (((todo) (remove hit? goals))
                  ((typed contracts) (partition typed? todo))
                  ((totals claims) (partition definition? typed)))
      (check-all contracts)
      (check-definitions totals)
      ;; Procedures are now known to terminate, so they can run. Report a
      ;; false claim directly instead of waiting for tactics.
      (for-each
        (lambda (proc)
          (let ((replay (refute proc)))
            (when replay
              (report-replay proc replay)
              (error (replay-message replay) (replay-name replay)))))
        (delete-duplicates (map goal-proc (filter claim? goals))))
      (check-all claims)
      ;; No call breaks a precondition now, so no sample can fail. A cached
      ;; proof says nothing about the VM running them now, so these checks
      ;; include cached goals.
      (check-samples (filter definition? goals))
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
