;;; Checking documentation, as Emacs's checkdoc and package-lint check
;;; theirs: every name a module provides has a docstring, and every
;;; command, action, mode, option and hook one too, each following the
;;; convention (runtime/TECHNE-VM.md, "Docstrings"); a docstring's
;;; \\[command] names a command; a key is bound to a command or to a
;;; named prefix. `checkdoc` shows what is wrong in a view, each problem
;;; at its definition; `techne check --all` keeps the list of what is wrong
;;; from growing in CI.

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "commands.scm")
(require "emacs.scm")
(require "modal.scm")
(require "targets.scm")
(require "minibuffer.scm")
(require "buffers.scm")
(require "completion.scm")
(require "views.scm")

(import (prefix (techne checkdoc) core-))

(provide module-documentation-problems editor-documentation-problems documentation-problems manual-problems
         problem-module problem-subject problem-name problem-text problem-location)

(define problem-module core-problem-module)
(define problem-subject core-problem-subject)
(define problem-name core-problem-name)
(define problem-text core-problem-text)
(define problem-location core-problem-location)

(define (make-problem subject name text location)
  (core-make-doc-problem 'editor subject name text location))

(define (doc-problems subject name doc params location)
  (core-check-docstring 'editor subject name doc params location #:known-commands (command-names)))

;; Commands and actions are checked as such, with their registries.
(define (registered? name)
  (or (memq name (command-names)) (memq name (map action-name (all-actions)))))

(define (module-documentation-problems module)
  "Return the problems of the documentation of what MODULE provides.
MODULE is named as `eval` names one; for the root module, which provides
nothing, the problems of every name it defines but internal ones (%...).
A name is checked where it is defined, not where it is provided again;
commands and actions are checked with the editor's registries."
  (core-module-documentation-problems module #:skip registered? #:known-commands (command-names)))

(define (by-name items name-of)
  (sort items (lambda (a b) (string<? (symbol->string (name-of a)) (symbol->string (name-of b))))))

;; Commands: their own docstring, on the procedure the command runs.
(define (command-problems)
  (append-map (lambda (name)
                (doc-problems 'command name (command-doc name) '() (procedure-location (command name))))
              (by-name (command-names) (lambda (n) n))))

(define (registry-problems subject names doc-of)
  (append-map (lambda (name) (doc-problems subject name (doc-of name) '() #f)) (by-name names (lambda (n) n))))

(define (action-problems)
  (append-map (lambda (a) (doc-problems 'action (action-name a) (action-doc a) '() #f))
              (by-name (all-actions) action-name)))

;; Keymaps: each binding a command.
(define (keymap-problems label km)
  (filter-map (lambda (seq)
                (let ((b (lookup-key km (kbd seq))))
                  (and (symbol? b) (not (memq b (command-names)))
                       (make-problem 'keymap label (string-append seq " is bound to " (symbol->string b) ", which is no command.") #f))))
              (keymap-sequences km)))

;; Prefixes of the profiles' keymaps, as which-key shows them.
;; FALLBACK, if given, is a companion map (e.g. emacs-map for package-emacs-map)
;; whose name for the same prefix also satisfies which-key.
(define (prefix-problems label km [fallback #f])
  (let walk ((km km) (keys '()))
    (append-map (lambda (key)
                  (let* ((full (append keys (list key)))
                         (b (lookup-key km (list key))))
                    (if (keymap? b)
                        (append (if (or (keymap-name b)
                                        (and fallback
                                             (let ((fb (lookup-key fallback full)))
                                               (and (keymap? fb) (keymap-name fb)))))
                                    '()
                                    (list (make-problem 'keymap label
                                                        (string-append "Name the prefix " (string-join full " ")
                                                                       " with `name-prefix!`.")
                                                        #f)))
                                (walk b full))
                        '())))
                (keymap-keys km))))

(define (all-mode-keymaps)
  (append-map (lambda (name) (list (cons name (mode-map name)) (cons name (mode-map name #:state 'normal))))
              (by-name (mode-names) (lambda (n) n))))

(define (editor-documentation-problems)
  "Return the problems of the documentation of the editor's registries.
Those are its commands, actions, modes, options and hooks, and its
keymaps: a key bound to something that is no command, a prefix of a
profile's keymap without a name."
  (let ((profiles (list (cons 'emacs emacs-map) (cons 'modal modal-map)))
        (package-maps (list (list 'package-emacs package-emacs-map emacs-map)
                            (list 'package-modal package-modal-map modal-map))))
    (append (command-problems)
            (action-problems)
            (registry-problems 'mode (mode-names) (lambda (n) (mode-doc (find-mode n))))
            (registry-problems 'option (option-names) (lambda (n) (option-doc (find-option n))))
            (registry-problems 'hook (hook-names) hook-doc)
            (append-map (lambda (e) (keymap-problems (car e) (cdr e)))
                        (append profiles
                                (map (lambda (e) (cons (car e) (cadr e))) package-maps)
                                (list (cons 'minibuffer minibuffer-map) (cons 'file-name file-name-map) (cons 'completion completion-map))
                                (all-mode-keymaps)))
            (append-map (lambda (e) (prefix-problems (car e) (cdr e))) profiles)
            (append-map (lambda (e) (prefix-problems (car e) (cadr e) (caddr e))) package-maps))))

(define (documentation-problems [modules (loaded-modules)])
  "Return the problems of the documentation of MODULES and the editor's.
MODULES are named as `eval` names them, all those loaded by default."
  (append (append-map module-documentation-problems modules) (editor-documentation-problems)))

(define (problem-rows problems)
  (map (lambda (p)
         (let ((where (problem-location p)))
           (row (string-append (symbol->string (problem-subject p)) " " (symbol->string (problem-name p)))
                (problem-text p)
                #:target (and where (target 'location (file-location (car where) (cadr where)))))))
       problems))

(define-command (checkdoc s n)
  "Show the problems of the documentation of the code loaded.
Each is shown at its definition, where it has one: RET goes there."
  (show-view! s "*checkdoc*" (lambda (s) (problem-rows (documentation-problems)))))

(define (manual-problems text)
  "Return the problems of TEXT, a manual written in Org.
A key, written `\\[command]`, must name a command; a name in code,
~name~, must be bound in a module loaded or name a command, option, mode
or hook. Code with spaces or parentheses in it is not a name."
  (let* ((known (lambda (name)
                  (or (memq name (command-names)) (memq name (option-names)) (memq name (mode-names)) (memq name (hook-names))
                      (any (lambda (m) (binding-description name m)) (loaded-modules)))))
         (code (let loop ((parts (cdr (string-split text "~"))) (acc '()))
                 (if (null? parts) (reverse acc) (loop (if (null? (cdr parts)) '() (cddr parts)) (cons (car parts) acc)))))
         (names (filter (lambda (c) (and (not (string=? c "")) (not (string-prefix? "-" c))
                                         (not (any (lambda (ch) (memv ch '(#\space #\( #\) #\\ #\newline))) (string->list c)))))
                        code)))
    (append (filter-map (lambda (c) (and (not (memq c (command-names)))
                                         (make-problem 'manual c "The key names no command." #f)))
                        (docstring-key-references text))
            (filter-map (lambda (n) (let ((name (string->symbol n)))
                                      (and (not (known name)) (make-problem 'manual name "The name is not defined." #f))))
                        names))))
