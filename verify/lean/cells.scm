(import (techne test) (techne verify) (techne verify prover) (techne path))
(test-file #:environment 'host)

(require "withdraw.scm")

(define-test "normal and exceptional exits check the final private cell"
  (let ((b (box 7)))
    (assert-equal 3 (withdraw! b 4))
    (assert-raises "insufficient" (withdraw! b 5))
    (assert-raises "precondition" (withdraw! b -1))
    (assert-equal 3 (unbox b))
    (assert-equal 'cell (contract-kind (procedure-contract withdraw!)))
    (assert-false (integer-contract withdraw!))))

(define-test "a live procedure can be inspected and checked without reloading its file" #:timeout 80
  (assert-equal '(withdraw!) (map car (verification-obligations withdraw!)))
  (assert-equal '(proved 1 cached 0) (verify withdraw!))
  (assert-raises "No declared contract" (verify (lambda (x) x))))

(define-test "reject a write before raising when the failure contract preserves the cell" #:timeout 80
  (call-with-temporary-directory
    (lambda (dir)
      (let ((file (path-join dir "bad.scm")))
        (call-with-output-file file
          (lambda (p)
            (display "(import (techne verify))
(define-verified-cell (bad b) \"Leave B unchanged on error.\"
  #:modifies (old new) #:requires #t #:ensures (r) #t #:raises (= old new)
  (begin (set-box! b (+ (unbox b) 1)) (error \"failed\")))" p)))
        (call-with-process (test-executable) (list "verify" file)
          (lambda (p)
            (let ((err (process-read-all p 'stderr)))
              (assert-equal 1 (process-wait p))
              (assert-true (string-contains err "(counterexample bad ((b . 0))") err)))
          #:stdin 'null #:stdout 'null)))))
