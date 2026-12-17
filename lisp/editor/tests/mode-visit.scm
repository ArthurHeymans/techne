;;; Mode #:visit dispatch, case-folded visitor suffixes, and image-mode visits.
(import (techne) (techne test) (techne path))
(test-file #:environment 'editor)

(require "../main.scm")
(require "../files.scm")
(require "../modes.scm")
(require "../buffers.scm")
(require "../session.scm")

(define (make-session-in root)
  (let* ((d (make-document "scratch"))
         (s (start-session (make-view d "user") #f)))
    s))

(define-test "mode-for-file folds visitor dot-suffixes and text-mode-for-file falls back"
  (assert-equal 'image-mode (mode-for-file "/tmp/pic.png"))
  (assert-equal 'image-mode (mode-for-file "/tmp/PIC.PNG"))
  (assert-equal 'image-mode (mode-for-file "/tmp/photo.JpEg"))
  ;; Non-visitor modes keep exact case matching.
  (assert-equal 'prog-mode (mode-for-file "/tmp/main.c"))
  (assert-equal 'fundamental-mode (mode-for-file "/tmp/main.C"))
  ;; Text document creation never assigns a presentation-only visitor mode.
  (assert-equal 'fundamental-mode (text-mode-for-file "/tmp/new.png"))
  (assert-equal 'prog-mode (text-mode-for-file "/tmp/main.rs")))

(define-test "file-visit! dispatches regular files to mode #:visit and preserves edge cases"
  (call-with-temporary-directory
    (lambda (tmp)
      (let* ((s (make-session-in tmp))
             (custom-file (path-join tmp "sample.BINX"))
             (missing-file (path-join tmp "new.binx"))
             (dir-as-ext (path-join tmp "folder.binx"))
             (dirty-file (path-join tmp "dirty.binx"))
             (calls 0)
             (sc (make-scope 'mode-visit-test)))
        (call-with-port (open-binary-output-file custom-file)
          (lambda (p) (write-bytevector #u8(0 255 1 2) p)))
        (create-directory dir-as-ext #o700)
        (call-with-output-file dirty-file (lambda (p) (display "text" p)))
        (dynamic-wind
          (lambda () #f)
          (lambda ()
            (with-scope sc
              (define-mode binx-mode
                "Test binary visitor mode."
                #:files '(".binx")
                #:visit (lambda (abs reload-clean?)
                          (set! calls (+ calls 1))
                          (let ((existing (find (lambda (b)
                                                  (and (eq? (buffer-mode b) 'binx-mode)
                                                       (equal? (buffer-state b) abs)))
                                                (buffer-list))))
                            (or existing
                                (let ((b (make-buffer (make-presentation) (file-name abs) 'binx-mode #:state abs)))
                                  (presentation-set-rows! (buffer-document b) (list (list "binx" (list abs))))
                                  (remember-buffer! b)
                                  b))))))
            ;; Existing uppercase file dispatches to visitor.
            (let ((d1 (file-visit! s custom-file)))
              (assert-equal 'binx-mode (buffer-mode (document-buffer d1)))
              (assert-equal 1 calls)
              ;; Second visit reuses the same buffer.
              (let ((d2 (file-visit! s custom-file)))
                (assert-true (document=? d1 d2))
                (assert-equal 2 calls))
              ;; #:other-pane displays in a split pane.
              (assert-equal 1 (length (session-panes s)))
              (file-visit! s custom-file #:other-pane #t)
              (assert-equal 2 (length (session-panes s)))
              ;; #:on-ready replaces normal display without splitting again.
              (let ((ready-doc #f))
                (file-visit! s custom-file #:other-pane #t
                             #:on-ready (lambda (sess d) (set! ready-doc d)))
                (assert-true (document=? d1 ready-doc))
                (assert-equal 2 (length (session-panes s)))))
            ;; Nonexistent .binx opens as text in fundamental-mode, not binx-mode.
            (let ((d-new (file-visit! s missing-file)))
              (assert-equal 'fundamental-mode (buffer-mode (document-buffer d-new))))
            ;; Directory named folder.binx is not routed to the visitor.
            (assert-raises (file-visit! s dir-as-ext))
            ;; An already-open dirty text document takes precedence over the visitor.
            (let* ((d-dirty (file-document dirty-file))
                   (b-dirty (add-buffer! d-dirty)))
              (assert-equal 'fundamental-mode (buffer-mode b-dirty))
              (view-edit! (make-view d-dirty "user") '((0 0 "edited ")) "new")
              (let ((before calls)
                    (shown (file-visit! s dirty-file)))
                (assert-true (document=? d-dirty shown))
                (assert-equal before calls))))
          (lambda () (scope-shutdown! sc)))))))
