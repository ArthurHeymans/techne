;;; Proofs of total procedures and theorems, and claims Lean must reject.
(import (techne test) (techne path))
(test-file #:environment 'host #:timeout 900)

;; Verify a file of FORMS. Return the exit status and all output.
(define (verify . forms)
  (call-with-temporary-directory
    (lambda (dir)
      (let ((path (path-join dir "theory.scm")))
        (call-with-output-file path
          (lambda (port) (for-each (lambda (f) (write f port) (newline port)) (cons '(import (techne verify)) forms))))
        (call-with-process (test-executable) (list "verify" path)
          (lambda (p)
            (let* ((stderr (spawn (lambda () (process-read-all p 'stderr))))
                   (out (process-read-all p 'stdout)) (err (task-join stderr)))
              (list (process-wait p) (string-append out err))))
          #:stdin 'null)))))
(define (accept expected . forms)
  (let ((r (apply verify forms)))
    (assert-equal 0 (car r) (cadr r))
    (assert-true (string-contains (cadr r) expected) (cadr r))))
(define (refuse expected . forms)
  (let ((r (apply verify forms)))
    (assert-equal 1 (car r) (cadr r))
    (assert-true (string-contains (cadr r) expected) (cadr r))))

(define append2
  '(define-total (append2 (xs (List A)) (ys (List A))) (List A) "Append." #:forall (A)
     (match xs ['() ys] [(cons x rest) (cons x (append2 rest ys))])))
(define size
  '(define-total (size (xs (List A))) Integer "Count." #:forall (A)
     (if (null? xs) 0 (+ 1 (size (cdr xs))))))

(define-test "polymorphic lists, a lemma and recursion on an integer" #:timeout 120
  (accept "(proved 9 cached 0)" append2 size
    '(define-total (flip (xs (List A))) (List A) "Reverse." #:forall (A)
       (match xs ['() '()] [(cons x rest) (append2 (flip rest) (list x))]))
    '(define-total (countdown (n Integer)) (List Integer) "Count down." #:measure n
       (if (<= n 0) '() (cons n (countdown (- n 1)))))
    '(define-theorem (append-size (xs (List A)) (ys (List A))) "Sizes add." #:forall (A) #:by (induction xs)
       (= (size (append2 xs ys)) (+ (size xs) (size ys))))
    '(define-theorem (append-empty (xs (List A))) "Right identity." #:forall (A) #:by (induction xs)
       (equal? (append2 xs '()) xs))
    '(define-theorem (append-associates (xs (List A)) (ys (List A)) (zs (List A))) "Regroup." #:forall (A)
       #:by (induction xs)
       (equal? (append2 (append2 xs ys) zs) (append2 xs (append2 ys zs))))
    '(define-theorem (flip-append (xs (List A)) (ys (List A))) "Flip a whole." #:forall (A)
       #:by (induction xs) #:use (append-empty append-associates)
       (equal? (flip (append2 xs ys)) (append2 (flip ys) (flip xs))))
    '(define-theorem (countdown-size (n Integer)) "N elements." #:by (recursion countdown n)
       (implies (<= 0 n) (= (size (countdown n)) n)))))

(define-test "recursion on either of two lists" #:timeout 120
  (accept "(proved 5 cached 0)"
    '(define-total (merge (xs (List Integer)) (ys (List Integer))) (List Integer) "Merge."
       #:measure (+ (length xs) (length ys))
       (match xs
         ['() ys]
         [(cons x more-xs)
          (match ys
            ['() xs]
            [(cons y more-ys) (if (<= x y) (cons x (merge more-xs ys)) (cons y (merge xs more-ys)))])]))
    '(define-total (least? (k Integer) (xs (List Integer))) Boolean "K is at most the first of XS."
       (match xs ['() #t] [(cons x _) (<= k x)]))
    '(define-total (sorted? (xs (List Integer))) Boolean "Ascending."
       (match xs ['() #t] [(cons x rest) (and (least? x rest) (sorted? rest))]))
    '(define-theorem (merge-length (xs (List Integer)) (ys (List Integer))) "Nothing is lost."
       #:by (recursion merge xs ys)
       (= (length (merge xs ys)) (+ (length xs) (length ys))))
    '(define-theorem (merge-sorted (xs (List Integer)) (ys (List Integer))) "Order is kept."
       #:by (recursion merge xs ys)
       (implies (and (sorted? xs) (sorted? ys)) (sorted? (merge xs ys))))))

(define-test "a false theorem is refuted by running it" #:timeout 60
  (refuse "(counterexample sizes-grow ((xs) (ys)) \"The theorem is false\")" append2 size
    '(define-theorem (sizes-grow (xs (List Integer)) (ys (List Integer))) "False." #:by (induction xs)
       (< (size xs) (size (append2 xs ys))))))

(define-test "a true theorem without its induction stays unproved" #:timeout 80
  (refuse "(unproved append-empty)" append2
    '(define-theorem (append-empty (xs (List Integer))) "No hint." (equal? (append2 xs '()) xs))))

(define-test "recursion that may not end is rejected before anything runs" #:timeout 60
  (refuse "(unproved spin)"
    '(define-total (spin (n Integer)) Integer "Loop." (spin (+ n 1)))
    '(define-theorem (spins (n Integer)) "Absurd." (= (spin n) (+ 1 (spin n))))))

(define-test "a measure must decrease" #:timeout 60
  (refuse "(unproved up)"
    '(define-total (up (n Integer)) Integer "Count up." #:measure n (if (< n 10) (up (+ n 1)) n))))

;; The types alone decide each of these tests. Dropping the call with the
;; test would hide the recursion from Lean.
(define-test "a decided test keeps the recursion it tested" #:timeout 200
  (for-each
    (lambda (test)
      (refuse "(unproved f)"
        `(define-total (f (n Integer)) (Tuple Integer) "Loop at 1000."
           (if (= n 1000) (if ,test (list 1) (list 0)) (list 0)))))
    '((pair? (f n)) (null? (f n)) (equal? (f n) '()) (null? (cdr (f n)))
      (let ((u (cdr (f n)))) #t) (match (f n) [(list x) #t]))))

(define-test "a lemma without parameters, and a callee under a decided test" #:timeout 120
  (accept "(proved 2 cached 0)"
    '(define-theorem (fact) "Trivial." (= 2 (+ 1 1)))
    '(define-theorem (same (x Integer)) "Trivial." #:use (fact) (= x x)))
  (refuse "(unproved spin)"
    '(define-total (spin (n Integer)) (Tuple Integer) "Loop." (spin (+ n 1)))
    '(define-theorem (absurd (n Integer)) "Uses SPIN." (null? (cdr (spin n))))))

(define-test "the search is bounded, so a false theorem may only stay unproved" #:timeout 80
  (refuse "(unproved never-1001)"
    '(define-theorem (never-1001 (x Integer)) "False twice." (not (= (* x x) 1002001)))))

(define-test "recursion on a list inside a tuple, and behind an and" #:timeout 80
  (accept "(proved 3 cached 0)"
    '(define-total (total (p (Tuple (List Integer) Integer))) Integer "Add the list to the integer."
       #:measure (length (car p))
       (match p [(list xs n) (match xs ['() n] [(cons x rest) (total (list rest (+ n x)))])]))
    '(define-total (even-steps? (n Integer)) Boolean "Return #t unless N is negative." #:measure n
       (and (>= n 0) (or (= n 0) (even-steps? (- n 1)))))
    '(define-theorem (steps (n Integer)) "Every natural number." #:by (recursion even-steps? n)
       (implies (<= 0 n) (even-steps? n)))))

(define-test "a long chain of procedures is defined once, not once per caller" #:timeout 120
  (define (link i)
    (define (name i) (string->symbol (string-append "f" (number->string i))))
    `(define-total (,(name i) (n Integer)) Integer "Link." #:measure n
       (if (<= n 0) ,(if (= i 0) 0 `(,(name (- i 1)) n)) (,(name i) (- n 1)))))
  (apply accept "(proved 20 cached 0)" (map link (iota 20))))

(define-test "a cached proof still runs the current procedures" #:timeout 60
  (call-with-temporary-directory
    (lambda (dir)
      (define path (path-join dir "theory.scm"))
      (define (run)
        (call-with-process (test-executable) (list "verify" (string-append "--cache=" (path-join dir "proofs")) path)
          (lambda (p)
            (let* ((out (process-read-all p 'stdout))) (list (process-wait p) out)))
          #:stdin 'null #:stderr 'null))
      (call-with-output-file path
        (lambda (port)
          (write '(import (techne verify)) port)
          (write '(define-total (twice (n Integer)) Integer "Double." (* 2 n)) port)
          ;; The check that runs procedures says so if it cannot.
          (write '(define-total (never (n Integer)) Integer "Return N." #:requires #f n) port)))
      (assert-equal 0 (car (run)))
      (let ((again (run)))
        (assert-equal 0 (car again))
        (assert-true (string-contains (cadr again) "(proved 0 cached 2)") (cadr again))
        (assert-true (string-contains (cadr again) "(not-sampled never)") (cadr again))))))

(define head
  '(define-total (head (xs (List A))) A "First." #:forall (A) #:requires (pair? xs) (car xs)))

(define-test "calls meet preconditions, by the path to them or by a theorem" #:timeout 120
  (accept "(proved 18 cached 0)" head
    '(define-total (head-or-0 (xs (List Integer))) Integer "First or 0." (if (null? xs) 0 (head xs)))
    '(define-total (item (xs (List A)) (i Integer)) A "Item I." #:forall (A)
       #:requires (and (<= 0 i) (< i (length xs)))
       (match xs ['() (error "No such item")] [(cons x rest) (if (= i 0) x (item rest (- i 1)))]))
    '(define-total (from? (k Integer) (xs (List Integer))) Boolean "K is at most the first."
       (match xs ['() #t] [(cons x _) (<= k x)]))
    '(define-total (sorted? (xs (List Integer))) Boolean "Ascending."
       (match xs ['() #t] [(cons x rest) (and (from? x rest) (sorted? rest))]))
    '(define-total (insert (x Integer) (xs (List Integer))) (List Integer) "Insert X." #:requires (sorted? xs)
       (match xs ['() (list x)] [(cons y rest) (if (<= x y) (cons x xs) (cons y (insert x rest)))]))
    '(define-theorem (insert-sorted (x Integer) (xs (List Integer))) "Order is kept." #:by (induction xs)
       (implies (sorted? xs) (sorted? (insert x xs))))
    '(define-total (ones (xs (List Integer))) (List Integer) "As many ones."
       (match xs ['() '()] [(cons _ rest) (cons 1 (ones rest))]))
    '(define-theorem (ones-sorted (xs (List Integer))) "They are equal." #:by (induction xs) (sorted? (ones xs)))
    '(define-total (add (x Integer) (xs (List Integer))) (List Integer) "Insert X in ones." #:use (ones-sorted)
       (insert x (ones xs)))
    '(define-theorem (head-is-first (x A) (xs (List A))) "What it returns." #:forall (A) (equal? x (head (cons x xs))))))

(define-test "recursion may end only because of the precondition" #:timeout 60
  (accept "(proved 4 cached 0)"
    '(define-total (down (n Integer)) Integer "0." #:requires (<= 0 n) #:measure n (if (= n 0) 0 (down (- n 1))))
    '(define-theorem (down-0 (n Integer)) "It is 0." #:by (recursion down n) (implies (<= 0 n) (= 0 (down n))))))

;; Lean's functions have some value for every argument. For head and an
;; empty list of integers that is 0. Nothing may be proved from that.
(define-test "nothing is proved about a call outside the precondition" #:timeout 200
  (for-each (lambda (statement)
              (refuse "(counterexample (calls claim) ((xs)) \"A precondition fails or an error is reached\")" head
                `(define-theorem (claim (xs (List Integer))) "False." ,statement)))
    '((implies (null? xs) (= 0 (head xs)))
      (= (head xs) (head xs))
      (or (= (head xs) (head xs)) (null? xs))))
  (refuse "(counterexample (calls g)" head
    '(define-total (g (xs (List Integer))) Integer "Hidden." (let ((x (head xs))) 1))
    '(define-theorem (g-1 (xs (List Integer))) "Not if G fails." (= 1 (g xs))))
  (refuse "(counterexample (calls g)"
    '(define-total (never (n Integer)) Integer "Not to be called." #:requires #f n)
    '(define-total (g (n Integer)) Integer "Calls it." (never n))))

(define-test "a broken call that the search misses stays unproved" #:timeout 80
  (refuse "(unproved (calls g))"
    '(define-total (g (n Integer)) Integer "Fails at 1001." (if (= (* n n) 1002001) (error "No") 1)))
  (refuse "(unproved (calls claim))"
    '(define-total (safe (n Integer)) Integer "Return N." #:requires (not (= (* n n) 1002001)) n)
    '(define-theorem (claim (n Integer)) "True where SAFE may be called." (= (safe n) (safe n)))))
