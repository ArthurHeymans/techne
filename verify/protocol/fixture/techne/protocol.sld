;;; (techne protocol): checked paths and explicit callback suspension.
(define-library (techne protocol)
  (export define-protocol advance! protocol-handle? protocol-state
          protocol-result? protocol-value)
  (import (techne))
  (include "protocol.scm"))
