(import (techne verify))
(provide merge-spans)

(define-verified-scan (merge-spans spans)
  "Return separate runs covering exactly the positions in SPANS."
  #:sort sort
  #:order (a b x y) (< a x)
  #:join (a b x y) (if (<= x b) (list a (max b y)) #f)
  #:ensures separated-cover)
