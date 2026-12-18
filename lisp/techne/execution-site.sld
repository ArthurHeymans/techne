;;; Execution sites and environment providers (`direnv` and extensions).
;;; Unifies where and under which launch policy (`project`,
;;; `endpoint-base`, or `user-trusted`) external processes execute.

(define-library (techne execution-site)
  (export make-execution-site execution-site? execution-site-for
          execution-site-location execution-site-route execution-site-directory
          execution-site-policy execution-site-environment execution-site-endpoint
          make-env-snapshot env-snapshot? env-snapshot-provider env-snapshot-status
          env-snapshot-root env-snapshot-rc-path env-snapshot-delta
          env-snapshot-message env-snapshot-loaded-at
          define-env-provider find-env-provider env-provider-names
          default-env-providers
          default-direnv-enabled set-direnv-enabled-hook!
          default-direnv-program set-direnv-program-hook!
          default-direnv-data-dir set-direnv-data-dir-hook!
          set-direnv-sync-dir-hook!
          default-direnv-timeout default-direnv-status-timeout
          execution-site-env-snapshot execution-site-cached-snapshot
          execution-site-resolved-environment execution-site-find-program
          execution-site-has-env-config? execution-site-needs-eval?
          execution-site-watched-path? execution-site-invalidate!
          execution-site-direnv-target execution-site-direnv-file-digest
          execution-site-direnv-allow! execution-site-direnv-deny!
          spawn-at-site call-with-process-at-site)
  (import (techne) (techne path) (techne location) (techne endpoint)
          (techne trusted-process) (techne task) (techne crypto))
  (include "execution-site.scm"))
