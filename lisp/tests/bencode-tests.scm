;;; Unit tests for `(techne bencode)`.
(import (techne) (techne bencode) (techne test))

(define (utf8 s) (string->utf8 s))

(define (parse-err bv #:max-length [max-length bencode-max-length] #:max-depth [max-depth bencode-max-depth])
  (guard (e ((bencode-error? e) (bencode-error-kind e)))
    (let-values (((val next) (bencode-parse bv #:max-length max-length #:max-depth max-depth)))
      (list 'no-error val next))))

(define-suite "bencode round-trip and canonical encoding"
  (define-test "nested dict matches Rust wire bytes and round-trips"
    (let* ((v (bencode-dict "op" (bencode-string "eval")
                            "id" 7
                            "args" (list (bencode-string "a") (bencode-dict))))
           (bytes (bencode-encode v)))
      (assert-equal (utf8 "d4:argsl1:adee2:idi7e2:op4:evale") bytes)
      (let-values (((got next) (bencode-parse bytes)))
        (assert-equal v got)
        (assert-equal (bytevector-length bytes) next))))

  (define-test "dict keys sort in unsigned bytewise lexicographic order"
    (let* ((v (bencode-dict #u8(255) 1
                            #u8(0) 2
                            "b" 3
                            "aa" 4
                            "a" 5))
           (bytes (bencode-encode v))
           (expected (bytevector-append
                      (utf8 "d")
                      #u8(49 58 0) (utf8 "i2e")
                      (utf8 "1:ai5e")
                      (utf8 "2:aai4e")
                      (utf8 "1:bi3e")
                      #u8(49 58 255) (utf8 "i1e")
                      (utf8 "e"))))
      (assert-equal expected bytes)))

  (define-test "i64 boundaries round-trip exactly"
    (for-each
      (lambda (pair)
        (let* ((n (car pair))
               (expected (utf8 (cdr pair)))
               (encoded (bencode-encode n)))
          (assert-equal expected encoded)
          (let-values (((got next) (bencode-parse encoded)))
            (assert-equal n got)
            (assert-equal (bytevector-length encoded) next))))
      '((-9223372036854775808 . "i-9223372036854775808e")
        (-9223372036854775807 . "i-9223372036854775807e")
        (-1 . "i-1e")
        (0 . "i0e")
        (1 . "i1e")
        (9223372036854775806 . "i9223372036854775806e")
        (9223372036854775807 . "i9223372036854775807e"))))

  (define-test "UTF-8 and arbitrary non-UTF-8 raw bytes round-trip"
    (let ((samples (list #u8()
                         (bencode-string "λ😀")
                         #u8(0 127 128 254 255))))
      (for-each
        (lambda (raw)
          (let ((encoded (bencode-encode raw)))
            (let-values (((got next) (bencode-parse encoded)))
              (assert-equal raw got)
              (assert-equal (bytevector-length encoded) next))))
        samples)))

  (define-test "start offset parses concatenated values sequentially"
    (let ((stream (utf8 "i10e2:hi")))
      (let-values (((v1 n1) (bencode-parse stream 0)))
        (assert-equal 10 v1)
        (assert-equal 4 n1)
        (let-values (((v2 n2) (bencode-parse stream n1)))
          (assert-equal (utf8 "hi") v2)
          (assert-equal (bytevector-length stream) n2))))))

(define-suite "bencode incomplete input"
  (define-test "truncated prefixes return (values #f #f)"
    (for-each
      (lambda (bv)
        (let-values (((val next) (bencode-parse bv)))
          (assert-false val)
          (assert-false next)))
      (list #u8()
            (utf8 "i")
            (utf8 "i-9223372036854775808")
            (utf8 "5:")
            (utf8 "5:ab")
            (utf8 "16777216:")
            (utf8 "l")
            (utf8 "li1e")
            (utf8 "d")
            (utf8 "d1:a")
            (utf8 "d1:ai1e")))))

(define-suite "bencode malformed input"
  (define-test "rejects invalid wire syntax with structured errors"
    (assert-equal 'unexpected-byte (parse-err (utf8 "x")))
    (assert-equal 'unexpected-byte (parse-err (utf8 "-1:a")))
    (assert-equal 'bad-number (parse-err (utf8 "ie")))
    (assert-equal 'bad-number (parse-err (utf8 "i-e")))
    (assert-equal 'bad-number (parse-err (utf8 "i-0e")))
    (assert-equal 'bad-number (parse-err (utf8 "i-01e")))
    (assert-equal 'bad-number (parse-err (utf8 "i00e")))
    (assert-equal 'bad-number (parse-err (utf8 "i01e")))
    (assert-equal 'bad-number (parse-err (utf8 "i+42e")))
    (assert-equal 'bad-number (parse-err (utf8 "i1a2e")))
    (assert-equal 'bad-number (parse-err (utf8 "i9223372036854775808e")))
    (assert-equal 'bad-number (parse-err (utf8 "i-9223372036854775809e")))
    (assert-equal 'number-too-long (parse-err (utf8 "i123456789012345678901")))
    (assert-equal 'number-too-long (parse-err (utf8 "i123456789012345678901e")))
    (assert-equal 'bad-number (parse-err (utf8 "00:")))
    (assert-equal 'bad-number (parse-err (utf8 "03:abc")))
    (assert-equal 'string-too-long (parse-err (utf8 "16777217:")))
    (assert-equal 'string-too-long (parse-err (utf8 "6:abcdef") #:max-length 5))
    (assert-equal 'odd-dict (parse-err (utf8 "d1:ae")))
    (assert-equal 'non-bytes-key (parse-err (utf8 "di1e1:ae"))))

  (define-test "enforces nesting depth limit"
    (let* ((depth bencode-max-depth)
           (ok (utf8 (string-append (make-string depth #\l) "i0e" (make-string depth #\e))))
           (too-deep (utf8 (string-append (make-string (+ depth 1) #\l) "i0e" (make-string (+ depth 1) #\e)))))
      (let-values (((val next) (bencode-parse ok)))
        (assert-true (list? val))
        (assert-equal (bytevector-length ok) next))
      (assert-equal 'nesting-too-deep (parse-err too-deep))))

  (define-test "encode rejects unsupported values and out-of-range integers"
    (assert-equal 'invalid-value
      (guard (e ((bencode-error? e) (bencode-error-kind e)))
        (bencode-encode 9223372036854775808)))
    (assert-equal 'invalid-value
      (guard (e ((bencode-error? e) (bencode-error-kind e)))
        (bencode-encode "not-bytes")))
    (assert-equal 'invalid-value
      (guard (e ((bencode-error? e) (bencode-error-kind e)))
        (bencode-encode '(1 . 2))))
    (assert-equal 'non-bytes-key
      (guard (e ((bencode-error? e) (bencode-error-kind e)))
        (bencode-encode (dict "a" 1))))))

(define-suite "bencode helpers"
  (define-test "bencode-ref and bencode->string"
    (let ((d (bencode-dict "op" (bencode-string "eval")
                           "raw" #u8(255 254))))
      (assert-equal (utf8 "eval") (bencode-ref d "op"))
      (assert-equal (utf8 "eval") (bencode-ref d (utf8 "op")))
      (assert-false (bencode-ref d "missing"))
      (assert-equal 'none (bencode-ref d "missing" 'none))
      (assert-false (bencode-ref 42 "op"))
      (assert-equal "eval" (bencode->string (bencode-ref d "op")))
      (assert-false (bencode->string (bencode-ref d "raw")))
      (assert-false (bencode->string 42))))

  (define-test "bencode->integer matches Rust B::as_int including trimmed decimal strings"
    (assert-equal 42 (bencode->integer 42))
    (assert-equal -9223372036854775808 (bencode->integer -9223372036854775808))
    (assert-equal 9223372036854775807 (bencode->integer (utf8 " 9223372036854775807\n")))
    (assert-equal -9223372036854775808 (bencode->integer (utf8 "\t-9223372036854775808 ")))
    (assert-equal 42 (bencode->integer (utf8 "+42")))
    (assert-equal 7 (bencode->integer (utf8 "007")))
    (assert-equal 0 (bencode->integer (utf8 "-0")))
    (assert-false (bencode->integer (utf8 "")))
    (assert-false (bencode->integer (utf8 " - ")))
    (assert-false (bencode->integer (utf8 "1_0")))
    (assert-false (bencode->integer (utf8 "9223372036854775808")))
    (assert-false (bencode->integer (utf8 "-9223372036854775809")))
    (assert-false (bencode->integer #u8(255)))
    (assert-false (bencode->integer 9223372036854775808))
    (assert-false (bencode->integer '()))))
