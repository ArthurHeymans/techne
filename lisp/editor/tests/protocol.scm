;;; Exercise the same transitions as a fixed path and as UI callbacks.
(import (techne test) (techne protocol))
(test-file #:environment 'editor)
(require "../api.scm")
(require "../main.scm")

(define-command (stage-word s word) "Replace the first word with WORD."
  #:arguments '((word string)) #:effects '(read edit) #:stageable #t
  (views-edit-at! (list (list (session-view s) (document-revision (session-document s))
                              (list (list 0 3 word)))) "new"))

(define (stage)
  (let ((s (start-session (make-view (make-document "one two") "user") "emacs")))
    (invoke s 'stage-word (dict 'word "ONE") #:mode 'stage)
    (car (kept-operation-records))))

(define (ids record) (operation-proposals (record-operation record)))
(define (source record) (proposal-document (car (ids record))))

;; Preview captures the exact revisions. Acceptance never reads them afresh.
(define-record-type <previewed>
  (previewed session record batch revisions)
  previewed?
  (session review-session)
  (record review-record)
  (batch review-batch)
  (revisions review-revisions))

(define (preview-batch record session)
  (let ((batch (ids record)))
    (previewed session record batch (map (lambda (id) (car (proposal-preview id))) batch))))

(define (accept-batch p)
  (accept-operation-proposals! (review-session p) (review-record p) (review-batch p) (review-revisions p))
  (map proposal-state (review-batch p)))

(define (reject-ids batch)
  (for-each proposal-reject! batch)
  (map proposal-state batch))
(define (reject-batch record) (reject-ids (ids record)))
(define (reject-preview p) (reject-ids (review-batch p)))

(define-protocol review (applied rejected)
  (pending (#:preview (session) ready preview-batch)
           (#:reject () rejected reject-batch))
  (ready   (#:accept () applied accept-batch)
           (#:reject () rejected reject-preview)))

(define-test "fixed paths run only the selected steps"
  (let* ((r (stage)) (d (source r)))
    (assert-equal "one two" (document-string d))
    (assert-equal '("applied") (review r (#:preview (current-session)) #:accept))
    (assert-equal "ONE two" (document-string d)))
  (assert-equal '("rejected") (review (stage) #:reject))
  (assert-equal '("rejected") (review (stage) (#:preview (current-session)) #:reject)))

(define-test "expansion rejects skipped, unfinished and repeated steps even in dead code"
  (define (expand steps)
    (eval-source (string-append "(if #f (review #f " steps ") #t)") (current-module) "path.scm"))
  (assert-true (expand "(#:preview #f) #:accept"))
  (assert-raises "no syntax rule matches" (expand "#:accept"))
  (assert-raises "no syntax rule matches" (expand "#:preview #:accept"))
  (assert-raises "no syntax rule matches" (expand "(#:preview #f #f) #:accept"))
  (assert-raises "no syntax rule matches" (expand "(#:preview #f)"))
  (assert-raises "no syntax rule matches" (expand "(#:preview #f) #:accept #:accept")))

(define-test "invalid event preserves a handle, valid events spend all its aliases"
  (let* ((r (stage)) (d (source r)) (p (review r #:suspend)) (alias p))
    (assert-raises "invalid protocol transition" (advance! p #:accept))
    (assert-raises "invalid protocol transition" (advance! p #:preview))
    (let* ((ready (advance! p #:preview (current-session))) (again ready))
      (assert-raises "already consumed" (advance! alias #:reject))
      (assert-equal "one two" (document-string d))
      (let ((result (advance! ready #:accept)))
        (assert-true (protocol-result? result))
        (assert-equal 'applied (protocol-state result))
        (assert-equal '("applied") (protocol-value result)))
      (assert-raises "already consumed" (advance! again #:accept))
      (assert-raises "already consumed" (advance! again #:reject))
      (assert-equal "ONE two" (document-string d)))))

(define-test "a stale preview fails at the editor boundary and cannot be retried"
  (let* ((r (stage)) (d (source r)) (ready (review r (#:preview (current-session)) #:suspend)))
    (assert-equal 'ready (protocol-state ready))
    (view-edit! (make-view d "human") '((4 7 "TWO")) "new")
    (assert-raises "changed since the preview" (advance! ready #:accept))
    (assert-raises "already consumed" (advance! ready #:accept))
    (assert-equal "one TWO" (document-string d))
    (assert-equal '("applied") (review r (#:preview (current-session)) #:accept))
    (assert-equal "ONE TWO" (document-string d))))
