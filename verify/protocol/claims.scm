;;; Serialize only the compiler nodes understood by Claim.lean. Unsupported
;;; nodes fail the benchmark. In particular they never count as refutations.
(import (techne) (techne path) (srfi 1))
(require "../../lisp/techne/verify/lean.scm" "declarations.scm")
(provide check-claims)

(define operators '((pair? . "pair") (null? . "empty") (car . "head") (cdr . "tail")
                    (box-cas! . "cas") (error . "raise") (%match-error . "matchError")
                    (action . "action") (resume . "next")))
(define (nat n)
  (unless (and (exact-integer? n) (>= n 0)) (error "Invalid local or arity" n))
  (number->string n))
(define (node tag . args) (string-append "(." tag " " (string-join args " ") ")"))
(define (encode expr)
  (match expr
    [#f "(.lit (.bit false))"]
    [#t "(.lit (.bit true))"]
    [(list 'void) "(.lit .unit)"]
    [(list 'literal 'target) "(.lit .target)"]
    [(list 'literal "protocol handle already consumed") "(.lit .spentMsg)"]
    [(list 'literal "invalid protocol transition: wrong arguments") "(.lit .arityMsg)"]
    [(list 'local i) (node "localVar" (nat i))]
    [(list 'if c y n) (node "ite" (encode c) (encode y) (encode n))]
    [(list 'let '() body) (encode body)]
    [(list 'let (list (list i x)) body) (node "let1" (nat i) (encode x) (encode body))]
    [(cons 'begin (cons x xs)) (fold (lambda (y acc) (node "seq" acc (encode y))) (encode x) xs)]
    [(list 'and x) (encode x)]
    [(cons 'and (cons x xs)) (node "ite" (encode x) (encode (cons 'and xs)) (encode #f))]
    [(cons 'call (cons _ (cons name (cons _ args))))
     (let ((op (assq name operators)))
       (unless op (error "Unsupported claim operation" name))
       (node "call" (string-append "." (cdr op)) (string-append "[" (string-join (map encode args) ", ") "]")))]
    [_ (error "Unsupported claim expression" expr)]))

;; The same closure that supplied the reflected expression runs four concrete
;; observations. A spent slot represents a competing claim after unbox.
(define (observations n)
  (let ((enter (list 'enter #f 7 (iota n))))
    (list (list 99 #f (list enter '(next target 99)))
          '("protocol handle already consumed" #f ())
          (list "handler failed" #f (list enter))
          '("invalid protocol transition: wrong arguments" #t ()))))

;; Mutants below have concrete witnesses which return normally. Make Lean
;; check the *observed* output as well as inequality with the specification.
(define (encode-replay replay)
  (define (slot live?) (if live? ".dispatch" "(.bit false)"))
  (define (atom x) (node "atom" (nat x)))
  (define (event e)
    (match e
      [(list 'enter live? v args)
       (node "enter" (slot live?) (string-append "[" (string-join (map atom (cons v args)) ",") "]"))]
      [(list 'next (and dst (or 'target 'source)) x)
       (node "next" (if (eq? dst 'target) ".target" ".source") (atom x))]
      [_ (error "Unsupported replay event" e)]))
  (match replay
    [(list result live? events)
     (string-append "(.ok " (atom result) ", ⟨" (slot live?) ", [" (string-join (map event events) ",") "]⟩)")]))

(define (check-claims base dir protocols child dispatch-test)
  (define port (open-output-string))
  (define ids '())
  (define (emit . parts) (for-each (lambda (s) (display s port)) parts) (newline port))
  (define probe (path-join dir "claim-probe.scm"))
  (define library (path-join dir "techne/protocol.scm"))
  (define original (file->string library))
  (define arities (sort (delete-duplicates (map (lambda (e) (length (cadr e))) (append-map edges protocols))) <))
  ;; Exercise the next arity without adding an application or a proof script.
  (define extra (+ 1 (last arities)))
  (define (capture ns)
    (let ((p (open-input-string (child (append (list "run" "--world" "vm" probe) (map nat ns)) #f))))
      (let ((data (map (lambda (n)
                         (let ((d (read p)))
                           (unless (and (list? d) (= 6 (length d)) (eqv? n (car d))) (error "Missing claim" n d)) d)) ns)))
        (unless (eof-object? (read p)) (error "Unexpected claim output"))
        data)))
  (define (prove prefix sample)
    (let* ((n (car sample)) (id (string-append prefix (nat n))))
      (unless (equal? (cddr sample) (observations n)) (error "Claim execution disagrees" id (cddr sample)))
      (emit "def code" id " : Expr := " (encode (cadr sample)))
      (emit "theorem " id " (v : Nat) (xs : List Nat) (live : Bool) (reply : Option Nat) : "
            "Claim.run code" id " v xs live reply = spec " (nat n) " v xs live reply := by")
      ;; Split just enough constructors to distinguish exact length and
      ;; an arbitrary longer tail. Any unclosed subgoal is a Lean error.
      (emit "  cases live <;> cases reply <;> iterate " (nat (+ 2 n)) " (all_goals first | rfl | cases ‹List Nat›)")
      (set! ids (cons id ids))))
  (define (change old new)
    (let ((parts (string-split original old)))
      (unless (= 2 (length parts)) (error "Missing or ambiguous claim mutation" old))
      (call-with-output-file library (lambda (p) (display (string-join parts new) p)))))
  (define refuted '())
  (define (refute id old new live?)
    (change old new)
    (let* ((sample (car (capture '(2)))) (actual (if live? (caddr sample) (cadddr sample)))
           (args (string-append " 7 [0,1] " (if live? "true" "false") " (some 99)")))
      (emit "def code" id " : Expr := " (encode (cadr sample)))
      (emit "theorem " id " : visible (Claim.run code" id args ") = " (encode-replay actual)
            " ∧ visible (Claim.run code" id args ") ≠ visible (spec 2" args ") := by decide")
      (set! ids (cons id ids))
      (set! refuted (cons (string->symbol id) refuted))))
  (define cas "(box-cas! slot expected #f)")
  (define handoff "(next 'to (action value actual ...))")
  (define check-slot (string-append "(unless " cas "\n          (error \"protocol handle already consumed\" state))"))
  (define originals
    (begin
      (call-with-output-file probe (lambda (p) (display (file->string (path-join base "claim-probe.scm")) p)))
      (capture arities)))
  (emit (file->string (path-join base "Claim.lean")) lean-version-guard)
  (for-each (lambda (d) (prove "claim" d)) originals)
  (prove "extra" (car (capture (list extra))))
  ;; Changing how the macro accumulates fresh names affects the pattern
  ;; and the call together. The resulting local references must be identical.
  (change "(actual ... fresh)" "(fresh actual ...)")
  (unless (equal? originals (capture arities)) (error "Fresh binder permutation changed the claim"))
  (change handoff "(let ((r (action value actual ...))) (next 'to r))")
  (for-each (lambda (d) (prove "bound" d)) (capture arities))
  (refute "keepLive" cas "(box-cas! slot expected expected)" #t)
  (refute "skipAction" handoff "(next 'to value)" #t)
  (refute "wrongTarget" handoff "(next state (action value actual ...))" #t)
  (refute "reverseArgs" handoff "(next 'to (action value (car (cdr args)) (car args)))" #t)
  (refute "ignoreLoss" cas "(begin (box-cas! slot expected #f) #t)" #f)
  (refute "doubleCall" handoff "(begin (action value actual ...) (next 'to (action value actual ...)))" #t)
  (refute "premature" (string-append check-slot "\n        " handoff)
          (string-append "(let ((r (action value actual ...))) " check-slot " (next 'to r))") #t)
  ;; A shadowed primitive must not be interpreted by name. Conversely, an
  ;; error in the outer dispatcher must be invisible to this step proof.
  (change "(define-syntax %claim" "(define (box-cas! cell old new) #t)\n(define-syntax %claim")
  (child (list "run" "--world" "vm" probe "0") "Unsupported claim binding box-cas!")
  (change "s next to action value key)) ..." "s next state action value key)) ...")
  (unless (equal? originals (capture arities)) (error "Dispatcher control changed claim expansion"))
  (child dispatch-test "Wrong state")
  (call-with-output-file library (lambda (p) (display original p)))
  (for-each (lambda (id) (emit "#print axioms " id)) ids)
  (check-lean-batch (lean-executable) (get-output-string port) ids (lambda (_) #f))
  (write (list 'claim-step 'proved-arities arities 'extra-arity extra 'let-refactor arities 'identical-ir 'fresh-binders
               'refuted-and-replayed (reverse refuted) 'unsupported 'shadowed-cas 'outside 'dispatcher-wiring
               'assumes '(nonfalse-dispatch private-slot atomic-cas procedure-actions))) (newline))
