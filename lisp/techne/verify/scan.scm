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
     (make-goal (contract-name spec) (list (cons "input" (car (contract-parameters spec))))
                (string-append " : Cover.Valid " less " (Cover.update " step
                               ") (fun xs => Cover.stackEval " finish " [.stack xs])")
                scan-proof proc scan-witness
                '(private-input captured-sort-permutation-and-order captured-left-fold) "Scan.lean")]))
