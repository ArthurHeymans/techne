;;; Run from the repository root, directly or through profile.scm. Use the
;;; editor's parser and verify the byte ranges it returns on the real manual.
(require "../../lisp/org/syntax.scm")
(define text (file->string "doc/manual.org"))
(define outline (org-parse-outline text))
(define headings (org-outline-headings outline))
(when (zero? (vector-length headings)) (error "manual has no headings"))
(define elements 0)
(vector-for-each
 (lambda (h)
   (let* ((start (org-heading-body-start h))
          (end (org-heading-section-end outline h)))
     (let loop ((at start) (xs (org-parse-section text start end)))
       (cond ((null? xs) (unless (= at end) (error "incomplete section" at end)))
             (else
              (let ((next (org-element-end (car xs))))
                (unless (and (= at (org-element-start (car xs))) (< at next))
                  (error "invalid element range" at next))
                (set! elements (+ elements 1))
                (loop next (cdr xs))))))))
 headings)
(write (list 'manual (vector-length headings) elements))
(newline)
