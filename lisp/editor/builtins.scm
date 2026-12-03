;;; The editor's built-in packages, shipped under packages/ beside
;;; Techne's Lisp and advertised from their manifests as installed
;;; packages are (doc/packages.md). Core editor subsystems (lsp, direnv,
;;; project-settings) stay under lisp/editor/.
;;;
;;; `(techne package)`, which checks a manifest and follows a package's
;;; dependencies, is not loaded for that at start: the manifests Techne
;;; ships are checked by its tests (lisp/tests/shipped-packages-tests.scm), which
;;; also hold them to depending on nothing, and reading one costs a
;;; fraction of loading the library (editor startup has a budget,
;;; runtime/bench/icount.scm).

(require "files.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "secrets-options.scm")

(define builtin-packages (quote (compile dired ibuffer vc markdown-preview mail terminal org))
  "The editor's own packages, loaded at start in this order.")

;; This file, which packages/ is beside.
(define %here (current-module))

;; Advertise the package directory NAME among those Techne ships: its
;; libraries are found under its lib/, its options declared and its
;; commands offered, nothing of it loaded.
(define (advertise-shipped-package! name)
  (let* ((found (or (%package-manifest (string-append (directory-of %here) "../../packages/" (symbol->string name)))
                    (error "No package shipped as" name)))
         (root (car found))
         (editor (cdr (assq (quote editor) (cddr (read (open-input-string (cadr found)))))))
         (bootstrap (assq (quote bootstrap) (cdr editor)))
         (options (assq (quote options) (cdr editor))))
    (%provide-libraries! (symbol->string name) (string-append root "/lib"))
    ;; It depends on nothing: its files import its own libraries only.
    (%package-imports! root (symbol->string name) (list (symbol->string name)))
    (advertise-package! name (string-append root "/" (car editor))
                        (cdr (assq (quote commands) (cdr editor))) (if options (cdr options) (quote ())))
    (when bootstrap
      (load-package (string->symbol (string-append (symbol->string name) "-bootstrap"))
                    (string-append root "/" (cadr bootstrap))))))

(for-each advertise-shipped-package! builtin-packages)
