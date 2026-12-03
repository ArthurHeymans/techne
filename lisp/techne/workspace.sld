;;; Shared helpers for workspace discovery and runner scripts (`techne test`,
;;; `techne check`).

(define-library (techne workspace)
  (export directory-exists? regular-file? find-upward make-short-temp-dir
          read-workspace-manifest)
  (import (techne) (techne path) (techne crypto))
  (begin

    (define (directory-exists? path)
      "Return #t if PATH resolves to an existing directory."
      (let ((real (guard (e (#t #f)) (file-truename path))))
        (and real
             (let ((a (guard (e (#t #f)) (file-attributes real))))
               (and a (eq? (car a) 'directory))))))

    (define (regular-file? path)
      "Return #t if PATH resolves to an existing regular file."
      (let ((real (guard (e (#t #f)) (file-truename path))))
        (and real
             (let ((a (guard (e (#t #f)) (file-attributes real))))
               (and a (eq? (car a) 'file))))))

    (define (find-upward start filename)
      "Return the nearest ancestor of START holding FILENAME, or #f."
      (let loop ((dir (file-truename start)))
        (let ((candidate (path-join dir filename)))
          (if (regular-file? candidate)
              dir
              (let ((up (path-parent dir)))
                (if (or (not up) (string=? up dir)) #f (loop up)))))))

    (define (make-short-temp-dir prefix)
      "Create a private temporary directory with a short path.
PREFIX names the directory's leading tag (such as \"tc\" or \"tr\")."
      (let* ((env-tmp (get-environment-variable "TMPDIR"))
             (base (if (and env-tmp (< (string-length env-tmp) 48)) env-tmp "/tmp")))
        (let make ((tries 32))
          (let ((dir (string-append base "/" prefix "-" (hex-encode (random-bytes 5)))))
            (if (guard (e (#t #f)) (create-directory dir #o700) #t)
                dir
                (if (<= tries 1)
                    (error "make-short-temp-dir: could not create temp dir" dir)
                    (make (- tries 1))))))))

    (define (read-workspace-manifest ws-dir)
      "Read `techne-workspace.scm` in WS-DIR and return `(packages . tests)`."
      (let* ((file (path-join ws-dir "techne-workspace.scm"))
             (datum (call-with-input-file file (lambda (p) (read p)))))
        (unless (and (pair? datum) (eq? (car datum) 'workspace))
          (error "techne-workspace.scm: expected (workspace ...)" file))
        (let ((pkgs '()) (tests '()))
          (for-each
            (lambda (clause)
              (when (and (pair? clause) (memq (car clause) '(packages tests)))
                (unless (and (list? (cdr clause)) (every string? (cdr clause)))
                  (error "techne-workspace.scm: expected list of string paths" clause))
                (if (eq? (car clause) 'packages)
                    (set! pkgs (append pkgs (cdr clause)))
                    (set! tests (append tests (cdr clause))))))
            (cdr datum))
          (cons pkgs tests))))))
