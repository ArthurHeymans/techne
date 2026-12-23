;;; sort-by-key puts the keys in order. For every key, the entries with it
;;; are the ones that went in, in the same order. No other result does both.
(import (techne verify) (techne sorting))
(provide has? all-in? sorted-in-order sorted-keeps-entries nothing-lost nothing-added)

(define-total (with-key (k Integer) (xs (List (Tuple Integer A)))) (List (Tuple Integer A))
  "Return the entries of XS with the key K, in their order."
  #:forall (A)
  (match xs
    ['() '()]
    [(cons (list j x) rest) (if (= j k) (cons (list j x) (with-key k rest)) (with-key k rest))]))

(define-total (all-from? (k Integer) (xs (List (Tuple Integer A)))) Boolean
  "Return #t if every key in XS is at least K."
  #:forall (A)
  (match xs ['() #t] [(cons (list j _) rest) (and (<= k j) (all-from? k rest))]))

(define-total (join (xs (List A)) (ys (List A))) (List A)
  "Return XS followed by YS."
  #:forall (A)
  (match xs ['() ys] [(cons x rest) (cons x (join rest ys))]))

(define-theorem (join-nothing (xs (List A)))
  "Nothing after XS leaves XS."
  #:forall (A) #:by (induction xs)
  (equal? (join xs '()) xs))

(define-theorem (join-three (xs (List A)) (ys (List A)) (zs (List A)))
  "Joining does not depend on the grouping."
  #:forall (A) #:by (induction xs)
  (equal? (join (join xs ys) zs) (join xs (join ys zs))))

;; ----- One merge

(define-theorem (all-from-less (j Integer) (k Integer) (xs (List (Tuple Integer A))))
  "Keys that are at least K are at least anything up to K."
  #:forall (A) #:by (induction xs)
  (implies (all-from? k xs) (or (all-from? j xs) (< k j))))

(define-total (ordered? (xs (List (Tuple Integer A)))) Boolean
  "Return #t if each key in XS is at most all of the later ones."
  #:forall (A)
  (match xs ['() #t] [(cons (list k _) rest) (and (all-from? k rest) (ordered? rest))]))

(define-theorem (none-below (k Integer) (j Integer) (xs (List (Tuple Integer A))))
  "Keys that are at least J include none below J."
  #:forall (A) #:by (induction xs)
  (implies (all-from? j xs) (or (equal? (with-key k xs) '()) (<= j k))))

(define-theorem (merge-all-from (k Integer) (xs (List (Tuple Integer A))) (ys (List (Tuple Integer A))))
  "Merging does not add smaller keys."
  #:forall (A) #:by (recursion merge-by-key xs ys)
  (equal? (all-from? k (merge-by-key xs ys)) (and (all-from? k xs) (all-from? k ys))))

(define-theorem (merge-ordered (xs (List (Tuple Integer A))) (ys (List (Tuple Integer A))))
  "Merging lists in order gives a list in order."
  #:forall (A) #:by (recursion merge-by-key xs ys) #:use (merge-all-from all-from-less)
  (implies (and (ordered? xs) (ordered? ys)) (ordered? (merge-by-key xs ys))))

(define-theorem (merge-keeps (k Integer) (xs (List (Tuple Integer A))) (ys (List (Tuple Integer A))))
  "If XS is in order, merging keeps the entries with key K, those of XS first."
  #:forall (A) #:by (recursion merge-by-key xs ys) #:use (none-below join-nothing)
  (implies (ordered? xs)
           (equal? (with-key k (merge-by-key xs ys)) (join (with-key k xs) (with-key k ys)))))

;; ----- The runs

(define-total (runs-ordered? (runs (List (List (Tuple Integer A))))) Boolean
  "Return #t if each of RUNS is in order."
  #:forall (A)
  (match runs ['() #t] [(cons run rest) (and (ordered? run) (runs-ordered? rest))]))

(define-total (runs-with-key (k Integer) (runs (List (List (Tuple Integer A))))) (List (Tuple Integer A))
  "Return the entries with key K in RUNS, whose first run is the latest."
  #:forall (A)
  (match runs ['() '()] [(cons run rest) (join (runs-with-key k rest) (with-key k run))]))

(define-theorem (add-run-ordered (run (List (Tuple Integer A))) (runs (List (List (Tuple Integer A)))))
  "Adding a run in order to such runs gives such runs."
  #:forall (A) #:by (recursion add-run run runs) #:use (merge-ordered)
  (implies (and (ordered? run) (runs-ordered? runs)) (runs-ordered? (add-run run runs))))

(define-theorem (add-run-keeps (k Integer) (run (List (Tuple Integer A))) (runs (List (List (Tuple Integer A)))))
  "Adding a run puts its entries after those in the runs."
  #:forall (A) #:by (recursion add-run run runs) #:use (merge-keeps join-three join-nothing)
  (implies (runs-ordered? runs)
           (equal? (runs-with-key k (add-run run runs)) (join (runs-with-key k runs) (with-key k run)))))

(define-theorem (add-items-ordered (xs (List (Tuple Integer A))) (runs (List (List (Tuple Integer A)))))
  "Adding entries to runs in order gives such runs."
  #:forall (A) #:by (recursion add-items xs runs) #:use (add-run-ordered)
  (implies (runs-ordered? runs) (runs-ordered? (add-items xs runs))))

(define-theorem (one-first (k Integer) (x (Tuple Integer A)) (xs (List (Tuple Integer A))))
  "The entries with key K in a list are those of its first and of the rest."
  #:forall (A)
  (equal? (with-key k (cons x xs)) (join (with-key k (list x)) (with-key k xs))))

(define-theorem (add-items-keeps (k Integer) (xs (List (Tuple Integer A))) (runs (List (List (Tuple Integer A)))))
  "Adding entries puts them after those in the runs, in their order."
  #:forall (A) #:by (recursion add-items xs runs)
  #:use (add-run-ordered add-run-keeps join-three join-nothing one-first)
  (implies (runs-ordered? runs)
           (equal? (runs-with-key k (add-items xs runs)) (join (runs-with-key k runs) (with-key k xs)))))

(define-theorem (join-runs-ordered (runs (List (List (Tuple Integer A)))) (later (List (Tuple Integer A))))
  "Joining runs in order gives a list in order."
  #:forall (A) #:by (recursion join-runs runs later) #:use (merge-ordered)
  (implies (and (runs-ordered? runs) (ordered? later)) (ordered? (join-runs runs later))))

(define-theorem (join-runs-keeps (k Integer) (runs (List (List (Tuple Integer A)))) (later (List (Tuple Integer A))))
  "Joining runs keeps their entries, and those of LATER after them."
  #:forall (A) #:by (recursion join-runs runs later) #:use (merge-ordered merge-keeps join-three)
  (implies (runs-ordered? runs)
           (equal? (with-key k (join-runs runs later)) (join (runs-with-key k runs) (with-key k later)))))

;; ----- The sort

(define-theorem (same-order (xs (List (Tuple Integer A))))
  "Looking at neighbours is enough to see that a list is in order."
  #:forall (A) #:by (recursion in-key-order? xs) #:use (all-from-less)
  (equal? (in-key-order? xs) (ordered? xs)))

(define-theorem (sorted-in-order (xs (List (Tuple Integer A))))
  "In the sorted list, each key is at most all of the later ones."
  #:forall (A) #:use (add-items-ordered join-runs-ordered same-order)
  (ordered? (sort-by-key xs)))

(define-theorem (sorted-keeps-entries (k Integer) (xs (List (Tuple Integer A))))
  "For every key, sort-by-key returns the same entries in the same order."
  #:forall (A) #:use (add-items-ordered add-items-keeps join-runs-keeps join-nothing)
  (equal? (with-key k (sort-by-key xs)) (with-key k xs)))

;; ----- What is in the sorted list, for callers that care neither about
;; the order nor about how often an entry is there

(define-total (has? (x A) (xs (List A))) Boolean
  "Return #t if X is one of XS."
  #:forall (A)
  (match xs ['() #f] [(cons y rest) (or (equal? x y) (has? x rest))]))

(define-total (all-in? (xs (List A)) (ys (List A))) Boolean
  "Return #t if each of XS is one of YS."
  #:forall (A)
  (match xs ['() #t] [(cons x rest) (and (has? x ys) (all-in? rest ys))]))

(define-theorem (all-in-more (xs (List A)) (y A) (ys (List A)))
  "One more element in YS changes nothing for those that were in it."
  #:forall (A) #:by (induction xs)
  (implies (all-in? xs ys) (all-in? xs (cons y ys))))

(define-theorem (all-in-itself (xs (List A)))
  "Each of XS is one of XS."
  #:forall (A) #:by (induction xs) #:use (all-in-more)
  (all-in? xs xs))

(define-theorem (has-with-key (x (Tuple Integer A)) (xs (List (Tuple Integer A))))
  "An entry is in a list if it is among those with its key."
  #:forall (A) #:by (induction xs)
  (equal? (has? x (with-key (car x) xs)) (has? x xs)))

(define-theorem (sorted-has-the-same (x (Tuple Integer A)) (xs (List (Tuple Integer A))))
  "sort-by-key returns the entries it was given and no others."
  #:forall (A) #:use (has-with-key sorted-keeps-entries)
  (equal? (has? x (sort-by-key xs)) (has? x xs)))

(define-theorem (all-in-sorted (xs (List (Tuple Integer A))) (ys (List (Tuple Integer A))))
  "Sorting YS does not change what is in it."
  #:forall (A) #:by (induction xs) #:use (sorted-has-the-same)
  (equal? (all-in? xs (sort-by-key ys)) (all-in? xs ys)))

(define-theorem (nothing-lost (xs (List (Tuple Integer A))))
  "Each entry of XS is in the sorted list."
  #:forall (A) #:use (all-in-sorted all-in-itself)
  (all-in? xs (sort-by-key xs)))

(define-theorem (sorted-in-sorted (xs (List (Tuple Integer A))))
  "The sorted entries are all in XS if they are all in the sorted list."
  #:forall (A) #:use (all-in-sorted)
  (equal? (all-in? (sort-by-key xs) xs) (all-in? (sort-by-key xs) (sort-by-key xs))))

(define-theorem (nothing-added (xs (List (Tuple Integer A))))
  "Each entry of the sorted list is in XS."
  #:forall (A) #:use (sorted-in-sorted all-in-itself)
  (all-in? (sort-by-key xs) xs))
