;; ----- Navigation commands -----

(define-command (org-next-visible-heading s n)
  "Move point to the next visible Org heading."
  (let* ((pair (org-doc-outline (doc s)))
         (hs (org-outline-headings (cdr pair)))
         (len (vector-length hs))
         (folds (org-view-folds (session-view s)))
         (p (point s))
         (cur (org-heading-at (cdr pair) p))
         (start-idx (if (not cur) 0 (+ (org-heading-index cur) 1))))
    (let loop ((i start-idx) (rem (max 1 n)) (found #f))
      (cond
        ((or (>= i len) (= rem 0))
         (if found
             (move! s (lambda (_) (org-heading-start found)))
             (message! s "No next heading")))
        (else
         (let ((h (vector-ref hs i)))
           (if (and (> (org-heading-start h) p) (not (pos-hidden-in? folds (org-heading-start h))))
               (loop (+ i 1) (- rem 1) h)
               (loop (+ i 1) rem found))))))))

(define-command (org-previous-visible-heading s n)
  "Move point to the previous visible Org heading."
  (let* ((pair (org-doc-outline (doc s)))
         (hs (org-outline-headings (cdr pair)))
         (folds (org-view-folds (session-view s)))
         (p (point s))
         (cur (org-heading-at (cdr pair) p)))
    (cond
      ((not cur) (message! s "No previous heading"))
      ((and (> p (org-heading-start cur)) (not (pos-hidden-in? folds (org-heading-start cur))))
       (move! s (lambda (_) (org-heading-start cur))))
      (else
       (let loop ((i (- (org-heading-index cur) 1)) (rem (max 1 n)) (found #f))
         (cond
           ((or (< i 0) (= rem 0))
            (if found
                (move! s (lambda (_) (org-heading-start found)))
                (message! s "No previous heading")))
           (else
            (let ((h (vector-ref hs i)))
              (if (not (pos-hidden-in? folds (org-heading-start h)))
                  (loop (- i 1) (- rem 1) h)
                  (loop (- i 1) rem found))))))))))

;; ----- Visibility cycling & reveal commands -----

(define (toggle-element-fold! s v d ol ek el)
  (let ((e-tbl (element-fold-table v))
        (kind (org-element-kind el)))
    (let-values (((_mode hide-drawers? hide-blocks?) (org-effective-startup d ol)))
      (let ((folded? (element-folded? e-tbl ek kind hide-drawers? hide-blocks?)))
        (hash-table-set! e-tbl ek (if folded? 'unfolded 'folded))
        (invalidate-view-folds! v)
        (unless folded? (normalize-point-visible! s))
        (message! s (if folded? "Unfolded" "Folded"))))))

(define (unfold-all-including-drawers! v d text ol)
  (let* ((h-tbl (heading-state-table v))
         (e-tbl (element-fold-table v))
         (hs (org-outline-headings ol))
         (n (vector-length hs))
         (keys (heading-identity-keys text ol))
         (first-h-start (if (> n 0) (org-heading-start (vector-ref hs 0)) (org-utf8-length text))))
    (clear-hash-table! h-tbl)
    (when (> first-h-start 0)
      (for-each (lambda (item) (hash-table-set! e-tbl (car item) 'unfolded))
                (section-fold-elements (org-cached-section d text 0 first-h-start) 'zeroth)))
    (let loop ((i 0))
      (when (< i n)
        (let* ((h (vector-ref hs i))
               (bstart (org-heading-body-start h))
               (sec-end (org-heading-section-end ol h)))
          (when (< bstart sec-end)
            (for-each (lambda (item) (hash-table-set! e-tbl (car item) 'unfolded))
                      (section-fold-elements (org-cached-section d text bstart sec-end) (vector-ref keys i)))))
        (loop (+ i 1))))
    (set-view-global-visibility! v 'show-all)
    (invalidate-view-folds! v)))

(define (find-toggle-element-at d text start end section-key p)
  (and (< start end)
       (find (lambda (item) (point-on-element-toggle-line? (cdr item) text p))
             (section-fold-elements (org-cached-section d text start end) section-key))))

(define-command (org-cycle s n)
  "Cycle visibility of the Org headline, drawer, or block at point.
Matches Emacs Org: cycles a subtree only on its headline, toggles
drawers on their opening line and blocks on their delimiter lines,
aligns tables, and indents plain body / drawer-body / block-body lines.
With \\[universal-argument] cycles global visibility; with two resets to
startup visibility; with three unfolds everything including drawers."
  (let* ((raw (current-prefix s))
         (v (session-view s))
         (d (doc s))
         (pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (p (point s))
         (h (org-heading-at ol p)))
    (cond
      ((equal? raw '(4))
       (org-shifttab s 1))
      ((equal? raw '(16))
       (apply-startup-visibility-to! (view-fold-state v) d)
       (normalize-point-visible! s)
       (message! s "Startup visibility"))
      ((equal? raw '(64))
       (unfold-all-including-drawers! v d text ol)
       (message! s "Entire buffer visible, including drawers"))
      ((let ((edits (org-edit-align-table text ol p)))
         (and (pair? edits) edits))
       => (lambda (edits)
            (org-apply-session-edits! s edits)
            (message! s "Aligned table")))
      ((not h)
       (let* ((hs (org-outline-headings ol))
              (first-h-start (if (> (vector-length hs) 0)
                                 (org-heading-start (vector-ref hs 0))
                                 (org-utf8-length text)))
              (on-elem (find-toggle-element-at d text 0 first-h-start 'zeroth p))
              (in-elem? (and (not on-elem)
                             (< 0 first-h-start)
                             (any (lambda (item)
                                    (let ((el (cdr item)))
                                      (and (<= (org-element-start el) p) (< p (org-element-end el)))))
                                  (section-fold-elements (org-cached-section d text 0 first-h-start) 'zeroth)))))
         (cond
           (on-elem
            (toggle-element-fold! s v d ol (car on-elem) (cdr on-elem)))
           (in-elem?
            (run-command s 'indent-for-tab-command n #:operation #f))
           ((and (option (current-buffer s) 'org-cycle-global-at-bob)
                 (> (vector-length hs) 0))
            (org-shifttab s n))
           (else
            (message! s "Use S-TAB for global visibility cycling")))))
      (else
       (let* ((keys (heading-identity-keys text ol))
              (hk (vector-ref keys (org-heading-index h)))
              (hstart (org-heading-start h))
              (hlen-end (org-heading-line-end h))
              (bstart (org-heading-body-start h))
              (sec-end (org-heading-section-end ol h))
              (sub-end (org-heading-subtree-end h))
              (on-headline? (and (>= p hstart) (<= p hlen-end)))
              (h-tbl (heading-state-table v))
              (at-sec-eof? (and (= p sec-end) (= sec-end (org-utf8-length text))))
              (on-elem (and (not on-headline?) (>= p bstart) (or (< p sec-end) at-sec-eof?)
                            (find-toggle-element-at d text bstart sec-end hk p))))
         (cond
           (on-elem
            (toggle-element-fold! s v d ol (car on-elem) (cdr on-elem)))
           ((not on-headline?)
            ;; Plain body, drawer interior, or block interior: indent instead of folding.
            (run-command s 'indent-for-tab-command n #:operation #f))
           ((>= bstart sub-end)
            (message! s "EMPTY ENTRY"))
           (else
            (let* ((cur (hash-table-ref/default h-tbl hk #f))
                   (children (org-heading-children ol h))
                   (has-children? (pair? children))
                   (next (cond
                           ((not cur) 'folded)
                           ((and (eq? cur 'folded) has-children?) 'children)
                           (else #f))))
              (if next
                  (hash-table-set! h-tbl hk next)
                  (hash-table-delete! h-tbl hk))
              (when (eq? next 'children)
                ;; Mark each direct child folded so cycling a child works independently.
                (for-each (lambda (c)
                            (hash-table-set! h-tbl (vector-ref keys (org-heading-index c)) 'folded))
                          children))
              (when (not next)
                (let* ((hs (org-outline-headings ol))
                       (nlen (vector-length hs)))
                  (let clear ((i (+ (org-heading-index h) 1)))
                    (when (and (< i nlen) (< (org-heading-start (vector-ref hs i)) sub-end))
                      (hash-table-delete! h-tbl (vector-ref keys i))
                      (clear (+ i 1))))))
              (invalidate-view-folds! v)
              (normalize-point-visible! s)
              (message! s (case next
                            ((folded) "FOLDED")
                            ((children) "CHILDREN")
                            (else "SUBTREE")))))))))))

(define (buffer-in-overview? hs keys h-tbl)
  (let ((len (vector-length hs)))
    (let loop ((i 0) (any-top? #f))
      (if (>= i len)
          any-top?
          (let ((h (vector-ref hs i)))
            (if (not (org-heading-parent h))
                (if (eq? (hash-table-ref/default h-tbl (vector-ref keys i) #f) 'folded)
                    (loop (+ i 1) #t)
                    #f)
                (loop (+ i 1) any-top?)))))))

(define (buffer-in-contents? hs keys h-tbl)
  (let ((len (vector-length hs)))
    (and (> len 0)
         (let loop ((i 0))
           (cond
             ((>= i len) #t)
             ((eq? (hash-table-ref/default h-tbl (vector-ref keys i) #f) 'body-only)
              (loop (+ i 1)))
             (else #f))))))

(define-command (org-shifttab s n)
  "Cycle global visibility of all headings: OVERVIEW -> CONTENTS -> SHOW ALL.
With a numeric prefix N, show headings up to level N. Drawers keep their
folded state across global cycling, matching Emacs Org."
  (let* ((raw (current-prefix s))
         (v (session-view s))
         (pair (org-doc-outline (doc s)))
         (text (car pair))
         (ol (cdr pair))
         (hs (org-outline-headings ol))
         (len (vector-length hs))
         (keys (heading-identity-keys text ol))
         (h-tbl (heading-state-table v)))
    (if (and (integer? raw) (>= raw 1))
        (begin
          (apply-level-visibility! h-tbl ol keys raw)
          (set-view-global-visibility! v 'contents)
          (invalidate-view-folds! v)
          (normalize-point-visible! s)
          (message! s (string-append "CONTENTS (" (number->string raw) " levels)")))
        (let ((next (cond
                      ((buffer-in-overview? hs keys h-tbl) 'contents)
                      ((buffer-in-contents? hs keys h-tbl) 'show-all)
                      (else 'overview))))
          (clear-hash-table! h-tbl)
          (case next
            ((overview)
             (let loop ((i 0))
               (when (< i len)
                 (let ((h (vector-ref hs i)))
                   (when (not (org-heading-parent h))
                     (hash-table-set! h-tbl (vector-ref keys i) 'folded)))
                 (loop (+ i 1)))))
            ((contents)
             (let loop ((i 0))
               (when (< i len)
                 (hash-table-set! h-tbl (vector-ref keys i) 'body-only)
                 (loop (+ i 1)))))
            ((show-all) #t))
          (set-view-global-visibility! v next)
          (invalidate-view-folds! v)
          (normalize-point-visible! s)
          (message! s (case next
                        ((overview) "OVERVIEW")
                        ((contents) "CONTENTS")
                        (else "SHOW ALL")))))))

(define-command (org-reveal s n)
  "Unfold any Org folds hiding point in the current view."
  (let* ((v (session-view s))
         (d (doc s))
         (pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (hs (org-outline-headings ol))
         (keys (heading-identity-keys text ol))
         (h-tbl (heading-state-table v))
         (e-tbl (element-fold-table v))
         (p (point s))
         (h (org-heading-at ol p)))
    (when h
      (let loop ((cur h))
        (when cur
          (hash-table-delete! h-tbl (vector-ref keys (org-heading-index cur)))
          (loop (and (org-heading-parent cur) (vector-ref hs (org-heading-parent cur)))))))
    (let* ((sec-start (if h (org-heading-body-start h) 0))
           (sec-end (if h
                        (org-heading-section-end ol h)
                        (if (> (vector-length hs) 0)
                            (org-heading-start (vector-ref hs 0))
                            (org-utf8-length text))))
           (sec-key (if h (vector-ref keys (org-heading-index h)) 'zeroth)))
      (when (< sec-start sec-end)
        (for-each (lambda (item)
                    (let ((ek (car item))
                          (el (cdr item)))
                      (when (and (<= (org-element-start el) p) (< p (org-element-end el)))
                        (hash-table-set! e-tbl ek 'unfolded))))
                  (section-fold-elements (org-cached-section d text sec-start sec-end) sec-key))))
    (invalidate-view-folds! v)
    (message! s "Revealed")))

;; ----- External-change handling & dirty-safe auto-revert -----

(define (view-pos v)
  (let ((rs (view-ranges v)))
    (if (pair? rs) (cadr (car rs)) 0)))

(define (org-reload-buffer! s b)
  (let* ((d (buffer-document b))
         (path (document-path d)))
    (cond
      ((not path) #f)
      ((document-dirty? d)
       (message! s (string-append (abbreviate-path path) " has unsaved edits; not auto-reloading"))
       #f)
      (else
       (let* ((pair (org-doc-outline d))
              (text (car pair))
              (ol (cdr pair))
              (keys (heading-identity-keys text ol))
              (views (filter (lambda (v) (document=? (view-document v) d)) (session-panes s)))
              (saved (map (lambda (v)
                            (let* ((p (view-pos v))
                                   (h (org-heading-at ol p)))
                              (cons v (and h (cons (vector-ref keys (org-heading-index h))
                                                   (- p (org-heading-start h)))))))
                          views)))
         (let ((changed? (reload-document! d)))
           (when changed?
             (let* ((pair2 (org-doc-outline d))
                    (text2 (car pair2))
                    (ol2 (cdr pair2))
                    (hs2 (org-outline-headings ol2))
                    (keys2 (heading-identity-keys text2 ol2))
                    (len2 (document-length d)))
               (for-each
                (lambda (entry)
                  (let ((v (car entry))
                        (info (cdr entry)))
                    (when info
                      (let* ((hk (car info))
                             (rel (cdr info))
                             (found-idx
                              (let loop ((i 0))
                                (cond ((>= i (vector-length keys2)) #f)
                                      ((equal? (vector-ref keys2 i) hk) i)
                                      (else (loop (+ i 1)))))))
                        (when found-idx
                          (let* ((h2 (vector-ref hs2 found-idx))
                                 (target (min (+ (org-heading-start h2) rel) (org-heading-subtree-end h2) len2)))
                            (view-set-ranges! v (list (list target target)) 0)))))
                    ;; Keep point outside any active fold after reload.
                    (let* ((p (view-pos v))
                           (folds (org-view-folds v)))
                      (for-each (lambda (r)
                                  (when (and (> p (car r)) (< p (cadr r)))
                                    (view-set-ranges! v (list (list (car r) (car r))) 0)))
                                folds))))
                saved)))
           changed?))))))

(define-command (org-reload s n)
  "Reload the current Org buffer from disk if clean, preserving folds."
  (let ((b (current-buffer s)))
    (guard (e (#t (message! s (string-append "Reload failed: " (error-object-message e)))))
      (if (org-reload-buffer! s b)
          (message! s "Reloaded Org buffer from disk")
          (unless (document-dirty? (buffer-document b))
            (message! s "Org buffer is up to date"))))))

(define-minor-mode org-auto-revert-mode
  "Check clean Org buffers for external disk changes on focus.")

(add-hook! 'frontend-focus 'org-auto-revert
           (lambda (s focused?)
             (when focused?
               (for-each (lambda (b)
                           (when (and (eq? (buffer-mode b) 'org-mode)
                                      (option b 'org-auto-revert-mode)
                                      (not (document-dirty? (buffer-document b))))
                             (guard (e (#t #f)) (org-reload-buffer! s b))))
                         (buffer-list)))))

(define-command (org-forward-heading-same-level s n)
  "Move point to the next sibling Org heading at the same level."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((hs (org-outline-headings ol))
           (len (vector-length hs))
           (lvl (org-heading-level h))
           (parent (org-heading-parent h)))
      (let loop ((i (+ (org-heading-index h) 1)) (rem (max 1 n)) (found #f))
        (cond
          ((or (>= i len) (= rem 0))
           (if found
               (move! s (lambda (_) (org-heading-start found)))
               (message! s "No next sibling heading")))
          (else
           (let ((x (vector-ref hs i)))
             (cond
               ((< (org-heading-level x) lvl)
                (if found
                    (move! s (lambda (_) (org-heading-start found)))
                    (message! s "No next sibling heading")))
               ((and (= (org-heading-level x) lvl) (eqv? (org-heading-parent x) parent))
                (loop (+ i 1) (- rem 1) x))
               (else (loop (+ i 1) rem found))))))))))

(define-command (org-backward-heading-same-level s n)
  "Move point to the previous sibling Org heading at the same level."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((hs (org-outline-headings ol))
           (lvl (org-heading-level h))
           (parent (org-heading-parent h)))
      (let loop ((i (- (org-heading-index h) 1)) (rem (max 1 n)) (found #f))
        (cond
          ((or (< i 0) (= rem 0))
           (if found
               (move! s (lambda (_) (org-heading-start found)))
               (message! s "No previous sibling heading")))
          (else
           (let ((x (vector-ref hs i)))
             (cond
               ((< (org-heading-level x) lvl)
                (if found
                    (move! s (lambda (_) (org-heading-start found)))
                    (message! s "No previous sibling heading")))
               ((and (= (org-heading-level x) lvl) (eqv? (org-heading-parent x) parent))
                (loop (- i 1) (- rem 1) x))
               (else (loop (- i 1) rem found))))))))))

(define-command (org-up-heading s n)
  "Move point to the parent Org heading."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((p (org-heading-parent h)))
      (if p
          (move! s (lambda (_) (org-heading-start (vector-ref (org-outline-headings ol) p))))
          (message! s "Already at top-level heading")))))

;; ----- Task & metadata commands -----

;; Set the keyword of the heading at point to KW, none if #f, logging the
;; change as the buffer's options say.
(define (org-set-heading-todo! s kw)
  (let-values (((text ol h) (org-current-heading s)))
    (org-set-todo-in! (session-view s) text ol h kw)))

;; Set the keyword of heading H, of TEXT and OL as the document of view V
;; has them now, to KW through V.
(define (org-set-todo-in! v text ol h kw)
  (let ((b (document-buffer (view-document v))))
    (unless (or (not kw) (member kw (org-outline-all-keywords ol)))
      (error "Not a TODO keyword of this file" kw))
    (check-editable! v)
    (let ((edits (org-edit-set-todo text ol h kw
                                    #:log-done (option b 'org-log-done)
                                    #:log-into-drawer (option b 'org-log-into-drawer))))
      (when (pair? edits) (view-edit! v edits "new")))))

;; The heading at point now, to change once a prompt is answered: a
;; procedure taking the keyword, which sets it on that heading, followed
;; through the edits since, wherever point has gone; one deleted since is
;; refused.
(define (org-todo-setter s)
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((v (session-view s)) (d (view-document v)) (rev (document-revision d)))
      (lambda (kw)
        (let* ((pair (org-doc-outline d))
               (now (if (= rev (document-revision d))
                        h
                        (follow-heading d rev h (cdr pair)))))
          (unless now (error "The heading is gone"))
          (org-set-todo-in! v (car pair) (cdr pair) now kw))))))

;; Every keyword of OL by its sequences, in order, as Org's
;; `org-todo-keywords-1`.
(define (org-outline-all-keywords ol)
  (delete-duplicates (append-map (lambda (seq) (append (car seq) (cdr seq))) (org-outline-todo-sequences ol))))

(define (org-keyword-sequence ol kw)
  (and kw (find (lambda (seq) (or (member kw (car seq)) (member kw (cdr seq)))) (org-outline-todo-sequences ol))))

;; The fast-selection choices of OL, (key keyword keyword face) in the order of
;; its keywords, then SPC for none. A key several keywords have goes to
;; the one in the sequence of CURRENT, else to the first, as in Org.
;; OL's keyword specs, one for each keyword, with a key for every one when
;; any has a key: those without get the first letter of their name not
;; taken, else a digit, as Org's `org-assign-fast-keys` gives them.
(define (org-fast-key-specs ol)
  (let* ((specs (let loop ((sps (org-outline-todo-specs ol)) (seen '()) (acc '()))
                  (cond ((null? sps) (reverse acc))
                        ((member (car (car sps)) seen) (loop (cdr sps) seen acc))
                        (else (loop (cdr sps) (cons (car (car sps)) seen) (cons (car sps) acc)))))))
    (if (not (any cadr specs))
        specs
        (let loop ((sps specs) (new '()))
          (if (null? sps)
              (reverse new)
              (let ((sp (car sps)))
                (if (cadr sp)
                    (loop (cdr sps) (cons sp new))
                    (let* ((used (filter-map cadr (append new (cdr sps))))
                           (letters (string->list (string-downcase (car sp))))
                           (key (or (find (lambda (c) (not (memv c used))) letters)
                                    (let digit ((c #\0))
                                      (if (memv c used) (digit (integer->char (+ 1 (char->integer c)))) c)))))
                      (loop (cdr sps) (cons (cons (car sp) (cons key (cddr sp))) new))))))))))

(define (org-todo-fast-choices ol current)
  (let* ((keyed (filter cadr (org-fast-key-specs ol)))
         (seq (org-keyword-sequence ol current))
         (preferred (if seq (append (car seq) (cdr seq)) '()))
         (claims (let loop ((sps (append (filter (lambda (sp) (member (car sp) preferred)) keyed)
                                         (filter (lambda (sp) (not (member (car sp) preferred))) keyed)))
                            (seen '()) (acc '()))
                   (cond ((null? sps) acc)
                         ((memv (cadr (car sps)) seen) (loop (cdr sps) seen acc))
                         (else (loop (cdr sps) (cons (cadr (car sps)) seen) (cons (car sps) acc)))))))
    (if (null? keyed)
        '()
        (append (filter-map (lambda (sp) (and (memq sp claims)
                                              (list (string (cadr sp)) (car sp) (car sp) (todo-keyword-face ol (car sp)))))
                            keyed)
                (list (list "SPC" "clear" #f))))))

(define-command (org-todo s n)
  "Change the TODO state of the current Org heading.
When its keywords have fast-selection keys, as \"TODO(t)\", ask for the
state with one key, SPC for none; otherwise cycle to the next state of
the heading's sequence. With a number N set the Nth keyword; with
\\[universal-argument] \\[universal-argument] start the next sequence, as
Org does."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((raw (current-prefix s)) (cur (org-heading-keyword h)) (all (org-outline-all-keywords ol)))
      (cond ((integer? raw)
             (if (<= 1 raw (length all))
                 (org-set-heading-todo! s (list-ref all (- raw 1)))
                 (error "No such TODO keyword" raw)))
            ((equal? raw '(16)) (org-todo-switch-sequence! s 1))
            ((pair? (org-todo-fast-choices ol cur))
             (read-multiple-choice s org-todo-prompt (org-todo-fast-choices ol cur)
                                   (let ((setter (org-todo-setter s))) (lambda (s kw) (setter kw)))))
            (else
             (let ((b (current-buffer s)))
               (org-apply-session-edits! s (org-edit-cycle-todo text ol h
                                                                #:log-done (option b 'org-log-done)
                                                                #:log-into-drawer (option b 'org-log-into-drawer)))))))))

;; Set the heading's keyword to the first of the sequence STEP away from
;; its own (the first sequence's without one), as Org's nextset and
;; previousset do.
(define (org-todo-switch-sequence! s step)
  (let-values (((text ol h) (org-current-heading s)))
    (let ((kw (org-sequence-head ol (org-heading-keyword h) step)))
      (when kw (org-set-heading-todo! s kw)))))

;; The first keyword of the sequence STEP away from CURRENT's in OL, the
;; first or last sequence's without CURRENT; #f without keywords.
(define (org-sequence-head ol current step)
  (let* ((heads (map (lambda (seq) (car (append (car seq) (cdr seq))))
                     (filter (lambda (seq) (pair? (append (car seq) (cdr seq)))) (org-outline-todo-sequences ol))))
         (seq (org-keyword-sequence ol current))
         (i (and seq (list-index (lambda (hd) (equal? hd (car (append (car seq) (cdr seq))))) heads)))
         (n (length heads)))
    (and (> n 0) (list-ref heads (if i (modulo (+ i step) n) (if (> step 0) 0 (- n 1)))))))

;; The TODO picker's prompt, as Org's fast selection shows it.
(define org-todo-prompt "[a-z..]:Set [SPC]:clear")

(define-command (org-shift-control-right s n)
  "Switch the current Org heading to the next TODO keyword sequence."
  (org-todo-switch-sequence! s 1))

(define-command (org-shift-control-left s n)
  "Switch the current Org heading to the previous TODO keyword sequence."
  (org-todo-switch-sequence! s -1))

;; The keyword STEP from the heading's in all the file's keywords, none
;; past either end, as Org's S-<right> and S-<left> go.
(define (org-todo-step! s step)
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((all (org-outline-all-keywords ol))
           (cur (org-heading-keyword h))
           (i (and cur (list-index (lambda (k) (string=? k cur)) all)))
           (j (cond (i (+ i step)) ((> step 0) 0) (else (- (length all) 1)))))
      (org-set-heading-todo! s (and (<= 0 j) (< j (length all)) (list-ref all j))))))

(define-command (org-priority s n)
  "Cycle the current Org heading's priority (#A -> #B -> #C -> none)."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((cur (org-heading-priority h))
           (next (cond ((not cur) #\A)
                       ((char=? cur #\A) #\B)
                       ((char=? cur #\B) #\C)
                       (else #f)))
           (edits (org-edit-set-priority text ol h next)))
      (org-apply-session-edits! s edits))))

(define (heading-existing-planning-ts text ol h kind)
  (let* ((elems (org-parse-section text (org-heading-body-start h) (org-heading-section-end ol h)))
         (plan (org-section-planning elems))
         (entries (if plan (car (org-element-data plan)) '()))
         (hit (find (lambda (e) (eq? (car e) kind)) entries)))
    (and hit (list-ref hit 5))))

(define-command (org-schedule s n)
  "Set the SCHEDULED timestamp on the current Org heading.
Accepts ISO dates or relative specs (`+2d`, `fri`, `tomorrow`, `HH:MM`),
preserving existing time/repeater/warning; empty clears SCHEDULED."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((existing (heading-existing-planning-ts text ol h 'scheduled))
           (default (if existing (date->string (org-timestamp-day existing)) (date->string (car (local-now))))))
      (org-prompt-edit! s "Scheduled (YYYY-MM-DD / +2d / fri, empty clears): " default '()
                        (lambda (input)
                          (let ((trimmed (string-trim input)))
                            (if (string-null? trimmed)
                                (org-edit-set-planning text ol h 'scheduled #f)
                                (let ((ts (org-parse-relative-date trimmed #:base-ts existing)))
                                  (if ts
                                      (org-edit-set-planning text ol h 'scheduled ts)
                                      (begin (message! s (string-append "Invalid date: " trimmed)) '()))))))))))

(define-command (org-deadline s n)
  "Set the DEADLINE timestamp on the current Org heading.
Accepts ISO dates or relative specs (`+2d`, `fri`, `tomorrow`, `HH:MM`),
preserving existing time/repeater/warning; empty clears DEADLINE."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((existing (heading-existing-planning-ts text ol h 'deadline))
           (default (if existing (date->string (org-timestamp-day existing)) (date->string (car (local-now))))))
      (org-prompt-edit! s "Deadline (YYYY-MM-DD / +2d / fri, empty clears): " default '()
                        (lambda (input)
                          (let ((trimmed (string-trim input)))
                            (if (string-null? trimmed)
                                (org-edit-set-planning text ol h 'deadline #f)
                                (let ((ts (org-parse-relative-date trimmed #:base-ts existing)))
                                  (if ts
                                      (org-edit-set-planning text ol h 'deadline ts)
                                      (begin (message! s (string-append "Invalid date: " trimmed)) '()))))))))))

(define-command (org-set-tags s n)
  "Set the tags on the current Org heading (colon- or space-separated)."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((initial (string-join (org-heading-tags h) ":")))
      (org-prompt-edit! s "Tags: " initial '()
                        (lambda (input)
                          (let ((tags (filter (lambda (t) (not (string-null? t)))
                                              (append-map (lambda (w) (string-split w ":"))
                                                          (string-split (string-trim input))))))
                            (org-edit-set-tags text ol h tags)))))))

(define-command (org-set-property s n)
  "Set a property on the current Org heading (prompts for NAME=VALUE)."
  (let-values (((text ol h) (org-current-heading s)))
    (org-prompt-edit! s "Property (NAME=VALUE): " "" '()
                      (lambda (input)
                        (let ((eq (string-index input #\=)))
                          (if (not eq)
                              (begin (message! s "Use NAME=VALUE (empty value deletes)") '())
                              (let ((k (string-trim (substring input 0 eq)))
                                    (v (string-trim (substring input (+ eq 1)))))
                                (org-edit-set-property text ol h k (if (string-null? v) #f v)))))))))

(define-command (org-set-effort s n)
  "Set the EFFORT property on the current Org heading."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((vals (option (current-buffer s) 'org-effort-values)))
      (org-prompt-edit! s "Effort: " "" vals
                        (lambda (input)
                          (let ((v (string-trim input)))
                            (org-edit-set-property text ol h "EFFORT" (if (string-null? v) #f v))))))))

;; ----- Structural editing commands -----

(define-command (org-do-promote s n)
  "Promote the current Org heading by one level."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((edits (org-edit-promote-heading text ol h)))
      (if (null? edits)
          (message! s "Cannot promote a level-1 heading")
          (org-apply-session-edits! s edits)))))

(define-command (org-do-demote s n)
  "Demote the current Org heading by one level."
  (let-values (((text ol h) (org-current-heading s)))
    (org-apply-session-edits! s (org-edit-demote-heading text ol h))))

(define-command (org-promote-subtree s n)
  "Promote the current Org subtree by one level."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((edits (org-edit-promote-subtree text ol h)))
      (if (null? edits)
          (message! s "Cannot promote a level-1 subtree")
          (org-apply-session-edits! s edits)))))

(define-command (org-demote-subtree s n)
  "Demote the current Org subtree by one level."
  (let-values (((text ol h) (org-current-heading s)))
    (org-apply-session-edits! s (org-edit-demote-subtree text ol h))))

(define-command (org-move-subtree-up s n)
  "Swap the current Org subtree with its previous sibling."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((edits (org-edit-move-subtree-up text ol h)))
      (if (null? edits)
          (message! s "Cannot move subtree past first sibling")
          (begin
            (org-apply-session-edits! s edits)
            (move! s (lambda (_) (car (car edits)))))))))

(define-command (org-move-subtree-down s n)
  "Swap the current Org subtree with its next sibling."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((edits (org-edit-move-subtree-down text ol h)))
      (if (null? edits)
          (message! s "Cannot move subtree past last sibling")
          (let* ((a-start (org-heading-start h))
                 (a-len (- (org-heading-subtree-end h) a-start))
                 (e (car edits))
                 (total-len (- (cadr e) (car e)))
                 (new-pos (+ a-start (- total-len a-len))))
            (org-apply-session-edits! s edits)
            (move! s (lambda (_) (min new-pos (document-length (doc s))))))))))

(define-command (org-meta-return s n)
  "Insert a new list item when in a list, or a heading at current level."
  (let* ((pair (org-doc-outline (doc s)))
         (list-res (org-edit-insert-list-item (car pair) (cdr pair) (point s) #:checkbox? #f))
         (res (or list-res (org-edit-insert-heading (car pair) (cdr pair) (point s) #:respect-content? #f))))
    (org-apply-session-edits! s (car res))
    (move! s (lambda (_) (min (cdr res) (document-length (doc s)))))))

(define-command (org-insert-todo-heading s n)
  "Insert a new checkbox item when in a list, or a TODO heading."
  (let* ((pair (org-doc-outline (doc s)))
         (list-res (org-edit-insert-list-item (car pair) (cdr pair) (point s) #:checkbox? #t))
         (res (or list-res (org-edit-insert-heading (car pair) (cdr pair) (point s) #:todo "TODO"))))
    (org-apply-session-edits! s (car res))
    (move! s (lambda (_) (min (cdr res) (document-length (doc s)))))))

(define-command (org-shift-right s n)
  "Shift timestamp at point +1 day, or set the heading's next TODO keyword.
The keywords are all the file's, in order, then none."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (ts-edits (org-edit-shift-timestamp-at (car pair) (point s) (max 1 n))))
    (if (pair? ts-edits)
        (org-apply-session-edits! s ts-edits)
        (org-todo-step! s 1))))

(define-command (org-shift-left s n)
  "Shift timestamp at point -1 day, or set the heading's previous TODO keyword.
The keywords are all the file's, in order, then none."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (ts-edits (org-edit-shift-timestamp-at (car pair) (point s) (- (max 1 n)))))
    (if (pair? ts-edits)
        (org-apply-session-edits! s ts-edits)
        (org-todo-step! s -1))))

(define-command (org-shift-up s n)
  "Shift timestamp at point +1 day, or raise heading priority."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (ts-edits (org-edit-shift-timestamp-at (car pair) (point s) (max 1 n))))
    (if (pair? ts-edits)
        (org-apply-session-edits! s ts-edits)
        (let-values (((text ol h) (org-current-heading s)))
          (let* ((cur (org-heading-priority h))
                 (nxt (case cur ((#\C) #\B) ((#\B) #\A) ((#\A) #f) (else #\C))))
            (org-apply-session-edits! s (org-edit-set-priority text ol h nxt)))))))

(define-command (org-shift-down s n)
  "Shift timestamp at point -1 day, or lower heading priority."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (ts-edits (org-edit-shift-timestamp-at (car pair) (point s) (- (max 1 n)))))
    (if (pair? ts-edits)
        (org-apply-session-edits! s ts-edits)
        (let-values (((text ol h) (org-current-heading s)))
          (let* ((cur (org-heading-priority h))
                 (nxt (case cur ((#\A) #\B) ((#\B) #\C) ((#\C) #f) (else #\A))))
            (org-apply-session-edits! s (org-edit-set-priority text ol h nxt)))))))

(define-command (org-id-get-create s n)
  "Ensure the current Org heading has a UUID `:ID:` property."
  (let-values (((text ol h) (org-current-heading s)))
    (let ((existing (org-heading-property text ol h "ID")))
      (if existing
          (message! s (string-append "Existing :ID: " existing))
          (let ((nid (org-new-id)))
            (org-apply-session-edits! s (org-edit-set-property text ol h "ID" nid))
            (message! s (string-append "Created :ID: " nid)))))))

(define-command (org-refile s n)
  "Move the current Org subtree into another Org node (file or heading)."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((orig-v (session-view s))
           (orig-d (view-document orig-v))
           (orig-rev (document-revision orig-d))
           (h-start (org-heading-start h))
           (h-end (org-heading-subtree-end h))
           (h-lvl (org-heading-level h))
           (sub-text (org-slice-bytes text h-start h-end))
           (idx (org-mem-current-index))
           (cands (node-choice-candidates idx)))
      (completing-read
       s "Refile to node: " (map car cands)
       #:require-match #t
       #:accept
       (lambda (s cand)
         (let ((hit (assoc (cand->string cand) cands)))
           (when hit
             (let* ((nd (cdr hit))
                    (t-path (absolute-path (org-mem-node-path nd)))
                    (same-doc? (and (document-path orig-d)
                                    (string=? (absolute-path (document-path orig-d)) t-path)))
                    (t-lvl (+ (org-mem-node-level nd) 1))
                    (releveled (org-edit-relevel-subtree sub-text (- t-lvl h-lvl))))
               (if same-doc?
                   (message! s "Cross-file refile supported; use M-up/M-down within same file")
                   (let* ((td (file-document t-path))
                          (tpair (org-doc-outline td))
                          (nid (org-mem-node-id nd))
                          (th (and (org-mem-node-heading-index nd)
                                   (find-unique-heading-by-id (car tpair) (cdr tpair) nid))))
                     (if (and (org-mem-node-heading-index nd) (not th))
                         (message! s "Refile target heading is missing or ambiguous")
                         (if (not (= (document-revision orig-d) orig-rev))
                             (message! s "Source buffer changed; refile cancelled")
                             (let* ((tv (make-view td "user"))
                                    (old-t-str (document-string td))
                                    (add-edits (org-capture-append-edits (car tpair) releveled #:heading th)))
                               (check-editable! tv)
                               (check-editable! orig-v)
                               (view-edit-at! tv (document-revision td) add-edits "new")
                               (guard (e (#t
                                          (guard (_ (#t #f))
                                            (view-edit-at! tv (document-revision td)
                                                           (list (list 0 (document-length td) old-t-str)) "new"))
                                          (raise e)))
                                 (view-edit-at! orig-v orig-rev (list (list h-start h-end "")) "new"))
                               (message! s (string-append "Refiled to " (org-mem-node-title nd))))))))))))))))

(define-command (org-archive-subtree s n)
  "Archive the current Org subtree to `<file>_archive`."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((orig-v (session-view s))
           (orig-d (view-document orig-v))
           (orig-rev (document-revision orig-d))
           (p (document-path orig-d)))
      (if (not p)
          (message! s "Save buffer before archiving")
          (let* ((arch-path (string-append (absolute-path p) "_archive"))
                 (h-start (org-heading-start h))
                 (h-end (org-heading-subtree-end h))
                 (sub-text (org-edit-relevel-subtree (org-slice-bytes text h-start h-end) (- 1 (org-heading-level h))))
                 (ad (file-document arch-path))
                 (av (make-view ad "user"))
                 (add-edits (org-capture-append-edits (document-string ad) sub-text)))
            (check-editable! av)
            (check-editable! orig-v)
            (view-edit-at! av (document-revision ad) add-edits "new")
            (save-document! ad)
            (view-edit-at! orig-v orig-rev (list (list h-start h-end "")) "new")
            (message! s (string-append "Archived to " (abbreviate-path arch-path))))))))

(define-command (org-babel-execute-buffer s n)
  "Execute all executable Org source blocks in the current buffer."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (blks (org-babel-blocks (car pair) (cdr pair)))
         (ran 0))
    ;; Execute from bottom to top so earlier byte offsets stay valid!
    (for-each
     (lambda (blk)
       (unless (or (org-babel-eval-disabled? blk) (org-babel-async? blk))
         (move! s (lambda (_) (org-src-block-body-start blk)))
         (org-babel-execute-src-block s 1)
         (set! ran (+ ran 1))))
     (reverse blks))
    (message! s (string-append "Executed " (number->string ran) " source block(s)"))))

(define-command (org-edit-src-exit s n)
  "Write the `*Org Src*` buffer back into its originating Org source block."
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b))))
    (if (not (and (hash-table? st) (hash-table-ref/default st 'src-orig-doc #f)))
        (message! s "Not in an Org source edit buffer")
        (let* ((orig-d (hash-table-ref st 'src-orig-doc))
               (orig-rev (hash-table-ref st 'src-orig-rev))
               (bstart (hash-table-ref st 'src-body-start))
               (bend (hash-table-ref st 'src-body-end))
               (new-body (document-string (doc s)))
               (new-body (if (or (string=? new-body "") (string-suffix? "\n" new-body))
                             new-body
                             (string-append new-body "\n"))))
          (if (not (equal? orig-rev (document-revision orig-d)))
              (message! s "Originating Org buffer changed; refusing stale writeback")
              (let ((v (make-view orig-d "user")))
                (check-editable! v)
                (view-edit-at! v orig-rev (list (list bstart bend new-body)) "new")
                (show-document! s orig-d)
                (drop-buffer! s b)
                (message! s "Updated Org source block")))))))

(define-command (org-edit-src-abort s n)
  "Discard edits in `*Org Src*` and return to the Org buffer."
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (orig-d (and (hash-table? st) (hash-table-ref/default st 'src-orig-doc #f))))
    (when orig-d (show-document! s orig-d))
    (when b (drop-buffer! s b))
    (message! s "Aborted Org source edit")))

(define-minor-mode org-src-edit-mode
  "Minor mode for editing an Org source block body in its native major mode."
  #:keys '(("C-c C-c" org-edit-src-exit)
           ("C-c '" org-edit-src-exit)
           ("C-c C-k" org-edit-src-abort))
  #:normal '(("SPC m c" org-edit-src-exit)
             ("SPC m k" org-edit-src-abort)))

(define-command (org-edit-special s n)
  "Edit the Org source block at point in a dedicated native major-mode buffer."
  (let* ((d (doc s))
         (rev (document-revision d))
         (pair (org-doc-outline d))
         (blk (org-babel-block-at (car pair) (cdr pair) (point s))))
    (if (not blk)
        (message! s "No Org source block at point")
        (let* ((lang (org-src-block-lang blk))
               (fake-file (string-append "src." (lang-extension lang)))
               (mode (mode-for-file fake-file))
               (st (make-hash-table))
               (nd (make-document (org-src-block-body blk)))
               (nb (make-generated-buffer! (string-append "*Org Src " lang "*") nd mode #:state st)))
          (hash-table-set! st 'src-orig-doc d)
          (hash-table-set! st 'src-orig-rev rev)
          (hash-table-set! st 'src-body-start (org-src-block-body-start blk))
          (hash-table-set! st 'src-body-end (org-src-block-body-end blk))
          (show-buffer! s nb)
          (toggle-mode! s 'org-src-edit-mode)
          (message! s "Edit block: C-c C-c to commit, C-c C-k to abort")))))

(define-command (org-export s n)
  "Export the current Org buffer to Markdown (`md`), HTML (`html`), or Hugo (`hugo`)."
  (let* ((d (doc s))
         (pair (org-doc-outline d)))
    (completing-read
     s "Export format: " '("md — Markdown" "html — HTML" "hugo — Hugo Markdown")
     #:require-match #f
     #:accept
     (lambda (s cand)
       (let* ((c (string-downcase (string-trim (cand->string cand))))
              (out+mode
               (cond
                 ((string-prefix? "html" c) (cons (org->html (car pair) (cdr pair)) 'text-mode))
                 ((string-prefix? "hugo" c) (cons (org->hugo (car pair) (cdr pair)) 'text-mode))
                 (else (cons (org->markdown (car pair) (cdr pair)) 'text-mode))))
              (buf (make-generated-buffer! "*Org Export*" (make-document (car out+mode)) (cdr out+mode))))
         (pop-to-buffer! s buf)
         (message! s (string-append "Exported Org to " c)))))))

(define-command (org-insert-heading-respect-content s n)
  "Insert a new Org heading after the current subtree's content."
  (let* ((pair (org-doc-outline (doc s)))
         (res (org-edit-insert-heading (car pair) (cdr pair) (point s) #:respect-content? #t)))
    (org-apply-session-edits! s (car res))
    (move! s (lambda (_) (min (cdr res) (document-length (doc s)))))))

(define (read-process-stream p stream)
  (let loop ((chunks '()))
    (let ((c (process-read p stream)))
      (if (eof-object? c)
          (apply string-append (reverse chunks))
          (loop (cons c chunks))))))

(define (run-external-babel-sync dir prog args stdin-text)
  (call-with-process-at dir prog args
    (lambda (p)
      (when stdin-text (process-write p stdin-text))
      (process-close-input p)
      (let* ((err-task (spawn (lambda () (read-process-stream p 'stderr))))
             (out (read-process-stream p 'stdout))
             (err (task-join err-task))
             (status (process-wait p)))
        (values status (if (and (string? err) (> (string-length err) 0))
                           (string-append out (if (and (> (string-length out) 0)
                                                       (not (string-suffix? "\n" out)))
                                                  "\n" "")
                                          err)
                           out))))))

(define (resolve-babel-dir s blk)
  (let* ((dval (header-arg-ref (org-src-block-params blk) ":dir" #f))
         (base (default-directory s)))
    (cond
      ((not dval) base)
      ((or (string-prefix? "/" dval) (string-prefix? "~" dval))
       (absolute-path (expand-tilde dval)))
      (else (absolute-path (path-join-clean base dval))))))

(define (replace-async-placeholder! d placeholder formatted)
  ;; Locate the exact unmodified placeholder line `: <token>\n` in live document D
  ;; and replace only that exact line via revision-checked view-edit-at!.
  (let* ((rev (document-revision d))
         (txt (document-string d))
         (needle (string-append ": " placeholder "\n"))
         (ci (string-contains txt needle)))
    (when (and ci (or (= ci 0) (char=? (string-ref txt (- ci 1)) #\newline)))
      (let* ((b-from (bytevector-length (string->utf8 (substring txt 0 ci))))
             (b-to (+ b-from (bytevector-length (string->utf8 needle))))
             (v (make-view d "user")))
        (view-edit-at! v rev (list (list b-from b-to formatted)) "new")))))

(define-command (org-babel-execute-src-block s n)
  "Execute the Org source block at point and insert or update `#+RESULTS:`."
  (let* ((orig-v (session-view s))
         (d (view-document orig-v))
         (orig-rev (document-revision d))
         (pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (blk (org-babel-block-at text ol (point s))))
    (cond
      ((not blk)
       (message! s "No Org source block at point"))
      ((org-babel-eval-disabled? blk)
       (message! s "Evaluation disabled by :eval no"))
      (else
       (let* ((lang (string-downcase (org-src-block-lang blk)))
              (params (org-src-block-params blk))
              (body (org-babel-expand-body text ol blk)))
         (cond
           ((or (string=? lang "scheme") (string=? lang "techne"))
            (guard (e (#t (message! s (string-append "Babel error: " (error-object-message e)))))
              (let* ((out (org-babel-eval-scheme body params))
                     (edits (org-babel-results-edits text blk out #:outline ol)))
                (if (pair? edits)
                    (begin (check-editable! orig-v)
                           (view-edit-at! orig-v orig-rev edits "new")
                           (message! s "Babel: updated #+RESULTS:"))
                    (message! s (string-append "Babel => " (string-trim out)))))))
           (else
            (guard (e (#t (message! s (string-append "Babel error: " (error-object-message e)))))
              (let ((cmd (org-babel-command-for blk #:body body)))
                (if (not cmd)
                    (message! s (string-append "Unsupported Babel language: " lang))
                    (let ((dir (resolve-babel-dir s blk))
                          (prog (car cmd))
                          (args (cadr cmd))
                          (stdin-text (caddr cmd)))
                      (if (org-babel-async? blk)
                          ;; Asynchronous execution: insert plain fixed-width placeholder line,
                          ;; then replace only that exact line on completion (never nesting wrappers).
                          (let* ((token (string-append "<async:org-babel-" (org-new-id) ">"))
                                 (plain-blk (make-org-src-block (org-src-block-name blk)
                                                                (org-src-block-lang blk)
                                                                '((":results" . "replace"))
                                                                body
                                                                (org-src-block-start blk)
                                                                (org-src-block-end blk)
                                                                (org-src-block-body-start blk)
                                                                (org-src-block-body-end blk)
                                                                (org-src-block-heading-index blk)))
                                 (edits (org-babel-results-edits text plain-blk token #:outline ol)))
                            (when (pair? edits)
                              (check-editable! orig-v)
                              (view-edit-at! orig-v orig-rev edits "new"))
                            (message! s (string-append "Babel: running " lang " asynchronously..."))
                            (spawn
                             (lambda ()
                               (guard (e (#t (replace-async-placeholder!
                                              d token
                                              (string-append ": ERROR: " (error-object-message e) "\n"))
                                             (message! s (string-append "Babel async failed: " (error-object-message e)))))
                                 (let-values (((_status out) (run-external-babel-sync dir prog args stdin-text)))
                                   (let ((formatted (or (format-babel-result out lang params) "")))
                                     (replace-async-placeholder! d token formatted)
                                     (message! s (string-append "Babel async finished (" lang ")"))))))))
                          ;; Synchronous execution: apply edits against originating view & revision.
                          (let-values (((_status out) (run-external-babel-sync dir prog args stdin-text)))
                            (let ((edits (org-babel-results-edits text blk out #:outline ol)))
                              (if (pair? edits)
                                  (begin (check-editable! orig-v)
                                         (view-edit-at! orig-v orig-rev edits "new")
                                         (message! s "Babel: updated #+RESULTS:"))
                                  (message! s (string-append "Babel => " (string-trim out))))))))))))))))))

(define-command (org-babel-tangle s n)
  "Tangle all `:tangle` source blocks in the current Org buffer to disk."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (src-path (document-path d)))
    (guard (e (#t (message! s (string-append "Tangle failed: " (error-object-message e)))))
      (let ((files (org-babel-tangle-file! (car pair) (cdr pair) #:source-path src-path)))
        (if (null? files)
            (message! s "No :tangle blocks found")
            (message! s (string-append "Tangled " (number->string (length files))
                                       " file(s): " (string-join files ", "))))))))

(define-command (org-babel-remove-result s n)
  "Remove the `#+RESULTS:` block for the Org source block at point."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (blk (org-babel-block-at (car pair) (cdr pair) (point s))))
    (if (not blk)
        (message! s "No Org source block at point")
        (let ((edits (org-babel-remove-result-edits (car pair) blk #:outline (cdr pair))))
          (if (null? edits)
              (message! s "No #+RESULTS: block to remove")
              (begin
                (org-apply-session-edits! s edits)
                (message! s "Removed #+RESULTS:")))))))

(define-command (org-ctrl-c-ctrl-c s n)
  "Perform a context-sensitive Org action at point.
Executes a source block, aligns a table, or toggles checkboxes and
updates headline statistics cookies."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (p (point s))
         (blk (org-babel-block-at text ol p)))
    (cond
      (blk (org-babel-execute-src-block s n))
      ((let ((edits (org-edit-align-table text ol p)))
         (and (pair? edits) edits))
       => (lambda (edits)
            (org-apply-session-edits! s edits)
            (message! s "Aligned table")))
      (else
       (let-values (((text ol h) (org-current-heading s)))
         (let ((edits (org-edit-toggle-checkbox text ol h p)))
           (if (pair? edits)
               (org-apply-session-edits! s edits)
               (message! s "Nothing to do here"))))))))

;; ----- Link following & meeting link opener -----

(define (meeting-url? url)
  (or (string-prefix? "https://meet.google.com/" url)
      (string-prefix? "https://teams.microsoft.com/meet/" url)
      (string-prefix? "https://teams.microsoft.com/l/meetup-join/" url)))

(define (clean-url url)
  (let loop ((e (string-length url)))
    (if (and (> e 0) (memv (string-ref url (- e 1)) '(#\] #\) #\. #\, #\; #\:)))
        (loop (- e 1))
        (substring url 0 e))))

(define (org-meeting-links-in text)
  (let ((inlines (org-parse-inline text 0 (org-utf8-length text))))
    (delete-duplicates
     (filter-map (lambda (in)
                   (and (eq? (org-inline-kind in) 'link)
                        (let ((u (clean-url (car (org-inline-data in)))))
                          (and (meeting-url? u) u))))
                 inlines))))

(define (open-external-url! s url)
  (note-effect! 'external)
  (spawn (lambda ()
           (guard (e (#t (message! s (string-append "Could not open " url))))
             (call-with-process "xdg-open" (list url) process-wait
                                #:stdin 'null #:stdout 'null #:stderr 'null))))
  (message! s (string-append "Opening " url)))

(define (jump-to-heading-title! s ol text title)
  (let* ((hs (org-outline-headings ol))
         (n (vector-length hs)))
    (let loop ((i 0))
      (cond
        ((>= i n) (message! s (string-append "Heading not found: " title)))
        ((string-ci=? (org-heading-title text (vector-ref hs i)) title)
         (move! s (lambda (_) (org-heading-start (vector-ref hs i)))))
        (else (loop (+ i 1)))))))

(define-command (org-open-at-point s n)
  "Open the Org link at point (file:, http(s):, heading target *Title)."
  (let* ((d (doc s))
         (link (org-link-at-point d (point s))))
    (if (not link)
        (message! s "No Org link at point")
        (let ((raw (car (org-inline-data link))))
          (cond
            ((or (string-prefix? "https://" raw) (string-prefix? "http://" raw))
             (open-external-url! s raw))
            ((string-prefix? "id:" raw)
             (let* ((nid (string-trim (substring raw 3)))
                    (idx (org-mem-current-index))
                    (nd (org-mem-find-node idx nid)))
               (if (not nd)
                   (message! s (string-append "Org node not found: " nid))
                   (org-visit-node! s nd))))
            ((string-prefix? "file:" raw)
             (let* ((path (substring raw 5))
                    (base (default-directory s))
                    (full (if (or (string-prefix? "/" path) (string-prefix? "~" path) (not base))
                              path
                              (path-join-clean base path))))
               (file-visit! s full)))
            ((string-prefix? "*" raw)
             (let ((pair (org-doc-outline d)))
               (jump-to-heading-title! s (cdr pair) (car pair) (substring raw 1))))
            (else
             (message! s (string-append "Unsupported link: " raw))))))))

;; Open the link RAW of document D: a web address, id:, file: relative
;; to D's directory, or *Heading in D.
(define (org-open-link! s d raw)
  (cond
    ((or (string-prefix? "https://" raw) (string-prefix? "http://" raw))
     (open-external-url! s raw))
    ((string-prefix? "id:" raw)
     (let* ((nid (string-trim (substring raw 3)))
            (nd (org-mem-find-node (org-mem-current-index) nid)))
       (if nd (org-visit-node! s nd) (message! s (string-append "Org node not found: " nid)))))
    ((string-prefix? "file:" raw)
     (let* ((path (substring raw 5))
            (base (and (document-path d) (directory-of (absolute-path (document-path d))))))
       (file-visit! s (if (or (string-prefix? "/" path) (string-prefix? "~" path) (not base)) path (path-join-clean base path)))))
    ((string-prefix? "*" raw)
     (show-document! s d)
     (let ((pair (org-doc-outline d)))
       (jump-to-heading-title! s (cdr pair) (car pair) (substring raw 1))))
    (else (message! s (string-append "Unsupported link: " raw)))))

(define-command (org-open-meeting-link s n)
  "Open a meeting link in the current Org entry. With a prefix, choose the link."
  (if (not (eq? (buffer-mode (session-buffer s)) 'org-mode))
      (message! s "Not in an Org buffer")
      (let* ((pair (org-doc-outline (doc s)))
             (text (car pair))
             (h (org-heading-at (cdr pair) (point s)))
             (slice (if h (org-slice-bytes text (org-heading-start h) (org-heading-subtree-end h)) text)))
        (org-join-meeting! s (org-meeting-links-in slice) (sget s 'current-prefix)))))

