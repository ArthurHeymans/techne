;;; Bencode codec for nREPL's wire format: exact 64-bit integers,
;;; bytevectors, lists, and bytevector-keyed dicts kept in canonical
;;; bytewise lexicographic key order when encoded.
;;;
;;; Nothing here needs the editor or network. `bencode-parse` returns
;;; `(values value next-offset)` on a complete value, `(values #f #f)`
;;; when more bytes are needed, and raises a `bencode-error` record on
;;; invalid wire syntax (strict BEP-3 integer and length syntax, bounded
;;; header length, byte-string size limit, and nesting depth limit).

(define-library (techne bencode)
  (export bencode-max-depth bencode-max-length
          bencode-error? bencode-error-kind bencode-error-offset bencode-error-message
          bencode-parse bencode-encode
          bencode-string bencode-dict bencode-ref
          bencode->string bencode->integer)
  (import (techne))
  (include "bencode.scm"))
