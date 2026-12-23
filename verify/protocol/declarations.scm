;;; Project literal protocols to control flow only. Neither paths nor handler
;;; implementations are copied into Lean. No Scheme identifier is Lean source.
(import (techne) (srfi 1))
(provide declarations rows edges machine event-id traces)

(define (declarations path)
  (define (walk f)
    (cond ((not (pair? f)) '())
          ((eq? (car f) 'define-protocol) (list f))
          ((memq (car f) '(define-library begin)) (append-map walk (cdr f)))
          (else '())))
  (call-with-input-file path
    (lambda (p)
      (let loop ((out '()))
        (let ((f (read p)))
          (if (eof-object? f) out (loop (append out (walk f)))))))))

(define (rows d) (cdddr d))
(define (edges d) (append-map cdr (rows d)))
(define (index x xs)
  (number->string (or (list-index (lambda (y) (eq? x y)) xs) (error "Unknown protocol label" x))))
(define (event-id d key) (index key (delete-duplicates (map car (edges d)))))

(define (machine d)
  (define active (map car (rows d)))
  (define final (caddr d))
  (define (state s) (index s (append active final)))
  (define (seq xs) (string-append "[" (string-join xs ", ") "]"))
  (define (row r)
    (map (lambda (edge)
           (match edge
             [(list (? keyword? key) args dst action)
              (unless (and (list? args) (every symbol? args) (symbol? action) (not (eq? key #:suspend)))
                (error "Unsupported edge" edge))
              (string-append "⟨" (state (car r)) ", " (event-id d key) ", "
                             (number->string (length args)) ", " (state dst) "⟩")]
             [_ (error "Malformed protocol edge" edge)]))
         (cdr r)))
  (unless (and (pair? active) (pair? final) (every symbol? (append active final))) (error "Invalid states" d))
  (string-append "⟨" (seq (map state active)) ", " (seq (map state final)) ", " (seq (append-map row (rows d))) "⟩"))

(define (path d from targets seen)
  (cond ((memq from targets) '())
        ((memq from seen) #f)
        ((assq from (rows d))
         => (lambda (row)
              (any (lambda (e)
                     (let ((tail (path d (caddr e) targets (cons from seen))))
                       (and tail (cons e tail))))
                   (cdr row))))
        (else #f)))

(define (traces d)
  (append-map
    (lambda (row)
      (let ((prefix (path d (caar (rows d)) (list (car row)) '())))
        (map (lambda (e) (append prefix (list e) (path d (caddr e) (caddr d) '()))) (cdr row))))
    (rows d)))
