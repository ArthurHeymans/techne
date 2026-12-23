(import (techne test) (techne path) (techne sorting))
(test-file #:environment 'host)

(define (by-key xs) (sort xs (lambda (a b) (< (car a) (car b)))))
(define (keyed keys) (map list keys (iota (length keys))))

(define-test "compiled sort: every short list, and longer ones" #:timeout 60
  (define count 0)
  (let grow ((keys '()) (n 6))
    (let ((xs (keyed keys)))
      (unless (equal? (sort-by-key xs) (by-key xs)) (error "Not the stable order" xs (sort-by-key xs))))
    (set! count (+ count 1))
    (when (positive? n) (for-each (lambda (k) (grow (cons k keys) (- n 1))) '(-1 0 1 2))))
  (assert-equal 5461 count)
  (for-each
    (lambda (n)
      (for-each (lambda (xs) (assert-true (equal? (sort-by-key xs) (by-key xs))))
        (list (keyed (iota n)) (keyed (reverse (iota n))) (keyed (map (lambda (i) (modulo (* i 7919) 1009)) (iota n))))))
    '(31 32 33 1000 20000))
  (assert-equal '((0 b) (9007199254740993 a)) (sort-by-key '((9007199254740993 a) (0 b)))))

;; Change the library once. Running the theorems, without a prover, must
;; find THEOREM false.
(define mutants 0)
(define (mutate old replacement theorem)
  (define here (test-file-directory))
  ;; A library cannot be defined twice.
  (define library (string-append "(mutant " (number->string mutants) ")"))
  (set! mutants (+ mutants 1))
  (define (put path text) (call-with-output-file path (lambda (port) (display text port))))
  (let ((parts (string-split (file->string (path-join here "../../lisp/techne/sorting.sld")) old))
        (theorems (string-split (file->string (path-join here "theorems.scm")) "(techne sorting)")))
    (assert-equal '(2 2) (map length (list parts theorems)))
    (call-with-temporary-directory
      (lambda (dir)
        (put (path-join dir "mutant.scm")
             (string-join (string-split (string-join parts replacement) "(techne sorting)") library))
        (put (path-join dir "theorems.scm") (string-join theorems library))
        (let ((env (environment '(techne) '(techne verify))))
          (eval `(require ,(path-join dir "mutant.scm")) env)
          (eval `(require ,(path-join dir "theorems.scm")) env)
          (assert-true (eval `(find-counterexample ,theorem) env)))))))

(define-test "the theorems notice wrong order, unstable, lost and doubled entries"
  (for-each (lambda (m) (apply mutate m))
    '(("(if (<= j k)" "(if (<= k j)" sorted-in-order)
      ("(if (<= j k)" "(if (< j k)" sorted-keeps-entries)
      ("(merge-by-key first run)" "(merge-by-key run first)" sorted-keeps-entries)
      ("(merge-by-key run later)" "run" sorted-keeps-entries)
      ("(cons '() (add-run (merge-by-key first run) rest))" "(cons run (add-run (merge-by-key first run) rest))" sorted-keeps-entries)
      ("(if (in-key-order? xs) xs " "(if #t xs " sorted-in-order)
      ("(and (<= j k) (in-key-order? rest))" "(in-key-order? rest)" sorted-in-order))))
