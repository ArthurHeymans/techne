;;; Cursor-based sequence protocol and Racket-style iteration (`for`,
;;; `for/list`, `for/fold`) without intermediate lists.
;;;
;;; Works in any VM world over lists, vectors, bytevectors, strings
;;; (via SRFI 130 cursors), hash tables (via native slot vectors),
;;; numeric ranges, input ports, and SRFI 115 regex matches. In an
;;; editor environment, `in-lines`, `in-document-lines`, and unbounded
;;; `in-matches` walk document ropes in bounded memory (bounded `#:end`
;;; slices the selected range).

(define-library (techne sequence)
  (export cursor? make-cursor cursor-next! cursor-close!
          sequence-end sequence-end?
          sequence-start
          in-range in-list in-vector in-bytevector in-string
          in-hash in-hash-keys in-hash-values in-hash-pairs
          in-lines in-document-lines in-matches
          for for/list for/fold)
  (import (techne) (srfi 115))
  (include "sequence.scm"))
