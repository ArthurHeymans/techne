;;; Markdown preview: live rich-text rendering beside a markdown buffer.
(package (techne markdown-preview)
  (version "0.1.0")
  (editor "editor.scm"
    (commands
      (markdown-preview "Show this markdown buffer rendered, beside it."))))
