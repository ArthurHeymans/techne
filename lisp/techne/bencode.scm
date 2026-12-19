;;; Implementation of `(techne bencode)`.

(define bencode-max-depth 64
  "Default maximum nesting depth accepted by `bencode-parse`.")

(define bencode-max-length 16777216
  "Default maximum byte-string length accepted by `bencode-parse` (16 MiB).")

(define %i64-min -9223372036854775808)
(define %i64-max 9223372036854775807)
(define %max-number-bytes 20)

(define %byte-colon 58)
(define %byte-minus 45)
(define %byte-zero 48)
(define %byte-nine 57)
(define %byte-d 100)
(define %byte-e 101)
(define %byte-i 105)
(define %byte-l 108)

(define-record-type bencode-error
  (%make-bencode-error kind offset message)
  bencode-error?
  (kind %bencode-error-kind)
  (offset %bencode-error-offset)
  (message %bencode-error-message))

(define (bencode-error-kind err)
  "Return the symbolic error kind of bencode error ERR."
  (%bencode-error-kind err))

(define (bencode-error-offset err)
  "Return the byte offset where bencode error ERR occurred, or #f."
  (%bencode-error-offset err))

(define (bencode-error-message err)
  "Return the human-readable message of bencode error ERR."
  (%bencode-error-message err))

(define (%fail kind offset message)
  (raise (%make-bencode-error kind offset message)))

(define (%i64? n)
  (and (exact-integer? n) (>= n %i64-min) (<= n %i64-max)))

(define (%ascii-digit? b)
  (and (>= b %byte-zero) (<= b %byte-nine)))

(define (%key->bytevector key who)
  (cond ((bytevector? key) key)
        ((string? key) (string->utf8 key))
        (else (%fail 'invalid-argument #f
                     (string-append who ": key must be a bytevector or string")))))

(define (%bytevector<? a b)
  (let* ((la (bytevector-length a))
         (lb (bytevector-length b))
         (n (min la lb)))
    (let loop ((i 0))
      (cond ((= i n) (< la lb))
            (else
             (let ((byte-a (bytevector-u8-ref a i))
                   (byte-b (bytevector-u8-ref b i)))
               (if (= byte-a byte-b)
                   (loop (+ i 1))
                   (< byte-a byte-b))))))))

;;; --- Helpers ---

(define (bencode-string s)
  "Return string S encoded as a UTF-8 bytevector for bencode."
  (unless (string? s)
    (%fail 'invalid-argument #f "bencode-string: expected a string"))
  (string->utf8 s))

(define (bencode-dict . entries)
  "Construct a bencode dict from alternating key and value ENTRIES.
Each key must be a bytevector or a string (encoded as UTF-8)."
  (let loop ((rest entries) (acc (dict)))
    (cond ((null? rest) acc)
          ((null? (cdr rest))
           (%fail 'invalid-argument #f "bencode-dict: expected an even number of arguments"))
          (else
           (loop (cddr rest)
                 (dict-set acc (%key->bytevector (car rest) "bencode-dict") (cadr rest)))))))

(define (bencode-ref value key [default #f])
  "Return the entry for KEY in bencode dict VALUE, or DEFAULT.
Returns DEFAULT if VALUE is not a dict or KEY is absent. KEY may be a
bytevector or a string (encoded as UTF-8)."
  (let ((k (%key->bytevector key "bencode-ref")))
    (if (dict? value)
        (dict-ref value k default)
        default)))

(define (bencode->string value)
  "Return bytevector VALUE decoded as UTF-8, or #f otherwise."
  (and (bytevector? value)
       (guard (e (#t #f)) (utf8->string value))))

(define (%trim-whitespace s)
  (let* ((n (string-length s))
         (start (let loop ((i 0))
                  (if (and (< i n) (char-whitespace? (string-ref s i)))
                      (loop (+ i 1))
                      i)))
         (end (let loop ((i n))
                (if (and (> i start) (char-whitespace? (string-ref s (- i 1))))
                    (loop (- i 1))
                    i))))
    (substring s start end)))

(define (%parse-trimmed-i64 s)
  (let ((n (string-length s)))
    (and (> n 0)
         (let* ((c0 (string-ref s 0))
                (neg? (char=? c0 #\-))
                (start (if (or neg? (char=? c0 #\+)) 1 0)))
           (and (< start n)
                (let loop ((i start) (acc 0))
                  (if (= i n)
                      (let ((v (if neg? (- acc) acc)))
                        (and (%i64? v) v))
                      (let ((b (char->integer (string-ref s i))))
                        (and (%ascii-digit? b)
                             (let ((next (+ (* acc 10) (- b %byte-zero))))
                               (and (<= next (if neg? (- %i64-min) %i64-max))
                                    (loop (+ i 1) next))))))))))))

(define (bencode->integer value)
  "Return VALUE as an exact 64-bit integer, or #f.
Accepts an exact 64-bit integer or a bytevector holding a trimmed
decimal integer."
  (cond ((%i64? value) value)
        ((bytevector? value)
         (let ((s (bencode->string value)))
           (and s (%parse-trimmed-i64 (%trim-whitespace s)))))
        (else #f)))

;;; --- Parsing ---

;; Find DELIM within at most %max-number-bytes after START.
;; Returns the index of DELIM, #f if truncated before DELIM, or raises
;; 'number-too-long when more than %max-number-bytes precede DELIM.
(define (%find-number-end bv len start delim)
  (let loop ((i start))
    (cond ((= i len) #f)
          ((= (bytevector-u8-ref bv i) delim) i)
          ((= (- i start) %max-number-bytes)
           (%fail 'number-too-long start "number too long"))
          (else (loop (+ i 1))))))

;; Parse strict BEP-3 decimal digits in [START, END).
;; Leading zeros are rejected unless the entire slice is a single "0".
(define (%parse-strict-uint bv start end allow-zero? err-offset)
  (when (= start end)
    (%fail 'bad-number err-offset "empty number"))
  (let ((first (bytevector-u8-ref bv start)))
    (unless (%ascii-digit? first)
      (%fail 'bad-number err-offset "bad number"))
    (when (and (= first %byte-zero)
               (or (not allow-zero?) (> (- end start) 1)))
      (%fail 'bad-number err-offset "leading zero or negative zero"))
    (let loop ((i start) (acc 0))
      (if (= i end)
          acc
          (let ((b (bytevector-u8-ref bv i)))
            (unless (%ascii-digit? b)
              (%fail 'bad-number err-offset "bad number"))
            (let ((next (+ (* acc 10) (- b %byte-zero))))
              (when (> next (- %i64-min))
                (%fail 'bad-number err-offset "number out of i64 range"))
              (loop (+ i 1) next)))))))

(define (%parse-int bv len pos)
  (let* ((start (+ pos 1))
         (end (%find-number-end bv len start %byte-e)))
    (if (not end)
        (values #f #f)
        (begin
          (when (= start end)
            (%fail 'bad-number pos "empty integer"))
          (let* ((first (bytevector-u8-ref bv start))
                 (neg? (= first %byte-minus))
                 (digits-start (if neg? (+ start 1) start))
                 (mag (%parse-strict-uint bv digits-start end (not neg?) pos))
                 (val (if neg? (- mag) mag)))
            (unless (%i64? val)
              (%fail 'bad-number pos "integer out of i64 range"))
            (values val (+ end 1)))))))

(define (%parse-bytes bv len pos max-length)
  (let ((colon (%find-number-end bv len pos %byte-colon)))
    (if (not colon)
        (values #f #f)
        (let ((str-len (%parse-strict-uint bv pos colon #t pos)))
          (when (> str-len %i64-max)
            (%fail 'bad-number pos "length out of i64 range"))
          (when (> str-len max-length)
            (%fail 'string-too-long pos
                   (string-append "string of " (number->string str-len) " bytes is too long")))
          (let ((data-start (+ colon 1)))
            (if (< (- len data-start) str-len)
                (values #f #f)
                (let ((data-end (+ data-start str-len)))
                  (values (bytevector-copy bv data-start data-end) data-end))))))))

(define (%parse-list bv len pos depth max-length max-depth)
  (let loop ((cur (+ pos 1)) (acc '()))
    (cond ((= cur len) (values #f #f))
          ((= (bytevector-u8-ref bv cur) %byte-e)
           (values (reverse acc) (+ cur 1)))
          (else
           (let-values (((item next) (%parse-value bv len cur (+ depth 1) max-length max-depth)))
             (if (not next)
                 (values #f #f)
                 (loop next (cons item acc))))))))

(define (%parse-dict bv len pos depth max-length max-depth)
  (let loop ((cur (+ pos 1)) (acc (dict)))
    (cond ((= cur len) (values #f #f))
          ((= (bytevector-u8-ref bv cur) %byte-e)
           (values acc (+ cur 1)))
          (else
           (let-values (((key k-next) (%parse-value bv len cur (+ depth 1) max-length max-depth)))
             (cond ((not k-next) (values #f #f))
                   ((not (bytevector? key))
                    (%fail 'non-bytes-key cur "dictionary key is not a byte string"))
                   ((= k-next len) (values #f #f))
                   ((= (bytevector-u8-ref bv k-next) %byte-e)
                    (%fail 'odd-dict k-next "dictionary with a key and no value"))
                   (else
                    (let-values (((val v-next) (%parse-value bv len k-next (+ depth 1) max-length max-depth)))
                      (if (not v-next)
                          (values #f #f)
                          (loop v-next (dict-set acc key val)))))))))))

(define (%parse-value bv len pos depth max-length max-depth)
  (when (> depth max-depth)
    (%fail 'nesting-too-deep pos "nesting too deep"))
  (if (>= pos len)
      (values #f #f)
      (let ((b (bytevector-u8-ref bv pos)))
        (cond ((= b %byte-i) (%parse-int bv len pos))
              ((%ascii-digit? b) (%parse-bytes bv len pos max-length))
              ((= b %byte-l) (%parse-list bv len pos depth max-length max-depth))
              ((= b %byte-d) (%parse-dict bv len pos depth max-length max-depth))
              (else (%fail 'unexpected-byte pos
                           (string-append "unexpected byte 0x" (number->string b 16))))))))

(define (bencode-parse bv [start 0] #:max-length [max-length bencode-max-length] #:max-depth [max-depth bencode-max-depth])
  "Parse one bencode value from bytevector BV at byte offset START.
Returns `(values value next-offset)` on success, `(values #f #f)` when
more bytes are needed, or raises a `bencode-error` on invalid syntax.
MAX-LENGTH bounds byte-string sizes and MAX-DEPTH bounds container nesting."
  (unless (bytevector? bv)
    (%fail 'invalid-argument #f "bencode-parse: expected a bytevector"))
  (let ((len (bytevector-length bv)))
    (unless (and (exact-integer? start) (>= start 0) (<= start len))
      (%fail 'invalid-argument #f "bencode-parse: start offset out of bounds"))
    (unless (and (exact-integer? max-length) (>= max-length 0))
      (%fail 'invalid-argument #f "bencode-parse: max-length must be a non-negative exact integer"))
    (unless (and (exact-integer? max-depth) (>= max-depth 0))
      (%fail 'invalid-argument #f "bencode-parse: max-depth must be a non-negative exact integer"))
    (%parse-value bv len start 0 max-length max-depth)))

;;; --- Encoding ---

(define (%write-ascii-decimal out n)
  (let ((s (number->string n)))
    (do ((i 0 (+ i 1)))
        ((= i (string-length s)))
      (write-u8 (char->integer (string-ref s i)) out))))

(define (%encode-bytes out bv)
  (%write-ascii-decimal out (bytevector-length bv))
  (write-u8 %byte-colon out)
  (write-bytevector bv out))

(define (%encode-into out value)
  (cond ((%i64? value)
         (write-u8 %byte-i out)
         (%write-ascii-decimal out value)
         (write-u8 %byte-e out))
        ((bytevector? value)
         (%encode-bytes out value))
        ((null? value)
         (write-u8 %byte-l out)
         (write-u8 %byte-e out))
        ((pair? value)
         (write-u8 %byte-l out)
         (let loop ((xs value))
           (cond ((null? xs) (write-u8 %byte-e out))
                 ((pair? xs)
                  (%encode-into out (car xs))
                  (loop (cdr xs)))
                 (else
                  (%fail 'invalid-value #f "bencode-encode: improper list")))))
        ((dict? value)
         (let ((keys (dict-keys value)))
           (for-each (lambda (k)
                       (unless (bytevector? k)
                         (%fail 'non-bytes-key #f "bencode-encode: dictionary key is not a bytevector")))
                     keys)
           (write-u8 %byte-d out)
           (for-each (lambda (k)
                       (%encode-bytes out k)
                       (%encode-into out (dict-ref value k)))
                     (sort keys %bytevector<?))
           (write-u8 %byte-e out)))
        (else
         (%fail 'invalid-value #f "bencode-encode: unsupported bencode value"))))

(define (bencode-encode value)
  "Encode bencode VALUE into a canonical bytevector.
VALUE must be an exact 64-bit integer, a bytevector, a proper list of
bencode values, or a bytevector-keyed dict (keys are emitted in sorted
unsigned bytewise lexicographic order)."
  (let ((out (open-output-bytevector)))
    (%encode-into out value)
    (get-output-bytevector out)))
