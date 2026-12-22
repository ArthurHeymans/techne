(define scan-proof " := by
  apply Cover.inductionRule
  · intro a b; rfl
  · intro b; rfl
  · intro a b acc ha hb h
    unfold Cover.Good Cover.ByStart at *
    by_cases c : b.1 ≤ a.2
    case' pos => refine ⟨(a.1, max a.2 b.2), acc, ?_⟩
    case' neg => refine ⟨b, a :: acc, ?_⟩
    all_goals
      simp [Cover.update, Cover.stackEval, evaluate, Core.eval, Core.args, env, sem, Core.bind, Core.ret,
            Core.choose, compareAll, chain, bin, Cover.first, Cover.rest, Cover.empty, Cover.push, Cover.make,
            List.lookup, c, Cover.Has, Cover.Gap, Cover.Good, Cover.cons]
      all_goals (repeat' (first | (intro) | apply And.intro)) <;> (first | omega | grind)
  · intro xs; rfl
")
;; Small pairs of admissible spans in both orders. These are replay inputs,
;; never the domain of the Lean proof. Adjacency, containment and gaps all
;; occur within five coordinates.
(define (scan-witness try)
  (let ((spans (append-map (lambda (x) (map (lambda (y) (list x y)) (iota (- 4 x) (+ x 1)))) (iota 4))))
    (any (lambda (a)
           (any (lambda (b)
                  (let ((args (list (list a b)))) (try args args))) spans)) spans)))

(define (scan-goal proc spec)
  (define (encode term)
    (numeric-expression term (lambda (callee) (error "Unexpected scan dependency" callee))))
  (match (map encode (contract-scan spec))
    [(list less step finish)
     (let ((claim (string-append "Cover.Valid " less " (Cover.update " step
                                 ") (fun xs => Cover.stackEval " finish " [.stack xs])")))
       (make-goal (contract-name spec) (list (cons "input" (car (contract-parameters spec))))
                  (string-append " : " claim) scan-proof proc scan-witness
                  '(private-input captured-sort-permutation-and-order captured-left-fold) "Scan.lean"
                  (lambda (lean core goal) (refute-scan lean core goal claim))))]))

;; Refute a false universal claim directly when the compiled step has a
;; concrete violation. A runtime rejection alone is not a Lean refutation.
;; Try boundary points of both intervals, never user-supplied Lean text.
(define (refute-scan lean core goal claim)
  (define (span a) (string-append "(" (nat (car a)) "," (nat (cadr a)) ")"))
  (match (witness goal)
    [(and report (list 'counterexample _ (list (list _ a b)) _))
     (let* ((pair (sort (list a b) (lambda (x y) (< (car x) (car y)))))
            (args (string-append (span (car pair)) " " (span (cadr pair))))
            (points (delete-duplicates (append a b)))
            (proof (string-append core (file->string (path-join (%lisp-directory) "techne/verify/Refute.lean"))
                     "\ntheorem refuted : ¬ (" claim ") := by\n  first\n"
                     (apply string-append
                       (map (lambda (x) (string-append "  | apply Cover.rejectPair " args " " (nat x) " <;> decide\n")) points))
                     "#print axioms refuted\n")))
       (check-lean-batch lean proof '("refuted") (lambda (_) #f))
       (write report (current-error-port)) (newline (current-error-port))
       (error "Lean refuted the scan contract" (goal-name goal)))]
    [#f #f]))
