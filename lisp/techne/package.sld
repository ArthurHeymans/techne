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
          package-source-datum?
          read-package-manifest package-manifest?
          manifest-name manifest-version manifest-techne manifest-description
          manifest-directory manifest-dependencies manifest-dependency-sources
          manifest-overrides manifest-editor manifest-cloud
          editor-entry editor-commands editor-options editor-modes editor-actions editor-keys
          directory-tree-sha256 package-tree-sha256
          register-package-world! use-package-directory! package-closure package-directories)
  (import (techne) (techne crypto) (techne path) (techne schema))
  (begin

    (define package-manifest-file "techne-package.scm"
      "The name of the file in a package's directory holding its manifest.")

    (define-record-type manifest
      (%manifest name version techne description directory dependencies dependency-sources overrides editor cloud)
      package-manifest?
      (name manifest-name)
      (version manifest-version)
      (techne manifest-techne)
      (description manifest-description)
      (directory manifest-directory)
      (dependencies manifest-dependencies)
      (dependency-sources manifest-dependency-sources)
      (overrides manifest-overrides)
      (editor manifest-editor)
      (cloud manifest-cloud))

    (define (editor-entry e)
      "Return the entry file path of an editor manifest clause E."
      (list-ref e 0))
    (define (editor-commands e)
      "Return the declared commands of an editor manifest clause E."
      (list-ref e 1))
    (define (editor-options e)
      "Return the declared options of an editor manifest clause E."
      (list-ref e 2))
    (define (editor-modes e)
      "Return the declared modes of an editor manifest clause E."
      (list-ref e 3))
    (define (editor-actions e)
      "Return the declared actions of an editor manifest clause E."
      (list-ref e 4))
    (define (editor-keys e)
      "Return the declared global keys of an editor manifest clause E."
      (list-ref e 5))

    (define (bad what . irritants)
      (apply error (string-append package-manifest-file ": " what) irritants))

    ;; A name that is one path component and nothing a shell or a path
    ;; could take otherwise.
    (define (ascii-component? s)
      (and (string? s) (positive? (string-length s))
           (let* ((cs (string->list s)) (n0 (char->integer (car cs))))
             (and (or (<= 97 n0 122) (<= 48 n0 57))
                  (every (lambda (c)
                           (let ((n (char->integer c)))
                             (or (<= 97 n 122) (<= 48 n 57) (memv c '(#\- #\_)))))
                         (cdr cs))))))

    (define (version-string? s)
      (and (string? s) (positive? (string-length s)) (not (string-contains s ".."))
           (let* ((cs (string->list s)) (n0 (char->integer (car cs))))
             (and (or (<= 48 n0 57) (<= 65 n0 90) (<= 97 n0 122))
                  (every (lambda (c)
                           (let ((n (char->integer c)))
                             (or (<= 48 n 57) (<= 65 n 90) (<= 97 n 122) (memv c '(#\. #\- #\_ #\+)))))
                         (cdr cs))))))

    (define (component? s)
      (and (string? s) (positive? (string-length s)) (not (member s '("." "..")))
           (every (lambda (c) (or (char-alphabetic? c) (char-numeric? c) (memv c '(#\- #\_ #\.)))) (string->list s))))

    (define (package-name? x)
      "Return whether X is a canonical two-symbol package name (owner pkg)."
      (and (list? x) (= 2 (length x))
           (symbol? (car x)) (symbol? (cadr x))
           (ascii-component? (symbol->string (car x)))
           (ascii-component? (symbol->string (cadr x)))))

    (define (package-name<? a b)
      "Return whether package identity A sorts lexicographically before B."
      (let ((oa (symbol->string (car a)))
            (ob (symbol->string (car b))))
        (or (string<? oa ob)
            (and (string=? oa ob)
                 (string<? (symbol->string (cadr a)) (symbol->string (cadr b)))))))

    (define (package-name->string name)
      "Format canonical package name NAME, (owner pkg), as owner/pkg."
      (unless (package-name? name) (error "Expected a canonical package name (owner pkg)" name))
      (string-append (symbol->string (car name)) "/" (symbol->string (cadr name))))

    (define (reserved-namespace? name)
      (memq (car name) '(scheme srfi)))

    (define (oid? s)
      (and (string? s) (memv (string-length s) '(40 64))
           (every (lambda (c) (and (string-index "0123456789abcdef" c) #t)) (string->list s))))

    (define (https-url? s)
      (and (string? s) (string-prefix? "https://" s) (> (string-length s) 8)
           (not (any (lambda (c) (or (char-whitespace? c) (< (char->integer c) 32))) (string->list s)))))

    (define (git-ref-clause? x)
      (and (list? x) (= 2 (length x)) (string? (cadr x)) (positive? (string-length (cadr x)))
           (case (car x)
             ((branch tag) (every component? (string-split (cadr x) "/")))
             ((commit) (oid? (cadr x)))
             (else #f))))

    (define (package-selector-clause? x)
      (and (list? x) (= 2 (length x)) (eq? (car x) 'package)
           (package-name? (cadr x)) (not (reserved-namespace? (cadr x)))))

    (define (git-source-valid? src)
      (and (list? src) (memv (length src) '(2 3 4)) (string? (cadr src))
           (case (car src)
             ((github) (let ((parts (string-split (cadr src) "/")))
                         (and (= 2 (length parts)) (every component? parts))))
             ((git) (https-url? (cadr src)))
             ((local) (and (positive? (string-length (cadr src))) (path-absolute? (cadr src))))
             (else #f))
           (let* ((rest (cddr src))
                  (pkgs (filter (lambda (e) (and (pair? e) (eq? (car e) 'package))) rest))
                  (refs (remove (lambda (e) (and (pair? e) (eq? (car e) 'package))) rest)))
             (and (<= (length pkgs) 1)
                  (<= (length refs) 1)
                  (every package-selector-clause? pkgs)
                  (every git-ref-clause? refs)))))

    (define (path-source-valid? src)
      (and (list? src) (= 2 (length src)) (eq? 'path (car src))
           (string? (cadr src)) (positive? (string-length (cadr src)))
           (not (path-absolute? (cadr src)))))

    (define (package-source-datum? src)
      "Return whether SRC is a valid dependency or override source datum."
      (or (path-source-valid? src) (git-source-valid? src)))

    (define (source-selected-package src)
      (and (pair? src) (not (eq? (car src) 'path))
           (let ((found (assq 'package (cddr src))))
             (and found (cadr found)))))

    (define (relative? path)
      (and (string? path) (every component? (string-split path "/"))))

    ;; Files are reached by the authority to load (`%package-manifest`,
    ;; `%loadable-path`), which a world deciding what it loads has: one
    ;; without authority over files uses packages too.

    ;; RELATIVE under ROOT, links resolved: it is an error if nothing is
    ;; there, or if it leaves ROOT.
    (define (contained root relative)
      (unless (relative? relative) (bad "expected a path inside the package" relative))
      (let ((p (or (%loadable-path (path-join root relative)) (bad "nothing at" relative))))
        (unless (string-prefix? (string-append root "/") p) (bad "path leaves the package" relative))
        p))

    (define (one-datum text)
      (let* ((port (open-input-string text))
             (d (read port)))
        (unless (and (not (eof-object? d)) (eof-object? (read port))) (bad "expected one datum"))
        d))

    (define (distinct! what names)
      (unless (= (length names) (length (delete-duplicates names))) (bad what names)))

    (define (version-clause what clause)
      (unless (and (list? clause) (= 1 (length clause)) (version-string? (car clause)))
        (bad (string-append "expected (" what " \"version\") with ASCII version characters") clause))
      (car clause))

    (define (description-clause clause)
      (unless (and (list? clause) (= 1 (length clause)) (string? (car clause)) (positive? (string-length (car clause))))
        (bad "expected (description \"...\")" clause))
      (car clause))

    (define (source-entries what name clause)
      (let ((entries
             (map (lambda (d)
                    (unless (and (list? d) (= 2 (length d)) (package-name? (car d))
                                 (not (reserved-namespace? (car d)))
                                 (package-source-datum? (cadr d)))
                      (bad (string-append "expected a " what " ((owner pkg) <source>)") d))
                    (when (equal? (car d) name)
                      (bad (string-append "a package cannot " what " itself") name))
                    (let ((selected (source-selected-package (cadr d))))
                      (when (and selected (not (equal? selected (car d))))
                        (bad (string-append what " source selects another package than named") (car d) selected)))
                    (cons (car d) (cadr d)))
                  clause)))
        (distinct! (string-append what " declared twice") (map car entries))
        entries))

    (define (dependencies-from-sources root sources)
      (map (lambda (entry)
             (let ((dep (car entry))
                   (src (cdr entry)))
               (if (eq? 'path (car src))
                   (cons dep (path-join root (cadr src)))
                   (cons dep src))))
           sources))

    (define (valid-key-seq? s)
      (and (string? s) (positive? (string-length s))
           (every (lambda (k) (positive? (string-length k))) (string-split s " "))))

    (define (modified-or-special-key? k)
      (or (string-prefix? "C-" k)
          (string-prefix? "M-" k)
          (string-prefix? "s-" k)
          (string-prefix? "H-" k)
          (and (>= (string-length k) 3) (string-prefix? "<" k) (string-suffix? ">" k))
          (and (>= (string-length k) 2) (char=? (string-ref k 0) #\F)
               (every char-numeric? (cdr (string->list k))))))

    (define (valid-first-key? profile k)
      (if (eq? profile 'emacs)
          (modified-or-special-key? k)
          (or (member k '("SPC" "[" "]" "g" "z"))
              (modified-or-special-key? k))))

    (define (seq-prefix? a b)
      (and (< (length a) (length b))
           (let loop ((a a) (b b))
             (or (null? a) (and (string=? (car a) (car b)) (loop (cdr a) (cdr b)))))))

    (define (check-option! o)
      (unless (and (list? o) (>= (length o) 3) (symbol? (car o)))
        (bad "expected option (NAME DEFAULT \"doc\" [#:type S] [#:directory-safe B] [#:user-only B] [#:merge M])" o))
      (if (and (= (length o) 4) (string? (cadddr o)) (not (string? (caddr o))))
          ;; Legacy 4-tuple: (NAME DEFAULT SCHEMA "doc").
          (unless (and (schema? (caddr o)) (valid? (caddr o) (cadr o)))
            (bad "invalid option schema or default" o))
          (begin
            (unless (string? (caddr o))
              (bad "expected option docstring" o))
            (let loop ((rest (cdddr o)) (seen '()) (type 'any) (dir-safe #f) (user-only #f) (merge 'replace))
              (cond ((null? rest)
                     (when (and user-only dir-safe) (bad "option cannot be both #:user-only and #:directory-safe" (car o)))
                     (unless (valid? type (cadr o)) (bad "option default does not satisfy its schema" (car o))))
                    ((null? (cdr rest)) (bad "option keyword missing value" (car o) (car rest)))
                    ((memq (car rest) seen) (bad "duplicate option keyword" (car o) (car rest)))
                    ((eq? (car rest) #:type)
                     (unless (schema? (cadr rest)) (bad "invalid option #:type schema" (car o) (cadr rest)))
                     (loop (cddr rest) (cons #:type seen) (cadr rest) dir-safe user-only merge))
                    ((eq? (car rest) #:directory-safe)
                     (unless (boolean? (cadr rest)) (bad "#:directory-safe must be a boolean in manifest" (car o) (cadr rest)))
                     (loop (cddr rest) (cons #:directory-safe seen) type (cadr rest) user-only merge))
                    ((eq? (car rest) #:user-only)
                     (unless (boolean? (cadr rest)) (bad "#:user-only must be a boolean in manifest" (car o) (cadr rest)))
                     (loop (cddr rest) (cons #:user-only seen) type dir-safe (cadr rest) merge))
                    ((eq? (car rest) #:merge)
                     (unless (memq (cadr rest) '(replace json-object)) (bad "#:merge must be replace or json-object" (car o) (cadr rest)))
                     (loop (cddr rest) (cons #:merge seen) type dir-safe user-only (cadr rest)))
                    (else (bad "unknown option keyword" (car o) (car rest))))))))

    (define (check-mode! m)
      (unless (and (list? m) (>= (length m) 2) (symbol? (car m)) (string? (cadr m)))
        (bad "expected mode (NAME \"doc\" [#:parent P] [#:files (\".ext\" ...)] [#:visit B])" m))
      (let loop ((rest (cddr m)) (seen '()) (files '()))
        (cond ((null? rest) files)
              ((null? (cdr rest)) (bad "mode keyword missing value" (car m) (car rest)))
              ((memq (car rest) seen) (bad "duplicate mode keyword" (car m) (car rest)))
              ((eq? (car rest) #:parent)
               (unless (symbol? (cadr rest)) (bad "mode #:parent must be a symbol" (car m) (cadr rest)))
               (loop (cddr rest) (cons #:parent seen) files))
              ((eq? (car rest) #:files)
               (unless (and (list? (cadr rest)) (every (lambda (s) (and (string? s) (positive? (string-length s)))) (cadr rest)))
                 (bad "mode #:files must be a list of non-empty strings" (car m) (cadr rest)))
               (loop (cddr rest) (cons #:files seen) (cadr rest)))
              ((eq? (car rest) #:visit)
               (unless (boolean? (cadr rest)) (bad "mode #:visit must be a boolean" (car m) (cadr rest)))
               (loop (cddr rest) (cons #:visit seen) files))
              (else (bad "unknown mode keyword" (car m) (car rest))))))

    (define (check-actions! actions)
      (let ((pairs '()) (defaults '()))
        (for-each
          (lambda (grp)
            (unless (and (list? grp) (>= (length grp) 2) (symbol? (car grp)))
              (bad "expected action group (KIND (NAME \"doc\" [#:key K] [#:default B] [#:interactive B]) ...)" grp))
            (let ((kind (car grp)))
              (for-each
                (lambda (a)
                  (unless (and (list? a) (>= (length a) 2) (symbol? (car a)) (string? (cadr a)))
                    (bad "expected action (NAME \"doc\" [#:key K] [#:default B] [#:interactive B])" a))
                  (set! pairs (cons (cons kind (car a)) pairs))
                  (let loop ((rest (cddr a)) (seen '()))
                    (cond ((null? rest) #t)
                          ((null? (cdr rest)) (bad "action keyword missing value" (car a) (car rest)))
                          ((memq (car rest) seen) (bad "duplicate action keyword" (car a) (car rest)))
                          ((eq? (car rest) #:key)
                           (unless (and (string? (cadr rest)) (positive? (string-length (cadr rest))))
                             (bad "action #:key must be a non-empty string" (car a) (cadr rest)))
                           (loop (cddr rest) (cons #:key seen)))
                          ((eq? (car rest) #:default)
                           (unless (boolean? (cadr rest)) (bad "action #:default must be a boolean" (car a) (cadr rest)))
                           (when (cadr rest) (set! defaults (cons kind defaults)))
                           (loop (cddr rest) (cons #:default seen)))
                          ((eq? (car rest) #:interactive)
                           (unless (boolean? (cadr rest)) (bad "action #:interactive must be a boolean" (car a) (cadr rest)))
                           (loop (cddr rest) (cons #:interactive seen)))
                          (else (bad "unknown action keyword" (car a) (car rest))))))
                (cdr grp))))
          actions)
        (distinct! "action declared twice" pairs)
        (distinct! "multiple default actions for kind" defaults)))

    (define (check-keys! keys targets)
      (unless (list? keys) (bad "expected (keys (emacs ...) (modal ...))" keys))
      (let ((profiles '()))
        (for-each
          (lambda (block)
            (unless (and (list? block) (pair? block) (memq (car block) '(emacs modal)))
              (bad "expected (emacs ...) or (modal ...) inside keys" block))
            (set! profiles (cons (car block) profiles))
            (let ((bindings '()) (prefixes '()))
              (for-each
                (lambda (e)
                  (cond ((and (list? e) (= 3 (length e)) (eq? (car e) 'prefix))
                         (unless (and (valid-key-seq? (cadr e)) (string? (caddr e)) (positive? (string-length (caddr e))))
                           (bad "expected (prefix \"KEYS\" \"label\")" e))
                         (set! prefixes (cons (cadr e) prefixes)))
                        ((and (list? e) (= 2 (length e)) (string? (car e)) (symbol? (cadr e)))
                         (unless (valid-key-seq? (car e)) (bad "invalid key sequence" e))
                         (unless (valid-first-key? (car block) (car (string-split (car e) " ")))
                           (bad "global key cannot start with a plain typing key" (car block) e))
                         (unless (memq (cadr e) targets) (bad "key target not declared by this package" e))
                         (set! bindings (cons (car e) bindings)))
                        (else (bad "expected (\"KEYS\" command) or (prefix \"KEYS\" \"label\")" e))))
                (cdr block))
              (distinct! "key bound twice" bindings)
              (distinct! "prefix named twice" prefixes)
              (let ((seqs (map (lambda (s) (cons s (string-split s " "))) bindings)))
                (for-each
                  (lambda (a)
                    (for-each
                      (lambda (b)
                        (when (seq-prefix? (cdr a) (cdr b))
                          (bad "key sequence conflicts with prefix" (car a) (car b))))
                      seqs))
                  seqs)
                (for-each
                  (lambda (p)
                    (let ((pk (string-split p " ")))
                      (unless (any (lambda (b) (seq-prefix? pk (cdr b))) seqs)
                        (bad "prefix label does not match any key in this block" p))))
                  prefixes))))
          keys)
        (distinct! "keymap profile given twice" profiles)))

    (define (editor root clause)
      (unless (and (pair? clause) (string? (car clause)))
        (bad "expected (editor \"entry.scm\" (commands ...) ...)"))
      (let* ((parts (cdr clause))
             (part (lambda (head)
                     (let ((found (filter (lambda (p) (and (pair? p) (eq? (car p) head))) parts)))
                       (when (pair? (if (pair? found) (cdr found) '())) (bad "given twice" head))
                       (and (pair? found) (cdar found)))))
             (commands (or (part 'commands) '()))
             (options (or (part 'options) '()))
             (modes (or (part 'modes) '()))
             (actions (or (part 'actions) '()))
             (keys (or (part 'keys) '())))
        (unless (every (lambda (p) (and (list? p) (pair? p) (memq (car p) '(commands options modes actions keys)))) parts)
          (bad "expected (commands ...), (options ...), (modes ...), (actions ...) or (keys ...) after the editor's entry"))
        (unless (or (pair? commands) (pair? modes) (pair? actions))
          (bad "expected at least one of commands, modes, or actions"))
        (unless (and (list? commands)
                     (every (lambda (c) (and (list? c) (= 2 (length c)) (symbol? (car c)) (string? (cadr c)))) commands))
          (bad "expected commands, each (NAME \"documentation\")"))
        (distinct! "command declared twice" (map car commands))
        (unless (list? options) (bad "expected options list"))
        (for-each check-option! options)
        (distinct! "option declared twice" (map car options))
        (unless (list? modes) (bad "expected modes list"))
        (let ((suffixes (append-map check-mode! modes)))
          (distinct! "mode declared twice" (map car modes))
          (distinct! "mode file suffix declared twice" suffixes)
          (distinct! "mode also listed as command" (append (map car commands) (map car modes))))
        (unless (list? actions) (bad "expected actions list"))
        (check-actions! actions)
        (check-keys! keys (append (map car commands) (map car modes)))
        (list (contained root (car clause)) commands options modes actions keys)))

    (define (cloud root clause)
      (unless (and (pair? clause) (string? (car clause)))
        (bad "expected (cloud \"entry.scm\" [(bindings (NAME kv|secret|text) ...)])"))
      (let* ((parts (cdr clause))
             (found (filter (lambda (p) (and (pair? p) (eq? (car p) 'bindings))) parts)))
        (unless (every (lambda (p) (and (pair? p) (list? p) (eq? (car p) 'bindings))) parts)
          (bad "expected (bindings ...) after the cloud entry"))
        (when (and (pair? found) (pair? (cdr found))) (bad "given twice" 'bindings))
        (let ((bindings (if (pair? found) (cdar found) '())))
          (unless (every (lambda (b)
                           (and (list? b) (= 2 (length b)) (symbol? (car b))
                                (symbol? (cadr b)) (memq (cadr b) '(kv secret text))))
                         bindings)
            (bad "expected bindings, each (NAME kv|secret|text)"))
          (distinct! "binding declared twice" (map car bindings))
          (list (contained root (car clause)) bindings))))

    (define (read-package-manifest directory)
      "Return the manifest of the package in DIRECTORY, read as data.
Nothing in it is evaluated and no other file is read: its entry must
exist inside the package, its dependencies need not be there yet. It
is an error if the manifest is missing or is not one."
      (let* ((found (or (%package-manifest directory) (bad "none to read in" directory)))
             (root (car found))
             (d (one-datum (cadr found))))
        (unless (and (list? d) (pair? d) (pair? (cdr d)) (eq? (car d) 'package) (package-name? (cadr d)))
          (bad "expected (package (OWNER PKG) clause ...)"))
        (let* ((name (cadr d))
               ;; Shorthand: (package (OWNER PKG) ENTRY COMMANDS OPTIONS).
               (clauses (if (and (pair? (cddr d)) (string? (caddr d)))
                            (if (and (= 5 (length d)) (list? (cadddr d)) (list? (list-ref d 4)))
                                `((editor ,(caddr d) (commands ,@(cadddr d)) (options ,@(list-ref d 4))))
                                (bad "expected (package (OWNER PKG) \"entry.scm\" (COMMAND ...) (OPTION ...))"))
                            (cddr d)))
               (clause (lambda (head)
                         (let ((found (assq head clauses))) (and found (cdr found))))))
          (unless (every (lambda (c) (and (pair? c) (list? c) (memq (car c) '(version techne description depends override editor cloud)))) clauses)
            (bad "unknown manifest clause"
                 (map (lambda (c) (if (pair? c) (car c) c)) clauses)))
          (distinct! "clause given twice" (map car clauses))
          (let* ((dep-sources (source-entries "dependency" name (or (clause 'depends) '())))
                 (deps (dependencies-from-sources root dep-sources))
                 (overrides (source-entries "override" name (or (clause 'override) '()))))
            (%manifest name
                       (and (clause 'version) (version-clause "version" (clause 'version)))
                       (and (clause 'techne) (version-clause "techne" (clause 'techne)))
                       (and (clause 'description) (description-clause (clause 'description)))
                       root
                       deps
                       dep-sources
                       overrides
                       (and (clause 'editor) (editor root (clause 'editor)))
                       (and (clause 'cloud) (cloud root (clause 'cloud))))))))

    (define (read-file-bytes path)
      (let ((port (open-binary-input-file path)))
        (dynamic-wind
          (lambda () #f)
          (lambda ()
            (let ((out (open-output-bytevector)))
              (let loop ()
                (let ((chunk (read-bytevector 65536 port)))
                  (unless (eof-object? chunk)
                    (write-bytevector chunk out)
                    (loop))))
              (get-output-bytevector out)))
          (lambda () (close-input-port port)))))

    (define (directory-tree-sha256 directory)
      "Return the canonical 64-hex SHA-256 tree digest of DIRECTORY.
Regular files are walked recursively in sorted UTF-8 relative POSIX path
order, excluding hidden files and directories whose path component begins
with `.` (including `.git`, `.jj`, `.secrets.scm`, and `.DS_Store`).
Symlinks and non-regular files are rejected. Each regular file is hashed
as \"F <relpath>\\0<byte-len>\\0<file-bytes>\\n\"."
      (let* ((root (file-truename directory))
             (attrs (file-attributes root)))
        (unless (and attrs (eq? 'directory (car attrs)))
          (error "Not a directory" directory))
        (let ((files '()))
          (let walk ((dir root) (prefix ""))
            (for-each
              (lambda (raw)
                (let ((name (if (string-suffix? "/" raw)
                                (substring raw 0 (- (string-length raw) 1))
                                raw)))
                  (unless (string-prefix? "." name)
                    (let* ((rel (if (string=? prefix "") name (string-append prefix "/" name)))
                           (full (path-join dir name))
                           (a (file-attributes full))
                           (kind (and a (car a))))
                      (cond ((eq? kind 'symlink)
                             (error "Symlink not allowed in package tree" rel))
                            ((eq? kind 'directory)
                             (walk full rel))
                            ((eq? kind 'file)
                             (set! files (cons (cons rel full) files)))
                            (else
                             (error "Unsupported file type in package tree" rel)))))))
              (directory-list dir)))
          (let ((sorted (sort files (lambda (a b) (string<? (car a) (car b)))))
                (out (open-output-bytevector)))
            (for-each
              (lambda (entry)
                (let* ((rel (car entry))
                       (bytes (read-file-bytes (cdr entry))))
                  (write-bytevector (string->utf8 "F ") out)
                  (write-bytevector (string->utf8 rel) out)
                  (write-u8 0 out)
                  (write-bytevector (string->utf8 (number->string (bytevector-length bytes))) out)
                  (write-u8 0 out)
                  (write-bytevector bytes out)
                  (write-u8 10 out)))
              sorted)
            (hex-encode (sha-256 (get-output-bytevector out)))))))

    (define (package-tree-sha256 directory)
      "Return the canonical tree-sha256 digest of the package in DIRECTORY."
      (directory-tree-sha256 directory))

    ;; The manifest of each directory used.
    (define used (make-hash-table equal?))
    ;; The directory each package name was used from.
    (define names (make-hash-table equal?))

    ;; The manifests of the package in ROOT and of those it depends on
    ;; that are not used yet, each after the ones it depends on. Everything
    ;; is checked here and nothing changed: a package set that cannot be
    ;; used leaves no part of itself behind. With WITHIN, a directory, none
    ;; of them may be outside it.
    (define (unused-closure root within)
      (let ((found '())
            ;; The packages known already whose dependencies were looked
            ;; at: once each, however many depend on them.
            (walked (make-hash-table equal?)))
        (define (check-within! root)
          (unless (or (not within) (equal? root within) (string-prefix? (string-append within "/") root))
            (error "A package depends on one outside its repository" root within)))
        (define (manifest-at root)
          (or (hash-table-ref/default used root #f)
              (let ((new (assoc root found))) (and new (cdr new)))))
        ;; ABOVE: the packages depending on this one that are being
        ;; visited, each (directory . name), not in FOUND yet.
        (define (check-name! m above)
          (let* ((name (manifest-name m))
                 (dir (manifest-directory m))
                 (same (filter (lambda (entry) (equal? name (manifest-name (cdr entry)))) found))
                 (visiting (filter (lambda (entry) (equal? name (cdr entry))) above))
                 (other (or (hash-table-ref/default names name #f) (and (pair? same) (caar same))
                            (and (pair? visiting) (caar visiting))))
                 ;; Asked now: refused when the libraries are provided, a
                 ;; set of packages would be left half made known.
                 (conflict (%library-conflict name (library-directory m))))
            (when (memq (car name) '(scheme srfi))
              (error "A package cannot take the reserved owner name" name))
            (when (and other (not (equal? other dir)))
              (error "Another directory holds a package of this name" name other dir))
            (when conflict
              (error (string-append "A package's libraries cannot be found in its directory: " conflict) name dir))))
        (define (visit root above)
          (when (assoc root above)
            (error "Packages depend on each other in a circle" (reverse (cons root (map car above)))))
          (check-within! root)
          ;; One known already was not held to WITHIN when it was made
          ;; known: what it depends on is looked at now.
          (let ((known (hash-table-ref/default used root #f)))
            (when (and known within (not (hash-table-ref/default walked root #f)))
              (for-each (lambda (dependency)
                          (when (string? (cdr dependency))
                            (let ((dir (%loadable-path (cdr dependency))))
                              (when dir (visit dir (cons (cons root (manifest-name known)) above))))))
                        (manifest-dependencies known))
              (hash-table-set! walked root #t)))
          (or (manifest-at root)
              (let ((m (read-package-manifest root)))
                (check-name! m above)
                (for-each (lambda (dependency)
                            (unless (string? (cdr dependency))
                              (error "Git dependency requires techne.lock (run `techne lock` and `techne run --locked`)"
                                     (car dependency) (cdr dependency)))
                            (unless (%loadable-path (path-join (cdr dependency) package-manifest-file))
                              (error "No package where a dependency says" (car dependency) (cdr dependency)))
                            (let ((name (manifest-name (visit (%loadable-path (cdr dependency))
                                                              (cons (cons root (manifest-name m)) above)))))
                              (unless (equal? name (car dependency))
                                (error "A dependency names another package than its directory holds" (car dependency) name))))
                          (manifest-dependencies m))
                (set! found (cons (cons root m) found))
                m)))
        (visit root '())
        (reverse (map cdr found))))

    ;; Where the libraries of the package of manifest M are, or would be.
    (define (library-directory m)
      (let ((lib (path-join (manifest-directory m) "lib")))
        (or (%loadable-path lib) lib)))

    (define (resolved directory)
      (or (%loadable-path directory) (error "No package directory at" directory)))

    (define (package-closure directory #:within [within #f])
      "Return the manifests `use-package-directory!` would make known.
They are those of the package in DIRECTORY and of the packages it
depends on that are not known yet, each after the ones it depends on:
none, if DIRECTORY's is known. Everything that procedure checks is
checked, WITHIN as it takes it, and nothing is changed."
      (let ((root (resolved directory)))
        (if (and (hash-table-ref/default used root #f) (not within))
            '()
            (unused-closure root (and within (resolved within))))))

    (define (register-package-world! manifests)
      "Register MANIFESTS (a list of resolved package manifests) atomically.
All conflicts are checked before anything changes: reserved namespaces,
duplicate package identities pointing to different directories, and VM
library provider collisions. Each manifest's libraries and declared
direct imports are then wired into the VM."
      (let ((batch (make-hash-table equal?)))
        (for-each
          (lambda (m)
            (let* ((name (manifest-name m))
                   (dir (manifest-directory m))
                   (existing (or (hash-table-ref/default names name #f)
                                 (hash-table-ref/default batch name #f)))
                   (conflict (%library-conflict name (library-directory m))))
              (when (reserved-namespace? name)
                (error "A package cannot take a reserved library namespace" name))
              (when (and existing (not (equal? existing dir)))
                (error "Another directory holds a package of this name" name existing dir))
              (when conflict
                (error (string-append "A package's libraries cannot be found in its directory: " conflict) name dir))
              (hash-table-set! batch name dir)))
          manifests)
        (for-each
          (lambda (m)
            (let ((dir (manifest-directory m))
                  (name (manifest-name m)))
              (%provide-libraries! name (library-directory m))
              (%package-imports! dir name (cons name (map car (manifest-dependency-sources m))))
              (hash-table-set! names name dir)
              (hash-table-set! used dir m)))
          manifests)
        manifests))

    (define (use-package-directory! directory #:within [within #f])
      "Make the package in DIRECTORY known here; return its manifest.
Its libraries, those under its `lib` directory, whose names begin with
its own, are found there from now on and nowhere else, and so are those
of the packages it depends on, and of theirs. Its files import, of the
libraries packages provide, only its own and those of the packages it
depends on itself: what it needs is what its manifest says. No code is
loaded. It is an error, and nothing changes, if another directory holds
a package of the same name, if a dependency is missing or is another
package than the one named, if packages depend on each other in a
circle, or, with WITHIN, a directory, if one of them is outside it (a
repository's packages depend on each other, not on what is beside it)."
      (let ((root (resolved directory)))
        ;; Nothing to make known of a package known already, which is
        ;; held to WITHIN all the same.
        (register-package-world! (package-closure root #:within within))
        (hash-table-ref/default used root #f)))

    (define (package-directories root)
      "Return the directories under ROOT holding a package, relative to it.
ROOT's own is \"\", and then the only one: a package's directory is not
searched for others. Directories whose names begin with a dot and
symbolic links are not searched, nor those more than four below ROOT."
      (let walk ((relative "") (depth 0))
        (let* ((dir (path-join root relative))
               (manifest-attrs (file-attributes (path-join dir package-manifest-file))))
          (cond ((and manifest-attrs (eq? (car manifest-attrs) 'file)) (list relative))
                ((= depth 4) '())
                (else
                 (append-map (lambda (entry)
                               (let ((name (if (string-suffix? "/" entry)
                                               (substring entry 0 (- (string-length entry) 1))
                                               entry)))
                                 (if (not (string-prefix? "." name))
                                     (let ((attrs (file-attributes (path-join dir name))))
                                       (if (and attrs (eq? (car attrs) 'directory))
                                           (walk (path-join relative name) (+ depth 1))
                                           '()))
                                     '())))
                             (directory-list dir)))))))))
