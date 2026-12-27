(define-record-type git-ref (%ref kind value) git-ref?
  (kind git-ref-kind) (value git-ref-value))
(define-record-type package-source (%source kind url ref package) package-source?
  (kind package-source-kind) (url package-source-url) (ref package-source-ref)
  ;; The package wanted of a repository holding several, a (owner pkg) list, or #f.
  (package package-source-package))
(define-record-type recipe (%recipe name source) recipe?
  (name recipe-name) (source recipe-source))
(define catalog (make-hash-table equal?))

(define (component? s)
  (and (string? s) (positive? (string-length s)) (not (member s '("." "..")))
       (every (lambda (c) (or (char-alphabetic? c) (char-numeric? c) (memv c '(#\- #\_ #\.)))) (string->list s))))
(define (parse-ref ref)
  (unless (and (list? ref) (= 2 (length ref)) (string? (cadr ref))
               (case (car ref)
                 ((branch tag) (every component? (string-split (cadr ref) "/")))
                 ((commit) (oid? (cadr ref))) (else #f)))
    (error "Expected (branch name), (tag name) or (commit full-object-id)" ref))
  (%ref (car ref) (cadr ref)))
(define (parse-package-source datum)
  "Validate DATUM and return a package source without network access."
  (unless (and (list? datum) (memv (length datum) '(2 3 4)) (string? (cadr datum)))
    (error "Expected (github owner/repo [ref] [(package (owner pkg))]), (git https-url ...) or (local absolute-repo ...)" datum))
  (let* ((kind (car datum)) (s (cadr datum))
         (url (case kind
                ((github) (unless (let ((parts (string-split s "/"))) (and (= 2 (length parts)) (every component? parts)))
                            (error "Expected a GitHub owner/repo" s))
                          (string-append "https://github.com/" s ".git"))
                ((git) (unless (and (string-prefix? "https://" s) (> (string-length s) 8)) (error "Expected HTTPS Git URL")) s)
                ((local) (unless (path-absolute? s) (error "Expected absolute repository path" s)) s)
                (else (error "Unknown package source" kind)))))
    ;; After the place: a revision, and the package wanted, in either order.
    (let* ((package? (lambda (e) (and (pair? e) (eq? (car e) 'package))))
           (packages (filter package? (cddr datum)))
           (refs (remove package? (cddr datum))))
      (when (or (pair? (if (pair? packages) (cdr packages) '())) (pair? (if (pair? refs) (cdr refs) '())))
        (error "Expected at most one revision and one (package (owner pkg))" datum))
      (for-each (lambda (p)
                  (unless (and (list? p) (= 2 (length p)) (package-name? (cadr p)))
                    (error "Expected (package (owner pkg))" p)))
                packages)
      (%source kind url (and (pair? refs) (parse-ref (car refs))) (and (pair? packages) (cadr (car packages)))))))
(define (register-package-recipe! datum)
  "Register catalog entry DATUM without fetching.
DATUM has the form (recipe (owner pkg) source)."
  (unless (and (list? datum) (= 3 (length datum)) (eq? 'recipe (car datum)) (package-name? (cadr datum)))
    (error "Invalid recipe" datum))
  (let ((wanted (package-source-package (parse-package-source (caddr datum)))))
    (when (and wanted (not (equal? wanted (cadr datum)))) (error "Recipe names another package than its source" (cadr datum) wanted)))
  (hash-table-set! catalog (cadr datum) (%recipe (cadr datum) (caddr datum))))

;; --- Domain records & single per-directory wired state ---

(define world-format-version 1)
(define profile-format-version 1)

(define-record-type world
  (make-world id roots lockfile)
  world?
  (id world-id)
  (roots world-roots)
  (lockfile world-lockfile))

(define-record-type profile-state
  (%make-profile-state active previous staged)
  profile-state?
  (active profile-active)
  (previous profile-previous)
  (staged profile-staged))

;; Normalize invariants: staged == active and previous == active are unrepresentable.
(define (make-profile-state active previous staged)
  (%make-profile-state
    active
    (and previous (not (and active (string=? previous active))) previous)
    (and staged (not (and active (string=? staged active))) staged)))

(define-record-type live-entry
  (make-live-entry hash manifest root?)
  live-entry?
  (hash live-entry-hash)
  (manifest live-entry-manifest)
  (root? live-entry-root?))

;; Single source of truth for what is wired in this VM:
;;   canonical-dir -> (hash-table package-name -> live-entry)
;; Wiring only ever grows within a VM, so every transition and pending-restart
;; check is derived purely from comparing `wired-of dir` against a target world.
(define wired-by-dir (make-hash-table equal?))

(define (wired-of dir)
  (or (hash-table-ref/default wired-by-dir dir #f)
      (let ((ht (make-hash-table equal?)))
        (hash-table-set! wired-by-dir dir ht)
        ht)))

(define (dir-wired-root-manifests dir)
  (filter-map (lambda (entry) (and (live-entry-root? entry) (live-entry-manifest entry)))
              (hash-table-values (wired-of dir))))

(define (other-dir-wired-root-manifests dir)
  (let ((acc '()))
    (hash-table-for-each
      (lambda (d ht)
        (unless (string=? d dir)
          (for-each (lambda (entry)
                      (when (live-entry-root? entry)
                        (set! acc (cons (live-entry-manifest entry) acc))))
                    (hash-table-values ht))))
      wired-by-dir)
    acc))

(define (wired-in-other-dir? dir name)
  (let ((found #f))
    (hash-table-for-each
      (lambda (d ht)
        (when (and (not found) (not (string=? d dir)))
          (let ((e (hash-table-ref/default ht name #f)))
            (when e (set! found e)))))
      wired-by-dir)
    found))

;; --- Pure transition planner ---

;; Compare DIR's wired table against TARGET-ROOTS and TARGET-LF.
;; Returns 'same, (extend ADDED-NAMES), or (rebuild REASONS).
(define (world-transition wired target-roots target-lf)
  (let ((target-map (make-hash-table equal?))
        (target-root-set (make-hash-table equal?))
        (reasons '())
        (added '()))
    (when target-lf
      (for-each (lambda (p) (hash-table-set! target-map (locked-package-name p) (locked-package-tree-sha256 p)))
                (lockfile-packages target-lf)))
    (for-each (lambda (r) (hash-table-set! target-root-set (car r) #t)) target-roots)
    (hash-table-for-each
      (lambda (name entry)
        (let ((new-hash (hash-table-ref/default target-map name #f)))
          (cond ((not new-hash)
                 (set! reasons (cons (list 'removed name) reasons)))
                ((not (string=? (live-entry-hash entry) new-hash))
                 (set! reasons (cons (list 'changed name) reasons)))
                ((and (live-entry-root? entry)
                      (not (hash-table-ref/default target-root-set name #f)))
                 (set! reasons (cons (list 'removed-root name) reasons))))))
      wired)
    (if (pair? reasons)
        (list 'rebuild (sort reasons (lambda (a b) (package-name<? (cadr a) (cadr b)))))
        (begin
          (hash-table-for-each
            (lambda (name _hash)
              (let ((entry (hash-table-ref/default wired name #f)))
                (unless entry
                  (set! added (cons name added)))))
            target-map)
          (hash-table-for-each
            (lambda (name _present)
              (let ((entry (hash-table-ref/default wired name #f)))
                (when (and (or (not entry) (not (live-entry-root? entry)))
                           (not (member name added)))
                  (set! added (cons name added)))))
            target-root-set)
          (if (pair? added)
              (list 'extend (sort added package-name<?))
              'same)))))

(define (world-transition-to wired w)
  (if w
      (world-transition wired (world-roots w) (world-lockfile w))
      (world-transition wired '() #f)))

(define (rebuild-transition? tr)
  (and (pair? tr) (eq? (car tr) 'rebuild)))

(define (restart-pending? dir active-w)
  (and active-w (rebuild-transition? (world-transition-to (wired-of dir) active-w))))

;; --- Paths, OS file lock, world & profile persistence ---

(define (canonical-dir dir create?)
  (when create? (make-directory dir))
  (if (file-exists? dir) (file-truename dir) dir))

(define (resolve-install-dirs directory store #:create? [create? #f])
  (let* ((raw-dir (or directory (packages-data-dir)))
         (dir (canonical-dir raw-dir create?))
         (sdir (or store
                   (if directory
                       (path-join dir "store")
                       (package-store-dir)))))
    (values dir sdir)))

(define (worlds-dir dir) (path-join dir "worlds"))
(define (world-file-path dir id) (path-join (worlds-dir dir) (string-append id ".scm")))
(define (profile-path dir) (path-join dir "profile.scm"))
(define (legacy-world-lock-path dir) (path-join dir "world.lock"))
(define (legacy-installed-roots-path dir) (path-join dir "installed.scm"))

(define (text-sha256-hex text) (hex-encode (sha-256 text)))

(define (one-datum-from-string text label)
  (let* ((p (open-input-string text))
         (d (read p)))
    (unless (and (not (eof-object? d)) (eof-object? (read p)))
      (error "Expected one datum" label))
    d))

(define (one-datum file)
  (one-datum-from-string (call-with-input-file file read-string-all) file))

(define (strip-package-clause datum)
  (remove (lambda (e) (and (pair? e) (eq? (car e) 'package))) datum))

(define (with-package-clause datum name)
  (if (any (lambda (e) (and (pair? e) (eq? (car e) 'package))) (cddr datum))
      datum
      (append datum (list (list 'package name)))))

(define (parse-root-entry entry)
  (unless (and (list? entry) (= 3 (length entry)) (eq? 'root (car entry))
               (package-name? (cadr entry)) (package-source-datum? (caddr entry)))
    (error "Invalid root entry" entry))
  (cons (cadr entry) (caddr entry)))

(define (read-legacy-installed-roots dir)
  (let ((path (legacy-installed-roots-path dir)))
    (if (not (file-exists? path))
        '()
        (let ((d (one-datum path)))
          (unless (and (list? d) (pair? d) (eq? 'installed (car d)))
            (error "Invalid installed.scm" path))
          (map parse-root-entry (cdr d))))))

(define (read-legacy-world-lock dir)
  (let ((path (legacy-world-lock-path dir)))
    (and (file-exists? path) (read-lockfile path))))

(define (write-world! dir roots lf)
  (let* ((effective-lf (or lf (make-lockfile default-techne-version '())))
         (sorted (sort roots (lambda (a b) (package-name<? (car a) (car b)))))
         (text (call-with-output-string
                 (lambda (port)
                   (display "(world\n" port)
                   (display "  (world-version " port) (write world-format-version port) (display ")\n" port)
                   (display "  (roots" port)
                   (for-each (lambda (r)
                               (display "\n    (root " port) (write (car r) port)
                               (display " " port) (write (cdr r) port) (display ")" port))
                             sorted)
                   (display ")\n  " port)
                   (display (format-lockfile effective-lf) port)
                   (display ")\n" port))))
         (id (text-sha256-hex text)))
    (make-directory (worlds-dir dir))
    (replace-file (world-file-path dir id) text)
    (make-world id sorted effective-lf)))

(define (read-world dir id)
  (unless (sha256-hex? id)
    (error "Invalid world id" id))
  (let ((path (world-file-path dir id)))
    (unless (file-exists? path)
      (error "Missing world file" path))
    (let* ((raw (call-with-input-file path read-string-all))
           (actual (text-sha256-hex raw)))
      (unless (string=? actual id)
        (error "Corrupted world file (sha256 mismatch)" path id actual))
      (let ((d (one-datum-from-string raw path)))
        (unless (and (list? d) (= 4 (length d)) (eq? 'world (car d)))
          (error "Invalid world file" path))
        (let ((ver (cadr d))
              (roots-clause (caddr d))
              (lock-clause (cadddr d)))
          (unless (and (list? ver) (= 2 (length ver)) (eq? 'world-version (car ver))
                       (equal? (cadr ver) world-format-version))
            (error "Unsupported world-version" ver))
          (unless (and (list? roots-clause) (pair? roots-clause) (eq? 'roots (car roots-clause)))
            (error "Invalid roots clause in world file" path))
          (make-world id (map parse-root-entry (cdr roots-clause)) (parse-lockfile lock-clause)))))))

(define (read-world-maybe dir id) (and id (read-world dir id)))
(define (valid-world-ref? x) (or (not x) (sha256-hex? x)))

(define (read-profile-file dir)
  (let ((path (profile-path dir)))
    (if (not (file-exists? path))
        #f
        (let ((d (one-datum path)))
          (unless (and (list? d) (= 5 (length d)) (eq? 'profile (car d)))
            (error "Invalid profile.scm" path))
          (let ((ver (list-ref d 1))
                (act (list-ref d 2))
                (prev (list-ref d 3))
                (stg (list-ref d 4)))
            (unless (and (list? ver) (= 2 (length ver)) (eq? 'profile-version (car ver))
                         (equal? (cadr ver) profile-format-version)
                         (list? act) (= 2 (length act)) (eq? 'active (car act)) (valid-world-ref? (cadr act))
                         (list? prev) (= 2 (length prev)) (eq? 'previous (car prev)) (valid-world-ref? (cadr prev))
                         (list? stg) (= 2 (length stg)) (eq? 'staged (car stg)) (valid-world-ref? (cadr stg)))
              (error "Invalid profile.scm clauses" path))
            (make-profile-state (cadr act) (cadr prev) (cadr stg)))))))

(define (write-profile! dir prof)
  (let ((active (profile-active prof))
        (previous (profile-previous prof))
        (staged (profile-staged prof)))
    (unless (and (valid-world-ref? active) (valid-world-ref? previous) (valid-world-ref? staged))
      (error "Invalid profile world id" active previous staged))
    (replace-file (profile-path dir)
                  (call-with-output-string
                    (lambda (port)
                      (display "(profile\n" port)
                      (display "  (profile-version " port) (write profile-format-version port) (display ")\n" port)
                      (display "  (active " port) (write active port) (display ")\n" port)
                      (display "  (previous " port) (write previous port) (display ")\n" port)
                      (display "  (staged " port) (write staged port) (display "))\n" port))))
    prof))

(define (has-legacy-files? dir)
  (or (file-exists? (legacy-world-lock-path dir))
      (file-exists? (legacy-installed-roots-path dir))))

;; Shared graph closure over LF: returns list of locked-package records reachable
;; from ROOT-NAMES. Raises if a root or dependency is missing.
(define (lockfile-closure lf root-names)
  (let ((by-name (make-hash-table equal?))
        (keep (make-hash-table equal?)))
    (when lf
      (for-each (lambda (p) (hash-table-set! by-name (locked-package-name p) p))
                (lockfile-packages lf)))
    (define (mark! name)
      (unless (hash-table-ref/default keep name #f)
        (let ((p (hash-table-ref/default by-name name #f)))
          (unless p (error "Installed root missing from lockfile" name))
          (hash-table-set! keep name p)
          (for-each mark! (locked-package-depends p)))))
    (for-each mark! root-names)
    (hash-table-values keep)))

(define (prune-lockfile-to-roots lf roots)
  (make-lockfile (if lf (lockfile-techne lf) default-techne-version)
                 (if (or (not lf) (null? roots))
                     '()
                     (lockfile-closure lf (map car roots)))))

(define (lockfile-without-root lf roots drop-name)
  (if (not lf)
      #f
      (let ((remaining (remove (lambda (r) (equal? (car r) drop-name)) roots)))
        (if (null? remaining)
            #f
            (prune-lockfile-to-roots lf remaining)))))

(define (refuse-if-depended-on! lf roots target)
  (when lf
    (let ((dependents
           (filter-map
             (lambda (r)
               (and (not (equal? (car r) target))
                    (any (lambda (p) (equal? (locked-package-name p) target))
                         (lockfile-closure lf (list (car r))))
                    (car r)))
             roots)))
      (when (pair? dependents)
        (error "Cannot upgrade package alone while other roots depend on it; run (package-upgrade!) to upgrade all"
               target dependents)))))

(define (find-installed-root roots datum wanted)
  (let ((base (strip-package-clause datum)))
    (if wanted
        (find (lambda (r)
                (and (equal? (car r) wanted)
                     (equal? (strip-package-clause (cdr r)) base)))
              roots)
        (let ((exact (filter (lambda (r) (equal? (cdr r) datum)) roots)))
          (if (= 1 (length exact))
              (car exact)
              (let ((norm (filter (lambda (r) (equal? (strip-package-clause (cdr r)) base)) roots)))
                (and (= 1 (length norm)) (car norm))))))))

(define (upsert-root roots name datum)
  (cons (cons name datum)
        (remove (lambda (r) (equal? (car r) name)) roots)))

;; Acquire DIR's OS-backed file lock, retrying briefly for concurrent startups.
(define (publishing dir thunk)
  (let* ((cdir (canonical-dir dir #t))
         (deadline (+ (current-milliseconds) 5000))
         (lock (let loop ()
                 (let ((l (file-try-lock-pinned cdir ".lock")))
                   (cond
                     (l l)
                     ((>= (current-milliseconds) deadline)
                      (error "Package store is busy (timed out waiting for lock)" cdir))
                     (else
                      (sleep 5)
                      (loop)))))))
    (dynamic-wind
      (lambda () #f)
      thunk
      (lambda () (file-unlock lock)))))

;; --- Manifest inspection, declaration & library-provider preflight ---

(define (commands m) (if (manifest-editor m) (editor-commands (manifest-editor m)) '()))
(define (options m) (if (manifest-editor m) (editor-options (manifest-editor m)) '()))
(define (modes m) (if (manifest-editor m) (editor-modes (manifest-editor m)) '()))
(define (actions m) (if (manifest-editor m) (editor-actions (manifest-editor m)) '()))
(define (keys m) (if (manifest-editor m) (editor-keys (manifest-editor m)) '()))
(define (mode-spec-files m)
  (let loop ((rest (cddr m)))
    (cond ((null? rest) '())
          ((eq? (car rest) #:files) (cadr rest))
          (else (loop (cddr rest))))))
(define (action-spec-default? a)
  (let loop ((rest (cddr a)))
    (cond ((null? rest) #f)
          ((eq? (car rest) #:default) (cadr rest))
          (else (loop (cddr rest))))))
(define (all-manifest-commands d)
  (append (map car (commands d)) (map car (modes d))))
(define (all-manifest-actions d)
  (append-map (lambda (grp) (map (lambda (a) (cons (car grp) (car a))) (cdr grp))) (actions d)))
(define (all-manifest-action-defaults d)
  (append-map (lambda (grp)
                (filter-map (lambda (a) (and (action-spec-default? a) (car grp))) (cdr grp)))
              (actions d)))
(define (profile-bindings d profile)
  (let ((blk (assq profile (keys d))))
    (if blk (filter (lambda (e) (string? (car e))) (cdr blk)) '())))
(define (profile-prefixes d profile)
  (let ((blk (assq profile (keys d))))
    (if blk (filter (lambda (e) (eq? (car e) 'prefix)) (cdr blk)) '())))
(define (key-seq-prefix? a b)
  (and (< (length a) (length b))
       (let loop ((a a) (b b))
         (or (null? a) (and (string=? (car a) (car b)) (loop (cdr a) (cdr b)))))))
(define (keymap-conflicts? km seq)
  (let ((ks (kbd seq)))
    (or (lookup-key km ks)
        (let loop ((prefix '()) (rest ks))
          (and (pair? rest)
               (let* ((next (append prefix (list (car rest))))
                      (b (lookup-key km next)))
                 (or (and b (not (keymap? b)))
                     (loop next (cdr rest)))))))))

(define (check-disjoint! manifests)
  (let ((unique! (lambda (names)
                   (unless (= (length names) (length (delete-duplicates names)))
                     (error "Conflicting package declarations" names)))))
    (unique! (map manifest-name manifests))
    (unique! (append-map all-manifest-commands manifests))
    (unique! (append-map (lambda (d) (map car (options d))) manifests))
    (unique! (append-map (lambda (d) (map car (modes d))) manifests))
    (unique! (append-map (lambda (d) (append-map mode-spec-files (modes d))) manifests))
    (unique! (append-map all-manifest-actions manifests))
    (unique! (append-map all-manifest-action-defaults manifests))
    (for-each
      (lambda (profile)
        (let* ((bs (append-map (lambda (d) (map car (profile-bindings d profile))) manifests))
               (seqs (map (lambda (s) (cons s (kbd s))) bs)))
          (unique! bs)
          (for-each (lambda (a)
                      (for-each (lambda (b)
                                  (when (key-seq-prefix? (cdr a) (cdr b))
                                    (error "Conflicting package key bindings" profile (car a) (car b))))
                                seqs))
                    seqs))
        (let ((labels (make-hash-table equal?)))
          (for-each (lambda (p)
                      (let ((prev (hash-table-ref/default labels (cadr p) #f)))
                        (when (and prev (not (string=? prev (caddr p))))
                          (error "Conflicting package prefix label" profile (cadr p) prev (caddr p)))
                        (hash-table-set! labels (cadr p) (caddr p))))
                    (append-map (lambda (d) (profile-prefixes d profile)) manifests))))
      '(emacs modal))))

;; Check manifest D against core, built-in packages, and live declarations.
;; EXEMPT is the list of currently wired root manifests in THIS directory that
;; will be replaced on restart (never roots from other directories).
(define (check-declarations! d expected #:exempt [exempt '()] #:other-roots [other-roots '()])
  (let ((name (manifest-name d))
        (ex-names (map manifest-name exempt))
        (ex-cmds (append-map all-manifest-commands exempt))
        (ex-opts (append-map (lambda (m) (map car (options m))) exempt))
        (ex-modes (append-map (lambda (m) (map car (modes m))) exempt))
        (ex-actions (append-map all-manifest-actions exempt))
        (ex-defaults (append-map all-manifest-action-defaults exempt)))
    (when (and expected (not (equal? expected name)))
      (error "Recipe and manifest disagree" expected name))
    (when (and (or (find-package name) (package-declared? name))
               (not (member name ex-names)))
      (error "Package name already installed" name))
    (for-each (lambda (c)
                (when (and (memq c (command-names)) (not (memq c ex-cmds)))
                  (error "Command already registered" c)))
              (all-manifest-commands d))
    (for-each (lambda (o)
                (when (and (find-option (car o)) (not (memq (car o) ex-opts)))
                  (error "Option already declared" (car o))))
              (options d))
    (for-each (lambda (m)
                (when (and (find-mode (car m)) (not (memq (car m) ex-modes)))
                  (error "Mode already registered" (car m)))
                (for-each (lambda (suffix)
                            (for-each (lambda (existing)
                                        (when (and (not (mode-core? existing))
                                                   (not (memq existing ex-modes))
                                                   (member suffix (mode-files (find-mode existing))))
                                          (error "File suffix already claimed by package mode" suffix existing)))
                                      (mode-names)))
                          (mode-spec-files m)))
              (modes d))
    (for-each (lambda (grp)
                (let* ((kind (car grp))
                       (existing (actions-for kind)))
                  (for-each (lambda (a)
                              (when (and (any (lambda (e) (eq? (action-name e) (car a))) existing)
                                         (not (member (cons kind (car a)) ex-actions)))
                                (error "Action already registered" kind (car a)))
                              (when (and (action-spec-default? a)
                                         (any action-default? existing)
                                         (not (memq kind ex-defaults)))
                                (error "Default action already registered for kind" kind (car a))))
                            (cdr grp))))
              (actions d))
    (for-each (lambda (pair)
                (let* ((profile (car pair))
                       (km (cdr pair))
                       (ex-kbd-seqs (append-map (lambda (m) (map (lambda (b) (kbd (car b))) (profile-bindings m profile))) exempt))
                       (other-pfxs (append-map (lambda (m) (map (lambda (p) (kbd (cadr p))) (profile-prefixes m profile))) other-roots))
                       (ex-pfxs (filter (lambda (p) (not (member (kbd p) other-pfxs)))
                                        (append-map (lambda (m) (map cadr (profile-prefixes m profile))) exempt))))
                  (for-each (lambda (b)
                              (let ((ks (kbd (car b))))
                                (when (and (keymap-conflicts? km (car b))
                                           (any (lambda (existing)
                                                  (let ((eks (kbd existing)))
                                                    (and (or (equal? ks eks)
                                                             (key-seq-prefix? ks eks)
                                                             (key-seq-prefix? eks ks))
                                                         (not (member eks ex-kbd-seqs)))))
                                                (keymap-sequences km)))
                                  (error "Global key already bound by package" profile (car b)))))
                            (profile-bindings d profile))
                  (for-each (lambda (p)
                              (let ((sub (lookup-key km (kbd (cadr p)))))
                                (when (and (keymap? sub) (keymap-name sub)
                                           (not (string=? (keymap-name sub) (caddr p)))
                                           (not (member (cadr p) ex-pfxs)))
                                  (error "Conflicting prefix label" profile (cadr p) (keymap-name sub) (caddr p)))))
                            (profile-prefixes d profile))))
              (list (cons 'emacs package-emacs-map) (cons 'modal package-modal-map)))))

;; Preflight every package in MANIFEST-ALIST against VM library reservations
;; (scheme/srfi/Techne stdlib) and cross-directory providers. When EXEMPT-LIVE?
;; is #t (staged/rebuild worlds), a provider already owned by DIR itself is
;; allowed to change on restart, while permanent VM reservations and other
;; directories' providers are still rejected.
(define (check-library-providers! dir lf manifest-alist #:exempt-live? [exempt-live? #f])
  (let ((wired (wired-of dir)))
    (for-each
      (lambda (pair)
        (let* ((name (car pair))
               (m (cdr pair))
               (hash (locked-package-hash lf name))
               (other (wired-in-other-dir? dir name)))
          (when (and other (not (string=? (live-entry-hash other) hash)))
            (error "Package name already installed" name))
          (let ((lib-dir (path-join (manifest-directory m) "lib")))
            (when (and (file-exists? lib-dir)
                       (let ((attrs (guard (e (#t #f)) (file-attributes lib-dir))))
                         (not (and attrs (eq? (car attrs) 'directory)))))
              (error "A package's libraries cannot be provided: lib is not a directory" name lib-dir))
            (let ((conflict (%library-conflict name lib-dir)))
              (when conflict
                (let ((owned-here? (and exempt-live?
                                        (hash-table-ref/default wired name #f)
                                        (%library-provider name))))
                  (unless owned-here?
                    (error (string-append "A package's libraries cannot be provided: " conflict) name lib-dir))))))))
      manifest-alist)))

;; Validate all roots of a verified world against core, built-ins, and live
;; declarations (without repeating check-disjoint!, which verify-world already ran).
(define (validate-world-declarations! dir lf manifest-alist root-manifests #:exempt-live? [exempt-live? #f])
  (check-library-providers! dir lf manifest-alist #:exempt-live? exempt-live?)
  (let ((wired (wired-of dir))
        (exempt (if exempt-live? (dir-wired-root-manifests dir) '()))
        (other-roots (if exempt-live? (other-dir-wired-root-manifests dir) '())))
    (for-each (lambda (m)
                (let ((le (hash-table-ref/default wired (manifest-name m) #f)))
                  (unless (and (not exempt-live?) le (live-entry-root? le))
                    (check-declarations! m #f #:exempt exempt #:other-roots other-roots))))
              root-manifests)))

;; --- World verification & live wiring ---

(define (locked-package-hash lf name)
  (let ((p (find (lambda (e) (equal? (locked-package-name e) name)) (lockfile-packages lf))))
    (unless p (error "Missing package in world" name))
    (locked-package-tree-sha256 p)))

(define (locked-package-subdir-of lf name)
  (let* ((p (find (lambda (e) (equal? (locked-package-name e) name)) (lockfile-packages lf)))
         (src (and p (locked-package-source p)))
         (sub (and src (assq 'subdir (cddr src)))))
    (and sub (cadr sub))))

;; Shared offline verification: exact closure against STORE, collect root
;; manifests, and verify root declarations are pairwise disjoint.
(define (verify-world w sdir)
  (let ((roots (world-roots w))
        (lf (world-lockfile w)))
    (if (null? roots)
        (begin
          (when (pair? (lockfile-packages lf))
            (error "Empty world lockfile contains unrelated packages"))
          (values '() '()))
        (let* ((root-names (map car roots))
               (manifest-alist (verify-world-closure lf root-names
                                                     #:store sdir
                                                     #:exact #t
                                                     #:root-recipes roots))
               (root-manifests (map (lambda (name)
                                      (let ((p (assoc name manifest-alist)))
                                        (unless p (error "Installed root missing from world" name))
                                        (cdr p)))
                                    root-names)))
          (check-disjoint! root-manifests)
          (values manifest-alist root-manifests)))))

;; Register libraries, advertise editor declarations for newly wired roots,
;; and record every package (roots and deps) in DIR's wired table.
(define (wire-world! dir lf manifest-alist root-names root-manifests)
  (let ((wired (wired-of dir)))
    (when (pair? manifest-alist)
      (register-package-world! (map cdr manifest-alist)))
    (for-each
      (lambda (pair)
        (let* ((name (car pair))
               (m (cdr pair))
               (hash (locked-package-hash lf name)))
          (unless (hash-table-ref/default wired name #f)
            (hash-table-set! wired name (make-live-entry hash m #f)))))
      manifest-alist)
    (for-each
      (lambda (name m)
        (let* ((hash (locked-package-hash lf name))
               (old (hash-table-ref/default wired name #f)))
          (unless (and old (live-entry-root? old))
            (when (manifest-editor m)
              (advertise-package! name (editor-entry (manifest-editor m)) (commands m) (options m)
                                  #:modes (modes m) #:actions (actions m) #:keys (keys m)))
            (hash-table-set! wired name (make-live-entry hash m #t)))))
      root-names root-manifests)
    root-names))

;; Load profile.scm, migrating legacy world.lock + installed.scm once if present.
;; Prunes any torn legacy lockfile to installed.scm's closure and verifies it
;; offline before writing profile.scm and removing legacy files.
(define (load-or-migrate-profile! dir sdir)
  (or (read-profile-file dir)
      (if (not (has-legacy-files? dir))
          (make-profile-state #f #f #f)
          (let ((roots (read-legacy-installed-roots dir))
                (lf (read-legacy-world-lock dir)))
            (when (and (pair? roots) (not lf))
              (error "Missing world.lock for installed packages" dir))
            (if (and (null? roots) (not lf))
                (make-profile-state #f #f #f)
                (let* ((pruned (prune-lockfile-to-roots lf roots))
                       (w (write-world! dir roots pruned)))
                  (verify-world w sdir)
                  (let ((prof (write-profile! dir (make-profile-state (world-id w) #f #f))))
                    (when (file-exists? (legacy-world-lock-path dir))
                      (delete-file (legacy-world-lock-path dir)))
                    (when (file-exists? (legacy-installed-roots-path dir))
                      (delete-file (legacy-installed-roots-path dir)))
                    prof)))))))

(define (with-profile directory store proc)
  (call-with-values (lambda () (resolve-install-dirs directory store #:create? #t))
    (lambda (dir sdir)
      (publishing dir
        (lambda ()
          (let ((prof (load-or-migrate-profile! dir sdir)))
            (proc dir sdir prof)))))))

(define (read-profile-readonly directory store)
  (call-with-values (lambda () (resolve-install-dirs directory store #:create? #f))
    (lambda (dir sdir)
      (if (not (file-exists? dir))
          (values dir sdir (make-profile-state #f #f #f))
          (let ((prof (or (read-profile-file dir)
                          (and (has-legacy-files? dir)
                               (publishing dir (lambda () (load-or-migrate-profile! dir sdir))))
                          ;; Re-check profile.scm in case a concurrent migrator just deleted legacy files.
                          (read-profile-file dir)
                          (make-profile-state #f #f #f))))
            (values dir sdir prof))))))

;; Pre-publish check during resolve-package-source for package-install!.
(define (validate-candidate! dir sdir root-name staged-manifests existing-lock existing-roots wanted upgrade? stage-only?)
  (let* ((root-pair (or (assoc root-name staged-manifests)
                        (error "Resolved package missing from staged manifests" root-name)))
         (root-manifest (cdr root-pair))
         (exempt (if (or upgrade? stage-only?) (dir-wired-root-manifests dir) '())))
    (when (and (not upgrade?) (assoc root-name existing-roots))
      (error "Package name already installed" root-name))
    (check-declarations! root-manifest wanted
                         #:exempt exempt
                         #:other-roots (if (or upgrade? stage-only?) (other-dir-wired-root-manifests dir) '()))
    (let ((other-manifests
           (if existing-lock
               (filter-map (lambda (r)
                             (and (not (and upgrade? (equal? (car r) root-name)))
                                  (let ((p (find (lambda (e) (equal? (locked-package-name e) (car r)))
                                                 (lockfile-packages existing-lock))))
                                    (and p (read-package-manifest (path-join sdir (locked-package-tree-sha256 p)))))))
                           existing-roots)
               '())))
      (check-disjoint! (cons root-manifest other-manifests)))))

;; --- Public API ---

(define (package-install! spec #:directory [directory #f] #:store [store #f] #:upgrade [upgrade #f])
  "Install SPEC (a source datum or catalog `(owner pkg)`).
DIRECTORY holds `profile.scm` and `worlds/<sha256>.scm` (defaulting to
`(packages-data-dir)`). STORE overrides the content-addressed store
directory (defaulting to `(package-store-dir)`, which honors
`$TECHNE_PACKAGE_STORE`, or `<DIRECTORY>/store` when DIRECTORY is given).
Repeats of an active or staged declaration reuse their pin offline even
when another change is staged or a restart is pending (repeating an active
package whose removal is staged leaves that staged removal intact). Pure
additions activate live immediately when nothing is staged; when UPGRADE
is `#t` or a change modifies an existing package, a new world is staged in
`profile.scm` without mutating the running VM."
  (let* ((recipe (and (package-name? spec) (or (hash-table-ref/default catalog spec #f) (error "Unknown recipe" spec))))
         (datum (if recipe (recipe-source recipe) spec))
         (source (parse-package-source datum))
         (wanted (or (package-source-package source) (and recipe (recipe-name recipe)))))
    (define (try-offline-repeat dir sdir prof)
      (let* ((wired (wired-of dir))
             (active-w (read-world-maybe dir (profile-active prof)))
             (active-hit (and active-w (find-installed-root (world-roots active-w) datum wanted))))
        (if active-hit
            (let* ((name (car active-hit))
                   (existing (hash-table-ref/default wired name #f)))
              (cond
                ((or (restart-pending? dir active-w)
                     (and existing (live-entry-root? existing)
                          (string=? (live-entry-hash existing)
                                    (locked-package-hash (world-lockfile active-w) name))))
                 name)
                (else
                 (let* ((lf (world-lockfile active-w))
                        (manifests (verify-world-closure lf (list name) #:store sdir #:root-recipes (list active-hit)))
                        (root-m (cdr (or (assoc name manifests) (error "Missing verified manifest" name)))))
                   (check-library-providers! dir lf manifests #:exempt-live? #f)
                   (check-declarations! root-m wanted)
                   (wire-world! dir lf manifests (list name) (list root-m))
                   name))))
            (let* ((staged-w (read-world-maybe dir (profile-staged prof)))
                   (staged-hit (and staged-w (find-installed-root (world-roots staged-w) datum wanted))))
              (and staged-hit (car staged-hit))))))
    (call-with-values (lambda () (read-profile-readonly directory store))
      (lambda (dir sdir init-prof)
        (or (and (not upgrade) (try-offline-repeat dir sdir init-prof))
            (with-profile directory store
              (lambda (dir sdir prof)
                (or (and (not upgrade) (try-offline-repeat dir sdir prof))
                    (let* ((wired (wired-of dir))
                           (active-id (profile-active prof))
                           (prev-id (profile-previous prof))
                           (staged-id (profile-staged prof))
                           (active-w (read-world-maybe dir active-id))
                           (base-w (read-world-maybe dir (or staged-id active-id)))
                           (cur-roots (if base-w (world-roots base-w) '()))
                           (cur-lock (and base-w (world-lockfile base-w)))
                           (drop-target
                            (and upgrade
                                 (or wanted
                                     (let ((existing (find-installed-root cur-roots datum #f)))
                                       (and existing (car existing)))
                                     (let ((same-repo
                                            (filter (lambda (r)
                                                      (and (eq? (car (cdr r)) (car datum))
                                                           (equal? (cadr (cdr r)) (cadr datum))))
                                                    cur-roots)))
                                       (and (= 1 (length same-repo)) (caar same-repo))))))
                           (_ (when (and upgrade drop-target)
                                (refuse-if-depended-on! cur-lock cur-roots drop-target)))
                           (base-lock (if (and upgrade drop-target)
                                          (lockfile-without-root cur-lock cur-roots drop-target)
                                          cur-lock))
                           (new-world #f))
                      (call-with-values
                        (lambda ()
                          (resolve-package-source
                            datum
                            #:wanted wanted
                            #:store sdir
                            #:existing-lock base-lock
                            #:stage-root sdir
                            #:wrap-publish
                            (lambda (root-name staged-manifests merged-lock publish!)
                              (let* ((sub (locked-package-subdir-of merged-lock root-name))
                                     (root-datum (if sub (with-package-clause datum root-name) datum))
                                     (new-roots (upsert-root cur-roots root-name root-datum))
                                     (tr (world-transition wired new-roots merged-lock))
                                     (stage-only? (or staged-id
                                                      (restart-pending? dir active-w)
                                                      (rebuild-transition? tr))))
                                (validate-candidate! dir sdir root-name staged-manifests cur-lock cur-roots wanted upgrade stage-only?)
                                (let ((published (publish!)))
                                  (set! new-world (write-world! dir new-roots merged-lock))
                                  published)))))
                        (lambda (root-name _merged-lock _newly)
                          (call-with-values (lambda () (verify-world new-world sdir))
                            (lambda (manifest-alist root-manifests)
                              (let* ((tr (world-transition-to wired new-world))
                                     (changed-world? (not (and active-id (string=? active-id (world-id new-world)))))
                                     (go-live? (and (not staged-id)
                                                    (not (restart-pending? dir active-w))
                                                    (not (rebuild-transition? tr))
                                                    (not (and upgrade changed-world?)))))
                                (if go-live?
                                    (begin
                                      (validate-world-declarations! dir (world-lockfile new-world)
                                                                    manifest-alist root-manifests #:exempt-live? #f)
                                      (when changed-world?
                                        (write-profile! dir (make-profile-state (world-id new-world)
                                                                                (or active-id prev-id)
                                                                                #f)))
                                      (wire-world! dir (world-lockfile new-world) manifest-alist
                                                   (map car (world-roots new-world)) root-manifests)
                                      root-name)
                                    (begin
                                      (validate-world-declarations! dir (world-lockfile new-world)
                                                                    manifest-alist root-manifests #:exempt-live? #t)
                                      (write-profile! dir (make-profile-state active-id prev-id (world-id new-world)))
                                      root-name))))))))))))))))

(define (package-upgrade! #:package [name #f] #:directory [directory #f] #:store [store #f])
  "Stage an upgrade for installed root NAME, or all roots when `#f`.
DIRECTORY holds `profile.scm` and `worlds/`, and STORE overrides the
content-addressed store directory. Upgrading all roots resolves from an
empty lockfile so shared dependencies upgrade cleanly together. Verifies
the resulting world offline before staging it in `profile.scm` without
mutating the running VM. Returns the staged world id, or `'same`."
  (with-profile directory store
    (lambda (dir sdir prof)
      (let* ((active-id (profile-active prof))
             (prev-id (profile-previous prof))
             (staged-id (profile-staged prof))
             (base-id (or staged-id active-id)))
        (unless base-id
          (error "No installed packages to upgrade" dir))
        (let* ((base-w (read-world dir base-id))
               (cur-roots (world-roots base-w))
               (cur-lock (world-lockfile base-w)))
          (when name
            (unless (assoc name cur-roots)
              (error "Package is not installed" name))
            (refuse-if-depended-on! cur-lock cur-roots name))
          (let* ((targets (if name (list (assoc name cur-roots)) cur-roots))
                 (init-lock (if name
                                (lockfile-without-root cur-lock cur-roots name)
                                #f))
                 (init-roots (if name (remove (lambda (r) (equal? (car r) name)) cur-roots) '())))
            (let loop ((rest targets) (roots init-roots) (lock init-lock))
              (if (null? rest)
                  (let ((new-w (write-world! dir roots lock)))
                    (call-with-values (lambda () (verify-world new-w sdir))
                      (lambda (manifest-alist root-manifests)
                        (validate-world-declarations! dir (world-lockfile new-w)
                                                      manifest-alist root-manifests #:exempt-live? #t)
                        (if (string=? (world-id new-w) base-id)
                            'same
                            (begin
                              (write-profile! dir (make-profile-state active-id prev-id (world-id new-w)))
                              (world-id new-w))))))
                  (let* ((entry (car rest))
                         (target-name (car entry))
                         (datum (cdr entry)))
                    (call-with-values
                      (lambda ()
                        (resolve-package-source
                          datum
                          #:wanted target-name
                          #:store sdir
                          #:existing-lock lock
                          #:stage-root sdir))
                      (lambda (root-name merged-lock _newly)
                        (let* ((sub (locked-package-subdir-of merged-lock root-name))
                               (root-datum (if sub (with-package-clause datum root-name) datum))
                               (next-roots (upsert-root roots root-name root-datum)))
                          (loop (cdr rest) next-roots merged-lock)))))))))))))

(define (package-remove! name #:directory [directory #f] #:store [store #f])
  "Stage removal of installed root package NAME.
DIRECTORY holds `profile.scm` and `worlds/`, and STORE is used only if a
legacy store must be migrated. Writes a new immutable world file without
NAME (and any unreferenced dependencies) and records it as `staged` in
`profile.scm` without mutating the running VM. Returns NAME."
  (unless (package-name? name)
    (error "Expected canonical package name (owner pkg)" name))
  (with-profile directory store
    (lambda (dir _sdir prof)
      (let* ((active-id (profile-active prof))
             (prev-id (profile-previous prof))
             (staged-id (profile-staged prof))
             (base-id (or staged-id active-id)))
        (unless base-id
          (error "Package is not installed" name))
        (let* ((base-w (read-world dir base-id))
               (cur-roots (world-roots base-w))
               (cur-lock (world-lockfile base-w)))
          (unless (assoc name cur-roots)
            (error "Package is not installed" name))
          (let* ((new-roots (remove (lambda (r) (equal? (car r) name)) cur-roots))
                 (new-lock (lockfile-without-root cur-lock cur-roots name))
                 (new-w (write-world! dir new-roots new-lock)))
            (write-profile! dir (make-profile-state active-id prev-id (world-id new-w)))
            name))))))

(define (package-discard! #:directory [directory #f] #:store [store #f])
  "Discard any staged world in DIRECTORY without changing the active world.
STORE is used only if a legacy store must be migrated. Returns `#t` if a
staged world was cleared, `#f` otherwise."
  (call-with-values (lambda () (resolve-install-dirs directory store #:create? #f))
    (lambda (dir _sdir)
      (if (not (file-exists? dir))
          #f
          (with-profile directory store
            (lambda (dir _sdir prof)
              (if (not (profile-staged prof))
                  #f
                  (begin
                    (write-profile! dir (make-profile-state (profile-active prof) (profile-previous prof) #f))
                    #t))))))))

(define (package-activate! #:directory [directory #f] #:store [store #f])
  "Activate the staged world in DIRECTORY.
Verifies the staged world offline against STORE. Pure additions against
this VM's wired state are wired live immediately and return
`(extended NAMES)`. Changes that modify or remove wired packages or roots
promote the staged world to `active` in `profile.scm` (keeping `previous`
for rollback) and return `(restart-required REASONS)`."
  (with-profile directory store
    (lambda (dir sdir prof)
      (let ((wired (wired-of dir))
            (active-id (profile-active prof))
            (prev-id (profile-previous prof))
            (staged-id (profile-staged prof)))
        (if (not staged-id)
            'same
            (let ((staged-w (read-world dir staged-id)))
              (call-with-values (lambda () (verify-world staged-w sdir))
                (lambda (manifest-alist root-manifests)
                  (let ((tr (world-transition-to wired staged-w)))
                    (cond
                      ((eq? tr 'same)
                       (validate-world-declarations! dir (world-lockfile staged-w)
                                                     manifest-alist root-manifests #:exempt-live? #f)
                       (write-profile! dir (make-profile-state staged-id (or active-id prev-id) #f))
                       (wire-world! dir (world-lockfile staged-w) manifest-alist
                                    (map car (world-roots staged-w)) root-manifests)
                       'same)
                      ((and (pair? tr) (eq? (car tr) 'extend))
                       (validate-world-declarations! dir (world-lockfile staged-w)
                                                     manifest-alist root-manifests #:exempt-live? #f)
                       (write-profile! dir (make-profile-state staged-id active-id #f))
                       (wire-world! dir (world-lockfile staged-w) manifest-alist
                                    (map car (world-roots staged-w)) root-manifests)
                       (list 'extended (cadr tr)))
                      (else
                       (validate-world-declarations! dir (world-lockfile staged-w)
                                                     manifest-alist root-manifests #:exempt-live? #t)
                       (write-profile! dir (make-profile-state staged-id active-id #f))
                       (list 'restart-required (cadr tr)))))))))))))

(define (package-rollback! #:directory [directory #f] #:store [store #f])
  "Roll back `active` in DIRECTORY's `profile.scm` to `previous`.
Verifies the previous world offline against STORE before flipping
`profile.scm` and clears any staged world. Returns `'same` if it already
matches this VM's wired state, `(extended NAMES)` if nothing wired conflicts,
or `(restart-required ((rollback)))`."
  (with-profile directory store
    (lambda (dir sdir prof)
      (let ((wired (wired-of dir))
            (active-id (profile-active prof))
            (prev-id (profile-previous prof)))
        (unless prev-id
          (error "No previous package world to roll back to" dir))
        (let ((prev-w (read-world dir prev-id)))
          (call-with-values (lambda () (verify-world prev-w sdir))
            (lambda (manifest-alist root-manifests)
              (let ((tr (world-transition-to wired prev-w)))
                (cond
                  ((eq? tr 'same)
                   (validate-world-declarations! dir (world-lockfile prev-w)
                                                 manifest-alist root-manifests #:exempt-live? #f)
                   (write-profile! dir (make-profile-state prev-id active-id #f))
                   'same)
                  ((and (pair? tr) (eq? (car tr) 'extend))
                   (validate-world-declarations! dir (world-lockfile prev-w)
                                                 manifest-alist root-manifests #:exempt-live? #f)
                   (write-profile! dir (make-profile-state prev-id active-id #f))
                   (wire-world! dir (world-lockfile prev-w) manifest-alist
                                (map car (world-roots prev-w)) root-manifests)
                   (list 'extended (cadr tr)))
                  (else
                   (validate-world-declarations! dir (world-lockfile prev-w)
                                                 manifest-alist root-manifests #:exempt-live? #t)
                   (write-profile! dir (make-profile-state prev-id active-id #f))
                   (list 'restart-required '((rollback)))))))))))))

(define (package-status #:directory [directory #f] #:store [store #f])
  "Return an alist describing the package worlds in DIRECTORY.
Entries are `active`, `previous`, `staged`, `live`, and `delta`.
STORE is used only if a legacy `world.lock` store must be migrated."
  (call-with-values (lambda () (read-profile-readonly directory store))
    (lambda (dir _sdir prof)
      (let* ((wired (wired-of dir))
             (active-id (profile-active prof))
             (prev-id (profile-previous prof))
             (staged-id (profile-staged prof))
             (active-w (read-world-maybe dir active-id))
             (staged-w (read-world-maybe dir staged-id))
             (live-id (and active-w (eq? 'same (world-transition-to wired active-w)) active-id))
             (delta
              (cond
                (staged-w (world-transition-to wired staged-w))
                (active-w (world-transition-to wired active-w))
                (else 'same))))
        (list (cons 'active active-id)
              (cons 'previous prev-id)
              (cons 'staged staged-id)
              (cons 'live live-id)
              (cons 'delta delta))))))

(define (package-restore! #:directory [directory #f] #:store [store #f])
  "Verify and restore the active package world in DIRECTORY offline.
Reads `profile.scm` (migrating legacy `world.lock` + `installed.scm` once
if present), verifies the exact transitive closure against STORE
(defaulting to `(package-store-dir)`, or `<DIRECTORY>/store` when
DIRECTORY is given), verifies every `tree-sha256`, registers library
providers and import boundaries, and advertises editor declarations when
present. Repeating `(package-restore!)` while already restored or while a
restart is pending is a harmless no-op."
  (call-with-values (lambda () (read-profile-readonly directory store))
    (lambda (dir sdir prof)
      (let ((active-id (profile-active prof)))
        (if (not active-id)
            '()
            (let* ((wired (wired-of dir))
                   (active-w (read-world dir active-id))
                   (root-names (map car (world-roots active-w)))
                   (tr (world-transition-to wired active-w)))
              (cond
                ((eq? tr 'same) root-names)
                ((rebuild-transition? tr)
                 ;; A restart is pending for this directory: keep the live world intact.
                 (filter-map (lambda (pair) (and (live-entry-root? (cdr pair)) (car pair)))
                             (hash-table->alist wired)))
                (else
                 (call-with-values (lambda () (verify-world active-w sdir))
                   (lambda (manifest-alist root-manifests)
                     (validate-world-declarations! dir (world-lockfile active-w)
                                                   manifest-alist root-manifests #:exempt-live? #f)
                     (wire-world! dir (world-lockfile active-w) manifest-alist
                                  root-names root-manifests)))))))))))
