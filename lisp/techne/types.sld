;;; Optional, first-order signature checking at module load.
(define-library (techne types)
  (export define-types define-checked)
  (import (techne))
  (include "types.scm"))
