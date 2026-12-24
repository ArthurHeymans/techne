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

(define-total (head (xs (List A))) A "Return the first of XS." #:forall (A) #:requires (pair? xs) (car xs))
(define-total (never (n Integer)) Integer "Return N." #:requires #f n)
(define-total (less (n Integer)) Integer "Return N - 1." #:requires (< 0 n) (- n 1))
(define-total (boom (n Integer)) Integer "Fail at 0." (if (= n 0) (error "No") 1))
(define-total (calls-boom (n Integer)) Integer "Call BOOM." (boom n))

(define-test "a body may rely on its precondition, and running it does not check it"
  (assert-equal 1 (head '(1 2)))
  (assert-equal 3 (never 3))
  (assert-raises "expected pair" (head '()))
  (define-total (item (xs (List A)) (i Integer)) A "Return item I of XS." #:forall (A)
    #:requires (and (<= 0 i) (< i (length xs)))
    (match xs ['() (error "No such item")] [(cons x rest) (if (= i 0) x (item rest (- i 1)))]))
  (assert-equal 'c (item '(a b c) 2))
  (assert-raises "Type mismatch" (let () (define-total (f (n Integer)) Integer "Doc." #:requires n n) #f))
  (assert-raises "List may be empty"
    (let () (define-total (f (xs (List Integer)) (ys (List Integer))) Integer "Doc." #:requires (pair? xs) (car ys)) #f)))

(define-test "options come in any order, and only where they do something"
  (define-total (down (n Integer)) Integer "Return 0." #:measure n #:requires (<= 0 n) (if (= n 0) 0 (down (- n 1))))
  (assert-equal 0 (down 3))
  (define-theorem (fact) "Trivial." #t)
  (assert-raises "Only calls with a precondition" (let () (define-total (f (n Integer)) Integer "Doc." #:use (fact) n) #f))
  (assert-raises "Expected a theorem" (let () (define-total (f (n Integer)) Integer "Doc." #:use (head) (never n)) #f))
  (assert-raises "repeated option"
    (let () (define-total (f (n Integer)) Integer "Doc." #:requires #t #:requires #f n) #f))
  (assert-raises "Unknown or repeated option" (let () (define-total (f (n Integer)) Integer "Doc." #:by (induction n) n) #f))
  (assert-raises "Unknown or repeated option"
    (let () (define-total (f (n Integer)) Integer "Doc." #:forall () #:forall () n) #f))
  (assert-raises "Unknown or repeated option" (let () (define-theorem (t (n Integer)) "Doc." #:use () #:use (head) #t) #f))
  (define-theorem (any-order (xs (List A))) "Doc." #:use (fact) #:by (induction xs) #:forall (A) (equal? xs xs))
  (assert-true (any-order '(1)))
  (assert-raises "Unknown or repeated option" (let () (define-theorem (t (n Integer)) "Doc." #:requires #f #t) #f))
  (assert-raises "Unknown or repeated option" (let () (define-theorem (t (n Integer)) "Doc." #:use (fact) #:use () #t) #f)))

(define-test "small inputs find a call that breaks a precondition"
  (define-syntax finds
    (syntax-rules () ((_ expected (x type) result body)
                      (let () (define-total (f (x type)) result "Doc." body) (assert-equal expected (find-counterexample f))))))
  (finds #f (xs (List Integer)) Integer (if (null? xs) 0 (head xs)))
  (finds '(()) (xs (List Integer)) Integer (head xs))
  (finds '(()) (xs (List Integer)) Integer (let ((x (head xs))) 1))
  (finds '((())) (xs (List (List Integer))) Integer (if (null? xs) 0 (head (head xs))))
  (finds '(0) (n Integer) Integer (never n))
  (finds #f (n Integer) Integer (if (< n n) (never n) 0))
  (finds '(77777) (n Integer) Integer (if (= n 77777) (error "Not this one") 0))
  ;; What was tested before a call counts, and calls can be anywhere.
  (finds #f (n Integer) Boolean (and (< 0 n) (<= 0 (less n))))
  (finds '(0) (n Integer) Boolean (and (<= 0 (less n)) (< 0 n)))
  (finds #f (n Integer) Boolean (or (<= n 0) (<= 0 (less n))))
  (finds '(0) (n Integer) Integer (if (= 5 (less n)) 1 2))
  (finds '(1) (n Integer) Integer (if (< 0 n) (less (less n)) 0))
  (finds '(0) (n Integer) (List Integer) (append2 (list (never n)) '()))
  (define-total (h (n Integer)) Integer "Doc." #:measure (less n) (if (< n 2) 0 (h (- n 1))))
  (assert-equal '(0) (find-counterexample h))
  ;; Its own precondition holds first, but not for its recursive call.
  (define-total (g (n Integer)) Integer "Doc." #:requires (< 0 n) #:measure n (if (< n 0) 0 (g (- n 1))))
  (assert-equal '(1) (find-counterexample g))
  ;; A precondition may use another, if it does so for all arguments.
  (define-total (up (xs (List Integer))) Integer "Doc." #:requires (< 0 (head xs)) 1)
  (assert-equal '(()) (find-counterexample up))
  (define-total (up2 (xs (List Integer))) Integer "Doc." #:requires (and (pair? xs) (< 0 (head xs))) (less (head xs)))
  (assert-false (find-counterexample up2))
  ;; A list of one is not its element.
  (define-total (one (x (Tuple Boolean))) Integer "Doc." #:requires (not (car x)) (if (car x) (error "No") 0))
  (assert-false (find-counterexample one))
  (define-total (last-of (x (Tuple Integer Integer))) Integer "Doc." (if (= 5 (cadr x)) (less (cadr x)) 0))
  (assert-false (find-counterexample last-of))
  ;; The fault may be in a procedure that is called.
  (define-theorem (boom-1 (n Integer)) "Doc." (= 1 (calls-boom n)))
  (assert-equal '(calls 0) (find-failure boom-1))
  ;; The search tells a broken call from a false theorem.
  (define-theorem (wrong (n Integer)) "False at 1." (or (<= n 0) (< (less n) 0)))
  (assert-equal '(false 1) (find-failure wrong))
  (assert-equal '(calls 1) (find-failure g))
  ;; A theorem says nothing about calls outside a precondition.
  (define-theorem (late (xs (List Integer))) "Too late." (or (= (head xs) (head xs)) (null? xs)))
  (assert-equal '(()) (find-counterexample late))
  (define-theorem (first (xs (List Integer))) "In time." (or (null? xs) (= (head xs) (car xs))))
  (assert-false (find-counterexample first)))

(define-test "samples meet the precondition"
  (assert-true (every (lambda (run) (pair? (caar run))) (sample-runs head)))
  (assert-true (> (length (sample-runs head)) 5))
  (assert-equal '() (sample-runs never)))
