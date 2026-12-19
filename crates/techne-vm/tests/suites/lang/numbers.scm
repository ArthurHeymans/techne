;;; Numbers as text: fixnums (48 bits) are written in any radix, the same
;;; as the bignums just past them.

(test-begin "numbers")

(test '("0" "-7" "-ff" "11111111" "z" "-12")
      (map number->string '(0 -7 -255 255 35 -10) '(10 10 16 2 36 8)))
(define hi (- (expt 2 47) 1))
(define lo (- (expt 2 47)))
(test '("140737488355327" "-140737488355328" "140737488355328" "-140737488355329")
      (map number->string (list hi lo (+ hi 1) (- lo 1))))
(test (list (make-string 47 #\1) (string-append "-1" (make-string 47 #\0)) (string-append "1" (make-string 47 #\0)))
      (map (lambda (n) (number->string n 2)) (list hi lo (+ hi 1))))
(test '("7fffffffffff" "-800000000000" "1dvxwqtywv" "-1dvxwqtyww")
      (map number->string (list hi lo hi lo) '(16 16 36 36)))
(test-error (number->string 1 37))

;; Immediate subtraction must match dynamic subtraction on signed zero,
;; i16 boundaries, i64::MIN, fixnum promotion, and type errors.
(define (sub0 x) (- x 0))
(define (sub-min16 x) (- x -32768))
(define (sub-max16 x) (- x 32767))
(define (sub-i64-min x) (- x -9223372036854775808))
(define (sub-dyn x y) (- x y))
(define (neg-zero? x) (and (inexact? x) (zero? x) (= (/ 1.0 x) -inf.0)))
(test #t (neg-zero? (sub0 -0.0)))
(test #t (neg-zero? (sub-dyn -0.0 0)))
(test 32768 (sub-min16 0))
(test -32767 (sub-max16 0))
(test 9223372036854775808 (sub-i64-min 0))
(test -140737488355329 ((lambda (x) (- x 1)) lo))
(test 140737488355328 ((lambda (x) (- x -1)) hi))
(test "-: expected number, got #f"
      (guard (e (#t (error-object-message e)))
        ((lambda (x) (- x 1)) #f)
        #f))

(test-end)
