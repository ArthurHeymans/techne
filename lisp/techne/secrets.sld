;;; Trusted local secret lookup with an opaque `secret` type and pluggable,
;;; scope-owned backends (`authinfo`, `sops`, `pass`, `env`, and package-
;;; registered backends). Secrets are never cached across queries, never
;;; exposed by `write`/`display`/`repr`/`record-fields`, and never serialized.

(define-library (techne secrets)
  (export make-secret secret? secret-reveal call-with-secret secret-label
          secret-ref secret-ref? secret-ref-backend secret-ref-options secret-resolve
          register-secret-backend! define-secret-backend find-secret-backend secret-backend-names
          default-secret-sources secret-lookup sops-secret)
  (import (techne) (techne authinfo) (techne trusted-process))
  (include "secrets.scm"))
