;;; Records show their fields to inspectors.

(define-record-type point (make-point x y) point? (x point-x) (y point-y set-point-y!))

(test-begin "records")

(test '((x . 1) (y . (2 3))) (record-fields (make-point 1 (list 2 3))))
(test 'point (type-of (make-point 1 2)))
(test #t (guard (e (#t #t)) (record-fields '(1)) #f))

;; Use one dynamic accessor for both valid fields and slow-path errors.
(define p (make-point 'first 'last))
(define (at i) (%record-ref p point i))
(test 'first (at 0))
(test 'last (at 1))
(test-error (at 2))
(test-error (at -1))
(test-error (at -140737488355328))
(test-error (at 140737488355327))
(test-error (at 0.0))
(test-error (at #f))
(set-point-y! p 'updated)
(test 'updated (at 1))

(test-end)
