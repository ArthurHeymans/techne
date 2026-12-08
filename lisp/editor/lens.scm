;;; Lens buffers (EDITOR.md, sections 1 and 3): rows of excerpts of other
;;; buffers between generated labels. Editing an excerpt edits its source
;;; (techne-editor's lens), and an edit the lens cannot make (its source
;;; changed since, it touches a label) is refused with the reason. Excerpts
;;; whose source changed are marked; C-c C-r shows the sources as they are
;;; now. Undo in a lens undoes its edits in their sources, whose history
;;; they are. The search lens shows the lines containing a string in every
;;; buffer; the minibuffer's candidates that are locations become one with
;;; C-c C-e, as Embark exports them.

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "commands.scm")
(require "targets.scm")
(require "files.scm")
(require "remote.scm")
(require "minibuffer.scm")
(require "buffers.scm")
(require "views.scm")

(provide show-lens! lens-search lens-refresh lens-save minibuffer-export line-rows check-lens-size document-label)

(define-mode lens-mode
  "Excerpts of other buffers between labels.
Editing an excerpt edits its source. \\[lens-refresh] shows the sources
as they are now; \\[lens-save] writes them."
  #:keys '(("C-c C-o" act-default-at-point) ("C-c C-r" lens-refresh) ("C-x C-s" lens-save))
  #:target-at (lambda (b pos)
                (let ((at (presentation-source-at (buffer-document b) pos)))
                  (and at (target 'location (location (car at) (cadr at)))))))

(define (show-lens! s name rows #:mode [mode 'lens-mode] #:state [state #f])
  "Show a lens of ROWS in S's focused pane as the buffer NAME.
Return its view. ROWS are a view's, with excerpts. The buffer is in
MODE, with STATE, and replaces a buffer of that name."
  (let ((p (make-presentation)))
    (present! p rows)
    (show-buffer! s (make-generated-buffer! name p mode #:state state))))

(define (lens-of s)
  (let ((d (session-document s)))
    (if (presentation? d) d (error "Not a lens"))))

(define-command (lens-refresh s n)
  "Show the sources of this lens as they are now."
  (presentation-refresh! (lens-of s)))

(define-command (lens-save s n)
  "Write the files edited through this lens."
  (let* ((dirty (filter (lambda (d) (and (document-dirty? d) (document-path d))) (presentation-sources (lens-of s))))
         (async-docs (filter (lambda (d) (or (document-codec d) (remote-path? (document-path d)))) dirty))
         (sync-docs (filter (lambda (d) (not (memq d async-docs))) dirty)))
    (cond
      ((null? dirty) (message! s "No changes to write"))
      ((null? async-docs)
       (for-each save-document! sync-docs)
       (message! s (string-append "Wrote " (string-join (map document-path dirty) ", "))))
      (else
       (for-each save-document! sync-docs)
       (let ((remaining (length async-docs))
             (failed '())
             (cancelled '()))
         (define (finish-lens-batch!)
           (cond
             ((and (null? failed) (null? cancelled))
              (message! s (string-append "Wrote " (string-join (map document-path dirty) ", "))))
             (else
              (let* ((wrote-count (- (length dirty) (length failed) (length cancelled)))
                     (parts (append (if (> wrote-count 0)
                                        (list (string-append "Wrote " (number->string wrote-count)))
                                        '())
                                    (if (pair? failed)
                                        (list (string-append "failed: " (string-join (reverse failed) ", ")))
                                        '())
                                    (if (pair? cancelled)
                                        (list (string-append "cancelled: " (string-join (reverse cancelled) ", ")))
                                        '()))))
                (message! s (string-join parts "; "))))))
         (for-each
          (lambda (d)
            (let ((settled? #f)
                  (p (document-path d)))
              (define (settle! kind)
                (unless settled?
                  (set! settled? #t)
                  (case kind
                    ((failed) (set! failed (cons p failed)))
                    ((cancelled) (set! cancelled (cons p cancelled))))
                  (set! remaining (- remaining 1))
                  (when (= remaining 0)
                    (finish-lens-batch!))))
              (guard (e ((cancelled-condition? e) (settle! 'cancelled))
                        (#t (settle! 'failed)))
                (save-document-in-session!
                 s d 'lens-save
                 #:after (lambda () (settle! 'saved))
                 #:on-fail (lambda (_e) (settle! 'failed))
                 #:on-cancel (lambda () (settle! 'cancelled))))))
          async-docs))))))

;;; Lenses of lines

;; The most lines a lens of lines shows. A lens is made all at once, some
;; 70,000 instructions a line: more would take longer than a key may.
(define lens-lines-max 200)

(define (check-lens-size n)
  "Refuse a lens of N lines when it is more than `lens-lines-max`."
  (when (> n lens-lines-max)
    (error (string-append (number->string n) " lines are too many for a lens; narrow them to "
                          (number->string lens-lines-max)))))

;; Rows of the lines at PLACES (document . position), each labelled by
;; buffer and line, which is its key.
(define (line-rows places)
  "Return a lens's rows of the lines at PLACES, each (document . position).
Each is labelled by its buffer and line, which is its key."
  (map (lambda (p)
         (let* ((d (car p)) (start (line-start d (cdr p)))
                (label (string-append (document-label d) ":" (number->string (line-number d start)) ": ")))
           (row (list (list label 'comment) (excerpt d start (line-end d start))) #:key label)))
       places))

;; A document's buffer's name, else its file's.
(define (document-label d)
  "Return the name of document D's buffer, else of its file, else ?."
  (let ((b (document-buffer d)))
    (cond (b (buffer-name b)) ((document-path d) => file-name) (else "?"))))

;; The documents of buffers with text of their own: not views, and not
;; what the editor writes (*Messages*).
(define (text-documents)
  (map buffer-document
       (remove (lambda (b) (or (presentation? (buffer-document b)) (derived-mode? (buffer-mode b) 'special-mode)))
               (buffer-list))))

(define (show-search-lens! s needle)
  (let ((places (append-map (lambda (d)
                              ;; One more than a lens shows, to say there are.
                              (map (lambda (start) (cons d start))
                                   (lines-containing d needle (fold-case-for needle) (+ lens-lines-max 1))))
                            (text-documents))))
    (cond ((null? places) (message! s (string-append "No buffer contains " needle)))
          (else (check-lens-size (length places))
                (show-lens! s (string-append "*lens " needle "*") (line-rows places))))))

(define-command (lens-search s n)
  "Show the lines of every buffer containing a string as a lens.
Editing them edits the buffers."
  (completing-read s "Lens of lines containing: " '()
                   #:require-match #f
                   #:history 'search
                   #:accept (lambda (s c) (show-search-lens! s (candidate-text c)))))

(define-command (minibuffer-export s n)
  "Show the candidates matching as a lens of their lines.
This is for candidates that are locations in text, which a lens can
excerpt: not in another lens or a view's rows."
  (unless (minibuffer-custom-export! s) (export-locations! s)))

(define (export-locations! s)
  (check-lens-size (minibuffer-match-count s))
  (let ((targets (map candidate-target (minibuffer-candidates s))) (input (minibuffer-input s)))
    (if (and (pair? targets)
             (every (lambda (t)
                      (and (target? t) (eq? (target-kind t) 'location)
                           (not (presentation? (location-document (target-value t))))))
                    targets))
        (begin
          (abort-minibuffer! s)
          (show-lens! s (string-append "*lens " input "*")
                      (line-rows (map (lambda (t) (let ((l (target-value t))) (cons (location-document l) (location-position l))))
                                      targets))))
        (message! s "Only locations in text can be shown as a lens"))))



(define-key! minibuffer-map "C-c C-e" 'minibuffer-export)
(define-key! minibuffer-map "C-c C-;" 'minibuffer-export)
