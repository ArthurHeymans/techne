;;; Total procedures and theorems run without a prover. These tests cover
;;; what loading rejects and what running finds. verify/total has the rest.
(import (techne test) (techne verify))

(define-total (append2 (xs (List A)) (ys (List A))) (List A)
  "Return XS followed by YS." #:forall (A)
  (match xs ['() ys] [(cons x rest) (cons x (append2 rest ys))]))

(define-test "a total procedure is an ordinary one, and calls its own definition"
  (assert-equal '(1 2 3) (append2 '(1) '(2 3)))
  (let ((old append2))
    (dynamic-wind
      (lambda () (set! append2 (lambda (xs ys) 'changed)))
      (lambda () (assert-equal '(1 2 3) (old '(1 2) '(3))))
      (lambda () (set! append2 old)))))

(define-syntax rejects
  (syntax-rules ()
    ((_ message (x type) result body)
     (assert-raises message (let () (define-total (f (x type)) result "Doc." body) #f)))))

(define-test "car needs a test on the same list that excludes the empty one"
  (rejects "List may be empty" (xs (List Integer)) Integer (car xs))
  (rejects "List may be empty" (xs (List Integer)) Integer (if (null? xs) (car xs) 0))
  (rejects "List may be empty" (xs (List Integer)) Integer (if (null? xs) 0 (cadr xs)))
  (rejects "List may be empty" (xs (List Integer)) Boolean (or (pair? xs) (= 1 (car xs))))
  (rejects "does not cover" (xs (List Integer)) Integer (match xs [(cons x _) x]))
  (rejects "does not cover" (xs (List Integer)) Integer (match xs ['() 0] [(list x) x]))
  ;; The same guards, the right way round.
  (define-total (second (xs (List Integer))) Integer "Return the second of XS or 0."
    (if (and (pair? xs) (pair? (cdr xs))) (cadr xs) 0))
  (define-total (starts-with-1? (xs (List Integer))) Boolean "Return #t if XS is empty or starts with 1."
    (or (null? xs) (= 1 (car xs))))
  (assert-equal '(0 0 2) (map second '(() (1) (1 2 3))))
  (assert-equal '(#t #t #f) (map starts-with-1? '(() (1 2) (2 1)))))

(define (ordinary x) x)
(define-test "reject ill-typed bodies and calls outside the language"
  (rejects "Type mismatch" (x Integer) Boolean x)
  (rejects "Type mismatch" (x Integer) Integer (if 0 x 1))
  (rejects "Type mismatch" (x Boolean) Integer (+ x 1))
  (rejects "Type mismatch" (x Integer) (List Integer) (list x #t))
  (rejects "Type mismatch" (x (List Integer)) Integer (if (null? x) 0 x))
  (rejects "Type mismatch" (x (Tuple Integer Boolean)) Integer (cadr x))
  (assert-raises "Wrong number" (let () (define-total (f (x Integer)) Integer "Doc." (f x x)) #f))
  (rejects "List or a Tuple" (x Integer) Integer (let ((y (list x x))) x))
  (rejects "supported primitive or a total" (x Integer) Integer (ordinary x))
  (rejects "Expected a type" (x 'Whole) Integer 0)
  (rejects "Expected a type" (x '(List 123)) Integer 0)
  (rejects "Expected a type" (x '(Tuple)) Integer 0)
  (rejects "Undeclared type variable" (x '(List (var A))) Integer 0)
  (assert-raises "Only recursion needs a #:measure"
    (let () (define-total (f (x Integer)) Integer "Doc." #:measure x (+ x 1)) #f))
  (assert-raises "Shadowed operator"
    (eval '(begin (define (+ a b) 0) (define-total (f (x Integer)) Integer "Doc." (+ x 1)))
          (environment '(techne) '(techne verify))))
  (assert-raises "Type mismatch"
    (let () (define-total (f (xs (List A)) (y B)) (List A) "Doc." #:forall (A B) (cons y xs)) #f)))

(define-theorem (append-is-shorter (xs (List Integer)) (ys (List Integer)))
  "A false claim." (equal? (append2 xs ys) (append2 ys xs)))
(define-theorem (append-empty (xs (List Integer)))
  "A true one." (equal? (append2 xs '()) xs))

(define-test "a theorem is a predicate, and small inputs refute a false one"
  (assert-true (append-is-shorter '(1) '(1)))
  (assert-false (append-is-shorter '(1) '(2)))
  (assert-false (apply append-is-shorter (find-counterexample append-is-shorter)))
  (assert-false (find-counterexample append-empty)))

(define-test "changing a type afterwards cannot change what was declared"
  (define pairs (Tuple Integer))
  (define-theorem (nonempty (xs pairs)) "Tuples have elements." (pair? xs))
  (set-car! pairs 'List)
  (assert-equal '((Tuple Integer)) (list-ref (contract-theory (procedure-contract nonempty)) 1)))

(define-test "a counterexample may need several arguments away from zero"
  (define-theorem (never (a Integer) (b Integer) (xs (List Integer)) (c Integer)) "False for one shape."
    (not (and (= a 5) (= b 4) (= c -2) (pair? xs) (pair? (cdr xs)))))
  (assert-false (apply never (find-counterexample never)))
  (define-theorem (never-77777 (x Integer)) "Samples include the constants in the code." (not (= x 77777)))
  (assert-equal '(77777) (find-counterexample never-77777)))

(define-total (countdown (n Integer)) (List Integer) "Return N down to 1." #:measure n
  (if (<= n 0) '() (cons n (countdown (- n 1)))))
(define-test "slow code cannot hold up the search or the samples" #:timeout 20
  (define-theorem (long) "Without parameters there is one instance to try." (= 20000 (length (countdown 20000))))
  (assert-false (find-counterexample long))
  (define-total (huge (n Integer)) Integer "Always slow." (+ n (length (countdown 99999999999))))
  (assert-equal '() (sample-runs huge))
  (assert-true (> (length (sample-runs countdown)) 5)))

(define-test "a bare list takes its type from any other argument"
  (define-total (prefix (xs (List Integer))) (List Integer) "Put 1 before XS." (append2 (list 1) xs))
  (define-total (one) (List Integer) "Return a list of 1." (append2 (list 1) '()))
  (assert-equal '((1 2) (1)) (list (prefix '(2)) (one))))

(define-test "patterns whose combinations explode are refused when loading"
  (rejects "Too many combinations" (xs (List Integer)) Integer
    (match xs
      [(cons 1 (cons 2 (cons 3 _))) 1] [(cons 2 (cons 3 (cons 1 _))) 2] [(cons 3 (cons 1 (cons 2 _))) 3]
      [(cons 1 (cons 3 (cons 2 _))) 4] [(cons 2 (cons 1 (cons 3 _))) 5] [(cons 3 (cons 2 (cons 1 _))) 6]
      [(cons 4 (cons 4 (cons 4 _))) 7] [_ 0])))

(define-test "proof hints name a list parameter or a total procedure"
  (assert-raises "Unknown parameter" (let () (define-theorem (t (x Integer)) "Doc." #:by (induction y) #t) #f))
  (assert-raises "needs a list" (let () (define-theorem (t (x Integer)) "Doc." #:by (induction x) #t) #f))
  (assert-raises "Expected a call" (let () (define-theorem (t (x Integer)) "Doc." #:by (recursion ordinary x) #t) #f))
  (assert-raises "Expected (induction xs)" (let () (define-theorem (t (x Integer)) "Doc." #:by (guess x) #t) #f))
  (assert-raises "Expected a theorem" (let () (define-theorem (t (x Integer)) "Doc." #:use (append2) #t) #f)))
