;;; What the runtime (techne-editor's runtime.rs) asks of the session: it
;;; hands it keys, clicks and the clipboard, and asks what to present (the
;;; panes, mode lines, highlights, the echo area, the cursor shape) and
;;; what to keep for coming back after a crash. The application (main.scm)
;;; provides these to the runtime.

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "commands.scm")
(require "emacs.scm")
(require "modal.scm")
(require "files.scm")
(require "remote.scm")
(require "minibuffer.scm")
(require "syntax.scm")
(require "buffers.scm")
(require "windows.scm")
(require "desktop.scm")

(provide editor-press editor-viewport! editor-pointer! editor-focus-event! editor-click editor-message! session-quit?
         editor-panes editor-focus pane-status pane-display echo-line pane-layers pane-inlays pane-projections pane-folds cursor-shape
         editor-session-state editor-restore! editor-pane-places editor-take-request! editor-paged! editor-clipboard! editor-clipboard-out
         editor-insert-text! bound-keys editor-unsendable! editor-take-violations!)

(define-hook viewport-changed
  "After frontend geometry changes: (session columns rows).")
(define (editor-viewport! s columns rows . gaps)
  "Record frontend COLUMNS and ROWS in session S.
The first element of GAPS is the split gap in cells; it defaults to one."
  (let ((cols (max 1 columns)) (rows (max 2 rows)) (gap (max 1 (if (null? gaps) 1 (car gaps)))))
    (unless (and (equal? (sget s (quote viewport-columns)) cols)
                 (equal? (sget s (quote viewport-rows)) rows)
                 (equal? (sget s (quote viewport-split-gap)) gap))
      (sset! s (quote viewport-columns) cols) (sset! s (quote viewport-rows) rows)
      (sset! s (quote viewport-split-gap) gap) (run-hook! s (quote viewport-changed) cols rows))))

(define (editor-press s key)
  "Handle the key KEY in session S, as the frontend sends it."
  (let ((private (sget s 'private-key)))
    (if private ((car private) key)
        (let ((input (and (not (sget s 'transient)) (buffer-input (current-buffer s)))))
          (unless (and input
                       (guard (e (#t (failed! s 'buffer-input e) #t)) (input s key)))
            (press s key))))))
(define-hook frontend-pointer "A pane grid pointer event: (session view column row code release?).")
(define-hook frontend-focus "A frontend focus change: (session focused?).")

(define (editor-pointer! s view col row code release)
  "Deliver a pointer event in VIEW at COL and ROW of session S.
CODE is an xterm button code, RELEASE true for releases."
  (unless (or (sget s 'transient) (sget s 'private-key))
    (run-hook! s 'frontend-pointer view col row code release)))

(define (editor-focus-event! s focused)
  "Report whether frontend session S is FOCUSED."
  (run-hook! s 'frontend-focus focused))

(define (editor-insert-text! s text)
  "Insert committed TEXT in S at the selection.
Does not change the kill ring. A private prompt gets it as typed
characters; a buffer's text handler
(`register-mode!' TEXT) before an edit, as a terminal takes a paste. A
transient other than the minibuffer refuses it."
  (unless (string=? text "")
    (let ((private (sget s 'private-key)) (transient (sget s 'transient)))
      (cond (private (string-for-each (lambda (c) ((car private) (if (char=? c #\space) "SPC" (string c)))) text))
            ((minibuffer-open? s) (message! s #f) (minibuffer-insert-text! s text))
            (transient (message! s "Text input is not accepted here"))
            (else
             (let ((handle (buffer-text-input (current-buffer s))))
               (unless (and handle (guard (e (#t (failed! s 'buffer-text-input e) #t)) (handle s text)))
                 (message! s #f)
                 (insert-text! s text "new"))))))))

(define (editor-click s view pos extend)
  "Handle a click at POS in VIEW, which the frontend resolved, in S.
With EXTEND, the click extends the selection."
  (let ((private (sget s 'private-key))) (when private ((cdr private))))
  (focus-view! s view)
  ((profile-click (sget s 'profile)) s pos extend))
(define (editor-paged! s view pos)
  "Put the caret of VIEW at POS in session S, where paging left it.
Paging another pane does not focus it or extend the focused pane's selection."
  (if (view=? view (pane-view s))
      (editor-click s view pos (or (sget s 'extend) (eq? (sget s 'mode) 'visual)))
      (view-set-ranges! view (list (list pos pos)) 0)))
(define (editor-message! s text)
  "Show TEXT, a message from the frontend, in session S."
  (message! s text))
(define (editor-take-violations! s)
  "Return and forget the violations raised in session S since last asked.
See `take-violations!`."
  (take-violations! s))
(define (session-quit? s)
  "Return #t if session S has been asked to end."
  (sget s 'quit))
;; Every keymap a key may be looked up in, those of the focused buffer
;; first.
(define (keymaps-to-send s)
  (reverse (fold (lambda (km acc) (if (memq km acc) acc (cons km acc)))
                 '()
                 (append (active-keymaps s 'chord) (active-keymaps s 'normal) (all-keymaps s (list minibuffer-map file-name-map isearch-map))))))

(define (bound-keys s)
  "Return every key sequence bound in session S.
The frontend checks which of them it can send."
  (delete-duplicates (append-map keymap-sequences (keymaps-to-send s))))

(define (editor-unsendable! s keys)
  "Note KEYS, bound keys the frontend cannot send, in session S.
Unless a message (such as the journal's recovery) is showing, say which
commands they leave out of reach."
  (sset! s 'unsendable keys)
  (unless (or (null? keys) (sget s 'message))
    (message! s (string-append
                 "Keys this terminal cannot send: "
                 (string-join (map (lambda (k)
                                     (let ((b (key-binding (keymaps-to-send s) (kbd k))))
                                       (if (symbol? b) (string-append k " (" (symbol->string b) ")") k)))
                                   keys)
                              ", ")))))

(define (editor-clipboard! s text)
  "Take TEXT, what the system clipboard has, as a kill in session S."
  (clipboard-in! s text))
(define (editor-clipboard-out s)
  "Return the newest kill of S for the system clipboard, or #f."
  (take-clipboard-out! s))

(define (state-name s)
  (case (sget s 'mode)
    ((insert) "INSERT")
    ((visual) "VISUAL")
    ((normal) "NORMAL")
    (else #f)))

;;; Coming back after a crash: the host keeps what `editor-session-state`
;;; last gave and hands it to the next runtime's `editor-restore!`. Files
;;; are opened again with their journals, so with their unsaved edits;
;;; generated buffers (lenses, views) are not kept.

(define (file-of d)
  (and (document-path d) (not (document-private? d)) (absolute-path (document-path d))))

(define (editor-session-state s)
  "Return what session S needs to come back after a crash, as a string.
That is its files, panes, carets, scroll and focus; the next runtime's
`editor-restore!` reads it."
  (let* ((kept (filter (lambda (v) (file-of (view-document v))) (session-panes s)))
         (focus (or (list-index (lambda (v) (view=? v (pane-view s))) kept) 0))
         (pane (lambda (v)
                 (let ((r (list-ref (view-ranges v) (view-primary v))))
                   (list (file-of (view-document v)) (car r) (cadr r) (view-scroll v))))))
    (call-with-output-string
     (lambda (p)
       (write `((buffers ,@(filter-map (lambda (b) (file-of (buffer-document b))) (buffer-list))) (panes ,@(map pane kept)) (focus ,focus)
                ;; The tiling, when every pane is kept.
                (tree ,(and (= (length kept) (length (session-panes s))) (session-tree s))))
              p)))))

(define (editor-restore! s text)
  "Bring back in session S the state TEXT `editor-session-state` gave.
Files are opened again with their journals, so with their unsaved
edits; files that are gone, private files, and those on other machines
are left out."
  (let* ((state (read (open-input-string text)))
         (field (lambda (k) (cdr (assq k state))))
         ;; A file on another machine is not: connecting would hold the
         ;; restart up. Its unsaved edits wait in its journal for it to
         ;; be opened again.
         (reported (make-hash-table))
         (open (lambda (path)
                 (and (not (remote-path? path))
                      (guard (e ((journal-mismatch? e)
                                 (unless (hash-table-ref/default reported path #f)
                                   (hash-table-set! reported path #t)
                                   (let ((reason (if (string-contains (error-object-message e) "unreadable")
                                                     "journal is unreadable"
                                                     "journal conflicts with file on disk")))
                                     (message! s (string-append "Skipped " (abbreviate-path path)
                                                                ": " reason " (open it or run M-x journals)"))))
                                 #f)
                                (#t #f))
                        (and (not (private-path? path))
                             (file-document path))))))
         (view-at (lambda (d anchor head scroll)
                    (let ((v (make-view d "user")) (len (document-length d)))
                      (guard (e (#t #f)) (view-set-ranges! v (list (list (min anchor len) (min head len))) 0))
                      (guard (e (#t #f)) (view-set-scroll! v (min scroll len)))
                      (set-buffer-view! (add-buffer! d) v)
                      v)))
         (views (filter-map (lambda (p)
                              (let ((d (open (car p))))
                                (and d (view-at d (cadr p) (caddr p) (cadddr p)))))
                            (field 'panes))))
    (for-each (lambda (path) (let ((d (open path))) (when d (add-buffer! d)))) (reverse (field 'buffers)))
    (unless (null? views)
      (set-session-panes! s views (min (car (field 'focus)) (- (length views) 1)))
      (let ((tree (let ((t (assq 'tree state))) (and t (cadr t)))))
        (when (and tree (= (length (tree-leaves tree)) (length views)))
          (set-session-tree! s tree))))))

;;; What the frontend shows: panes, each with its mode line and the
;;; layers' highlights, and the echo area.

(define (editor-panes s)
  "Return the views the panes of session S show."
  (session-panes s))
(define (editor-pane-places s)
  "Return where each pane of session S is, as `pane-places` does."
  (pane-places s))
(define (editor-focus s)
  "Return the index of the focused pane of session S."
  (session-focus s))


;; File, modified mark, line, the modes on; in the focused pane, the modal
;; state too.
;; A mode's name as the mode line shows it: without "-mode".
(define (mode-label name)
  (let ((n (symbol->string name)))
    (if (string-suffix? "-mode" n) (substring n 0 (- (string-length n) 5)) n)))

(define (pane-status s view)
  "Return the mode line of VIEW in session S.
It says the file or buffer, the modified mark, the line, the major mode
and the minor modes on; in the focused pane, the modal state too; then
what the mode line segments say of the buffer."
  (let* ((d (view-document view))
         (b (document-buffer d))
         (focused (view=? view (session-view s)))
         (modes (if b (cons (buffer-mode b) (map (lambda (m) (mode-name (car m))) (buffer-minor-modes b))) '()))
         (parts (list (or (document-path d) (and b (buffer-name b)) "*scratch*")
                      (if (and (document-dirty? d) (not (and b (option b 'read-only)))) "[+]" #f)
                      (string-append "L" (number->string (line-number d (view-point view))))
                      (and focused (state-name s))
                      (and (pair? modes) (string-append "(" (string-join (map mode-label modes) " ") ")")))))
    (or (desktop-pane-label s view)
        (string-join (append (filter (lambda (x) x) parts) (if b (mode-line-segments b) '())) "  "))))

(define (pane-display s view)
  "Return what is drawn beside VIEW's text in session S, and its syntax.
That is (line-numbers eob-marker language word-wrap truncate-lines
report-pointer), plus the epoch, window id and pending prefix flag on a desktop.
LANGUAGE the syntax language to colour it by, or #f for none (never
without `syntax-highlight' or past `syntax-max-size'; the mode's
`syntax-language' first, then the file's name)."
  (let* ((b (document-buffer (view-document view))) (opts (buffer-display-options b)))
    (append (list (vector-ref opts 0) (vector-ref opts 1) (and (vector-ref opts 2) (buffer-parsed-language b #:limit (vector-ref opts 6)))
                  (vector-ref opts 3) (vector-ref opts 4) (and (vector-ref opts 5) (not (sget s 'transient)) (not (sget s 'private-key))))
            (desktop-pane s view))))

(define (echo-line s)
  "Return the echo area of session S.
It shows the keys waiting for the rest of their sequence, the search
being typed, and the message."
  (let* ((pending (append (or (sget s 'prefix-keys) '()) (or (sget s 'pending) '()) (or (sget s 'mode-pending) '())))
         (parts (list (and (pair? pending) (string-append (string-join pending " ") "-"))
                      (and (sget s 'isearch) (string-append "I-search: " (cadr (sget s 'isearch))))
                      (sget s 'message))))
    (string-join (filter (lambda (x) x) parts) "  ")))

(define (pane-layers s view from to)
  "Return the highlights of VIEW from FROM to TO in session S.
Those are its buffer's layers and the matches of a search being typed
in the focused pane, as Emacs's isearch and lazy-highlight. Their
order is their precedence where they overlap: the matches last, over
the layers, which the runtime composes attribute by attribute."
  (append (buffer-layers (view-document view) from to)
          (search-highlights s view from to)))

(define (pane-folds s view)
  "Return the folded line ranges (from to) of VIEW in session S."
  (buffer-folds view))

(define (pane-inlays s view from to)
  "Return the inlays of VIEW from FROM to TO in session S.
Each is (position text face): text shown in the line, not in the text.
Includes fold ellipses at the end of folded header lines."
  (let* ((d (view-document view))
         (base (buffer-inlays d from to))
         (folds (buffer-folds view)))
    (if (null? folds)
        base
        (append base
                (filter-map (lambda (f)
                              (and (> (car f) 0)
                                   (let ((at (line-end d (- (car f) 1))))
                                     (and (>= at from) (<= at to) (list at " …" 'fold.ellipsis)))))
                            folds)))))

(define (pane-projections s view from to)
  "Return how VIEW's text from FROM to TO is laid out in session S.
Each is (hang LINE AT) or (block AT IMAGE), as `buffer-projections' says."
  (buffer-projections (view-document view) from to))

;; How far past the scroll anchor matches are highlighted, in bytes.
(define search-highlight-span 16384)

(define (search-highlights s view from to)
  (let ((needle (cond ((sget s 'isearch) (cadr (sget s 'isearch)))
                      ((search-reading s) (minibuffer-input s))
                      (else #f))))
    (if (and needle (not (string=? needle "")) (view=? view (pane-view s)))
        (let ((current (let ((m (sget s 'isearch-match))) (and m (car m)))))
          (map (lambda (m) (list (car m) (cadr m) (if (eqv? (car m) current) 'isearch 'lazy-highlight)))
               ;; Over a few screens, not the whole window layers cover: a
               ;; letter typed matches thousands of times in 64 KB.
               ;; The span is in bytes: its end is rounded to a character.
               (let ((d (view-document view)))
                 (search-all d needle from
                             (char-start d (min to (+ from search-highlight-span) (document-length d)))))))
        '())))

(define (cursor-shape s view)
  "Return the caret of VIEW in session S: block, bar, or hidden."
  (cond ((desktop-pane-label s view) 'hidden)
        ((not (option (document-buffer (view-document view)) 'cursor-visible)) 'hidden)
        ((and (view=? view (session-view s)) (memq (sget s 'mode) '(normal visual))) 'block)
        (else 'bar)))
