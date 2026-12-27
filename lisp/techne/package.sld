;;; A package's directory: its manifest, `techne-package.scm`, one datum
;;; read and never evaluated; the libraries it provides, under `lib/`; and
;;; the packages it depends on. Nothing here needs the editor: a program
;;; run from a package's directory (`techne run`) and the editor's
;;; packages resolve their libraries the same way.
;;;
;;;   (package (techne mail)
;;;     (version "0.1.0")
;;;     (depends ((techne authinfo) (path "../authinfo")))
;;;     (editor "editor.scm"
;;;       (commands (mail "Open the mail dashboard."))
;;;       (options (mail-prefer-html #t boolean "Whether to show HTML."))))
;;;
;;; The package (OWNER PKG) owns the libraries whose names begin with it:
;;; `(techne mail imap)` is `lib/techne/mail/imap.sld` in its directory
;;; and nowhere else. They
;;; are the world's, one instance whoever imports them. `depends` names the
;;; packages whose libraries this one imports, each by the directory it is
;;; in, relative to this one. `editor` is what the editor loads on first
;;; use (doc/packages.md): the entry file, the commands advertised before
;;; that and the options declared early, as (name default schema
;;; documentation).

(define-library (techne package)
  (export package-manifest-file package-name? package-name<? package-name->string
          version-string? package-source-datum?
          read-package-manifest package-manifest?
          manifest-name manifest-version manifest-techne manifest-description
          manifest-directory manifest-dependencies manifest-dependency-sources
          manifest-overrides manifest-editor manifest-cloud
          editor-entry editor-commands editor-options editor-modes editor-actions editor-keys
          directory-tree-sha256 package-tree-sha256
          register-package-world! use-package-directory! package-closure package-directories)
  (import (techne) (techne crypto) (techne path) (techne schema))
  (include "package.scm"))
