;;; The editor application: a session over a view the host made, the
;;; built-in features, and the keys of both profiles. The runtime
;;; (techne-editor) calls what host.scm provides, through here.

(import (only (techne format) first-line))
(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "faces.scm")
(require "commands.scm")
(require "emacs.scm")
(require "modal.scm")
(require "targets.scm")
(require "files.scm")
(require "minibuffer.scm")
(require "buffers.scm")
(require "contracts.scm")
(require "projects.scm")
(require "views.scm")
(require "listings.scm")
(require "lens.scm")
(require "inspect.scm")
(require "operation-views.scm")
(require "forms.scm")
(require "staging.scm")
(require "recovery.scm")
(require "shell.scm")
(require "direnv.scm")
(require "repl.scm")
(require "which-key.scm")
(require "options.scm")
(require "completion.scm")
(require "windows.scm")
(require "desktop.scm")
(require "live.scm")
(require "syntax.scm")
(require "xref.scm")
(require "eldoc.scm")
(require "project-settings.scm")
(require "lsp.scm")
(require "host.scm")
(require "checkdoc.scm")
(require "help.scm")
(require "server.scm")
(require "capture.scm")
(require "operations.scm")
(require "requests.scm")
(require "remote.scm")

(provide editor-restore-packages! editor-load-init! start-session editor-detach! editor-select! editor-open! %attach-file-document %attach-file-visit!
         editor-take-opened! editor-take-failed! editor-take-done! editor-forget! editor-eval! editor-eval-ended!
         editor-desktop! editor-set-launcher! editor-set-desktop-controls! editor-press editor-viewport! editor-pointer! editor-focus-event! editor-click editor-message! session-quit?
         editor-panes editor-focus pane-status pane-display echo-line editor-completion pane-layers pane-inlays pane-projections pane-folds face-table face-generation cursor-shape editor-minibuffer
         editor-session-state editor-restore! editor-pane-places editor-key-hints editor-take-request! editor-paged! editor-clipboard! editor-clipboard-out
         editor-insert-text! bound-keys editor-unsendable! editor-take-violations! keep-histories!
         editor-capture-request! editor-take-captures! editor-captured! editor-cancel-capture! editor-cancel-captures! editor-record! editor-stop-record!)

;; Look only in the user's trusted XDG/HOME directories, never in the project
;; or an environment supplied by its .envrc. Keep headless runtimes bare.
(define (trusted-xdg-path env-var home-subpath suffix)
  (let* ((get (eval 'trusted-environment-variable (environment '(techne trusted-process))))
         (xdg (get env-var)) (home (get "HOME")))
    (cond ((and xdg (string-prefix? "/" xdg)) (string-append xdg suffix))
          ((and home (string-prefix? "/" home)) (string-append home home-subpath suffix))
          (else #f))))

(define (init-path) (trusted-xdg-path "XDG_CONFIG_HOME" "/.config" "/techne/init.scm"))
(define (packages-dir) (trusted-xdg-path "XDG_DATA_HOME" "/.local/share" "/techne/packages"))

(define (load-init! path)
  (with-init-themes (lambda () (load-package 'user-init path))))

(define (editor-restore-packages!)
  "Restore the active package world before init.scm, if one exists.
Return the restored package names, or #f when skipped or absent.
Skip startup with TECHNE_NO_INIT=1."
  (and (not (equal? (get-environment-variable "TECHNE_NO_INIT") "1"))
       (let ((dir (packages-dir)))
         (and dir
              (or (file-exists? (string-append dir "/profile.scm"))
                  (file-exists? (string-append dir "/world.lock"))
                  (file-exists? (string-append dir "/installed.scm")))
              ((eval 'package-restore! (environment '(techne package-install))))))))

(define (editor-load-init!)
  "Load the user's init.scm at frontend startup, if it exists.
Return the loaded path or #f. Skip startup with TECHNE_NO_INIT=1."
  (and (not (equal? (get-environment-variable "TECHNE_NO_INIT") "1"))
       (let ((path (init-path)))
         (cond ((not path) (log-message! "Skipped init.scm: no trusted user configuration directory") #f)
               ((file-exists? path) (load-init! path) path)
               (else #f)))))

(define-command (reload-init s n)
  "Reload the saved user init.scm and replace its owned registrations."
  (let ((path (or (init-path) (error "No trusted user configuration directory"))))
    (unless (equal? (current-principal) "user") (error "Only the user may reload init.scm"))
    (load-init! path)
    (message! s (string-append "Loaded " path))))

(define (start-session view profile-name)
  "Start a session for a frontend attaching, keys read by PROFILE-NAME.
It shows VIEW; with VIEW #f, it inherits the current or last session's
buffer unless that buffer opts out via inherit-on-attach. Otherwise it
starts with an empty *scratch*. PROFILE-NAME is \"emacs\" or \"modal\".
Return the session, now the current one."
  ;; *Messages* is a buffer from the start, as in Emacs.
  (unless (buffer-named "*Messages*")
    (make-generated-buffer! "*Messages*" (messages-document) 'log-mode))
  (let* ((current (and (current-session) (pane-view (current-session))))
         (inherited (if current (view-document current) %last-shown))
         (b (and inherited (document-buffer inherited)))
         (view (or view
                   (and b (option b 'inherit-on-attach)
                        (if current (view-split current) (make-view inherited "user")))
                   (make-view (make-document "") "user")))
         (s (make-session-for-view view (if (equal? profile-name "modal") modal-profile emacs-profile))))
    ;; Attached first: the buffer's hooks run in the session showing it.
    (attach-session! s)
    (add-buffer! (view-document view))
    s))

;; The document the last session to end showed, if one did.
(define %last-shown #f)

(define (editor-detach! s)
  "End the session S of a frontend detaching.
The buffers it showed stay, with their unsaved edits; the minibuffer
histories are written where they are kept (`keep-histories!`)."
  (cancel-file-visit! s)
  (set! %last-shown (view-document (pane-view s)))
  (let ((private (sget s 'private-key))) (when private ((cdr private))))
  (detach-session! s)
  (save-histories!))

(define (editor-select! s)
  "Make S, whose frontend's input comes next, the current session."
  (set-current-session! s))

(define (%attach-file-visit! s path journal-path [alias #f])
  "Internal helper used by live attach to open codec files asynchronously."
  (file-visit! s path #:journal-path journal-path #:alias alias #:pinned #t))

(define-command (save-buffer s n)
  "Write the document to its file."
  (save-document-in-session! s (doc s) 'save-buffer))

(define (finish-save-and-quit! s d b accepted-waits if-clean)
  (let ((attached-at-start? (and (memq s (attached-sessions)) #t))
        (was-waited? (pair? accepted-waits)))
    (save-document-in-session!
     s d 'save-buffer
     #:if-clean if-clean
     #:after (lambda ()
               (let ((valid? (or (not attached-at-start?) (and (memq s (attached-sessions)) #t))))
                 (cond
                   ((document-dirty? d)
                    (when valid?
                      (message! s "Wrote earlier revision; newer edits remain")))
                   ((or was-waited? (waited? d))
                    (if was-waited?
                        (finish-waited-ids! accepted-waits)
                        (finish-waited! d))
                    (when (and (memq b (buffer-list)) (not (waited? d)))
                      (if (memq s (attached-sessions))
                          (drop-buffer! s b)
                          (forget-buffer! b))))
                   ((not valid?) #f)
                   ((not (document=? (doc s) d))
                    (message! s (string-append "Wrote " (abbreviate-path (document-path d))
                                               "; active buffer changed, not quitting")))
                   (else
                    (sset! s 'quit #t))))))))

(define-command (save-and-quit s n)
  "Write the document to its file, then end the session or waited buffer."
  (let ((d (doc s))
        (b (current-buffer s)))
    (finish-save-and-quit! s d b (waited-ids d) 'write)))

(define-command (save-if-modified-and-quit s n)
  "Write the document if modified, then end the session or waited buffer."
  (let ((d (doc s))
        (b (current-buffer s)))
    (finish-save-and-quit! s d b (waited-ids d) 'skip)))

(define-command (quit s n)
  "End the session. Unsaved edits stay in the journal for the next start.
In the buffer of a file a program waits for, be done with the file
instead, without saving it, and kill its buffer."
  (if (waited? (doc s))
      (drop-buffer! s (current-buffer s))
      (sset! s 'quit #t)))

(define-key! emacs-map "C-x C-s" 'save-buffer)
(define-key! emacs-map "C-x C-c" 'quit)
;; What a failure offers (recovery.scm), on a key its message names.
(define-key! emacs-map "C-c r" 'recover)
(define-key! modal-map "SPC r" 'recover)
(set-failure-note! (lambda (s e) (recovery-note e (substitute-command-keys s "\\[recover]"))))

;; The key each command is bound to in keymaps MAPS, the first binding of
;; a key winning, as Marginalia shows one: (command . key), a plain chord
;; before a named key, the shortest first.
(define (command-keys maps)
  (let ((by-command (make-hash-table)) (named? (lambda (k) (string-contains k "<"))))
    (for-each (lambda (seq)
                (let ((b (key-binding maps (kbd seq))))
                  (when (symbol? b)
                    (hash-table-update!/default by-command b (lambda (l) (cons seq l)) '()))))
              (delete-duplicates (append-map keymap-sequences maps)))
    (map (lambda (b)
           (cons b (car (sort (hash-table-ref/default by-command b '())
                              (lambda (x y) (if (eq? (not (named? x)) (not (named? y)))
                                                (if (= (string-length x) (string-length y))
                                                    (string>? x y)
                                                    (< (string-length x) (string-length y)))
                                                (not (named? x))))))))
         (hash-table-keys by-command))))



(define-command (execute-extended-command s n)
  "Run a command by its name, with the prefix argument given before."
  (let* ((arg (current-prefix s))
         (keys (command-keys (if (eq? (profile-name (sget s 'profile)) 'emacs)
                                (active-keymaps s 'chord)
                                (append (active-keymaps s 'normal) (active-keymaps s 'chord)))))
         ;; Shorter names first, then in order, as vertico sorts: typing
         ;; forward-char selects it, not delete-forward-char.
         (names (sort (command-names)
                      (lambda (a b)
                        (let ((a (symbol->string a)) (b (symbol->string b)))
                          (or (< (string-length a) (string-length b))
                              (and (= (string-length a) (string-length b)) (string<? a b))))))))
    (completing-read s "M-x "
                     (map (lambda (name)
                            (let* ((key (assq name keys)) (doc (command-doc name))
                                   ;; A command with a contract may say it cannot run here.
                                   (why (if (command-contract name) (guard (e (#t #t)) (command-available s name)) #t)))
                              (candidate (symbol->string name)
                                         #:suffix (and key (string-append "(" (cdr key) ")"))
                                         #:annotation (cond ((not (eq? why #t))
                                                             (string-append "unavailable: " (if (string? why) why "not here")))
                                                            ((string? doc) (first-line doc))
                                                            (else ""))
                                         #:target (target 'command name))))
                          names)
                     #:history 'extended-command
                     #:accept (lambda (s c)
                                (sset! s 'current-prefix arg)
                                (run-command s (target-value (candidate-target c)) (prefix-count arg))
                                (sset! s 'current-prefix #f)))))

(define-command (view-echo-area-messages s n)
  "Show *Messages*, the messages shown so far, at its end."
  (let* ((d (messages-document)) (v (show-document! s d)) (end (document-length d)))
    (view-set-ranges! v (list (list end end)) 0)))

;;; M-y, as consult-yank-pop: a kill chosen in the minibuffer, previewed
;;; where it goes; after C-y it replaces the text yanked. C-g puts back
;;; what was there.

(define (one-line text)
  (string-join (string-split text "\n") "⏎"))

(define-command (yank-pop s n)
  "Choose a kill to insert, previewing it in place.
After a yank, it replaces the text yanked."
  (when (null? (kill-ring s)) (error "the kill ring is empty"))
  (check-editable! (pane-view s))
  (let* ((v (pane-view s))
         (d (view-document v))
         (after-yank (and (memq (sget s 'last-command) '(yank yank-pop)) (sget s 'last-yank)))
         ;; The span replaced and what it holds, (start end revision text),
         ;; followed through others' edits when it is used.
         (span (or after-yank (list (point s) (point s) (document-revision d) "")))
         (now (lambda ()
                (let ((from (document-map-position d (car span) (caddr span)))
                      (to (document-map-position d (cadr span) (caddr span))))
                  (and from to (string=? (document-substring d from to) (cadddr span)) (list from to)))))
         (original (cadddr span))
         ;; After a yank the replacement joins its undo unit.
         (group (if after-yank "extend" "new"))
         ;; Put TEXT in place of the span; refused when another actor has
         ;; changed it.
         (put! (lambda (s text)
                 (let ((r (or (now) (error "The text yanked over has changed"))))
                   (check-editable! v)
                   (view-edit! v (list (list (car r) (cadr r) text)) group)
                   (set! group "extend")
                   (set! span (list (car r) (cadr (list-ref (view-ranges v) (view-primary v))) (document-revision d) text))))))
    (unless (now) (error "The text yanked has changed"))
    (completing-read s "Yank from kill ring: "
                     (map (lambda (k) (candidate (one-line (car k)) #:target (target 'kill (car k)))) (kill-ring s))
                     #:preview (lambda (s c) (put! s (target-value (candidate-target c))))
                     #:accept (lambda (s c)
                                (put! s (target-value (candidate-target c)))
                                (sset! s 'last-yank span))
                     #:abort (lambda (s) (put! s original)))))

(define-action kill (insert-kill s text) "Insert the text." (insert-text! s text 'new))

;; Commands are targets too.
(define-action command (run-named-command s name)
  "Run the command."
  ;; RET on the row of the command RET runs would run it again, for ever.
  (when (eq? name (sget s 'this-command)) (error "A command cannot run itself" name))
  (run-command s name 1))
(define-action command (describe-named-command s name)
  "Show the command's documentation, keys and definition."
  (describe-name! s name))
(define-action command (find-command-definition s name)
  "Go to the command's definition."
  (let ((where (procedure-location (command name))))
    (if where (visit! s (car where) (cadr where) (caddr where)) (error "No source for" name))))

;; Keep running a command its default action; forms are an explicit one.
(define-action command (configure-command s name)
  "Open the command's argument form, without executing it."
  (open-command-form! s name))

(for-each (lambda (b) (define-key! emacs-map (car b) (cadr b)))
          '(("M-x" execute-extended-command) ("C-x C-f" find-file) ("C-x b" switch-to-buffer) ("C-x k" kill-buffer)
            ("C-;" act-at-point) ("M-s o" lens-search) ("M-y" yank-pop)
            ("C-v" scroll-up-command) ("<next>" scroll-up-command) ("M-v" scroll-down-command) ("<prior>" scroll-down-command)
            ("C-l" recenter-top-bottom) ("M-:" eval-expression)
            ("M-!" shell-command) ("M-&" async-shell-command) ("M-|" shell-command-on-region)
            ;; Doom's leader key without evil: C-c.
            ("C-c a" act-at-point) ("C-c f f" find-file) ("C-c p f" project-find-file) ("C-c SPC" project-find-file)
            ("C-c s s" search-lines) ("C-c s b" search-lines) ("C-c s B" search-all-buffers) ("C-c s p" search-project)))

;; Help, under C-h as in Emacs and SPC h as in Doom.
(define help-keys
  '(("f" describe-function) ("v" describe-variable) ("o" describe-symbol) ("x" describe-command)
    ("k" describe-key) ("m" describe-mode) ("b" describe-bindings) ("w" where-is) ("a" apropos)
    ("e" view-echo-area-messages) ("r" view-manual) ("." describe-at-point))
  "The help commands, by the key that follows the help prefix.")

(for-each (lambda (b)
            (define-key! emacs-map (string-append "C-h " (car b)) (cadr b))
            (define-key! modal-map (string-append "SPC h " (car b)) (cadr b)))
          help-keys)

;; The modal profile's leader key, as in Doom.
(for-each (lambda (b) (define-key! modal-map (car b) (cadr b)))
          '(("SPC :" execute-extended-command) ("SPC f f" find-file) ("SPC ." find-file)
            ("SPC b b" switch-to-buffer) ("SPC ," switch-to-buffer) ("SPC b k" kill-current-buffer)
            ("SPC SPC" project-find-file) ("SPC p f" project-find-file)
            ("SPC a" act-at-point) ("SPC s s" search-lines) ("SPC s b" search-lines) ("SPC s B" search-all-buffers) ("SPC s p" search-project)
            ("SPC w s" split-window-below) ("SPC w v" split-window-right) ("SPC w w" other-window) ("SPC w d" delete-window)
            ;; evil's paging and z keys.
            ("C-f" scroll-up-command) ("C-b" scroll-down-command) ("<next>" scroll-up-command) ("<prior>" scroll-down-command)
            ("C-d" scroll-half-down) ("C-u" scroll-half-up)
            ("z z" recenter-middle) ("z t" recenter-top) ("z b" recenter-bottom)
            ("SPC c e" eval-buffer-or-region) ("SPC c d" xref-find-definitions) ("SPC c D" xref-find-references)
            ("SPC c i" xref-find-implementations) ("SPC c t" xref-find-type-definition) ("SPC c j" xref-find-apropos)
            ("SPC c k" inspect-at-point)))

(for-each (lambda (b) (define-key! emacs-map (car b) (cadr b)))
          '(("C-x #" server-edit) ("C-x 2" split-window-below) ("C-x 3" split-window-right) ("C-x o" other-window) ("C-x 0" delete-window) ("C-x 1" delete-other-windows)
            ;; Global in Arthur's Emacs (eros).
            ("C-x C-e" eval-last-sexp)
            ;; xref's, as Emacs has them; C-. for references too.
            ("M-." xref-find-definitions) ("M-," xref-go-back) ("M-?" xref-find-references) ("C-." xref-find-references)
            ("C-M-." xref-find-apropos)
            ;; Doom's code prefix, C-c c.
            ("C-c c e" eval-buffer-or-region) ("C-c c d" xref-find-definitions) ("C-c c D" xref-find-references)
            ("C-c c i" xref-find-implementations) ("C-c c t" xref-find-type-definition) ("C-c c j" xref-find-apropos)
            ("C-c c k" inspect-at-point)))

;; Moving by syntax nodes, as Emacs binds it in its tree-sitter modes;
;; imenu where Doom has it.
(for-each (lambda (b) (define-key! emacs-map (car b) (cadr b)))
          '(("C-M-f" forward-sexp) ("C-M-b" backward-sexp) ("C-M-u" backward-up-list) ("C-M-d" down-list)
            ("C-M-k" kill-sexp) ("C-M-SPC" mark-sexp) ("C-M-@" mark-sexp)
            ("C-M-a" beginning-of-defun) ("C-M-e" end-of-defun) ("C-M-h" mark-defun)
            ("C-=" expand-region) ("M-g i" imenu) ("C-c s i" imenu)))
(for-each (lambda (b) (define-key! modal-map (car b) (cadr b)))
          '(("[ [" beginning-of-defun) ("] ]" end-of-defun) ("SPC s i" imenu)))

;; Prefix names, as which-key shows them (Doom's for its leader keys).
(for-each (lambda (n) (name-prefix! emacs-map (car n) (cadr n)))
          '(("C-x" "C-x") ("C-c" "leader") ("C-c c" "code") ("C-c f" "file") ("C-c p" "project") ("C-c s" "search")
            ("C-h" "help") ("M-g" "goto") ("M-s" "search")))
(name-prefix! (mode-map 'scheme-mode) "C-c C-d" "documentation")
(for-each (lambda (n) (name-prefix! modal-map (car n) (cadr n)))
          '(("SPC" "leader") ("SPC b" "buffer") ("SPC c" "code") ("SPC h" "help") ("z" "scroll") ("SPC f" "file") ("SPC p" "project") ("SPC s" "search") ("SPC w" "window")
            ("[" "previous") ("]" "next")))
