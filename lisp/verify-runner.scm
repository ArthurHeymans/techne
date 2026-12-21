;;; Run proof collection with the ordinary `techne run` package resolver,
;;; including the VM's locked-library restrictions, not a second lock loader.
(import (techne) (techne path) (techne workspace))

(define usage
  "usage: techne verify [--cache DIR] [--package DIR] [--locked [--store DIR]] [--] FILE...
Load trusted Scheme files in one package and prove their integer contracts
with Lean 4.34.1. Use --cache only with a private, trusted directory.
--package, --locked and --store have the same meaning as in techne run.")

(define (bad-option message)
  (display (string-append "techne verify: " message "\n" usage "\n") (current-error-port))
  (exit 2))

(define-record-type options
  (make-options package locked store cache files)
  options?
  (package package-dir) (locked locked?) (store store-dir) (cache cache-dir) (files sources))

(define (parse args)
  (let loop ((args args) (opts '()) (files '()))
    (define (option key) (cond ((assoc key opts) => cdr) (else #f)))
    (define (add key value rest)
      (when (option key) (bad-option (string-append "Repeated option " key)))
      (loop rest (cons (cons key value) opts) files))
    (cond
      ((null? args)
       (when (null? files) (bad-option "Expected a file"))
       (when (and (option "--store") (not (option "--locked"))) (bad-option "--store requires --locked"))
       (make-options (option "--package") (option "--locked") (option "--store") (option "--cache") (reverse files)))
      ((member (car args) '("--help" "-h")) (display usage) (newline) (exit 0))
      ((equal? (car args) "--") (loop '() opts (append (reverse (cdr args)) files)))
      ((equal? (car args) "--locked") (add "--locked" #t (cdr args)))
      ((find (lambda (key) (or (string=? key (car args)) (string-prefix? (string-append key "=") (car args))))
             '("--cache" "--store" "--package"))
       => (lambda (key)
            (let* ((separate? (string=? key (car args)))
                   (dir (if separate? (and (pair? (cdr args)) (cadr args))
                            (substring (car args) (+ 1 (string-length key)) (string-length (car args))))))
              (when (or (not dir) (string=? dir "") (and separate? (string-prefix? "-" dir)))
                (bad-option (string-append key " expects a directory")))
              (add key dir (if separate? (cddr args) (cdr args))))))
      ((string-prefix? "-" (car args)) (bad-option (string-append "Unknown option " (car args))))
      (else (loop (cdr args) opts (cons (car args) files))))))

(define (main exe opts)
  (let* ((files (map file-truename (sources opts)))
         (roots (map (lambda (f) (find-upward (path-directory f) "techne-package.scm")) files))
         (root (or (package-dir opts) (car roots))))
    (when (and (not (package-dir opts)) (not (every (lambda (r) (equal? root r)) roots)))
      (bad-option "Files must share a package or specify --package"))
    (when (and (locked? opts) (not root)) (bad-option "--locked requires a package"))
    (let ((args (append '("run")
                        (if root (list "--package" root) '())
                        (if (locked? opts) '("--locked") '())
                        (if (store-dir opts) (list "--store" (store-dir opts)) '())
                        (list (path-join (%lisp-directory) "techne/verify/worker.scm") (or (cache-dir opts) ""))
                        files)))
      (exit (or (call-with-process exe args process-wait #:stdin 'inherit #:stdout 'inherit #:stderr 'inherit) 1)))))

(main (cadr (command-line)) (parse (cddr (command-line))))
