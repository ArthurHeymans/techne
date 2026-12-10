;;; Sequence protocol and iteration implementation.

;; ----- Core protocol -----

(define-record-type %sequence-end-type
  (%make-sequence-end)
  sequence-end?)

(define sequence-end
  (%make-sequence-end)
  "Sentinel value returned by a cursor when its sequence is exhausted.")

(define-record-type cursor
  (%make-cursor next! close!)
  cursor?
  (next! cursor-next!)
  (close! cursor-close!))

(define (make-cursor next! [close! #f])
  "Return a sequence cursor driven by NEXT! with optional cleanup CLOSE!.
NEXT! is a thunk returning the next element (or multiple values) or
`sequence-end`. CLOSE!, if given, is a thunk called at most once when
iteration ends or exits early."
  (unless (procedure? next!)
    (error "make-cursor: expected a procedure for next!" next!))
  (when (and close! (not (procedure? close!)))
    (error "make-cursor: expected a procedure or #f for close!" close!))
  (let ((closed? #f))
    (%make-cursor
      next!
      (lambda ()
        (unless closed?
          (set! closed? #t)
          (when close! (close!)))))))

(define sequence-start
  (make-generic 'sequence-start)
  "Return a sequence cursor for the sequence object in ARGS.")

(define-method (sequence-start (c cursor))
  c)

(define-method (sequence-start (xs list))
  (in-list xs))

(define-method (sequence-start (v vector))
  (in-vector v))

(define-method (sequence-start (bv bytevector))
  (in-bytevector bv))

(define-method (sequence-start (s string))
  (in-string s))

(define-method (sequence-start (h hash-table))
  (in-hash h))

;; `document?` is only bound in editor worlds; globals are late-bound so
;; this library loads in plain VM worlds too. Guard only the lookup.
(define (%editor-document? obj)
  (let ((pred (guard (e ((error-object? e) #f)) document?)))
    (and (procedure? pred) (pred obj))))

;; ----- Sequence constructors -----

(define (in-range a [b #f] [step 1])
  "Return a cursor over numbers from A to B stepping by STEP.
With one argument A, iterates 0, 1, ..., A - 1. With A and B, iterates
from A toward B (exclusive) by STEP (default 1)."
  (let* ((start (if b a 0))
         (stop (if b b a)))
    (unless (and (real? start) (real? stop) (real? step)
                 (not (nan? start)) (not (nan? stop)) (not (nan? step)))
      (error "in-range: expected non-NaN real bounds and step" start stop step))
    (when (zero? step)
      (error "in-range: step must not be zero"))
    (let ((cur start)
          (asc? (> step 0)))
      (make-cursor
        (lambda ()
          (if (if asc? (< cur stop) (> cur stop))
              (let ((v cur)
                    (next (+ cur step)))
                (when (= next cur)
                  (error "in-range: step does not advance" cur step))
                (set! cur next)
                v)
              sequence-end))))))

(define (in-list xs)
  "Return a cursor over the elements of proper list XS."
  (let ((cur xs))
    (make-cursor
      (lambda ()
        (cond ((pair? cur)
               (let ((v (car cur)))
                 (set! cur (cdr cur))
                 v))
              ((null? cur) sequence-end)
              (else (error "in-list: improper list" xs)))))))

(define (in-vector v [start 0] [end #f])
  "Return a cursor over elements of vector V from START to END."
  (unless (vector? v)
    (error "in-vector: expected a vector" v))
  (let* ((len (vector-length v))
         (stop (or end len)))
    (unless (and (exact-integer? start) (exact-integer? stop) (<= 0 start stop len))
      (error "in-vector: invalid slice bounds" start stop len))
    (let ((i start))
      (make-cursor
        (lambda ()
          (if (< i stop)
              (let ((elem (vector-ref v i)))
                (set! i (+ i 1))
                elem)
              sequence-end))))))

(define (in-bytevector bv [start 0] [end #f])
  "Return a cursor over bytes of bytevector BV from START to END."
  (unless (bytevector? bv)
    (error "in-bytevector: expected a bytevector" bv))
  (let* ((len (bytevector-length bv))
         (stop (or end len)))
    (unless (and (exact-integer? start) (exact-integer? stop) (<= 0 start stop len))
      (error "in-bytevector: invalid slice bounds" start stop len))
    (let ((i start))
      (make-cursor
        (lambda ()
          (if (< i stop)
              (let ((b (bytevector-u8-ref bv i)))
                (set! i (+ i 1))
                b)
              sequence-end))))))

(define (in-string s [start #f] [end #f])
  "Return a cursor over characters of string S from START to END.
START and END may be string cursors or character indexes; stepping is
constant time on Unicode text."
  (unless (string? s)
    (error "in-string: expected a string" s))
  (let ((cur (if start (string-index->cursor s start) (string-cursor-start s)))
        (stop (if end (string-index->cursor s end) (string-cursor-end s))))
    (make-cursor
      (lambda ()
        (if (string-cursor<? cur stop)
            (let ((ch (string-ref/cursor s cur)))
              (set! cur (string-cursor-next s cur))
              ch)
            sequence-end)))))

(define (%make-hash-cursor who h emit)
  (unless (hash-table? h)
    (error (string-append who ": expected a hash table") h))
  (let ((slots (%hash-table-slots h)))
    (if (vector? slots)
        (let ((version (%hash-table-version h))
              (cap (quotient (vector-length slots) 2))
              (i 0))
          (make-cursor
            (lambda ()
              (unless (eqv? version (%hash-table-version h))
                (error (string-append who ": hash table changed during iteration")))
              (let loop ()
                (if (>= i cap)
                    sequence-end
                    (let* ((idx (* 2 i))
                           (k (vector-ref slots idx)))
                      (set! i (+ i 1))
                      (if (= (%hash-key-state k) 2)
                          (emit k (vector-ref slots (+ idx 1)))
                          (loop))))))))
        ;; Weak hash tables store ephemerons rather than a slot vector.
        (let ((entries (hash-table->alist h)))
          (make-cursor
            (lambda ()
              (if (null? entries)
                  sequence-end
                  (let ((entry (car entries)))
                    (set! entries (cdr entries))
                    (emit (car entry) (cdr entry))))))))))

(define (in-hash h)
  "Return a cursor yielding key and value for each entry in H.
Each step returns two values: the entry's key and value."
  (%make-hash-cursor "in-hash" h (lambda (k v) (values k v))))

(define (in-hash-keys h)
  "Return a cursor over the keys of hash table H."
  (%make-hash-cursor "in-hash-keys" h (lambda (k v) k)))

(define (in-hash-values h)
  "Return a cursor over the values of hash table H."
  (%make-hash-cursor "in-hash-values" h (lambda (k v) v)))

(define (in-hash-pairs h)
  "Return a cursor over (key . value) pairs of hash table H."
  (%make-hash-cursor "in-hash-pairs" h (lambda (k v) (cons k v))))

;; ----- Line sequences -----

(define (%string-lines-cursor s)
  (let* ((end (string-cursor-end s))
         (cur (let ((c (string-cursor-start s)))
                (and (string-cursor<? c end) c))))
    (make-cursor
      (lambda ()
        (if (not cur)
            sequence-end
            (let ((start cur))
              (let scan ((p cur))
                (cond
                  ((string-cursor=? p end)
                   (set! cur #f)
                   (substring/cursors s start end))
                  ((char=? (string-ref/cursor s p) #\newline)
                   (let* ((next (string-cursor-next s p))
                          (line-end (if (and (string-cursor>? p start)
                                             (char=? (string-ref/cursor s (string-cursor-prev s p)) #\return))
                                        (string-cursor-prev s p)
                                        p)))
                     (set! cur (and (string-cursor<? next end) next))
                     (substring/cursors s start line-end)))
                  (else (scan (string-cursor-next s p)))))))))))

(define (%port-lines-cursor port close?)
  (make-cursor
    (lambda ()
      (let ((line (read-line port)))
        (if (eof-object? line) sequence-end line)))
    (and close? (lambda () (close-input-port port)))))

;; Walk a document rope in fixed-size chunks via `document-lines-from`.
;; Fetching (+ chunk-size 1) lines gives the exact byte offset of the next
;; chunk's first line regardless of CRLF or multi-byte UTF-8, while holding
;; at most (+ chunk-size 1) lines in memory. `next-pos` is #f once exhausted.
(define (%document-lines-cursor who doc from chunk-size emit)
  (unless (and (exact-integer? from) (>= from 0))
    (error (string-append who ": expected a non-negative byte offset") from))
  (unless (and (exact-integer? chunk-size) (> chunk-size 0))
    (error (string-append who ": expected a positive chunk size") chunk-size))
  (let ((rev (document-revision doc))
        (buf '())
        (next-pos from))
    (define (refill!)
      (when next-pos
        (let ((got (document-lines-from doc next-pos (+ chunk-size 1))))
          (if (null? got)
              (set! next-pos #f)
              (let loop ((rest got) (n 0) (acc '()))
                (cond
                  ((null? rest)
                   (set! next-pos #f)
                   (set! buf (reverse acc)))
                  ((= n chunk-size)
                   (set! next-pos (car (car rest)))
                   (set! buf (reverse acc)))
                  (else
                   (loop (cdr rest) (+ n 1) (cons (car rest) acc)))))))))
    (make-cursor
      (lambda ()
        (unless (eqv? rev (document-revision doc))
          (error (string-append who ": document changed during iteration")))
        (when (and (null? buf) next-pos)
          (refill!))
        (if (null? buf)
            sequence-end
            (let ((entry (car buf)))
              (set! buf (cdr buf))
              (emit entry))))
      (lambda ()
        (set! buf '())
        (set! next-pos #f)))))

(define (in-lines source #:from [from 0] #:chunk-size [chunk-size 64] #:close? [close? #f])
  "Return a cursor over the line strings of SOURCE.
SOURCE may be a string, an input port, or an editor document. For
documents, iteration starts from byte offset FROM (as `document-lines-from`
does) and reads CHUNK-SIZE lines at a time. With CLOSE? #t, `cursor-close!`
closes an input port (loop forms call it automatically; direct callers of
`cursor-next!` must call `cursor-close!` themselves)."
  (cond ((string? source) (%string-lines-cursor source))
        ((input-port? source) (%port-lines-cursor source close?))
        ((%editor-document? source)
         (%document-lines-cursor "in-lines" source from chunk-size cadr))
        (else (error "in-lines: expected string, input port, or document" source))))

(define (in-document-lines doc #:from [from 0] #:chunk-size [chunk-size 64])
  "Return a cursor over lines of editor document DOC from FROM.
Starts from byte offset FROM (as `document-lines-from` does), reads at
most CHUNK-SIZE lines at a time, and yields three values per line: start
byte offset, line text without line break, and 1-based line number."
  (unless (%editor-document? doc)
    (error "in-document-lines: expected an editor document" doc))
  (%document-lines-cursor
    "in-document-lines" doc from chunk-size
    (lambda (entry) (values (car entry) (cadr entry) (caddr entry)))))

;; ----- Regexp match sequences -----

(define (%string-matches-cursor re s start end)
  (let* ((compiled (regexp re))
         (start-cur (if start (string-index->cursor s start) (string-cursor-start s)))
         (end-cur (if end (string-index->cursor s end) (string-cursor-end s)))
         (pos (and (string-cursor<=? start-cur end-cur) start-cur)))
    (make-cursor
      (lambda ()
        (if (not pos)
            sequence-end
            (let ((m (regexp-search-from compiled s start-cur end-cur pos)))
              (if (not m)
                  (begin (set! pos #f) sequence-end)
                  (let ((a (regexp-match-submatch-start-cursor m 0))
                        (b (regexp-match-submatch-end-cursor m 0)))
                    (set! pos
                      (cond
                        ((string-cursor<? a b) (and (string-cursor<? b end-cur) b))
                        ((string-cursor<? b end-cur) (string-cursor-next s b))
                        (else #f)))
                    m))))))))

(define (%document-matches-cursor re doc start end)
  (let ((compiled (regexp re))
        (len (document-length doc))
        (rev (document-revision doc))
        (from (or start 0)))
    (unless (and (exact-integer? from) (>= from 0))
      (error "in-matches: expected a non-negative start byte offset" start))
    (when (and end (not (and (exact-integer? end) (>= end 0))))
      (error "in-matches: expected a non-negative end byte offset" end))
    (let ((limit (if end (min end len) len)))
      (if end
          ;; Bounded search: slice from one grapheme before `from` (when
          ;; `from > 0`) to `limit` so `bos` and word boundaries behave the
          ;; same as unbounded `search-text-regexp` without scanning past
          ;; `limit`, and step empty matches by grapheme just like it.
          (let* ((base (if (and (> from 0) (<= from limit)) (prev-grapheme doc from) from))
                 (sub (if (<= from limit) (document-substring doc base limit) ""))
                 (start-cur (string-cursor-start sub))
                 (end-cur (string-cursor-end sub))
                 (from-cur (if (and (<= from limit) (< base from))
                               (string-cursor-forward sub start-cur
                                 (string-length (document-substring doc base from)))
                               start-cur))
                 (pos (and (<= from limit) from-cur))
                 (last-cur from-cur)
                 (last-byte from))
            (make-cursor
              (lambda ()
                (unless (eqv? rev (document-revision doc))
                  (error "in-matches: document changed during iteration"))
                (if (not pos)
                    sequence-end
                    (let ((m (regexp-search-from compiled sub start-cur end-cur pos)))
                      (if (not m)
                          (begin (set! pos #f) sequence-end)
                          (let* ((a (regexp-match-submatch-start-cursor m 0))
                                 (b (regexp-match-submatch-end-cursor m 0))
                                 (a-byte (+ last-byte (bytevector-length (string->utf8 (substring/cursors sub last-cur a)))))
                                 (b-byte (+ a-byte (bytevector-length (string->utf8 (substring/cursors sub a b))))))
                            (set! last-cur b)
                            (set! last-byte b-byte)
                            (set! pos
                              (cond
                                ((string-cursor<? a b) (and (string-cursor<? b end-cur) b))
                                ((< b-byte limit)
                                 (let ((next-byte (next-grapheme doc b-byte)))
                                   (and (> next-byte b-byte) (<= next-byte limit)
                                        (string-cursor-forward sub b
                                          (string-length (document-substring doc b-byte next-byte))))))
                                (else #f)))
                            (list a-byte b-byte))))))))
          ;; Unbounded search: stream directly over the rope without copying.
          (let ((pos (and (<= from len) from)))
            (make-cursor
              (lambda ()
                (unless (eqv? rev (document-revision doc))
                  (error "in-matches: document changed during iteration"))
                (if (not pos)
                    sequence-end
                    (let ((m (search-text-regexp doc pos compiled #t)))
                      (if (not m)
                          (begin (set! pos #f) sequence-end)
                          (let ((a (car m)) (b (cadr m)))
                            (set! pos
                              (cond
                                ((< a b) (and (< b len) b))
                                ((< b len)
                                 (let ((next (next-grapheme doc b)))
                                   (and (> next b) (<= next len) next)))
                                (else #f)))
                            m)))))))))))

(define (in-matches re source #:start [start #f] #:end [end #f])
  "Return a cursor over matches of regular expression RE in SOURCE.
On a string, yields SRFI 115 `regexp-match` objects between START and END
(cursors or indexes). On an editor document, yields (start end) byte spans
between START and END."
  (cond ((string? source) (%string-matches-cursor re source start end))
        ((%editor-document? source) (%document-matches-cursor re source start end))
        (else (error "in-matches: expected string or document" source))))

;; ----- Loop runtime helpers -----

(define (%close-cursors! cursors propagate-error?)
  (let ((first-err #f)
        (has-err? #f))
    (let loop ((rest cursors))
      (when (pair? rest)
        (dynamic-wind
          (lambda () (void))
          (lambda ()
            (guard (e (#t (unless has-err?
                            (set! first-err e)
                            (set! has-err? #t))))
              ((cursor-close! (car rest)))))
          (lambda ()
            (loop (cdr rest))))))
    (when (and propagate-error? has-err?)
      (raise first-err))))

;; ----- Iteration macros -----
;;
;; `for/fold` is the single core:
;; 1. `%for-parse` collects sequence clauses first, then `%for-parse-guards`
;;    parses trailing `#:when`, `#:unless`, and `#:break` clauses (rejecting
;;    sequence clauses after a filter to stay consistent with Racket's `for`).
;; 2. `%with-cursors` opens each cursor inside one `dynamic-wind`, closing
;;    every opened cursor on exit while preserving any body error.
;; 3. `%for-step` steps cursors left-to-right using internal accumulator
;;    bindings so user loop variables cannot shadow accumulator exit values.
;; `for` and `for/list` are thin wrappers over `for/fold`.

(define-syntax %for-step
  (syntax-rules ()
    ((_ loop (acc-val ...) () body-expr)
     body-expr)
    ((_ loop (acc-val ...) ((#:when test) rest ...) body-expr)
     (if test
         (%for-step loop (acc-val ...) (rest ...) body-expr)
         (loop acc-val ...)))
    ((_ loop (acc-val ...) ((#:unless test) rest ...) body-expr)
     (if test
         (loop acc-val ...)
         (%for-step loop (acc-val ...) (rest ...) body-expr)))
    ((_ loop (acc-val ...) ((#:break test) rest ...) body-expr)
     (if test
         (values acc-val ...)
         (%for-step loop (acc-val ...) (rest ...) body-expr)))
    ((_ loop (acc-val ...) (((v1 v2 ...) c) rest ...) body-expr)
     (call-with-values (cursor-next! c)
       (lambda (%first . %rest)
         (if (and (null? %rest) (sequence-end? %first))
             (values acc-val ...)
             (apply (lambda (v1 v2 ...)
                      (%for-step loop (acc-val ...) (rest ...) body-expr))
                    (cons %first %rest))))))
    ((_ loop (acc-val ...) ((v c) rest ...) body-expr)
     (call-with-values (cursor-next! c)
       (lambda (v)
         (if (sequence-end? v)
             (values acc-val ...)
             (%for-step loop (acc-val ...) (rest ...) body-expr)))))))

(define-syntax %for-parse-guards
  (syntax-rules ()
    ((_ () (opens ...) (steps ...) acc-specs body)
     (%for-bind-accs acc-specs () (opens ...) (steps ...) body))
    ((_ (#:when test rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse-guards (rest ...) (opens ...) (steps ... (#:when test)) acc-specs body))
    ((_ (#:unless test rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse-guards (rest ...) (opens ...) (steps ... (#:unless test)) acc-specs body))
    ((_ (#:break test rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse-guards (rest ...) (opens ...) (steps ... (#:break test)) acc-specs body))))

(define-syntax %for-parse
  (syntax-rules ()
    ((_ () (opens ...) (steps ...) acc-specs body)
     (%for-bind-accs acc-specs () (opens ...) (steps ...) body))
    ((_ (#:when test rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse-guards (#:when test rest ...) (opens ...) (steps ...) acc-specs body))
    ((_ (#:unless test rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse-guards (#:unless test rest ...) (opens ...) (steps ...) acc-specs body))
    ((_ (#:break test rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse-guards (#:break test rest ...) (opens ...) (steps ...) acc-specs body))
    ((_ (((v1 v2 ...) seq) rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse (rest ...) (opens ... (c seq)) (steps ... ((v1 v2 ...) c)) acc-specs body))
    ((_ ((v seq) rest ...) (opens ...) (steps ...) acc-specs body)
     (%for-parse (rest ...) (opens ... (c seq)) (steps ... (v c)) acc-specs body))))

;; Give each accumulator a fresh internal name `a` distinct from user `acc`.
(define-syntax %for-bind-accs
  (syntax-rules ()
    ((_ () (bound ...) (opens ...) (steps ...) (body ...))
     (%for/fold-run (bound ...) (opens ...) (steps ...) body ...))
    ((_ ((acc init) rest ...) (bound ...) opens steps body)
     (%for-bind-accs (rest ...) (bound ... (a acc init)) opens steps body))))

(define-syntax %with-cursors
  (syntax-rules ()
    ((_ () opened body ...)
     (let () body ...))
    ((_ ((c seq) rest ...) opened body ...)
     (let ((c (sequence-start seq)))
       (unless (cursor? c)
         (error "sequence-start: expected a cursor" c))
       (set! opened (cons c opened))
       (%with-cursors (rest ...) opened body ...)))))

(define-syntax %for/fold-run
  (syntax-rules ()
    ;; Zero sequence clauses: run once (matching Racket's `for`).
    ((_ ((a acc init) ...) () (steps ...) body ...)
     (let ((a init) ...)
       (let ((acc a) ...)
         (%for-step (lambda (a ...) (values a ...)) (a ...) (steps ...)
           (call-with-values (lambda () body ...)
             (lambda (a ...) (values a ...)))))))
    ;; One or more sequence clauses: loop until any cursor reaches `sequence-end`.
    ((_ ((a acc init) ...) (opens ...) (steps ...) body ...)
     (let ((opened '())
           (normal-exit? #f))
       (dynamic-wind
         (lambda () (void))
         (lambda ()
           (call-with-values
             (lambda ()
               (%with-cursors (opens ...) opened
                 (let loop ((a init) ...)
                   (let ((acc a) ...)
                     (%for-step loop (a ...) (steps ...)
                       (call-with-values (lambda () body ...) loop))))))
             (lambda vals
               (set! normal-exit? #t)
               (apply values vals))))
         (lambda ()
           (%close-cursors! opened normal-exit?)))))))

(define-syntax for/fold
  (syntax-rules ()
    "Fold BODY over sequence CLAUSES with accumulators ((ACC INIT) ...).
Returns the final accumulator values. Each clause is (VAR SEQ) or
((VAR1 VAR2 ...) SEQ), optionally followed by #:when TEST, #:unless TEST,
or #:break TEST. All opened cursors are closed on exit."
    ((_ ((acc init) ...) (clause ...) body ...)
     (%for-parse (clause ...) () () ((acc init) ...) (body ...)))))

(define-syntax for
  (syntax-rules ()
    "Iterate BODY over sequence CLAUSES for side effects and return void.
Each clause is (VAR SEQ) or ((VAR1 VAR2 ...) SEQ), optionally followed by
#:when TEST, #:unless TEST, or #:break TEST. All opened cursors are closed
on normal exit, break, error, or escape."
    ((_ (clause ...) body ...)
     (for/fold ((%u (void))) (clause ...)
       (begin body ... (void))))))

(define-syntax for/list
  (syntax-rules ()
    "Collect the values of BODY over sequence CLAUSES into a list.
Each clause is (VAR SEQ) or ((VAR1 VAR2 ...) SEQ), optionally followed by
#:when TEST, #:unless TEST, or #:break TEST. All opened cursors are closed
on exit."
    ((_ (clause ...) body ...)
     (reverse (for/fold ((%acc '())) (clause ...)
                (cons (let () body ...) %acc))))))
