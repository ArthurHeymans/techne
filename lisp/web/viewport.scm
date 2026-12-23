;;; Bounds on the browser's requested viewport, in cells.
(import (techne verify))
(provide clamp viewport-size)

(define-verified-integer (clamp x low high)
  "Return X bounded by LOW and HIGH, inclusive."
  #:requires (<= low high)
  #:ensures (r) (and (<= low r high) (implies (<= low x high) (= r x)))
  (max low (min high x)))

(define-verified-integer (viewport-size n minimum)
  "Return N cells, at least MINIMUM and at most 4096."
  #:requires (<= 1 minimum 4096)
  #:ensures (r) (and (<= minimum r 4096) (implies (<= minimum n 4096) (= r n)))
  (clamp n minimum 4096))
