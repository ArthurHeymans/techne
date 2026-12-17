;;; Physical outputs. Keep the kernel handles in the host; a plan uses
;;; indices into a single probe, never persistent connector or CRTC ids.
(define-library (techne monitors)
  (export monitor-plan)
  (import (techne))
  (begin
    (define (monitor-plan names routes preferred order)
      "Choose a mode and a distinct scanout controller per output.
NAMES lists connected outputs. ROUTES lists each output's possible
controllers and PREFERRED flags its preferred modes. ORDER names the
outputs to use, left to right, or is empty for all in probe order.
Return a list of (output-index controller-index mode-index) triples."
      (let ((outputs (if (null? order) (iota (length names))
                         (map (lambda (name)
                                (or (list-index (lambda (n) (string=? n name)) names)
                                    (error "Output is not connected" name))) order))))
        (when (null? outputs) (error "No connected outputs"))
        (when (> (length outputs) 8) (error "At most eight outputs supported"))
        (unless (= (length outputs) (length (delete-duplicates outputs)))
          (error "Duplicate output in layout" order))
        ;; A later connector may have just one route. Backtrack instead of
        ;; leaving it dark because an earlier connector took that route.
        (or (let assign ((left outputs) (used '()))
              (if (null? left) '()
                  (let* ((i (car left))
                         (mode (or (list-index (lambda (x) x) (list-ref preferred i)) 0)))
                    (any (lambda (controller)
                           (and (not (memv controller used))
                                (let ((rest (assign (cdr left) (cons controller used))))
                                  (and rest (cons (list i controller mode) rest)))))
                         (list-ref routes i)))))
            (error "No independent display controllers for these outputs" names))))))
