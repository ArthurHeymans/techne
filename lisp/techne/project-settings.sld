;;; Headless per-project settings (`.techne.scm` + `.editorconfig`),
;;; compiled selectors, JSON-object overlay merging, and value-based trust.
;;;
;;; Security invariants:
;;; - `.techne.scm` is parsed with pure `read`, NEVER `eval`.
;;; - Unclassified options are risky by default and remain inert until the
;;;   user principal approves the exact `(scope, option, effective-value)`.
;;; - `#:user-only` options are rejected unconditionally from project files.
;;; - Option lookup against a cached snapshot performs zero filesystem I/O.

(define-library (techne project-settings)
  (export default-project-settings-max-bytes
          default-trust-store-path
          set-trust-principal-hook!
          json-unset json-unset?
          json-object-strip-unset json-object-overlay json-object-compose-overlays
          canonical-value-string value-trust-digest
          settings-rule? settings-rule-selector-kind settings-rule-selector-arg
          settings-rule-option settings-rule-value
          settings-rule-source-path settings-rule-source-dir
          settings-diagnostic? settings-diagnostic-path
          settings-diagnostic-severity settings-diagnostic-message
          project-settings-file? project-settings-file-path
          project-settings-file-directory project-settings-file-version
          project-settings-file-root? project-settings-file-rules
          project-settings-file-diagnostics
          parse-project-settings-string parse-project-settings-file
          project-settings-discover
          project-settings-snapshot? project-settings-snapshot-directory
          project-settings-snapshot-generation
          project-settings-snapshot-techne-files
          project-settings-snapshot-editorconfig-files
          project-settings-snapshot-diagnostics
          project-settings-generation
          project-settings-canonical-dir
          project-settings-load! project-settings-cached-snapshot
          project-settings-invalidate! project-settings-invalidate-ancestors!
          project-settings-watched-path?
          settings-context? make-settings-context
          settings-context-directory settings-context-path
          settings-context-modes settings-context-snapshot
          project-trust-verdict project-trust-approve!
          project-trust-deny! project-trust-revoke!
          project-trust-entries project-trust-load! project-trust-clear-memory!
          project-settings-resolve-option
          project-settings-collect-pending
          project-settings-collect-all-pending
          set-trust-store-path-hook!)
  (import (techne) (techne path) (techne crypto) (techne location) (techne editorconfig)
          (techne project-settings params))
  (include "project-settings.scm"))
