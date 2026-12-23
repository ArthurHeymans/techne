(import (techne verify))
(provide withdraw!)

(define-verified-cell (withdraw! balance cost)
  "Subtract COST or raise without changing BALANCE."
  #:modifies (old new)
  #:requires (and (>= old 0) (>= cost 0))
  #:ensures (r) (and (>= old cost) (= r new (- old cost)))
  #:raises (and (< old cost) (= new old))
  (let ((n (unbox balance)))
    (if (< n cost) (error "insufficient")
        (begin (set-box! balance (- n cost)) (unbox balance)))))
