;;; A service searching a project's files (`search-project`): the lines
;;; that have every part of a pattern, as the minibuffer matches them. Its
;;; world has the files capability and no editor: open documents come as
;;; snapshots, searched instead of their files, unsaved edits and all.
;;; The files of a project are listed when a search starts (`fresh`) and
;;; kept for the requests after, a key each.

(import (only (techne crypto) sha-256 hex-encode))

;; Retain at most one listing. Interleaved projects can relist on a miss.
(define %files #f)

(define (files-of root fresh)
  (or (and (not fresh) %files (string=? root (car %files)) (cdr %files))
      (let ((files (project-files root)))
        (set! %files (cons root files))
        files)))

(define (list-project root snapshots)
  "Return the canonical ROOT and its sorted project files, ignoring SNAPSHOTS."
  (files-of root #t))

(define (search-open argument snapshots)
  "Search SNAPSHOTS only. ARGUMENT is (parts limit paths), in snapshot order."
  (let ((parts (car argument)) (limit (cadr argument)))
    (let loop ((ps (caddr argument)) (ss snapshots) (left limit) (found '()))
      (if (or (null? ss) (zero? left))
          (reverse found)
          (let* ((s (car ss)) (lines (search-snapshot s parts left)))
            (loop (cdr ps) (cdr ss) (- left (length lines))
                  (fold (lambda (l found)
                          (cons (list (car ps) (car ps) (car l) (cadr l) (caddr l)
                                      (snapshot-id s) (snapshot-revision s)) found))
                        found lines)))))))

(define (search argument snapshots)
  "Search the files under a root for the lines with every part of a pattern.
ARGUMENT is (root parts limit paths fresh [excluded]): PATHS are the files of
SNAPSHOTS, in order, canonical, which are searched instead of those
files; FRESH lists the root's files again. EXCLUDED lists disk
nonmatches as NUL-separated paths. It never excludes open documents. Return LIMIT matches at
most, each (path name line position text id revision): PATH is
canonical, NAME is it under the root, ID and REVISION are the
snapshot's when it was one, else #f, and POSITION is a byte offset.
A clipped disk match has an eighth field: the full line's SHA-256 in hex."
  (let* ((root (list-ref argument 0)) (parts (list-ref argument 1)) (limit (list-ref argument 2))
         (paths (list-ref argument 3)) (fresh (list-ref argument 4))
         (listed (files-of root fresh)) (base (car listed))
         (excluded (and (> (length argument) 5) (list-ref argument 5)))
         (skip (make-hash-table))
         (open (make-hash-table))
         (open? (lambda (name) (hash-table-contains? open (string-append base name))))
         (wanted? (lambda (name) (and (not (hash-table-contains? skip name)) (not (open? name))))))
    (when excluded
      (for-each (lambda (name)
                  (hash-table-set! skip (if (string-prefix? "./" name) (substring name 2) name) #t))
                (string-split excluded "\x0;")))
    (for-each (lambda (p s) (hash-table-set! open p s)) paths snapshots)
    ;; Open documents first, then the other files, until LIMIT.
    (let loop ((todo (append (filter open? (cdr listed)) (filter wanted? (cdr listed)))) (found '()) (left limit))
      (if (or (null? todo) (<= left 0))
          (reverse found)
          (let* ((name (car todo)) (path (string-append base name)) (s (hash-table-ref/default open path #f))
                 (lines (if s (search-snapshot s parts left) (search-file path parts left)))
                 (id (and s (snapshot-id s))) (revision (and s (snapshot-revision s))))
            (loop (cdr todo)
                  (fold (lambda (l found)
                          ;; Only the digest of a clipped line crosses worlds.
                          (let ((hit (list path name (car l) (cadr l) (caddr l) id revision)))
                            (cons (if (pair? (cdddr l))
                                      (append hit (list (hex-encode (sha-256 (cadddr l))))) hit) found)))
                        found lines)
                  (- left (length lines))))))))
