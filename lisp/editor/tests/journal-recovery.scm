;;; Edit journal recovery choices, base-snapshot diffing, and journal listing.
;;; Run by `techne test` in the editor environment.

(import (techne test))
(test-file #:environment (quote editor))

(require "../main.scm")
(require "../session.scm")
(require "../dispatch.scm")
(require "../modes.scm")
(require "../buffers.scm")
(require "../contracts.scm")
(require "../files.scm")
(require "../operations.scm")
(require "../recovery.scm")

(define (write-string-file! path text)
  (call-with-output-file path (lambda (p) (write-string text p))))

(define (with-conflict-fixture proc)
  (call-with-temporary-directory
   (lambda (dir)
     (let ((src (string-append dir "/src.txt"))
           (src-journal (string-append dir "/src.journal"))
           (file (string-append dir "/note.txt"))
           (journal (string-append dir "/note.journal")))
       (write-string-file! src "alpha\nbeta\n")
       ;; Open src with an explicit journal, make an unsaved edit, then copy
       ;; its journal to a separate unopened file whose disk contents differ.
       (let* ((d (%open-file-pinned src src-journal #f))
              (v (make-view d "user")))
         (view-edit! v (list (list 6 6 "unsaved\n")) "new"))
       (let ((jbytes (%read-file-bytes src-journal #f))
             (p (open-binary-output-file journal)))
         (write-bytevector jbytes p)
         (close-port p))
       (write-string-file! file "alpha\nchanged-on-disk\n")
       (proc file journal)))))

(define-test "journal mismatch choices carry journal identity and recover into buffer"
  (with-conflict-fixture
   (lambda (file journal)
     (let ((s (start-session #f "emacs"))
           (info (journal-info file #:journal-path journal)))
       (assert-true (dict? info))
       (assert-equal (dict-ref info "tx-count" 0) 1)
       (assert-true (dict-ref info "has-base-text" #f))
       (assert-equal (journal-recovered-text file #:journal-path journal)
                     "alpha\nunsaved\nbeta\n")
       ;; Opening through file-document raises a condition with recovery choices
       ;; that carry the explicit journal path.
       (let ((caught #f))
         (guard (e (#t (set! caught e)))
           (file-document file #:journal-path journal))
         (assert-true (journal-mismatch? caught))
         (let* ((choices (condition-choices caught))
                (labels (map choice-label choices))
                (compare (list-ref choices 2))
                (recover (list-ref choices 0)))
           (assert-equal labels '("Recover into buffer" "Discard journal" "Compare"))
           (assert-equal (dict-ref (choice-arguments recover) "journal" #f) journal)
           ;; Invoke Compare choice directly.
           (invoke s (choice-command compare) (choice-arguments compare))
           (let ((diff-buf (buffer-named "*diff*")))
             (assert-true diff-buf)
             (assert-contains "+unsaved" (document-string (buffer-document diff-buf))))
           ;; Invoke Recover choice directly.
           (invoke s (choice-command recover) (choice-arguments recover))
           (let ((d (view-document (pane-view s))))
             (assert-true (document-dirty? d))
             (assert-equal (document-string d) "alpha\nunsaved\nbeta\n")
             (save-document! d)
             (assert-false (document-dirty? d))
             (assert-false (file-exists? journal)))))))))

(define-test "journal mismatch discard choice opens disk file cleanly"
  (with-conflict-fixture
   (lambda (file journal)
     (let ((s (start-session #f "emacs"))
           (caught #f))
       (guard (e (#t (set! caught e)))
         (file-document file #:journal-path journal))
       (assert-true (journal-mismatch? caught))
       (let ((discard (list-ref (condition-choices caught) 1)))
         (invoke s (choice-command discard) (choice-arguments discard))
         (let ((d (view-document (pane-view s))))
           (assert-false (document-dirty? d))
           (assert-equal (document-string d) "alpha\nchanged-on-disk\n")
           (assert-false (file-exists? journal))))))))

(define-test "recovery refuses private, codec-backed, and aliased files"
  (call-with-temporary-directory
   (lambda (dir)
     (let ((plain (string-append dir "/plain.txt"))
           (priv (string-append dir "/secret.gpg"))
           (gz (string-append dir "/notes.txt.gz")))
       (write-string-file! plain "plain")
       (write-string-file! priv "plain")
       (write-string-file! gz "plain")
       (assert-raises (open-file-discarding-journal! priv))
       (assert-raises (open-file-recovering-journal! priv))
       (assert-raises (open-file-discarding-journal! gz))
       (assert-raises (open-file-recovering-journal! gz))
       ;; Explicit private/codec alias alongside a plain canonical path is refused.
       (assert-raises (open-file-discarding-journal! plain #:alias priv))
       (assert-raises (open-file-recovering-journal! plain #:alias gz))))))

(define-test "stale discard choice is refused when journal changes"
  (with-conflict-fixture
   (lambda (file journal)
     (let ((s (start-session #f "emacs"))
           (caught #f))
       (guard (e (#t (set! caught e)))
         (file-document file #:journal-path journal))
       (assert-true (journal-mismatch? caught))
       (let ((discard (list-ref (condition-choices caught) 1)))
         ;; Overwrite journal with different bytes to simulate newer edits.
         (write-string-file! journal "TXJOURNL-newer-payload")
         (assert-raises (invoke s (choice-command discard) (choice-arguments discard)))
         (assert-true (file-exists? journal)))))))
