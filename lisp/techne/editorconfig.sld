;;; Headless EditorConfig parser, glob compiler, and ancestor resolver.
;;; Supports the standard EditorConfig glob syntax (*, **, ?, [...], [!...]
;;; {a,b}, {n1..n2}, backslash escapes), ancestor traversal stopping only at
;;; `root = true` or filesystem root, `unset`, and bounded cached reads.

(define-library (techne editorconfig)
  (export default-editorconfig-max-bytes
          editorconfig-glob-compile editorconfig-glob-match?
          editorconfig-file? editorconfig-file-path editorconfig-file-directory
          editorconfig-file-root? editorconfig-file-sections
          editorconfig-section? editorconfig-section-pattern
          editorconfig-section-properties
          parse-editorconfig-string parse-editorconfig-file
          editorconfig-discover editorconfig-resolve editorconfig-resolve-with-sources
          editorconfig-properties->options editorconfig-sourced-options
          editorconfig-invalidate! editorconfig-invalidate-ancestors!)
  (import (techne) (techne path) (techne location))
  (include "editorconfig.scm"))
