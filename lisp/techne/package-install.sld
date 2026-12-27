;;; Recipes and manifests are read as data. Import this installer only in a
;;; configured editor, not in every VM that starts up or lists commands.
(define-library (techne package-install)
  (export parse-package-source package-source? package-source-kind package-source-url package-source-ref package-source-package
          git-ref? git-ref-kind git-ref-value register-package-recipe!
          package-install! package-upgrade! package-remove!
          package-activate! package-rollback! package-discard! package-status
          package-restore!)
  (import (techne) (techne crypto) (techne editor) (techne package) (techne lock) (techne path))
  (include "package-install.scm"))
