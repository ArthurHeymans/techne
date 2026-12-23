;;; merge-spans returns separate, nonempty runs in ascending order that
;;; cover the same positions as its input, whatever its order.
(import (techne verify) (techne sorting))
(require "../../lisp/editor/merge-spans.scm")
(require "../sorting/theorems.scm")
(provide spans-are-separated spans-cover-the-input)

(define Span (Tuple Integer Integer))

(define-total (covers? (spans (List Span)) (x Integer)) Boolean
  "Return #t if X lies in one of SPANS."
  (match spans
    ['() #f]
    [(cons (list a b) rest) (or (and (<= a x) (< x b)) (covers? rest x))]))

(define-total (starts-after? (k Integer) (runs (List Span))) Boolean
  "Return #t if the first of RUNS, if any, starts after K."
  (match runs ['() #t] [(cons (list a b) _) (< k a)]))

(define-total (separated? (runs (List Span))) Boolean
  "Return #t if each of RUNS is nonempty and ends before the next starts."
  (match runs
    ['() #t]
    [(cons (list a b) rest) (and (< a b) (starts-after? b rest) (separated? rest))]))

(define-theorem (starts-after-less (j Integer) (k Integer) (runs (List Span)))
  "Runs that start after K start after anything up to K."
  (implies (and (<= j k) (starts-after? k runs)) (starts-after? j runs)))

(define-theorem (insert-starts-after (k Integer) (a Integer) (b Integer) (runs (List Span)))
  "Inserting a span that starts after K leaves the runs starting after K."
  #:by (induction runs) #:use (starts-after-less)
  (implies (and (< k a) (starts-after? k runs) (separated? runs))
           (starts-after? k (insert-span a b runs))))

(define-theorem (insert-keeps-separate (a Integer) (b Integer) (runs (List Span)))
  "Inserting a nonempty span keeps the runs separate."
  #:by (induction runs) #:use (insert-starts-after)
  (implies (and (< a b) (separated? runs)) (separated? (insert-span a b runs))))

(define-theorem (insert-adds-the-span (a Integer) (b Integer) (runs (List Span)) (x Integer))
  "Inserting a span adds its own positions and no others."
  #:by (induction runs)
  (implies (and (< a b) (separated? runs))
           (equal? (covers? (insert-span a b runs) x) (or (and (<= a x) (< x b)) (covers? runs x)))))

;; The same without a condition on the span.
(define-theorem (one-keeps-separate (span Span) (runs (List Span)))
  "Adding any span to separate runs gives separate runs."
  #:use (insert-keeps-separate)
  (implies (separated? runs) (separated? (add-span span runs))))

(define-theorem (one-covers-both (span Span) (runs (List Span)) (x Integer))
  "Adding a span adds its positions, if any, and no others."
  #:use (insert-adds-the-span)
  (implies (separated? runs)
           (equal? (covers? (add-span span runs) x) (or (covers? (list span) x) (covers? runs x)))))

(define-theorem (add-keeps-separate (spans (List Span)) (runs (List Span)))
  "Adding any spans to separate runs gives separate runs."
  #:by (induction spans) #:use (one-keeps-separate)
  (implies (separated? runs) (separated? (add-spans spans runs))))

(define-theorem (add-covers-both (spans (List Span)) (runs (List Span)) (x Integer))
  "Adding spans adds their positions and no others."
  #:by (induction spans) #:use (one-covers-both add-keeps-separate)
  (implies (separated? runs)
           (equal? (covers? (add-spans spans runs) x) (or (covers? spans x) (covers? runs x)))))

(define-theorem (one-is-covered (span Span) (spans (List Span)) (x Integer))
  "Spans cover the positions in each of them."
  #:by (induction spans)
  (implies (and (has? span spans) (covers? (list span) x)) (covers? spans x)))

(define-theorem (more-cover-more (xs (List Span)) (ys (List Span)) (x Integer))
  "If each of XS is one of YS, then YS cover the positions that XS do."
  #:by (induction xs) #:use (one-is-covered)
  (implies (and (all-in? xs ys) (covers? xs x)) (covers? ys x)))

(define-theorem (sorted-cover-the-same (spans (List Span)) (x Integer))
  "Sorting spans does not change which positions they cover."
  #:use (more-cover-more nothing-lost nothing-added)
  (equal? (covers? (sort-by-key spans) x) (covers? spans x)))

(define-theorem (spans-are-separated (spans (List Span)))
  "merge-spans returns separate runs for any input."
  #:use (add-keeps-separate)
  (separated? (merge-spans spans)))

(define-theorem (spans-cover-the-input (spans (List Span)) (x Integer))
  "merge-spans covers a position exactly when its input does."
  #:use (add-covers-both sorted-cover-the-same)
  (equal? (covers? (merge-spans spans) x) (covers? spans x)))
