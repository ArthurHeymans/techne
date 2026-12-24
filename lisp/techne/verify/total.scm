;;; Lean goals for total procedures and theorems. Each reachable procedure
;;; becomes a Lean function, which Lean must show to terminate. A theorem
;;; becomes a proposition, with the lemmas it uses as hypotheses. Every
;;; name printed here is generated. Nothing from the source is.

(define (lean-type type vars)
  (define (emit t)
    (match t
      ['Integer "Int"]
      ['Boolean "Bool"]
      [(list 'var a) (numbered "a" (list-index (lambda (v) (eq? v a)) vars))]
      [(list 'List t) (string-append "(List " (emit t) ")")]
      [(list 'Tuple) "Unit"]
      [(list 'Tuple t) (emit t)]
      [(cons 'Tuple (cons t ts)) (string-append "(" (emit t) " × " (emit (cons 'Tuple ts)) ")")]))
  (emit type))

(define (local-name i) (if (negative? i) (numbered "y" (- i)) (numbered "x" i)))
(define (type-binders vars)
  (apply string-append
    (map (lambda (i) (string-append " {" (numbered "a" i) " : Type} [DecidableEq " (numbered "a" i) "] [Inhabited " (numbered "a" i) "]")) (iota (length vars)))))
(define (binders vars types)
  (apply string-append (type-binders vars)
    (map (lambda (t i) (string-append " (" (local-name i) " : " (lean-type t vars) ")")) types (iota (length types)))))

;; Boolean terms have two forms. The prover searches propositions far
;; better, so conditions and statements use them, and results use Bool.
;; With GUARDS, a later operand that calls a procedure sees the earlier
;; ones, as its termination proof may need.
(define (total-terms vars function self #:guards [guards #f])
  (define (type t) (lean-type t vars))
  (define (paren . parts) (string-append "(" (string-join parts " ") ")"))
  (define (cases emit scrutinee head tail empty nonempty)
    ;; Name the equation unless the list is a name. Recursion on a list in a
    ;; tuple needs it to decrease.
    (paren "match" (match scrutinee [(or (list 'local _) (list 'only (list 'local _))) ""] [_ (string-append (numbered "e" (- tail)) " :")]) (value scrutinee) "with | [] =>" (emit empty) "|" (local-name head) "::" (local-name tail) "=>" (emit nonempty)))
  (define (value x)
    (match x
      [(? exact-integer? n) (paren (number->string n) ": Int")]
      [(? boolean? b) (if b "true" "false")]
      [(list 'local i) (local-name i)]
      [(list 'unit) "()"]
      [(list 'nil t) (paren "[] :" (type t))]
      [(list 'let i v body) (paren "let" (local-name i) ":=" (value v) ";" (value body))]
      [(list 'if c a b) (paren "if" (proposition c) "then" (value a) "else" (value b))]
      [(list 'case s h t a b) (cases value s h t a b)]
      [(list 'cons a b) (paren (value a) "::" (value b))]
      [(cons 'tuple xs) (paren (string-join (map value xs) ", "))]
      [(list 'first a) (string-append (value a) ".1")]
      [(list 'rest a) (string-append (value a) ".2")]
      [(list 'only a) (value a)]
      [(list 'length a) (paren (paren "List.length" (value a)) ": Int")]
      [(list 'and a b) (if guards (value (list 'if a b #f)) (paren (value a) "&&" (value b)))]
      [(list 'or a b) (if guards (value (list 'if a #t b)) (paren (value a) "||" (value b)))]
      [(list 'not a) (paren "!" (value a))]
      [(cons (or 'compare 'equal) _) (paren "decide" (proposition x))]
      [(list 'arith op) (value (if (eq? op '*) 1 0))]
      [(list 'arith '- a) (paren "-" (value a))]
      [(cons 'arith (cons op (cons a rest)))
       (fold (lambda (b acc) (if (memq op '(min max)) (paren (symbol->string op) acc (value b)) (paren acc (symbol->string op) (value b))))
             (value a) rest)]
      [(cons 'call (cons f args)) (apply paren (function f) (map value args))]
      [(cons 'self args) (apply paren self (map value args))]
      [(cons 'meets (cons f args)) (apply paren (requires-name (function f)) (map value args))]
      ;; Lean's functions have a value for all arguments. No proof can use
      ;; this one: the goals about calls show that it is never reached.
      [(list 'unreachable t) (paren "default :" (type t))]))
  (define (proposition x)
    (match x
      [#t "True"]
      [#f "False"]
      [(list 'not a) (paren "¬" (proposition a))]
      [(list 'and a b) (paren (proposition a) "∧" (proposition b))]
      [(list 'or (list 'not a) b) (paren (proposition a) "→" (proposition b))]
      [(list 'or a b) (paren (proposition a) "∨" (proposition b))]
      [(list 'equal a b) (paren (value a) "=" (value b))]
      [(cons 'compare (cons op xs))
       (paren (string-join (map (lambda (a b) (paren (value a) (cdr (assq op comparisons)) (value b))) xs (cdr xs)) " ∧ "))]
      [(list 'let i v body) (paren "let" (local-name i) ":=" (value v) ";" (proposition body))]
      [(list 'if c a b) (paren (paren (proposition c) "→" (proposition a)) "∧" (paren "¬" (proposition c) "→" (proposition b)))]
      [(list 'case s h t a b) (cases proposition s h t a b)]
      [_ (paren (value x) "= true")]))
  (values value proposition))

;; The precondition of the function F.
(define (requires-name f) (string-append f "r"))

(define (called-procedures term)
  (match term
    [(cons (or 'call 'meets) (cons f args)) (cons f (append-map called-procedures args))]
    [(cons _ rest) (append-map called-procedures (filter pair? rest))]
    [_ '()]))

(define (theory proc) (contract-theory (procedure-contract proc)))

;; The total procedures reachable from TERMS, callees first.
(define (reachable-totals terms)
  (let ((seen '()) (out '()))
    (define (visit proc)
      (unless (memq proc seen)
        (set! seen (cons proc seen))
        (match (theory proc)
          [(list _ _ body _ _ _ measure requires) (for-each visit (called-procedures (list 'and body measure requires)))])
        (set! out (cons proc out))))
    (for-each visit (append-map called-procedures terms))
    (reverse out)))

(define (function-names procs)
  (lambda (f) (numbered "f" (list-index (lambda (p) (eq? p f)) procs))))

(define (definitions procs)
  (define function (function-names procs))
  (apply string-append
    (map (lambda (proc)
           (match (theory proc)
             [(list vars types body _ _ result measure requires)
              (let-values (((value proposition) (total-terms vars function (function proc) #:guards measure)))
                (string-append
                  (if (eq? requires #t) ""
                      (string-append "def " (requires-name (function proc)) (binders vars types) " : Bool := " (value requires) "\n"))
                  "def " (function proc) (binders vars types) " : " (lean-type result vars) " := " (value body) "\n"
                  (if measure
                      (string-append "termination_by (" (value measure) ").toNat\ndecreasing_by all_goals (first | omega | grind)\n")
                      "")))]))
         procs)))

(define (theory-goal proc spec statement proof procs kind #:name [name (contract-name spec)])
  (make-goal name
             (map (lambda (x i) (cons (local-name i) x)) (contract-parameters spec) (iota (length (contract-parameters spec))))
             statement proof proc kind #f '() (definitions procs)))

;; Accepting the definition is the proof of termination. Naming it in a
;; theorem makes the axiom report cover it.
(define (exists-statement name) (string-append " : ∃ g, g = @" name))
(define exists-proof " := ⟨_, rfl⟩\n")
(define (total-goal proc spec visit)
  (let* ((procs (reachable-totals (list (list 'call proc)))))
    (for-each visit (delete proc procs))
    (theory-goal proc spec (exists-statement ((function-names procs) proc)) exists-proof procs 'definition)))

;; Check several definitions at once, printing each callee only once.
(define (definition-checks targets ids)
  (let* ((procs (reachable-totals (map (lambda (p) (list 'call p)) targets))) (function (function-names procs)))
    (apply string-append (definitions procs)
      (map (lambda (proc id) (string-append "theorem " id (exists-statement (function proc)) exists-proof "#print axioms " id "\n"))
           targets ids))))

;; The translation to Lean is trusted, so test it. Compare each function
;; with the compiled procedure on a few inputs. Type variables take
;; integers. Call this only once Lean has accepted the definitions.
(define (execution-checks targets)
  (define procs (reachable-totals (map (lambda (p) (list 'call p)) targets)))
  (define (literal type x)
    (match type
      ['Boolean (if x "true" "false")]
      [(list 'List t) (lean-list (map (lambda (y) (literal t y)) x))]
      [(cons 'Tuple ts) (string-append "(" (string-join (map literal ts x) ", ") ")")]
      [_ (string-append "(" (number->string x) ")")]))
  (define (typed-literal type x)
    (let ((type (integers-for type))) (string-append "(" (literal type x) " : " (lean-type type '()) ")")))
  (define (check proc)
    (match (theory proc)
      [(list _ types _ _ _ result _ _)
       (let* ((runs (sample-runs proc))
              (tests (map (lambda (run)
                            (string-append "#guard " ((function-names procs) proc) " "
                              (string-join (map typed-literal types (car run)) " ") " == " (typed-literal result (cdr run)) "\n"))
                          runs))
              (kept (filter (lambda (t) (< (string-length t) 2000)) tests)))
         (when (null? kept)
           (write (list 'not-sampled (contract-name (procedure-contract proc)))) (newline))
         (apply string-append kept))]))
  (apply string-append (definitions procs) (map check targets)))
(define (integers-for type)
  (match type
    [(list 'var _) 'Integer]
    [(cons (and head (or 'List 'Tuple)) ts) (cons head (map integers-for ts))]
    [_ type]))

(define (theorem-goal proc spec visit)
  (match (theory proc)
    [(list vars types body lemmas _ hint) (claim-goal proc spec visit vars types body hint lemmas (contract-name spec))]))

;; The claim that every call PROC makes meets the precondition of the
;; procedure it calls and that it reaches no `error`. #f if there are none.
(define (calls-goal proc spec visit)
  (match (theory proc)
    [(list vars types _ lemmas conditions _ ...)
     (and (not (eq? conditions #t))
          (claim-goal proc spec visit vars types conditions #f lemmas (calls-name spec)))]))
(define (calls-name spec) (list 'calls (contract-name spec)))

;; Run PROC to refute its claims, before asking Lean.
(define (refute proc)
  (let ((spec (procedure-contract proc)))
    (match (find-failure proc)
      [#f #f]
      [(cons 'calls args) (make-replay (calls-name spec) args "A precondition fails or an error is reached")]
      [(cons 'false args) (make-replay (contract-name spec) args "The theorem is false")])))

(define (claim-goal proc spec visit vars types claimed hint lemmas name)
  (define (statement-of lemma) (list-ref (theory lemma) 2))
  (let* ((guide (match hint [(list 'recursion f _ ...) (list (list 'call f))] [_ '()]))
         (self (if (eq? (contract-kind spec) 'total) (list (list 'call proc)) '()))
         (procs (reachable-totals (append guide self (list claimed) (map statement-of lemmas))))
         (function (function-names procs)))
    (define (claim lemma)
      (match (theory lemma)
        [(list vars types body _ ...)
         (let-values (((value proposition) (total-terms vars function #f)))
           (if (null? types) (proposition body)
               (string-append "∀" (binders vars types) ", " (proposition body))))]))
    (define (goal-claim)
      (let-values (((value proposition) (total-terms vars function (and (pair? self) (function proc))))) (proposition claimed)))
    (define (all suffix)
      (string-join
        (append-map (lambda (p)
                      (let ((f (function p)))
                        (map (lambda (name) (string-append name suffix))
                             (if (eq? (list-ref (theory p) 7) #t) (list f) (list f (requires-name f))))))
                    procs)
        ", "))
    (define (search suffix) (string-append "grind (splits := 24) (ematch := 12) (gen := 12) [" (all suffix) "]"))
    (define others (lambda (i) (filter-map (lambda (j) (and (not (= i j)) (local-name j))) (iota (length types)))))
    (define guided
      (match hint
        [#f "skip"]
        [(list 'induction i)
         (string-append "induction " (local-name i)
           (if (null? (others i)) "" (string-append " generalizing " (string-join (others i) " "))))]
        [(cons 'recursion (cons f xs)) (string-append "fun_induction " (string-join (cons (function f) (map local-name xs)) " "))]))
    (for-each visit (delete proc procs))
    (for-each visit lemmas)
    (theory-goal proc spec
      (string-append (binders vars types)
        (apply string-append (map (lambda (l i) (string-append " (" (numbered "h" i) " : " (claim l) ")")) lemmas (iota (length lemmas))))
        " : " (goal-claim))
      ;; Equations by constructor keep the search small. The second
      ;; attempt also unfolds a procedure applied to an unknown list.
      (string-append " := by\n  " guided " <;> first\n    | " (search "") "\n    | " (search ".eq_def") "\n")
      procs 'claim #:name name)))
