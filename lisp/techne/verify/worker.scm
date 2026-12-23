(import (techne) (techne verify) (techne verify prover))

(define (main cache files)
  (let ((roots (collect-integer-contracts
                 (lambda ()
                   (for-each (lambda (file) (eval `(require ,file) (environment '(techne)))) files)))))
    (write (verify-procedures roots #:cache (and (not (string=? cache "")) cache))) (newline)))
(main (cadr (command-line)) (cddr (command-line)))
