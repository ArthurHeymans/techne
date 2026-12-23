;;; Highlight runs. verify/spans/theorems.scm proves what merge-spans
;;; guarantees for every list, in any order.
(import (techne verify) (techne sorting))
(provide merge-spans add-spans add-span insert-span)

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
  "Add the positions in SPANS, the last first, to the runs RUNS."
  (match spans ['() runs] [(cons span rest) (add-span span (add-spans rest runs))]))

;; Sorting is only for speed: from the last span to the first, each goes in
;; front of the runs so far or joins the first ones. A few spans are not
;; worth it.
(define-total (merge-spans (spans (List Span))) (List Span)
  "Return SPANS merged into separate runs in ascending order."
  (add-spans (if (<= (length spans) 16) spans (sort-by-key spans)) '()))
