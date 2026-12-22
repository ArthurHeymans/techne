;;; Highlight runs. verify/spans/theorems.scm states what merge-runs
;;; guarantees for every list, in any order.
(import (techne verify))
(provide merge-spans merge-runs add-spans add-span insert-span)

(define Span (Tuple Integer Integer))

(define-total (insert-span (start Integer) (end Integer) (runs (List Span))) (List Span)
  "Add the positions from START up to END to the separate runs RUNS."
  (match runs
    ['() (list (list start end))]
    [(cons (list a b) rest)
     (cond ((< end a) (cons (list start end) runs))
           ((< b start) (cons (list a b) (insert-span start end rest)))
           (else (insert-span (min start a) (max end b) rest)))]))

(define-total (add-span (span Span) (runs (List Span))) (List Span)
  "Add the positions in SPAN, if it has any, to the separate runs RUNS."
  (match span
    [(list start end) (if (< start end) (insert-span start end runs) runs)]))

(define-total (add-spans (spans (List Span)) (runs (List Span))) (List Span)
  "Add the positions in each of SPANS to the separate runs RUNS."
  (match spans ['() runs] [(cons span rest) (add-spans rest (add-span span runs))]))

(define-total (merge-runs (spans (List Span))) (List Span)
  "Return separate runs covering exactly the positions in SPANS."
  (add-spans spans '()))

;; Sorting is only for speed: with later spans first, each goes in front of
;; the runs so far. The runs are separate whatever order it gives. They
;; cover the same positions as long as it returns the same spans.
(define (merge-spans spans)
  "Return SPANS merged into separate runs in ascending order."
  (merge-runs (if (or (null? spans) (null? (cdr spans)))
                  spans
                  (sort spans (lambda (a b) (> (car a) (car b)))))))
