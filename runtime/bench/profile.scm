;;; techne run --profile runtime/bench/profile.scm FILE.scm ...
;;; Profile loading trusted modules, including their top-level work, once
;;; each. Paths are relative to the working directory. Counts include the
;;; harness and compilation warmup. No input file is rewritten.
(define files (cdr (command-line)))
(when (null? files) (error "profile.scm needs one or more Scheme files"))
(for-each (lambda (path) (eval (list 'require (file-truename path)))) files)
(define snapshot (profile-snapshot))
(define (counts key) (cdr (assq key snapshot)))
(define (emit . xs) (for-each display xs) (newline))
(define (report-pauses key)
  (let* ((bins (counts key)) (n (apply + bins)))
    (emit key " pauses: " n)
    (when (> n 0)
      (for-each
       (lambda (p)
         (let loop ((left (* p n)) (bins bins) (bounds (counts 'pause-us-below)))
           (cond ((null? bounds) (emit "  p" p " in overflow bucket"))
                 ((<= left (* 100 (car bins))) (emit "  p" p " < " (car bounds) " us"))
                 (else (loop (- left (* 100 (car bins))) (cdr bins) (cdr bounds))))))
       '(50 95 99)))))
(for-each report-pauses '(regular full))
(for-each (lambda (key) (emit key ": " (car (counts key))))
          '(native-returns slow-steps entry-misses compiler-results compiler-us))
