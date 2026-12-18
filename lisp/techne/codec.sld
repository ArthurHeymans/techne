;;; Headless stored-bytes <-> text codecs.
;;;
;;; A codec defines how stored bytes on disk (or on a remote endpoint)
;;; decode into editor text and encode back into stored bytes, along with
;;; an optional per-document envelope (e.g. encryption recipients or format
;;; metadata), a logical path for mode/language detection, and whether
;;; documents using the codec require the private profile (no journal, no
;;; LSP, no session persistence).
;;;
;;; Built-in codecs live in `%builtin-codecs` so cold-importing `(techne codec)`
;;; inside a temporary scope never removes them on scope shutdown. User and
;;; extension codecs registered via `register-codec!` / `define-codec` are
;;; scope-owned and override built-ins of the same name while active.

(define-library (techne codec)
  (export codec? codec-name codec-doc codec-private? codec-priority
          codec-result? make-codec-result codec-result-text codec-result-envelope
          register-codec! define-codec find-codec codec-names
          codecs-for-path codec-for-path path-private-by-codec?
          codec-logical-path codec-init-envelope codec-save-description
          codec-decode codec-encode
          default-gzip-program default-codec-max-bytes default-codec-timeout
          default-gpg-program default-gpg-homedir default-gpg-recipients
          default-gpg-id-roots default-gpg-trust-file-recipients
          default-gpg-armor default-gpg-batch default-gpg-timeout
          default-age-program default-age-identities default-age-recipients
          default-age-recipients-file default-age-recipient-roots
          default-age-armor default-age-timeout)
  (import (techne) (techne codec params) (techne path) (techne location) (techne trusted-process))
  (include "codec.scm"))
