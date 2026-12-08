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
(require "targets.scm")
(require "secrets-options.scm")

(define builtin-packages
  (quote ((techne compile) (techne dired) (techne ibuffer) (techne vc)
          (techne markdown-preview) (techne mail) (techne terminal) (techne org)))
  "The editor's own packages, loaded at start in this order.")

;; This file, which packages/ is beside.
(define %here (current-module))

;; Advertise the package NAME, (techne PKG), among those Techne ships:
;; its libraries are found under its lib/, its options declared and its
;; commands offered, nothing of it loaded.
(define (advertise-shipped-package! name)
  (let* ((found (or (%package-manifest (string-append (directory-of %here) "../../packages/" (symbol->string (cadr name))))
                    (error "No package shipped as" name)))
         (root (car found))
         (editor (cdr (assq (quote editor) (cddr (read (open-input-string (cadr found)))))))
         (part (lambda (k) (let ((p (assq k (cdr editor)))) (if p (cdr p) (quote ()))))))
    (%provide-libraries! name (string-append root "/lib"))
    ;; It depends on nothing: its files import its own libraries only.
    (%package-imports! root name (list name))
    (advertise-package! name (string-append root "/" (car editor))
                        (part (quote commands)) (part (quote options))
                        #:modes (part (quote modes))
                        #:actions (part (quote actions))
                        #:keys (part (quote keys)))))

(for-each advertise-shipped-package! builtin-packages)
