;;; Projects: the directory a file belongs to, its version-control root;
;;; and searching the project's files as you type (consult-ripgrep is the
;;; reference). The search runs in a service (services/search.scm), a
;;; world of its own: listing and reading the files holds up neither
;;; keys nor frames, and typing cancels the search for the input before.

(require "session.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "commands.scm")
(require "targets.scm")
(require "files.scm")
(require "remote.scm")
(require "orderless.scm")
(require "minibuffer.scm")
(require "buffers.scm")
(require "project-remote-search.scm")
(require "lens.scm")

(provide project-root search-project)

(define (project-root dir)
  "Return the root of the project the directory DIR is in.
That is the nearest directory up from DIR with a .jj or .git in it,
else DIR itself; with a slash, as DIR has. DIR may be on another
machine: its endpoint looks, in one request."
  (endpoint-project-root dir))

;; This file, which the service's is found beside.
(define %here (current-module))

;; The search service, made when first asked for.
(define %search #f)

(define (search-service)
  (or %search
      (begin
        ;; A cold scan of a large tree can exceed the default ten seconds.
        ;; Superseded inputs still cancel the service call immediately.
        (set! %search (make-service "search" (string-append (directory-of %here) "services/search.scm") 60000 #:files #t))
        %search)))

;; The candidates searching shows at most.
(define search-limit 1000)

;; A candidate of the match M the service found, (path name line
;; position text id revision): in one of DOCUMENTS, a location as of the
;; revision searched; else a line of a file.
(define (match-candidate documents m)
  (let* ((path (list-ref m 0)) (line (list-ref m 2)) (id (list-ref m 5))
         (d (and id (find (lambda (d) (= (document-id d) id)) documents))))
    (candidate (list-ref m 4)
               #:annotation (string-append (list-ref m 1) ":" (number->string line))
               #:target (target 'location (if d (location d (list-ref m 3) #:revision (list-ref m 6)) (file-location path line))))))

(define-command (search-project s n)
  "Go to a line of a file of this project, previewing each while choosing.
The project is the version-control root above the focused file (see
`project-root`). The lines with every word of the input are found as
you type, from three characters on; open files are searched as they
are, unsaved edits and all."
  (let ((dir (default-directory s)))
    (if (remote-path? dir)
        (read-remote-project-search s dir project-root
                                    (lambda (parts limit paths docs)
                                      (service-call (search-service) "search-open" (list parts limit paths) docs))
                                    match-candidate search-limit)
        (read-local-project-search s dir))))

(define (read-local-project-search s dir)
  (let* ((root (project-root dir))
         (documents (filter document-path (map buffer-document (buffer-list))))
         ;; The files are listed again for each search, not each key.
         (fresh #t) (digests '()))
    (define (make-hit m)
      (let ((c (match-candidate documents m)))
        (when (> (length m) 7) (set! digests (cons (cons c (list-ref m 7)) digests)))
        c))
    (define (resolve c)
      (let ((h (assq c digests))) (checked-place c (and h (cdr h)))))
    (define (export! s)
      (let ((cs (minibuffer-candidates s)) (input (minibuffer-input s)))
        (check-lens-size (length cs))
        (if (null? cs) (message! s "No results to export yet")
            (let* ((places (map resolve cs))
                   (rows (line-rows (map (lambda (p) (cons (car p) (cadr p))) places))))
              (abort-minibuffer! s)
              (show-lens! s (string-append "*lens " input "*") rows)))))
    (completing-read s (string-append "Search " root ": ")
                     (async-source
                      (lambda (input)
                        (when fresh (sleep 110))
                        (let ((found (service-call (search-service) "search"
                                                   (list root (orderless-filter-specs (orderless-parse input)) search-limit (map document-path documents) fresh)
                                                   documents)))
                          (set! fresh #f)
                          (set! digests '())
                          (map make-hit found)))
                      #:fresh-only #t)
                     #:export export!
                     #:preview (lambda (s c) (act-default! s (candidate-target c)))
                     #:history 'search
                     #:remember 'input)))
