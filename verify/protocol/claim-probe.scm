;;; Run as a private staged client beside techne/protocol.scm. Include the
;;; actual library so we can instantiate its unexported %claim transformer.
(import (techne))
(include "techne/protocol.scm")

;; Stub the two procedure calls outside the step. Observe entry, not only
;; normal return: an exception in the action must leave the slot spent.
(define cell #f)
(define events '())
(define fail? #f)
(define (action value . args)
  (set! events (cons (list 'enter (and (unbox cell) #t) value args) events))
  (if fail? (error "handler failed") 99))
(define (resume dst result)
  (set! events (cons (list 'next dst result) events))
  result)

(define (replay proc args live? raises?)
  (let ((expected (lambda () #f)))
    (set! cell (box (and live? expected)))
    (set! events '())
    (set! fail? raises?)
    (let ((out (guard (e ((error-object? e) (error-object-message e)))
                 (proc cell expected 'source 7 #:event args))))
      (list out (and (unbox cell) #t) (reverse events)))))

(define (inspect code tree . callees)
  (define ops `((pair? . ,pair?) (null? . ,null?) (car . ,car) (cdr . ,cdr)
                (box-cas! . ,box-cas!) (error . ,error) (%match-error . ,%match-error)
                (action . ,action) (resume . ,resume)))
  (define (check x)
    (when (pair? x)
      (when (eq? (car x) 'call)
        (let* ((name (caddr x)) (op (assq name ops)))
          (unless (and op (eq? (list-ref callees (cadr x)) (cdr op))
                       (or (cadddr x) (memq name '(action resume))))
            (error "Unsupported claim binding" name))))
      (for-each check x)))
  (check tree)
  (cons code tree))

(define (capture n)
  (let ((form `(%closed-code inspect (slot expected state value key args)
                  (%claim ,(make-list n 'arg) () args slot expected state resume target action value key))))
    (eval-source (call-with-output-string (lambda (p) (write form p))) (current-module) "selected-edge.scm")))

(for-each
  (lambda (arg)
    (let* ((n (string->number arg)) (capture (capture n)) (proc (car capture)) (xs (iota n)))
      (write (list n (cdr capture) (replay proc xs #t #f) (replay proc xs #f #f)
                   (replay proc xs #t #t) (replay proc (cons 42 xs) #t #f)))
      (newline)))
  (cdr (command-line)))
