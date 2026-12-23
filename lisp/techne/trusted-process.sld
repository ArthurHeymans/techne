;;; Trusted local helper execution for credential tools (`gpg`, `sops`,
;;; `pass`, `gh`) and clean host baseline environment resolution.
;;;
;;; Helpers always run in a user-trusted working directory (never a
;;; project directory), resolve executables against a clean host PATH
;;; (rejecting relative helper paths containing `/`), unload any
;;; inherited startup `DIRENV_*` overlay, use null stdin, bounded
;;; stdout, a child task draining stderr to EOF, optional timeout, and
;;; full cancellation propagation.

(define-library (techne trusted-process)
  (export executable-file?
          trusted-baseline-environment trusted-baseline-clean? trusted-baseline-path
          trusted-environment-variable
          resolve-trusted-program set-trusted-direnv-program-hook! envfs-mount-points passes-through?
          trusted-home expand-trusted-home trusted-cwd
          run-bounded-process run-trusted-tool run-trusted-tool-bytes)
  (import (techne) (techne path) (techne task) (techne trusted-process params))
  (include "trusted-process.scm"))
