(import (techne test) (techne path))
(test-file #:environment 'host)
(require "../../lisp/editor/merge-spans.scm")

;; Independent of the definitions in theorems.scm.
(define-test "compiled merge: pointwise coverage and strict separation" #:timeout 60
  (define (covers? xs point)
    (any (lambda (s) (and (<= (car s) point) (< point (cadr s)))) xs))
  (define (separate? xs)
    (or (null? xs)
        (and (< (caar xs) (cadar xs))
             (or (null? (cdr xs))
                 (and (< (cadar xs) (caadr xs)) (separate? (cdr xs)))))))
  (define spans (append-map (lambda (x) (map (lambda (y) (list x y)) (iota (- 4 x) (+ x 1)))) (iota 4)))
  (define count 0)
  (define (exercise xs depth)
    (let ((out (merge-spans xs)))
      (unless (and (separate? out) (every (lambda (p) (eq? (covers? xs p) (covers? out p))) '(0 1 2 3 4)))
        (error "Scan disagrees with specification" xs out)))
    (set! count (+ count 1))
    (when (positive? depth) (for-each (lambda (s) (exercise (cons s xs) (- depth 1))) spans)))
  (exercise '() 4)
  (assert-equal 11111 count)
  (assert-equal '((-2 9007199254740993)) (merge-spans '((0 9007199254740993) (-2 0))))
  (assert-equal '((1 2)) (merge-spans '((5 5) (1 2) (4 3))))
  (define many (map (lambda (i) (list (* 3 i) (+ 1 (* 3 i)))) (iota 2000)))
  (assert-equal many (merge-spans (reverse many)))
  ;; Spans in no order, on both sides of the length where sorting starts.
  (for-each
    (lambda (n)
      (let* ((xs (map (lambda (i) (let ((k (modulo (* i 37) 101))) (list k (+ k (modulo i 4))))) (iota n))) (out (merge-spans xs)))
        (assert-true (separate? out))
        (assert-true (every (lambda (p) (eq? (covers? xs p) (covers? out p))) (iota 110 -2)))))
    '(8 15 16 17 18 40 100)))

;; Without the sort each span would walk past all of the runs before it.
(define-test "merging many spans does not take quadratic time" #:timeout 10
  (define many (map (lambda (i) (list (* 3 i) (+ 1 (* 3 i)))) (iota 50000)))
  (assert-equal many (merge-spans (reverse many))))

;; Change the production source once. Running the same theorems, without a
;; prover, must find THEOREM false.
(define (mutate old replacement theorem)
  (define here (test-file-directory))
  (define (put path text) (call-with-output-file path (lambda (port) (display text port))))
  (let ((parts (string-split (file->string (path-join here "../../lisp/editor/merge-spans.scm")) old))
        (theorems (string-split
                    (string-join (string-split (file->string (path-join here "theorems.scm")) "../sorting/") (path-join here "../sorting/"))
                    "../../lisp/editor/merge-spans.scm")))
    (assert-equal '(2 2) (map length (list parts theorems)))
    (call-with-temporary-directory
      (lambda (dir)
        (put (path-join dir "mutant.scm") (string-join parts replacement))
        (put (path-join dir "theorems.scm") (string-join theorems "mutant.scm"))
        (let ((env (environment '(techne) '(techne verify))))
          (eval `(require ,(path-join dir "theorems.scm")) env)
          (assert-true (eval `(find-counterexample ,theorem) env)))))))

(define-test "the theorems notice touching, nested, widened and dropped runs"
  (for-each (lambda (m) (apply mutate m))
    '(("(< end a)" "(<= end a)" spans-are-separated)
      ("(max end b)" "end" spans-cover-the-input)
      ("(min start a)" "(- (min start a) 1)" spans-cover-the-input)
      ("(cons (list a b) (insert-span start end rest))" "(insert-span start end rest)" spans-cover-the-input))))
