(import (techne) (techne test) (techne monitors))

(define-test "The left output leaves a controller for a less flexible neighbor"
  (define (plan routes order)
    (monitor-plan '("DP-4" "DP-6") routes '((#t) (#f #t)) order))
  (assert-equal '((1 1 1) (0 0 0)) (plan '((0) (0 1)) '("DP-6" "DP-4")))
  (assert-raises (plan '((0) (0)) '()))
  (assert-raises (plan '((0) (1)) '("DP-6" "DP-6")))
  (assert-raises (plan '((0) (1)) '("DP-7"))))
