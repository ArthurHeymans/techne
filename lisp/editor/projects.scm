;;; Projects: the directory a file belongs to, its version-control root;
;;; and searching the project's files as you type (consult-ripgrep is the
;;; reference). The search runs in a service (services/search.scm), a
;;; world of its own: listing and reading the files holds up neither
;;; keys nor frames, and typing cancels the search for the input before.

(require "session.scm")
(require "keymaps.scm")
(require "dispatch.scm")
(require "modes.scm")
(require "commands.scm")
(require "targets.scm")
(require "files.scm")
(require "remote.scm")
(require "orderless.scm")
(require "operations.scm")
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

(define-command (project-find-file s n)
  "Find a file by its project-relative name, matching parts in any order.
List the files once per prompt. Typing filters the names, not file contents."
  (let ((dir (default-directory s)))
    (completing-read s "Project file: "
      (async-source
       (lambda (_)
         (let* ((root (project-root dir))
                (listed (if (remote-path? root) (remote-project-files root)
                            (service-call (search-service) "list-project" root '())))
                (base (car listed)) (m (make-matcher (cdr listed))))
           (candidate-table m
             (lambda (entry)
               (let ((name (matcher-text m entry)))
                 (candidate name #:target (target 'file (string-append base name))))))))
       #:once #t #:fresh-only #t)
      #:keymap project-file-map)))

(define project-file-map (make-keymap))
(define-key! project-file-map "C-c C-r" 'minibuffer-retry)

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

;; A local rg is optional. Ask only for filenames: the service still decides
;; which files belong to the project, searches snapshots first, and validates
;; every line. A failed, incomplete or overly broad prefilter costs a scan,
;; never a missing result. Don't pass regexps through a second regexp dialect.
(define (literal-seed specs)
  (fold (lambda (part best)
          (if (not (string=? (car part) "literal")) best
              (let ((text (cadr part)))
                ;; Only ASCII. Lowercasing U+0130 produces i and a combining
                ;; dot. A case-insensitive rg search for i would miss it.
                (if (not (every (lambda (c) (< (char->integer c) 128)) (string->list text))) best
                    (fold (lambda (piece old) (if (> (string-length piece) (string-length old)) piece old))
                          best (string-split text "i"))))))
        "" specs))

(define (nonmatching-files root specs)
  (let ((seed (literal-seed specs)))
    (and (>= (string-length seed) 3)
         (guard (e ((cancelled-condition? e) (raise e)) (#t #f))
           (let* ((env (environment '(techne trusted-process)))
                  (rg ((eval 'resolve-trusted-program env) "rg"))
                  ;; Exclude only files rg actually read. A project may
                  ;; have stricter .rgignore rules than the editor uses.
                  (res (and rg ((eval 'run-bounded-process env) rg
                                (list "--no-config" "--files-without-match" "--null" "--text"
                                      "--encoding" "none" "--max-filesize" "8M" "--fixed-strings"
                                      "--ignore-case" "-e" seed "--" ".")
                                #:directory root #:environment ((eval 'trusted-baseline-environment env))
                                #:timeout 3000 #:max-stdout 4194304))))
             (and res (eq? (car res) 'ok) (memv (cadr res) '(0 1))
                  (string-suffix? "\x0;" (caddr res))
                  (not (string-contains (caddr res) "\xfffd;")) (caddr res)))))))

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
                        (let* ((specs (orderless-filter-specs (orderless-parse input)))
                               (excluded (nonmatching-files root specs))
                               (found (service-call (search-service) "search"
                                                    (list root specs search-limit (map document-path documents) fresh excluded)
                                                    documents)))
                          (set! fresh #f)
                          (set! digests '())
                          (map make-hit found)))
                      #:fresh-only #t)
                     #:export export!
                     #:preview (lambda (s c) (act-default! s (candidate-target c)))
                     #:history 'search
                     #:remember 'input)))
