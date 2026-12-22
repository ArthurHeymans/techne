;;; nREPL protocol implementation over `(techne bencode)`: streaming
;;; wire framing, session bookkeeping with principal isolation, op
;;; dispatch, reply envelope formatting, debugger frame/restart
;;; formatting, and inspector view formatting.
;;;
;;; Host-side operations (evaluation, interruption, completion, lookup,
;;; guest inspection, debugger choice routing, and byte transport) are
;;; injected as a backend dict when constructing a server with
;;; `make-nrepl-server`, so this library runs in an isolated protocol VM
;;; or directly under unit tests with a stub backend.

(define-library (techne nrepl)
  (export nrepl-ops
          nrepl-max-sessions
          nrepl-max-line
          nrepl-max-column
          nrepl-max-message-bytes
          make-nrepl-server
          nrepl-handle-bytes!
          nrepl-handle-message!
          nrepl-close-input!
          nrepl-disconnect!
          nrepl-describe-response
          nrepl-parse-frame
          nrepl-format-restart
          nrepl-truncate
          nrepl-emit-output!
          nrepl-emit-eval-value!
          nrepl-emit-eval-error!
          nrepl-emit-error!
          nrepl-emit-status!
          nrepl-emit-completions!
          nrepl-emit-info!
          nrepl-emit-inspect-view!
          nrepl-emit-debug-open!
          nrepl-emit-debug-end!)
  (import (techne) (techne bencode) (techne types))
  (include "nrepl.scm"))
