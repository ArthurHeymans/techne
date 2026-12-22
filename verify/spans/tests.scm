(import (techne test) (techne path))
(test-file #:environment 'host)
(require "../../lisp/editor/merge-spans.scm")

;; Independent of sort order or the choice of which pair to merge. This
;; exercises the actual recursive scan and sort that the proof assumes.
(define-test "compiled scan: pointwise coverage and strict separation" #:timeout 60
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
  (assert-raises "Expected nonempty" (merge-spans '((1 1))))
  (assert-raises "Expected nonempty" (merge-spans '((0 2.0)))))

(define (mutate old replacement expected [refuted? #t])
  (let* ((file (path-join (test-file-directory) "../../lisp/editor/merge-spans.scm"))
         (parts (string-split (file->string file) old)))
    (assert-equal 2 (length parts))
    (call-with-temporary-directory
      (lambda (dir)
        (let ((path (path-join dir "mutant.scm")))
          (call-with-output-file path (lambda (port) (display (string-join parts replacement) port)))
          (call-with-process (test-executable) (list "verify" path)
            (lambda (p)
              (let ((err (process-read-all p 'stderr)))
                (assert-equal 1 (process-wait p))
                (assert-true (string-contains err expected) err)
                (when (string-prefix? "(counterexample" expected)
                  (assert-equal refuted? (and (string-contains err "Lean refuted the scan contract") #t) err)
                  (unless refuted? (assert-true (string-contains err "(unproved merge-spans)") err)))))
            #:stdin 'null #:stdout 'null))))))

(define-test "touching spans must coalesce" #:timeout 75
  (mutate "(<= x b)" "(< x b)" "(counterexample merge-spans ((spans (0 1) (1 2)))"))

(define-test "a nested span cannot shorten the preceding run" #:timeout 75
  (mutate "(max b y)" "y" "(counterexample merge-spans ((spans (0 2) (0 1)))"))

(define-test "extending below both starts has a negative witness" #:timeout 75
  (mutate "(list a (max b y))" "(list (- a 1) (max b y))" "(counterexample merge-spans ((spans (0 1) (0 1)))"))

(define-test "preserve runtime evidence when the fold alone cannot refute the comparator" #:timeout 75
  (mutate "(< a x)" "(> a x)" "(counterexample merge-spans ((spans (0 1) (1 2)))" #f))

(define-test "a local procedure cannot impersonate the trusted sort"
  (mutate "(provide merge-spans)" "(provide merge-spans)\n(define (sort xs less) xs)" "Shadowed scan sort"))
