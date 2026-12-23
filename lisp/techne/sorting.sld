;;; A stable sort by integer keys. verify/sorting/theorems.scm proves that
;;; it is one, for every list.
(define-library (techne sorting)
  (export sort-by-key
          ;; Its steps, for the proofs.
          in-key-order? merge-by-key add-run add-items join-runs)
  (import (techne) (techne verify))
  (begin
    (define-total (in-key-order? (xs (List (Tuple Integer A)))) Boolean
      "Return #t if no key in XS is less than the one before it."
      #:forall (A)
      (match xs
        ['() #t]
        [(cons _ '()) #t]
        [(cons (list j _) (and rest (cons (list k _) _))) (and (<= j k) (in-key-order? rest))]))

    (define-total (merge-by-key (xs (List (Tuple Integer A))) (ys (List (Tuple Integer A)))) (List (Tuple Integer A))
      "Return the entries of XS and YS, both in key order, in key order.
For the same key, those of XS come first."
      #:forall (A) #:measure (+ (length xs) (length ys))
      (match xs
        ['() ys]
        [(cons (list j x) more-xs)
         (match ys
           ['() xs]
           [(cons (list k y) more-ys)
            (if (<= j k)
                (cons (list j x) (merge-by-key more-xs ys))
                (cons (list k y) (merge-by-key xs more-ys)))])]))

    ;; Sorted runs, the latest entries first. As add-items adds one entry at
    ;; a time, the run at place I, from 0, is empty or has 2^I entries.
    ;; Adding one works like adding 1 in binary.
    (define-total (add-run (run (List (Tuple Integer A))) (runs (List (List (Tuple Integer A))))) (List (List (Tuple Integer A)))
      "Add RUN, whose entries come after those in RUNS, to RUNS."
      #:forall (A)
      (match runs
        ['() (list run)]
        [(cons '() rest) (cons run rest)]
        [(cons first rest) (cons '() (add-run (merge-by-key first run) rest))]))

    (define-total (add-items (xs (List (Tuple Integer A))) (runs (List (List (Tuple Integer A))))) (List (List (Tuple Integer A)))
      "Add each entry of XS to RUNS."
      #:forall (A)
      (match xs ['() runs] [(cons x rest) (add-items rest (add-run (list x) runs))]))

    (define-total (join-runs (runs (List (List (Tuple Integer A)))) (later (List (Tuple Integer A)))) (List (Tuple Integer A))
      "Merge RUNS, and LATER after them, into one."
      #:forall (A)
      (match runs ['() later] [(cons run rest) (join-runs rest (merge-by-key run later))]))

    (define-total (sort-by-key (xs (List (Tuple Integer A)))) (List (Tuple Integer A))
      "Return XS, a list of (KEY ITEM), with the keys in ascending order.
Entries with the same key keep their order."
      #:forall (A)
      (if (in-key-order? xs) xs (join-runs (add-items xs '()) '())))))
