;; ----- Habit logging & interactive Agenda lens -----

(define-command (org-habit-log s n)
  "Log one habit completion into `:LOGBOOK:` for the current Org heading."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((hspec (org-heading-habit-spec text ol h))
           (unit (and hspec (org-habit-spec-unit hspec))))
      (if (and unit (not (eq? unit 'times)))
          (let* ((orig-v (session-view s))
                 (orig-d (view-document orig-v))
                 (orig-rev (document-revision orig-d))
                 (title (org-heading-title text h))
                 (u-str (symbol->string unit)))
            (completing-read
             s (string-append "Log " title " (" u-str "): ") '()
             #:require-match #f
             #:accept
             (lambda (s cand)
               (let ((amt (string->number (string-trim (cand->string cand)))))
                 (cond
                   ((or (not amt) (<= amt 0))
                    (message! s (string-append "Expected a positive number of " u-str)))
                   ((not (= (document-revision orig-d) orig-rev))
                    (message! s "Buffer changed; habit log cancelled"))
                   (else
                    (let ((edits (org-edit-log-habit text ol h #:now (local-now) #:amount amt #:unit unit)))
                      (check-editable! orig-v)
                      (view-edit-at! orig-v orig-rev edits "new")
                      (message! s (string-append "Logged habit: " title)))))))))
          (let ((edits (org-edit-log-habit text ol h #:now (local-now))))
            (org-apply-session-edits! s edits)
            (message! s (string-append "Logged habit: " (org-heading-title text h))))))))

(define (expand-tilde path)
  (cond
    ((string=? path "~") (or (get-environment-variable "HOME") path))
    ((string-prefix? "~/" path)
     (let ((home (get-environment-variable "HOME")))
       (if home (string-append home "/" (substring path 2)) path)))
    (else path)))

(define (org-resolved-directory)
  (absolute-path (expand-tilde (option #f 'org-directory))))

(define (org-resolved-daily-directory)
  (absolute-path (expand-tilde (option #f 'org-daily-directory))))

(define (org-resolved-watch-dirs)
  (let ((dirs (option #f 'org-mem-watch-dirs)))
    (map (lambda (p) (absolute-path (expand-tilde p)))
         (if (pair? dirs) dirs (list (option #f 'org-directory))))))

(define (path-in-dir? path dir)
  (let* ((ap (absolute-path (expand-tilde path)))
         (ad (absolute-path (expand-tilde dir)))
         (prefix (if (string-suffix? "/" ad) ad (string-append ad "/"))))
    (string-prefix? prefix ap)))

(define %org-mem #f)

(define (live-org-buffer-entries)
  (filter-map
   (lambda (b)
     (and (eq? (buffer-mode b) 'org-mode)
          (let* ((d (buffer-document b))
                 (p (and (document-path d) (absolute-path (document-path d))))
                 (pair (org-doc-outline d)))
            (and p (cons p pair)))))
   (buffer-list)))

(define (org-mem-current-index)
  "Return the synced global `org-mem-index` covering watched dirs and open buffers."
  (let ((roots (org-resolved-watch-dirs)))
    (when (not %org-mem)
      (set! %org-mem (make-org-mem roots #:todo-sequences (option #f 'org-todo-keywords))))
    (unless (equal? (org-mem-index-roots %org-mem) roots)
      (set-org-mem-index-roots! %org-mem roots))
    (org-mem-sync! %org-mem #:live-buffers (live-org-buffer-entries))))

(define (agenda-collect-sources #:index [idx (org-mem-current-index)])
  ;; Collect open org-mode buffers plus dynamic #+filetags: todo files from org-mem,
  ;; default agenda files under org-directory, and explicit org-agenda-files.
  ;; Each item is (source buffer snapshot-revision-or-#f).
  (let* ((open-org (filter (lambda (b) (eq? (buffer-mode b) 'org-mode)) (buffer-list)))
         (seen-paths (make-hash-table))
         (from-buffers
          (map (lambda (b)
                 (let* ((d (buffer-document b))
                        (p (or (document-path d)
                                (string-append (buffer-name b) " #" (number->string (document-id d)))))
                        (pair (org-doc-outline d)))
                   (when (document-path d) (hash-table-set! seen-paths (absolute-path (document-path d)) #t))
                   (list (make-org-source p (car pair) (cdr pair)) b (document-revision d))))
               open-org))
         (org-dir (org-resolved-directory))
         (todo-files (org-mem-todo-files idx))
         (def-files (map (lambda (f)
                           (if (or (string-prefix? "/" f) (string-prefix? "~" f))
                               (absolute-path (expand-tilde f))
                               (path-join-clean org-dir f)))
                         (option #f 'org-default-agenda-files)))
         (cfg-files (map (lambda (f) (absolute-path (expand-tilde f))) (option #f 'org-agenda-files)))
         (disk-candidates (append todo-files def-files cfg-files))
         (seqs (option #f 'org-todo-keywords))
         (from-disk
          (filter-map
           (lambda (abs)
             (and (not (hash-table-ref/default seen-paths abs #f))
                  (begin
                    (hash-table-set! seen-paths abs #t)
                    (or (let ((cached (org-mem-file-source idx abs)))
                          (and cached (list cached #f #f)))
                        (and (path-exists? abs)
                             (guard (e (#t #f))
                               (let* ((txt (file->string abs))
                                      (ol (org-parse-outline txt #:todo-sequences seqs)))
                                 (list (make-org-source abs txt ol) #f #f))))))))
           disk-candidates)))
    (append from-buffers from-disk)))

(define (habit-status-face hev)
  (case (org-habit-eval-status hev)
    ((satisfied on-track cooldown) 'org.agenda.habit.ok)
    ((at-risk) 'org.agenda.habit.risk)
    ((must-today) 'org.agenda.habit.must)
    (else 'org.agenda.habit.missed)))

(define (pad-col s width)
  (let ((len (string-length s)))
    (if (>= len width) s (string-append s (make-string (- width len) #\space)))))

(define (trunc-pad-col s width)
  ;; Fixed-width column: truncates with "…" when longer than WIDTH, pads with spaces when shorter.
  (let ((len (string-length s)))
    (cond
      ((<= len width) (string-append s (make-string (- width len) #\space)))
      ((<= width 1) (substring s 0 width))
      (else (string-append (substring s 0 (- width 1)) "…")))))

;; A keyword's pill in the agenda takes the colour its face has in text.
(define (todo-badge-face ol kw)
  (if (not kw)
      'org.keyword
      (case (todo-keyword-face ol kw)
        ((org.todo.review) 'org.agenda.review.badge)
        ((org.todo.active) 'org.agenda.active.badge)
        ((org.todo.onhold) 'org.agenda.onhold.badge)
        ((org.todo.project) 'org.agenda.project.badge)
        ((org.todo.cancel) 'org.agenda.cancel.badge)
        ((org.done) 'org.agenda.done.badge)
        (else 'org.agenda.todo.badge))))

(define (prio-badge-face prio)
  (case prio
    ((#\A) 'org.agenda.prio.a)
    ((#\B) 'org.agenda.prio.b)
    (else 'org.agenda.prio.c)))

(define (habit-bar-face hev)
  (case (org-habit-eval-status hev)
    ((satisfied on-track cooldown) 'org.agenda.habit.bar.ok)
    ((at-risk) 'org.agenda.habit.bar.risk)
    ((must-today) 'org.agenda.habit.bar.must)
    (else 'org.agenda.habit.bar.miss)))

(define (group-hidden-tags group-name)
  ;; Hide tags already implied by the group header so rows stay crisp.
  (cond
    ((string=? group-name "Habit: ora") '("prayer" "religie"))
    ((string=? group-name "Habit: corpus") '("lichaam"))
    (else '())))

(define (format-habit-right-bar hev)
  ;; Compact fixed-width visual bar (22 chars) with progress + status glyph.
  (let* ((prog (org-habit-eval-progress hev))
         (targ (max 1 (org-habit-eval-target hev)))
         (status (org-habit-eval-status hev))
         (filled (min 14 (quotient (* prog 14) targ)))
         (bar (string-append (make-string filled #\█)
                             (make-string (- 14 filled) #\░)))
         (glyph (case status
                  ((satisfied) " ✓ ")
                  ((on-track cooldown) " · ")
                  ((at-risk) " ! ")
                  ((must-today) " ! ")
                  (else " ✕ ")))
         (lbl (string-append " " (number->string prog) "/" (number->string targ) " " bar glyph)))
    (list (list lbl (habit-bar-face hev)))))

(define (format-agenda-entry-row key group-name entry meta-map marked?)
  (let* ((src (org-entry-source entry))
         (h (org-entry-heading entry))
         (ol (org-source-outline src))
         (text (org-source-text src))
         (title (org-heading-title text h))
         (hev (org-entry-habit entry))
         (reason (org-entry-reason entry))
         (past? (memq reason '(scheduled-past deadline-past)))
         (t (org-entry-time entry))
         (et (org-entry-end-time entry))
         (ef (org-entry-effort entry))
         (kw (org-heading-keyword h))
         (prio (org-heading-priority h))
         (hidden-tags (append (map string-downcase (option #f 'org-agenda-hide-tags))
                              (group-hidden-tags group-name)))
         (tags (filter (lambda (tg) (not (member (string-downcase tg) hidden-tags)))
                       (org-entry-tags entry)))
         (meta (hash-table-ref/default meta-map src '(#f #f)))
         (buf (car meta))
         (snap-rev (cadr meta))
         (cat-str (string-append (trunc-pad-col (org-entry-category entry) 16) "  "))
         (cat-face (if past? 'org.agenda.cat.past 'org.agenda.cat))
         (time-str (cond
                     (hev (make-string 13 #\space))
                     ((and t et) (pad-col (string-append (format-time t) "-" (format-time et)) 13))
                     (t (pad-col (format-time t) 13))
                     (else (trunc-pad-col (org-entry-label entry) 13))))
         (time-face (if t 'org.timestamp.active 'org.agenda.cat.past))
         (eff-str (if ef (pad-col (org-format-duration ef) 6) (make-string 6 #\space)))
         (kw-runs (if kw
                      (list (list (string-append " " kw " ") (todo-badge-face ol kw))
                            (make-string (max 1 (- 6 (string-length kw))) #\space))
                      (list (make-string 8 #\space))))
         (prio-runs (if prio
                        (list (list (string-append " #" (string prio) " ") (prio-badge-face prio)) " ")
                        (list (make-string 5 #\space))))
         (title-col 40)
         (title-disp (trunc-pad-col title title-col))
         (title-face (if past? 'org.agenda.cat.past 'default))
         (right-runs
          (cond
            (hev (cons "  " (format-habit-right-bar hev)))
            ((pair? tags)
             (cons "  "
                   (append-map (lambda (tg)
                                 (list (list (string-append " " tg " ") 'org.agenda.tag.badge) " "))
                               tags)))
            (else '())))
         (runs
          (append (if marked? (list '("* " match)) (list "  "))
                  (list (list cat-str cat-face)
                        (list (string-append time-str " ") time-face)
                        (list (string-append eff-str " ") 'org.agenda.effort))
                  kw-runs prio-runs (list (list title-disp title-face)) right-runs)))
    (row #:key (string-append key "|" (org-entry-key entry))
         #:target (target 'org-entry (list entry buf snap-rev))
         runs)))

(define (build-time-grid-rows group-name entries is-today? now-min item-row)
  ;; Interleave 08:00..20:00 time-grid rows and a `now` line with timed schedule events.
  (let* ((ev-times (map (lambda (e) (or (org-entry-time e) -1)) entries))
         (grid-hours (filter (lambda (m) (not (member m ev-times))) '(480 600 720 840 960 1080 1200)))
         (grid-items (map (lambda (m) (list m 'grid #f)) grid-hours))
         (now-item (if is-today? (list (list now-min 'now #f)) '()))
         (ev-items (map (lambda (e) (list (or (org-entry-time e) 0) 'event e)) entries))
         (merged (sort (append grid-items now-item ev-items)
                       (lambda (a b)
                         (if (= (car a) (car b))
                             (let ((rank (lambda (k) (case k ((event) 0) ((now) 1) (else 2)))))
                               (< (rank (cadr a)) (rank (cadr b))))
                             (< (car a) (car b)))))))
    (map (lambda (item)
           (let ((m (car item))
                 (kind (cadr item))
                 (e (caddr item)))
             (case kind
               ((event) (item-row e))
               ((now)
                (row #:key (string-append group-name "|grid:now")
                     (list (list (string-append (make-string 20 #\space)
                                                (format-time m) "......  now ────────────────────────────────────────")
                                 'org.agenda.now))))
               (else
                (row #:key (string-append group-name "|grid:" (number->string m))
                     (list (list (string-append (make-string 20 #\space)
                                                (format-time m) "......  ────────────────────")
                                 'org.agenda.grid)))))))
         merged)))

;; Which heading an entry is: its file and where the heading starts in the
;; snapshot the agenda was built from. Marks are keyed by it and keyed
;; again, or dropped, each time the agenda is built (`agenda-rekey-marks`),
;; so a mark never passes to another heading that took its place.
(define (agenda-mark-key e)
  (list (org-source-path (org-entry-source e)) (org-heading-start (org-entry-heading e))))

;; MARKS, each (key . entry-info), keyed by where their headings are now;
;; those whose heading is gone are left out.
(define (agenda-rekey-marks marks)
  (filter-map (lambda (mark)
                (let-values (((d _opened _text _ol h) (guard (e (#t (values #f #f #f #f #f))) (resolve-agenda-target (cdr mark)))))
                  (and h (cons (list (car (car mark)) (org-heading-start h)) (cdr mark)))))
              marks))

(define (agenda-entry-visible? st e)
  (every (lambda (spec) ((caddr spec) e)) (hash-table-ref/default st 'filters '())))

(define (agenda-item-row st key name entry meta-map)
  (format-agenda-entry-row key name entry meta-map
    (assoc (agenda-mark-key entry) (hash-table-ref/default st 'marks '()))))

(define (agenda-group-rows st group entries meta-map prefix today? multi? now-min)
  (let* ((name (org-group-result-name group))
         (key (string-append prefix "|" name))
         (grid? (eq? (org-group-result-render group) 'time-grid))
         (es (filter (lambda (e) (agenda-entry-visible? st e)) entries))
         (item-row (lambda (e) (agenda-item-row st key name e meta-map))))
    (if (and (null? es) (not (and grid? today? (null? (hash-table-ref/default st 'filters '())))))
        '()
        (let* ((effort (apply + (map (lambda (e) (or (org-entry-effort e) 0)) es)))
               (unknown (length (filter (lambda (e) (not (org-entry-effort e))) es)))
               (hdr (string-append "  " name
                                   (if (> effort 0) (string-append "  [" (org-format-duration effort) "]") "")
                                   (if (and (> effort 0) (> unknown 0)) (string-append " (+" (number->string unknown) "?)") ""))))
          (append (list (row #:key (string-append "rule:" key)
                             '(("  ────────────────────────────────────────────────────────────────────────────────────────" org.agenda.rule)))
                        (row #:key (string-append "group:" key) (list (list hdr 'org.agenda.group))))
                  (if (and grid? (or today? (not multi?)))
                      (build-time-grid-rows key es today? now-min item-row)
                      (map item-row es))
                  (list (row #:key (string-append "sep:" key) "")))))))

(define (agenda-section-rows st groups meta-map day actual-today now-min multi?)
  (let ((prefix (if multi? (date->string day) "")))
    (append-map
     (lambda (group)
       (let* ((entries (org-group-result-entries group))
              (es (if multi? (filter (lambda (e) (= day (org-entry-day e))) entries) entries)))
         (agenda-group-rows st group es meta-map prefix (= day actual-today) multi? now-min)))
     groups)))

(define (agenda-filter-header st)
  (let ((filters (hash-table-ref/default st 'filters '())))
    (if (null? filters) '()
        (list (row #:key "header:filters"
                   (list (list (string-append "  Filters: " (string-join (map cadr filters) " · ")) 'org.agenda.cat)))))))

(define (agenda-reference-day spec start today)
  (if (<= start today (+ start (- (org-view-spec-span spec) 1))) today start))

(define (build-agenda-rows st view-spec src+meta day now-min workday day-start-hour actual-today)
  (let* ((meta-map (make-hash-table))
         (sources (map (lambda (m) (hash-table-set! meta-map (car m) (cdr m)) (car m)) src+meta))
         (res (with-agenda-options
               (lambda ()
                 (org-run-view view-spec sources #:today day #:now-minutes now-min
                               #:reference-day (agenda-reference-day view-spec day actual-today)
                               #:workday-minutes workday #:day-start-hour day-start-hour))))
         (budget (org-view-result-budget res))
         (booked (cdr (assq 'booked budget)))
         (free (cdr (assq 'free budget)))
         (planned (cdr (assq 'planned budget)))
         (unk (cdr (assq 'unknown budget)))
         (over? (> planned free))
         (span (org-view-spec-span view-spec))
         (multi? (> span 1))
         (day-key (string-append "date:" (date->string day)))
         (day-label (lambda (d) (string-append (weekday-name d) " " (date->string d))))
         (label (if multi? (string-append (date->string day) " .. " (date->string (+ day (- span 1)))
                                          " (" (number->string span) " days)")
                    (day-label day)))
         (budget-text (string-append "  Booked " (org-format-duration booked)
                                     " · Free " (org-format-duration free)
                                     " · Planned " (org-format-duration planned)
                                     (if (> unk 0) (string-append " (+" (number->string unk) " unestimated)") "")
                                     (if over? (string-append " · OVER by " (org-format-duration (- planned free))) "")))
         (groups (org-view-result-groups res)))
    (values
     (append (list (row #:key "pad:top" "")
                   (row #:key (if multi? "header:day" day-key)
                        (list (list (string-append "  " (org-view-spec-name view-spec) " — " label) 'org.agenda.header))))
             (if multi? '()
                 (list (row #:key "header:budget"
                            (list (list budget-text (if over? 'org.agenda.budget.over 'org.agenda.budget))))))
             (agenda-filter-header st)
             (list (row #:key "sep:top" ""))
             (if multi?
                 (append-map (lambda (d)
                               (cons (row #:key (string-append "date:" (date->string d))
                                          (list (list (string-append "  " (day-label d) (if (= d actual-today) " · Today" ""))
                                                      'org.agenda.header)))
                                     (agenda-section-rows st groups meta-map d actual-today now-min #t)))
                             (map (lambda (offset) (+ day offset)) (iota span)))
                 (agenda-section-rows st groups meta-map day actual-today now-min #f))
             (agenda-extra-rows st src+meta day span))
     res)))

(define (build-search-rows st pred raw src+meta)
  (let* ((meta-map (make-hash-table))
         (sources (map (lambda (m) (hash-table-set! meta-map (car m) (cdr m)) (car m)) src+meta))
         (hits (filter (lambda (e) (agenda-entry-visible? st e)) (org-search-headings pred sources)))
         (rows (append
                (list (row #:key "pad:s" "")
                      (row #:key "header:s"
                           (list (list (string-append "  Org Search: " raw " (" (number->string (length hits)) " headings)")
                                       'org.agenda.header))))
                (agenda-filter-header st)
                (list (row #:key "sep:s" ""))
                (if (null? hits)
                    (list (row #:key "empty:s" '(("  (no matching headings)" org.keyword))))
                    (map (lambda (e) (agenda-item-row st "Search" "Search" e meta-map)) hits)))))
    (values rows hits)))

;;; The agenda is built from the Org buffers as they were: it notes each
;;; one's revision, and when the agenda has the keys again after one
;;; changed (a TODO marked done in its file, say) it is built anew.

(define (org-buffer-revisions)
  (filter-map (lambda (b)
                (and (eq? (buffer-mode b) 'org-mode)
                     (let ((d (buffer-document b))) (cons d (document-revision d)))))
              (buffer-list)))

;; Whether A and B, each ((document . revision) ...), have the same
;; documents at the same revisions, in whatever order: visiting buffers
;; reorders the buffer list without changing any.
(define (same-revisions? a b)
  (and (= (length a) (length b))
       (every (lambda (x) (let ((y (assq (car x) b))) (and y (= (cdr x) (cdr y))))) a)))

(add-hook! 'after-key 'org-agenda-follow-sources
           (lambda (s key)
             (let* ((b (current-buffer s)) (st (and b (buffer-state b))))
               ;; Not inside a prompt or a key sequence: the rows they act
               ;; on stay put until they end.
               (when (and (not (sget s 'transient)) (null? (or (sget s 'pending) '()))
                          (eq? (buffer-mode b) 'org-agenda-mode) (hash-table? st)
                          (hash-table-ref/default st 'table #f)
                          (agenda-stale? st))
                 (agenda-refresh-buffer! b)))))

(define (agenda-refresh-buffer! b #:today [today #f] #:now-minutes [now-min #f])
  (let ((st (buffer-state b)))
    (hash-table-set! st 'marks (agenda-rekey-marks (hash-table-ref/default st 'marks '()))))
  (let* ((st (buffer-state b))
         (revisions (org-buffer-revisions))
         (spec (hash-table-ref/default st 'view-spec #f))
         (now-pair (local-now))
         (actual-today (car now-pair))
         (day (or today (hash-table-ref/default st 'today #f) actual-today))
         (nmin (or now-min (hash-table-ref/default st 'now-min #f) (cdr now-pair)))
         (src+meta (agenda-collect-sources)))
    (let-values (((rows result)
                  (if spec
                      (build-agenda-rows st spec src+meta day nmin
                                         (option b 'org-workday-minutes) (option b 'org-day-start-hour) actual-today)
                      (build-search-rows st (hash-table-ref st 'search-pred) (hash-table-ref st 'search-raw) src+meta))))
      (hash-table-set! st 'source-revisions revisions)
      (hash-table-set! st 'table (present! (buffer-document b) rows))
      (hash-table-set! st 'result result)
      (hash-table-set! st 'last-day day)
      (hash-table-set! st 'last-now-min nmin)
      result)))

;; The agenda row at point's entry, as (entry buffer revision), or #f:
;; the row you see. Its heading is followed through the edits since
;; (`resolve-agenda-target`); an agenda one of whose Org buffers changed
;; is then built anew, so what the action did is shown.
(define (agenda-entry-at s)
  (let* ((b (current-buffer s)) (st (and b (buffer-state b))) (ep (agenda-row-entry s)))
    (when (and (hash-table? st) (hash-table-ref/default st 'table #f) (agenda-stale? st))
      (agenda-refresh-buffer! b))
    ep))

(define (agenda-stale? st)
  (not (same-revisions? (hash-table-ref/default st 'source-revisions '()) (org-buffer-revisions))))

(define (agenda-row-entry s)
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (table (and (hash-table? st) (hash-table-ref/default st 'table #f)))
         (r (and table (row-at (buffer-document b) table (point s))))
         (t (and r (row-target r))))
    (and t (eq? (target-kind t) 'org-entry) (target-value t))))

(define (find-open-buffer-by-path path)
  (and (string? path)
       (let ((abs (absolute-path path)))
         (find (lambda (b)
                 (let ((p (document-path (buffer-document b))))
                   (and p (string=? (absolute-path p) abs))))
               (buffer-list)))))

(define (find-unique-heading-by-id text ol eid)
  ;; Return the unique heading with :ID: = EID in OL, or #f if missing or duplicated.
  (let* ((hs (org-outline-headings ol))
         (n (vector-length hs)))
    (let loop ((i 0) (found #f))
      (if (>= i n)
          found
          (let* ((cand (vector-ref hs i))
                 (cid (org-heading-property text ol cand "ID")))
            (if (and cid (string=? cid eid))
                (if found #f (loop (+ i 1) cand))
                (loop (+ i 1) found)))))))

(define (resolve-heading-in-outline src h text ol same-snapshot?)
  ;; Exact index in the same snapshot; otherwise require the same unique
  ;; :ID: in the old and live outlines. Never guess which entry to edit.
  (let ((hs (org-outline-headings ol)))
    (if same-snapshot?
        (let ((idx (org-heading-index h)))
          (and (< idx (vector-length hs)) (vector-ref hs idx)))
        (let* ((src-txt (org-source-text src))
               (src-ol (org-source-outline src))
               (eid (org-heading-property src-txt src-ol h "ID")))
          (and eid (> (string-length eid) 0)
               (find-unique-heading-by-id src-txt src-ol eid)
               (find-unique-heading-by-id text ol eid))))))

(define (resolve-agenda-target entry-info)
  ;; Returns (values doc opened-now? text outline heading-or-#f).
  (let* ((entry (car entry-info))
         (orig-buf (cadr entry-info))
         (snap-rev (caddr entry-info))
         (src (org-entry-source entry))
         (live-buf (or orig-buf (find-open-buffer-by-path (org-source-path src))))
         (d (if live-buf (buffer-document live-buf) (file-document (absolute-path (org-source-path src)))))
         (pair (org-doc-outline d))
         (same? (if orig-buf (equal? snap-rev (document-revision d))
                    (equal? (car pair) (org-source-text src))))
         (h (or (resolve-heading-in-outline src (org-entry-heading entry) (car pair) (cdr pair) same?)
                (and orig-buf (not same?) (document=? d (buffer-document orig-buf))
                     (follow-heading d snap-rev (org-entry-heading entry) (cdr pair))))))
    (values d (not live-buf) (car pair) (cdr pair) h)))

;; Heading H of document D as of revision REV, in D's outline OL now,
;; following the edits since as Org's markers do; #f if its headline was
;; deleted or D's history is gone.
(define (follow-heading d rev h ol)
  (let ((start (document-map-position d (org-heading-start h) rev))
        (end (document-map-position d (org-heading-line-end h) rev)))
    (and start end (< start end)
         (let ((now (org-heading-at ol start)))
           (and now (= (org-heading-start now) start) now)))))

(define (apply-agenda-source-edits! d v rev opened-now? edits)
  (when (pair? edits)
    (check-editable! v)
    (view-edit-at! v rev (sort edits (lambda (a b) (< (car a) (car b)))) "new")
    (when opened-now?
      (when (and (option #f 'org-auto-todo-filetag)
                 (document-path d)
                 (path-in-dir? (document-path d) (org-resolved-directory)))
        (let* ((pair (org-doc-outline d))
               (ft-edits (org-edit-update-todo-filetag (car pair) (cdr pair))))
          (when (pair? ft-edits) (view-edit-at! v (document-revision d) ft-edits "extend"))))
      ;; Checked save refuses disk changes rather than clobbering them.
      ;; The edit is made by then: open the file in a buffer, so that it is
      ;; not lost and can be saved once the conflict is resolved.
      (guard (e (#t (add-buffer! d)
                    (error (string-append "Edited " (abbreviate-path (document-path d))
                                          " but could not save it; it is open in a buffer: " (error-text e)))))
        (save-document! d)))))

;; The headings of the subtree of H in OL, H first.
(define (subtree-headings ol h)
  (let ((hs (org-outline-headings ol)) (end (org-heading-subtree-end h)))
    (let loop ((i (org-heading-index h)) (acc '()))
      (if (and (< i (vector-length hs)) (< (org-heading-start (vector-ref hs i)) end))
          (loop (+ i 1) (cons (vector-ref hs i) acc))
          (reverse acc)))))

;; Refuse to move the subtree of H in TEXT and OL to DEST-OL (#f for an
;; archive): not with a clock running in it, which would then be lost to
;; the agenda's clock commands, and not to a file whose keywords would
;; turn its TODO states into title text.
(define (check-movable! text ol h dest-ol)
  (let ((hs (subtree-headings ol h)))
    (when (any (lambda (x) (any org-clock-open? (org-clock-records text ol x))) hs)
      (error "Clock out of this subtree before moving it"))
    (when dest-ol
      (let* ((known (org-outline-all-keywords dest-ol))
             (lost (delete-duplicates (filter (lambda (k) (and k (not (member k known)))) (map org-heading-keyword hs)))))
        (unless (null? lost)
          (error (string-append "The destination has no TODO keyword " (string-join lost ", ")
                                "; the move would turn it into title text")))))))

(define (mutate-entry-source! s entry-info make-edits)
  ;; Resolve against the snapshot, refusing to edit ambiguous/stale headings.
  (let-values (((d opened-now? text ol h) (resolve-agenda-target entry-info)))
    (if (not h)
        (begin (message! s "Agenda item is stale; press g to refresh") #f)
        (let ((rev (document-revision d)))
          (apply-agenda-source-edits! d (make-view d "user") rev opened-now? (make-edits text ol h))
          #t))))

(define (format-proof-lines proof indent)
  (let* ((pred (car proof))
         (ok? (cadr proof))
         (detail (caddr proof))
         (children (cadddr proof))
         (line (string-append indent (if ok? "[OK] " "[NO] ")
                              (call-with-output-string (lambda (p) (write pred p)))
                              "  -- " detail)))
    (cons line (append-map (lambda (c) (format-proof-lines c (string-append indent "  "))) children))))

(define (show-explanation-buffer! s title exp)
  (let* ((lines (list (string-append "Explanation: " title)
                      (string-append "Status: " (symbol->string (cdr (assq 'status exp))))
                      ""))
         (reason (assq 'reason exp))
         (occs (cdr (assq 'occurrences exp)))
         (lines (if reason (append lines (list (cdr reason))) lines))
         (lines
          (append lines
                  (append-map
                   (lambda (o)
                     (let* ((e (cdr (assq 'entry o)))
                            (outcome (cdr (assq 'outcome o)))
                            (hdr (string-append "Occurrence (" (symbol->string (org-entry-reason e))
                                                ", day " (date->string (org-entry-day e)) "): "
                                                (symbol->string outcome))))
                       (append
                        (list hdr)
                        (cond
                          ((eq? outcome 'matched)
                           (append (list (string-append "  Claimed by group: " (cdr (assq 'group o))))
                                   (format-proof-lines (cdr (assq 'proof o)) "  ")))
                          ((eq? outcome 'discarded)
                           (append (list "  Discarded before grouping:")
                                   (format-proof-lines (cdr (assq 'discard-proof o)) "  ")))
                          (else
                           (append-map (lambda (tr)
                                         (cons (string-append "  Group " (car tr) " did not match:")
                                               (format-proof-lines (cdr tr) "    ")))
                                       (cdr (assq 'tried o)))))
                        (let ((hev (org-entry-habit e)))
                          (if (not hev)
                              '()
                              (append
                               (list ""
                                     (string-append "  Habit: " (org-habit-eval-summary hev)
                                                    " (streak " (number->string (org-habit-eval-streak hev))
                                                    ", attainment " (number->string (car (org-habit-eval-attainment hev)))
                                                    "/" (number->string (cdr (org-habit-eval-attainment hev))) ")")
                                     (string-append "  Credited events in window: " (number->string (length (org-habit-eval-credited hev)))))
                               (map (lambda (ex)
                                      (string-append "  Excluded event on " (date->string (org-habit-event-day (car ex)))
                                                     ": " (cdr ex)))
                                    (org-habit-eval-excluded hev)))))
                        (list ""))))
                   occs)))
         (doc (make-document (string-append (string-join lines "\n") "\n")))
         (buf (make-generated-buffer! "*Org Explain*" doc 'special-mode)))
    (pop-to-buffer! s buf)))

(define-command (org-agenda-refresh s n)
  "Refresh the `*Org Agenda*` lens from open buffers and disk."
  (let ((b (current-buffer s)))
    (unless (eq? (buffer-mode b) 'org-agenda-mode) (error "Not in Org Agenda"))
    (agenda-refresh-buffer! b)
    (message! s "Agenda refreshed")))

(define (agenda-edit! s b ep make-edits)
  (and (mutate-entry-source! s ep make-edits)
       (begin (agenda-refresh-buffer! b) #t)))

;; Choices (key description value): with a key each, one key takes one,
;; as Org's prompts read a character; otherwise their keys take them or
;; their descriptions complete.
(define (org-read-choice s prompt choices accept)
  (if (every car choices)
      (read-multiple-choice s prompt choices accept)
      (org-complete-choice s prompt choices accept)))

(define (org-complete-choice s prompt choices accept)
  (let ((map* (make-keymap)))
    (completing-read
     s prompt
     (map (lambda (choice)
            (let* ((key (car choice))
                   (c (candidate (cadr choice) #:suffix key #:target (target 'org-choice (caddr choice)))))
              (when key (define-key! map* key c))
              c))
          choices)
     #:keymap map*
     #:accept (lambda (s c) (accept s (target-value (candidate-target c)))))))

(define (agenda-source-location ep)
  (let-values (((d _opened _text _ol h) (resolve-agenda-target ep)))
    (and h (cons d (org-heading-start h)))))

(define (agenda-visit! s ep other? focus? page)
  (let ((loc (and ep (agenda-source-location ep))))
    (cond ((not ep) (message! s "No agenda item on this line"))
          ((not loc) (message! s "Agenda item is stale; press r to refresh"))
          (else
           (let* ((d (car loc)) (pos (cdr loc))
                  (v (if other?
                         (begin
                           (display-buffer! s d)
                           (find (lambda (v) (document=? (view-document v) d)) (session-panes s)))
                         (show-document! s d))))
             (if (and page (equal? loc (sget s 'org-agenda-preview)))
                 (request-view! s (list 'page page 2) #:view v)
                 (begin
                   (view-set-ranges! v (list (list pos pos)) 0)
                   (request-view! s '(recenter middle) #:view v)))
             (sset! s 'org-agenda-preview (and page loc))
             (when (and other? focus?)
               (sset! s 'focus (list-index (lambda (p) (view=? p v)) (session-panes s)))))))))

(define-command (org-agenda-switch-to s n)
  "Switch to the source heading of the agenda row at point."
  (agenda-visit! s (agenda-entry-at s) #f #t #f))

(define-command (org-agenda-goto s n)
  "Visit the agenda row's source heading in another pane."
  (agenda-visit! s (agenda-entry-at s) #t #t #f))

(define-command (org-agenda-show-and-scroll-up s n)
  "Show the source in another pane without leaving the agenda; repeat to scroll down."
  (agenda-visit! s (agenda-entry-at s) #t #f 1.0))

(define-command (org-agenda-show-and-scroll-down s n)
  "Show the source in another pane without leaving the agenda; repeat to scroll up."
  (agenda-visit! s (agenda-entry-at s) #t #f -1.0))

(define (agenda-spans b)
  (let ((p (buffer-document b)))
    (presentation-rows-between p 0 (document-length p))))

(define (agenda-row-info b key)
  (let* ((table (hash-table-ref/default (buffer-state b) 'table #f))
         (r (and table (hash-table-ref/default table key #f)))
         (t (and r (row-target r))))
    (and t (eq? (target-kind t) 'org-entry) (target-value t))))

(define (agenda-move! s direction n date?)
  (let* ((b (current-buffer s))
         (here (point s))
         (current (presentation-key-at (buffer-document b) here))
         (spans (agenda-spans b))
         (ordered (if (> direction 0) spans (reverse spans)))
         (matches (filter (lambda (span)
                            (let ((key (car span)))
                              (and (if (> direction 0) (> (cadr span) here) (< (cadr span) here))
                                   (not (equal? key current))
                                   (if date? (string-prefix? "date:" key) (agenda-row-info b key)))))
                          ordered)))
    (if (null? matches)
        (message! s (if date? "No further agenda date" "No further agenda item"))
        (move! s (lambda (_) (cadr (list-ref matches (min (- (length matches) 1) (- (max 1 n) 1)))))))))

(define-command (org-agenda-next-item s n)
  "Move to the next agenda item, skipping headers and grid lines."
  (agenda-move! s 1 n #f))

(define-command (org-agenda-previous-item s n)
  "Move to the previous agenda item, skipping headers and grid lines."
  (agenda-move! s -1 n #f))

(define-command (org-agenda-next-date-line s n)
  "Move to the next date heading in the calendar."
  (agenda-move! s 1 n #t))

(define-command (org-agenda-previous-date-line s n)
  "Move to the previous date heading in the calendar."
  (agenda-move! s -1 n #t))

(define-command (org-agenda-refresh-all s n)
  "Refresh all live Org agenda and search buffers."
  (for-each (lambda (b)
              (when (eq? (buffer-mode b) 'org-agenda-mode) (agenda-refresh-buffer! b)))
            (buffer-list))
  (message! s "Org agendas refreshed"))

(define-command (org-save-all-agenda-buffers s n)
  "Save all modified, file-backed Org buffers and refresh agendas."
  (let* ((docs (filter-map (lambda (b)
                            (let ((d (buffer-document b)))
                              (and (eq? (buffer-mode b) 'org-mode) (document-path d) (document-dirty? d) d)))
                          (buffer-list))))
    (let loop ((pending docs))
      (if (null? pending)
          (begin
            ;; Org's before-save hook can insert or remove the todo filetag.
            (unless (null? docs) (org-agenda-refresh-all s 1))
            (message! s (string-append "Saved " (number->string (length docs)) " Org buffer(s)")))
          (save-document-in-session! s (car pending) 'org-save-all-agenda-buffers
            #:after (lambda () (loop (cdr pending))))))))

(define-command (org-agenda-log-habit s n)
  "Log one habit completion for the agenda row at point and refresh."
  (let ((ep (agenda-entry-at s))
        (b (current-buffer s)))
    (cond
      ((not ep) (message! s "No agenda item on this line"))
      ((not (agenda-habit-spec (car ep)))
       (message! s "Not a habit; use t to cycle TODO state"))
      (else
       (when (mutate-entry-source! s ep (lambda (txt ol h) (org-edit-log-habit txt ol h #:now (local-now))))
         (agenda-refresh-buffer! b)
         (message! s "Logged habit completion"))))))

(define (agenda-calendar-state s)
  (let ((st (buffer-state (current-buffer s))))
    (if (hash-table-ref/default st 'view-spec #f)
        st
        (begin (message! s "This is a heading list, not an agenda calendar") #f))))

(define (agenda-span-spec name span)
  (let ((base (org-default-day-view)))
    (if (= span 1) base
        (make-org-view-spec name
          (append (org-view-spec-groups base)
                  (list (make-org-group-spec "Upcoming scheduled"
                          '(or (scheduled future) (and (reason inline-ts) (not (scheduled today)))))
                        (make-org-group-spec "Upcoming deadlines" '(deadline future))
                        (make-org-group-spec "Earlier in span" '(reason scheduled deadline inline-ts))))
          #:discard (org-view-spec-discard base) #:span span))))

(define (agenda-show-date! s b day)
  (let* ((key (string-append "date:" (date->string day)))
         (span (presentation-row-span (buffer-document b) key)))
    (when span (move! s (lambda (_) (car span))))))

(define (agenda-display-start! s st day)
  (let ((b (current-buffer s)))
    (hash-table-set! st 'today day)
    (agenda-refresh-buffer! b)
    (agenda-show-date! s b day)))

(define (agenda-span-bounds day kind)
  (let* ((civil (civil-from-days day))
         (y (car civil)) (m (cadr civil)))
    (case kind
      ((month)
       (let ((lo (days-from-civil y m 1))) (list "Month" lo (- (add-months lo 1) lo))))
      ((year)
       (let ((lo (days-from-civil y 1 1))) (list "Year" lo (- (days-from-civil (+ y 1) 1 1) lo))))
      ((week) (list "Week" day 7))
      ((fortnight) (list "Fortnight" day 14))
      (else (list "Day" day 1)))))

(define (agenda-set-span! s st day kind)
  (let* ((bounds (agenda-span-bounds day kind)) (start (cadr bounds)) (span (caddr bounds)))
    (hash-table-set! st 'span-kind kind)
    (hash-table-set! st 'view-spec (agenda-span-spec (car bounds) span))
    (agenda-display-start! s st start)
    (agenda-show-date! s (current-buffer s) day)))

(define (agenda-step! s amount)
  (let ((st (agenda-calendar-state s)))
    (when st
      (let* ((day (hash-table-ref st 'last-day))
             (kind (hash-table-ref/default st 'span-kind #f))
             (span (org-view-spec-span (hash-table-ref st 'view-spec))))
        (case kind
          ((month year) (agenda-set-span! s st (add-months day (* amount (if (eq? kind 'year) 12 1))) kind))
          (else (agenda-display-start! s st (+ day (* amount span)))))))))

(define-command (org-agenda-later s n)
  "Move the calendar forward by one view span."
  (agenda-step! s n))

(define-command (org-agenda-earlier s n)
  "Move the calendar backward by one view span."
  (agenda-step! s (- n)))

(define (agenda-focus-date! s st day)
  (let* ((b (current-buffer s))
         (start (hash-table-ref st 'last-day))
         (span (org-view-spec-span (hash-table-ref st 'view-spec)))
         (kind (hash-table-ref/default st 'span-kind #f)))
    (cond ((<= start day (+ start (- span 1))) (agenda-show-date! s b day))
          ((memq kind '(month year)) (agenda-set-span! s st day kind))
          (else (agenda-display-start! s st day)))))

(define-command (org-agenda-goto-today s n)
  "Go to today's date in the calendar."
  (let ((st (agenda-calendar-state s)))
    (when st (agenda-focus-date! s st (car (local-now))))))

(define-command (org-agenda-goto-date s n)
  "Prompt for a date and go to it in the calendar."
  (let ((st (agenda-calendar-state s)) (b (current-buffer s)))
    (when st
      (completing-read s "Go to date (YYYY-MM-DD, tomorrow, +1w): " '()
        #:history 'org-agenda-date #:require-match #f
        #:accept (lambda (s c)
                   (when (eq? b (current-buffer s))
                     (let ((ts (org-parse-relative-date (cand->string c))))
                       (if ts (agenda-focus-date! s st (org-timestamp-day ts))
                           (message! s "Invalid date")))))))))

(define (agenda-selected-day s st)
  (let* ((ep (agenda-entry-at s))
         (key (presentation-key-at (doc s) (point s))))
    (or (and ep (org-entry-day (car ep)))
        (and key (string-prefix? "date:" key) (parse-iso-date (substring key 5)))
        (hash-table-ref st 'last-day))))

(define (agenda-select-span! s kind)
  (let ((st (agenda-calendar-state s)))
    (when st (agenda-set-span! s st (agenda-selected-day s st) kind))))

(define-command (org-agenda-day-view s n)
  "Switch to a one-day calendar."
  (agenda-select-span! s 'day))

(define-command (org-agenda-week-view s n)
  "Switch to a seven-day calendar."
  (agenda-select-span! s 'week))

(define-command (org-agenda-year-view s n)
  "Switch to a calendar year."
  (agenda-select-span! s 'year))

(define-command (org-agenda-view-dispatch s n)
  "Choose a day, week, fortnight, month or year calendar span."
  (when (agenda-calendar-state s)
    (org-read-choice s "Calendar span: "
      '(("d" "Day" day) ("w" "Week" week) ("t" "Fortnight" fortnight)
        ("m" "Month" month) ("y" "Year" year))
      agenda-select-span!)))

(define (agenda-edit-at! s edit)
  (let ((ep (agenda-entry-at s)))
    (if ep (agenda-edit! s (current-buffer s) ep edit)
        (message! s "No agenda item on this line"))))

(define (agenda-prompt-edit! s setup)
  (let ((b (current-buffer s)) (ep (agenda-entry-at s)))
    (if (not ep) (message! s "No agenda item on this line")
        (let-values (((_d _opened text ol h) (resolve-agenda-target ep)))
          (if (not h) (message! s "Agenda item is stale; press r to refresh")
              (let-values (((prompt initial choices edit) (setup text ol h)))
                (completing-read s prompt choices #:initial initial #:require-match #f
                  #:select-input (lambda (input) #t)
                  #:accept (lambda (s c)
                             (agenda-edit! s b ep
                               (lambda (text ol h) (edit text ol h (string-trim (cand->string c)))))))))))))

(define-command (org-agenda-priority s n)
  "Set the agenda row's priority to A, B or C, or clear it."
  (agenda-prompt-edit! s
    (lambda (_text _ol h)
      (values "Priority (A, B, C; empty clears): "
              (if (org-heading-priority h) (string (org-heading-priority h)) "") '("A" "B" "C")
              (lambda (text ol h input)
                (cond ((string-null? input) (org-edit-set-priority text ol h #f))
                      ((member (string-upcase input) '("A" "B" "C"))
                       (org-edit-set-priority text ol h (string-ref (string-upcase input) 0)))
                      (else (error "Priority must be A, B or C"))))))))

(define (agenda-priority-step! s amount)
  (agenda-edit-at! s
    (lambda (text ol h)
      (let* ((priority (or (org-heading-priority h) #\B))
             (next (max (char->integer #\A) (min (char->integer #\C) (+ (char->integer priority) amount)))))
        (org-edit-set-priority text ol h (integer->char next))))))

(define-command (org-agenda-priority-up s n)
  "Raise the agenda row's priority."
  (agenda-priority-step! s (- n)))

(define-command (org-agenda-priority-down s n)
  "Lower the agenda row's priority."
  (agenda-priority-step! s n))

(define (agenda-plan! s kind)
  (agenda-prompt-edit! s
    (lambda (text ol h)
      (let ((existing (heading-existing-planning-ts text ol h kind)))
        (values (string-append (if (eq? kind 'scheduled) "Schedule" "Deadline") " (date, +2d, or empty to clear): ")
                (if existing (date->string (org-timestamp-day existing)) (date->string (car (local-now))))
                '("+1d" "+1w")
                (lambda (txt outline heading input)
                  (let ((ts (and (not (string-null? input))
                                 (org-parse-relative-date input #:base-ts (heading-existing-planning-ts txt outline heading kind)))))
                    (if (or ts (string-null? input))
                        (org-edit-set-planning txt outline heading kind ts)
                        (error "Invalid date" input)))))))))

(define-command (org-agenda-schedule s n)
  "Set or clear SCHEDULED on the agenda row's source heading."
  (agenda-plan! s 'scheduled))

(define-command (org-agenda-deadline s n)
  "Set or clear DEADLINE on the agenda row's source heading."
  (agenda-plan! s 'deadline))

(define (agenda-shift-planning! s days)
  (let* ((ep (agenda-entry-at s)) (reason (and ep (org-entry-reason (car ep))))
         (kind (case reason ((deadline deadline-soon deadline-past) 'deadline) (else 'scheduled))))
    (agenda-edit-at! s
      (lambda (text ol h)
        (let ((ts (heading-existing-planning-ts text ol h kind)))
          (unless ts (error "No planning timestamp on this agenda row"))
          (org-edit-set-planning text ol h kind (org-shift-timestamp-days ts days)))))))

(define-command (org-agenda-do-date-later s n)
  "Move the agenda row's SCHEDULED or DEADLINE timestamp later by N days."
  (agenda-shift-planning! s n))

(define-command (org-agenda-do-date-earlier s n)
  "Move the agenda row's SCHEDULED or DEADLINE timestamp earlier by N days."
  (agenda-shift-planning! s (- n)))

(define-command (org-agenda-set-tags s n)
  "Set the agenda row's own tags, separated by spaces or colons."
  (agenda-prompt-edit! s
    (lambda (_text _ol h)
      (values "Tags: " (string-join (org-heading-tags h) ":") '()
              (lambda (text ol h input)
                (org-edit-set-tags text ol h
                  (filter (lambda (t) (not (string-null? t)))
                          (append-map (lambda (w) (string-split w ":")) (string-split input)))))))))

(define-command (org-agenda-set-effort s n)
  "Set or clear the EFFORT property on the agenda row's source heading."
  (agenda-prompt-edit! s
    (lambda (text ol h)
      (values "Effort: " (or (org-heading-property text ol h "EFFORT") "") (option #f 'org-effort-values)
              (lambda (text ol h input)
                (cond ((string-null? input) (org-edit-set-property text ol h "EFFORT" #f))
                      ((org-parse-effort-minutes input) (org-edit-set-property text ol h "EFFORT" input))
                      (else (error "Invalid effort" input))))))))

(define (agenda-habit-spec entry)
  (let ((src (org-entry-source entry)))
    (org-heading-habit-spec (org-source-text src) (org-source-outline src) (org-entry-heading entry))))

(define (habit-history-chart events today)
  (let* ((monday (- today (modulo (- (weekday today) 1) 7)))
         (begin (- monday 21)) (by-day (make-hash-table)))
    (for-each (lambda (event)
                (let ((d (org-habit-event-day event)))
                  (hash-table-set! by-day d (+ (hash-table-ref/default by-day d 0) (org-habit-event-amount event)))))
              events)
    (cons (row '(("                 Mon Tue Wed Thu Fri Sat Sun" org.agenda.cat)))
          (map (lambda (week)
                 (let ((first (+ begin (* 7 week))))
                   (row (cons (list (string-append "  " (date->string first) "     ") 'org.agenda.cat)
                              (map (lambda (offset)
                                     (let* ((d (+ first offset)) (completed? (> (hash-table-ref/default by-day d 0) 0)))
                                       (cond ((> d today) "    ")
                                             (completed? (list " █  " 'org.agenda.habit.bar.ok))
                                             ((= d today) (list " ○  " 'org.agenda.habit.bar.risk))
                                             (else (list " ·  " 'org.agenda.grid)))))
                                   (iota 7))))))
               (iota 4)))))

(define-command (org-agenda-habit-history s n)
  "Show the agenda row's habit progress, four-week chart and completion details."
  (let* ((ep (agenda-entry-at s)) (spec (and ep (agenda-habit-spec (car ep)))))
    (cond
     ((not ep) (message! s "No agenda item on this line"))
     ((not spec) (org-agenda-explain s n))
     (else
      (let* ((e (car ep)) (src (org-entry-source e)) (h (org-entry-heading e))
             (text (org-source-text src)) (ol (org-source-outline src))
             (hour (option (current-buffer s) 'org-day-start-hour))
             (now (local-now)) (today (- (car now) (if (< (cdr now) (* 60 hour)) 1 0)))
             (events (org-habit-events text ol h #:day-start-hour hour))
             (since (org-heading-property text ol h "HABIT_SINCE"))
             (hev (org-habit-evaluate spec events today #:now-minutes (cdr now) #:day-start-hour hour
                                      #:since (and since (parse-iso-date since))))
             (att (org-habit-eval-attainment hev))
             (details
              (append
               (map (lambda (ev) (row (string-append "  ✓ " (date->string (org-habit-event-day ev))
                                                       "  " (number->string (org-habit-event-amount ev)))))
                    (org-habit-eval-credited hev))
               (map (lambda (ex) (row (string-append "  × " (date->string (org-habit-event-day (car ex))) "  " (cdr ex))))
                    (org-habit-eval-excluded hev))))
             (d (make-presentation))
             (b (make-generated-buffer! "*Org Habit History*" d 'special-mode)))
        (present! d
          (append (list (row (list (list (string-append "  Habit History: " (agenda-entry-title e)) 'org.agenda.header)))
                        (row (cons (string-append "  " (org-habit-eval-summary hev) "   ") (format-habit-right-bar hev)))
                        (row (string-append "  Streak: " (number->string (org-habit-eval-streak hev))
                                             "   Attainment: " (number->string (car att)) "/" (number->string (cdr att))))
                        (row ""))
                  (habit-history-chart events today)
                  (list (row '(("  █ recorded  · no record  ○ today" org.agenda.cat))) (row "")
                        (row (list (list (string-append "  Current window: " (date->string (org-habit-eval-window-start hev))
                                                        " .. " (date->string (org-habit-eval-window-end hev))) 'org.agenda.group))))
                  (if (null? details) (list (row "  No credited or excluded events yet")) details)))
        (pop-to-buffer! s b))))))

(define-command (org-search s n)
  "Search Org headings using a tag or a Scheme query predicate."
  (completing-read
   s "Org query (e.g. (tag \"WORK\") or tag name): " '("(open?)" "(done?)" "(tag \"WORK\")")
   #:require-match #f
   #:accept
   (lambda (s cand)
     (let ((raw (string-trim (cand->string cand))))
       (unless (string-null? raw)
         (open-agenda-view! s "*Org Search*" #f #f (agenda-tag-query raw) raw #:pop #t))))))

(define (agenda-todo-edit state)
  (lambda (txt ol h)
    (let ((now (local-now)) (log (option #f 'org-log-done)) (drawer (option #f 'org-log-into-drawer)))
      (cond ((eq? state 'cycle)
             (org-edit-cycle-todo txt ol h #:now now #:log-done log #:log-into-drawer drawer))
            ((or (not state) (member state (append (org-outline-todo-keywords ol) (org-outline-done-keywords ol))))
             (org-edit-set-todo txt ol h state #:now now #:log-done log #:log-into-drawer drawer))
            (else (error "TODO state is not defined in the source file" state))))))

(define (agenda-todo-choices ol)
  (let ((used (make-hash-table)))
    (append (map (lambda (kw)
                   (let* ((spec (assoc kw (org-outline-todo-specs ol)))
                          (key (and spec (cadr spec) (string (cadr spec))))
                          (unique (and key (not (hash-table-ref/default used key #f)))))
                     (when unique (hash-table-set! used key #t))
                     (list (and unique key) kw kw)))
                 (delete-duplicates (append (org-outline-todo-keywords ol) (org-outline-done-keywords ol))))
            (list (list "SPC" "No TODO state" #f)))))

;; With fast keys, ask with one key as in an Org buffer; FORCE-PICKER?
;; without them completes the keywords; else cycle.
(define (agenda-change-todo! s force-picker?)
  (let ((ep (agenda-entry-at s)) (b (current-buffer s)))
    (if (not ep)
        (message! s "No agenda item on this line")
        (let* ((ol (org-source-outline (org-entry-source (car ep))))
               (cur (org-heading-keyword (org-entry-heading (car ep))))
               (fast (org-todo-fast-choices ol cur))
               (apply-state (lambda (s state)
                              (when (agenda-edit! s b ep (agenda-todo-edit state))
                                (message! s "Updated TODO state")))))
          (cond ((pair? fast) (read-multiple-choice s org-todo-prompt fast apply-state))
                (force-picker? (org-complete-choice s "TODO state: " (agenda-todo-choices ol) apply-state))
                (else (apply-state s 'cycle)))))))

(define (agenda-switch-sequence! s step)
  (let ((ep (agenda-entry-at s)))
    (if (not ep)
        (message! s "No agenda item on this line")
        (let* ((ol (org-source-outline (org-entry-source (car ep))))
               (kw (org-sequence-head ol (org-heading-keyword (org-entry-heading (car ep))) step)))
          (when kw (agenda-edit! s (current-buffer s) ep (agenda-todo-edit kw)))))))

(define-command (org-agenda-todo-nextset s n)
  "Switch the agenda row's heading to the next TODO keyword sequence."
  (agenda-switch-sequence! s 1))

(define-command (org-agenda-todo-previousset s n)
  "Switch the agenda row's heading to the previous TODO keyword sequence."
  (agenda-switch-sequence! s -1))

;; Call (PROC text outline heading) on the agenda row's source heading.
(define (with-agenda-heading s proc)
  (let ((ep (agenda-entry-at s)))
    (if (not ep)
        (message! s "No agenda item on this line")
        (let-values (((d _opened text ol h) (resolve-agenda-target ep)))
          (if h (proc d text ol h) (message! s "Agenda item is stale; press r to refresh"))))))

(define (read-note s accept)
  (completing-read s "Note: " '() #:require-match #f #:select-input (lambda (input) #t)
                   #:accept (lambda (s c) (let ((note (string-trim (cand->string c))))
                                            (unless (string-null? note) (accept s note))))))

(define (note-edits note)
  (lambda (text ol h) (org-edit-add-logbook-line text ol h (org-format-note-log note (local-now)))))

(define-command (org-add-note s n)
  "Add a note to the current Org heading's LOGBOOK."
  (let ((v (session-view s)))
    (read-note s (lambda (s note)
                   (let-values (((text ol h) (org-current-heading s)))
                     (check-editable! v)
                     (view-edit! v ((note-edits note) text ol h) "new"))))))

(define-command (org-agenda-add-note s n)
  "Add a note to the LOGBOOK of the agenda row's source heading."
  (let ((ep (agenda-entry-at s)) (b (current-buffer s)))
    (if (not ep)
        (message! s "No agenda item on this line")
        (read-note s (lambda (s note) (when (agenda-edit! s b ep (note-edits note)) (message! s "Note added")))))))

;; The links of a heading's text, the bracket ones' targets and bare URLs.
(define (org-links-in text)
  (delete-duplicates
   (filter-map (lambda (in) (and (eq? (org-inline-kind in) 'link) (car (org-inline-data in))))
               (org-parse-inline text 0 (org-utf8-length text)))))

(define-command (org-agenda-open-link s n)
  "Open a link of the agenda row's entry, asking which with several."
  (with-agenda-heading s
    (lambda (d text ol h)
      (let ((links (org-links-in (org-slice-bytes text (org-heading-start h) (org-heading-subtree-end h))))
            (open (lambda (s raw) (org-open-link! s d raw))))
        (cond ((null? links) (message! s "No link in this entry"))
              ((null? (cdr links)) (open s (car links)))
              (else (completing-read s "Link: " links #:accept (lambda (s c) (open s (cand->string c))))))))))

(define-command (org-agenda-show-tags s n)
  "Show the tags of the agenda row's heading, inherited ones too."
  (with-agenda-heading s
    (lambda (d text ol h)
      (let ((tags (org-heading-all-tags ol h)))
        (message! s (if (null? tags) "No tags" (string-append "Tags are :" (string-join tags ":") ":")))))))

(define-command (org-agenda-set-property s n)
  "Set a property on the agenda row's heading (prompts for NAME=VALUE)."
  (agenda-prompt-edit! s
    (lambda (_text _ol _h)
      (values "Property (NAME=VALUE): " "" '()
              (lambda (text ol h input)
                (let ((eq (string-index input #\=)))
                  (if (not eq)
                      (error "Use NAME=VALUE (empty value deletes)")
                      (let ((k (string-trim (substring input 0 eq))) (v (string-trim (substring input (+ eq 1)))))
                        (org-edit-set-property text ol h k (if (string-null? v) #f v))))))))))

(define-command (org-agenda-toggle-archive-tag s n)
  "Add or remove the ARCHIVE tag of the agenda row's heading."
  (agenda-edit-at! s (lambda (text ol h)
                       (let ((tags (org-heading-tags h)))
                         (org-edit-set-tags text ol h (if (member "ARCHIVE" tags)
                                                         (remove (lambda (t) (string=? t "ARCHIVE")) tags)
                                                         (append tags (list "ARCHIVE"))))))))

(define-command (org-agenda-kill s n)
  "Delete the agenda row's source subtree, after asking."
  (let ((ep (agenda-entry-at s)) (b (current-buffer s)))
    (if (not ep)
        (message! s "No agenda item on this line")
        (read-multiple-choice s "Delete this entry and its subtree? (y or n)" '(("y" "yes" #t) ("n" "no" #f))
          (lambda (s yes?)
            (when (and yes? (agenda-edit! s b ep (lambda (text ol h) (list (list (org-heading-start h) (org-heading-subtree-end h) "")))))
              (message! s "Entry deleted")))))))

(define-command (org-agenda-capture s n)
  "Capture an Org entry, as \\[org-capture] does."
  (run-command s 'org-capture 1))

(define-command (org-agenda-exit s n)
  "Leave the agenda, killing its buffer."
  (run-command s 'kill-current-buffer 1))

(define-command (org-agenda-todo s n)
  "Change the TODO state of the agenda row. Use the source's fast keys
if configured, otherwise cycle its TODO sequence."
  (agenda-change-todo! s #f))

(define-command (org-agenda-set-todo s n)
  "Choose a TODO state for the agenda row, even without fast keys."
  (agenda-change-todo! s #t))

(define (org-join-meeting! s links choose?)
  (cond ((null? links) (message! s "No Google Meet or Microsoft Teams link found here"))
        ((and choose? (pair? (cdr links)))
         (completing-read s "Meeting link: " links
           #:accept (lambda (s c) (open-external-url! s (cand->string c)))))
        (else (open-external-url! s (car links)))))

(define-command (org-agenda-open-meeting-link s n)
  "Open a meeting link in the agenda row's entry. With a prefix, choose the link."
  (let ((ep (agenda-entry-at s)))
    (if (not ep) (message! s "No agenda item on this line")
        (let-values (((_d _opened text _ol h) (resolve-agenda-target ep)))
          (if h (org-join-meeting! s (org-meeting-links-in (org-slice-bytes text (org-heading-start h) (org-heading-subtree-end h)))
                                    (sget s 'current-prefix))
              (message! s "Agenda item is stale; press r to refresh"))))))

(define-command (org-agenda-explain s n)
  "Explain why the agenda item at point matched its group or query."
  (let* ((ep (agenda-entry-at s)) (b (current-buffer s)) (st (buffer-state b)))
    (if (not ep) (message! s "No agenda item on this line")
        (let* ((entry (car ep)) (src (org-entry-source entry)) (h (org-entry-heading entry))
               (spec (hash-table-ref/default st 'view-spec #f))
               (day (hash-table-ref st 'last-day))
               (title (agenda-entry-title entry)))
          (if spec
              (show-explanation-buffer! s title
                (with-agenda-options
                 (lambda ()
                   (org-explain-heading spec src h #:today day #:now-minutes (hash-table-ref st 'last-now-min)
                                        #:reference-day (agenda-reference-day spec day (car (local-now)))
                                        #:day-start-hour (option b 'org-day-start-hour)))))
              (let* ((proof (org-query-explain (hash-table-ref st 'search-pred) entry #:today day))
                     (text (string-join (cons (string-append "Org query: " title) (format-proof-lines proof "  ")) "\n"))
                     (out (make-generated-buffer! "*Org Explain*" (make-document text) 'special-mode)))
                (pop-to-buffer! s out)))))))

(define-command (org-explain-in-agenda s n)
  "Explain whether the current Org heading matches the agenda."
  (let-values (((text ol h) (org-current-heading s)))
    (let* ((d (doc s))
           (src (make-org-source (or (document-path d) (buffer-name (current-buffer s))) text ol))
           (now-pair (local-now))
           (exp (with-agenda-options
                 (lambda ()
                   (org-explain-heading (org-default-day-view) src h
                                        #:today (car now-pair) #:now-minutes (cdr now-pair)
                                        #:day-start-hour (option (current-buffer s) 'org-day-start-hour))))))
      (show-explanation-buffer! s (org-heading-title text h) exp))))

(define (agenda-each-item b proc)
  (for-each (lambda (span)
              (let ((ep (agenda-row-info b (car span))))
                (when ep (proc ep))))
            (agenda-spans b)))

(define (agenda-entry-title e)
  (org-heading-title (org-source-text (org-entry-source e)) (org-entry-heading e)))

(define (agenda-top-title e)
  (let* ((src (org-entry-source e))
         (hs (org-outline-headings (org-source-outline src))))
    (let loop ((h (org-entry-heading e)))
      (if (org-heading-parent h) (loop (vector-ref hs (org-heading-parent h)))
          (org-heading-title (org-source-text src) h)))))

(define (agenda-filter-spec type input)
  (let ((predicate
         (case type
           ((tag)
            (let ((pred (agenda-tag-query input)))
              (lambda (e) (org-query-eval pred e #:today (org-entry-day e)))))
           ((category) (lambda (e) (string-ci=? (org-entry-category e) input)))
           ((top) (lambda (e) (string-ci=? (agenda-top-title e) input)))
           ((effort)
            (let* ((cmp (case (string-ref input 0) ((#\<) <) ((#\>) >) ((#\=) =) (else #f)))
                   (minutes (org-parse-effort-minutes (if cmp (substring input 1) input))))
              (unless minutes (error "Expected duration, optionally preceded by < or >" input))
              (lambda (e) (and (org-entry-effort e) ((or cmp <=) (org-entry-effort e) minutes)))))
           (else
            (let ((re (string->regexp input)))
              (lambda (e)
                (string-search-regexp (string-append (org-entry-category e) " " (agenda-entry-title e)
                                                    " " (string-join (org-entry-tags e) " ")) re)))))))
    (list type (string-append (symbol->string type) ": " input) predicate)))

(define (agenda-prompt-filter! s type)
  (let* ((b (current-buffer s)) (st (buffer-state b))
         (filters (hash-table-ref/default st 'filters '()))
         (choices '())
         (label (case type ((tag) "Tags (e.g. +WORK -HOLD)") ((category) "Category")
                      ((top) "Top-level heading") ((effort) "Effort (e.g. <1:00)") (else "Regexp"))))
    (agenda-each-item b
      (lambda (ep)
        (let* ((e (car ep)) (items (case type ((tag) (org-entry-tags e))
                                        ((category) (list (org-entry-category e)))
                                        ((top) (list (agenda-top-title e))) (else '()))))
          (set! choices (append items choices)))))
    (completing-read s (string-append label " (empty removes): ") (delete-duplicates choices)
      #:require-match #f #:history 'org-agenda-filter #:select-input string-null?
      #:accept
      (lambda (s c)
        (let* ((input (string-trim (cand->string c)))
               (others (filter (lambda (f) (not (eq? type (car f)))) filters)))
          (hash-table-set! st 'filters (if (string-null? input) others (append others (list (agenda-filter-spec type input)))))
          (agenda-refresh-buffer! b))))))

(define-command (org-agenda-filter s n)
  "Choose a filter for the current agenda; different filter types combine."
  (org-read-choice s "Filter by: "
    '(("t" "Tag query" tag) ("c" "Category" category) ("r" "Regexp" regexp)
      ("e" "Effort" effort) ("h" "Top heading" top) ("|" "Remove all filters" clear))
    (lambda (s type)
      (if (eq? type 'clear) (org-agenda-filter-remove-all s 1) (agenda-prompt-filter! s type)))))

(define-command (org-agenda-filter-by-tag s n) "Filter the agenda by tags." (agenda-prompt-filter! s 'tag))
(define-command (org-agenda-filter-by-category s n) "Filter the agenda by category." (agenda-prompt-filter! s 'category))
(define-command (org-agenda-filter-by-regexp s n) "Filter the agenda by regular expression." (agenda-prompt-filter! s 'regexp))
(define-command (org-agenda-filter-by-effort s n) "Filter the agenda by task effort." (agenda-prompt-filter! s 'effort))
(define-command (org-agenda-filter-by-top-headline s n) "Filter the agenda by top-level heading." (agenda-prompt-filter! s 'top))

(define-command (org-agenda-filter-remove-all s n)
  "Remove all filters from the current agenda."
  (let ((b (current-buffer s)))
    (hash-table-set! (buffer-state b) 'filters '())
    (agenda-refresh-buffer! b)))

(define (agenda-change-marks! b proc)
  (let* ((st (buffer-state b)) (old (hash-table-ref/default st 'marks '())))
    (hash-table-set! st 'marks (proc old))
    (agenda-refresh-buffer! b)))

(define (agenda-mark-entry ep marks action)
  (let* ((key (agenda-mark-key (car ep)))
         (existing (assoc key marks))
         (add? (case action ((toggle) (not existing)) ((remove) #f) (else #t))))
    (cond ((and add? (not existing)) (cons (cons key ep) marks))
          ((and existing (not add?)) (filter (lambda (mark) (not (equal? (car mark) key))) marks))
          (else marks))))

(define (agenda-mark-at! s action)
  (let ((b (current-buffer s)) (ep (agenda-entry-at s)))
    (if (not ep) (message! s "No agenda item on this line")
        (begin (agenda-change-marks! b (lambda (marks) (agenda-mark-entry ep marks action)))
               (org-agenda-next-item s 1)))))

(define (agenda-mark-items! b action match?)
  (agenda-change-marks! b
    (lambda (marks)
      (let ((seen (make-hash-table)))
        (agenda-each-item b
          (lambda (ep)
            (let ((key (agenda-mark-key (car ep))))
              (unless (hash-table-ref/default seen key #f)
                (hash-table-set! seen key #t)
                (when (match? (car ep)) (set! marks (agenda-mark-entry ep marks action))))))))
      marks)))

(define-command (org-agenda-bulk-mark s n) "Mark this heading and advance." (agenda-mark-at! s 'add))
(define-command (org-agenda-bulk-unmark s n) "Unmark this heading and advance." (agenda-mark-at! s 'remove))
(define-command (org-agenda-bulk-toggle s n) "Toggle this heading's mark and advance." (agenda-mark-at! s 'toggle))
(define-command (org-agenda-bulk-mark-all s n)
  "Mark all visible agenda headings."
  (agenda-mark-items! (current-buffer s) 'add (lambda (e) #t)))
(define-command (org-agenda-bulk-toggle-all s n)
  "Toggle the mark on each visible agenda heading."
  (agenda-mark-items! (current-buffer s) 'toggle (lambda (e) #t)))
(define-command (org-agenda-bulk-unmark-all s n)
  "Clear all agenda marks, including marks hidden by filters."
  (agenda-change-marks! (current-buffer s) (lambda (marks) '())))

(define-command (org-agenda-bulk-mark-regexp s n)
  "Mark visible headings whose title matches a regular expression."
  (let ((b (current-buffer s)))
    (completing-read s "Mark headings matching regexp: " '() #:require-match #f
      #:accept (lambda (s c)
                 (let ((re (string->regexp (cand->string c))))
                   (agenda-mark-items! b 'add (lambda (e) (string-search-regexp (agenda-entry-title e) re))))))))

;; Resolve every mark and compute all byte splices before applying any.
;; Merge changes for each document into one checked edit and one undo step.
;; Each document's edits are one change. When one fails, the marks of the
;; documents already changed are cleared (one whose save failed after its
;; edit is open in a buffer to save) and the others kept, to try again.
(define (agenda-bulk-edit! s b marks edit)
  (let ((plans '()))
    (for-each
     (lambda (mark)
       (let-values (((d opened? text ol h) (resolve-agenda-target (cdr mark))))
         (unless h (error "A marked agenda item is stale; unmark it and refresh" (car mark)))
         (let* ((edits (edit text ol h))
                (old (find (lambda (plan) (document=? d (vector-ref plan 0))) plans)))
           (if old
               (begin (vector-set! old 4 (append edits (vector-ref old 4)))
                      (vector-set! old 5 (cons mark (vector-ref old 5))))
               (let ((v (make-view d "user")))
                 (check-editable! v)
                 (set! plans (cons (vector d v (document-revision d) opened? edits (list mark)) plans)))))))
     marks)
    (let loop ((ps (reverse plans)) (done 0))
      (if (null? ps)
          (begin
            (hash-table-set! (buffer-state b) 'marks '())
            (agenda-refresh-buffer! b)
            (message! s (string-append "Updated " (number->string (length marks)) " agenda item(s)")))
          (let* ((p (car ps)) (d (vector-ref p 0)) (rev (vector-ref p 2))
                 (failure (guard (e (#t e))
                            (apply-agenda-source-edits! d (vector-ref p 1) rev (vector-ref p 3) (vector-ref p 4))
                            #f)))
            (if (not failure)
                (loop (cdr ps) (+ done (length (vector-ref p 5))))
                (let* ((edited? (not (= rev (document-revision d))))
                       (left (append-map (lambda (p) (vector-ref p 5)) (if edited? (cdr ps) ps))))
                  (hash-table-set! (buffer-state b) 'marks left)
                  (agenda-refresh-buffer! b)
                  (message! s (string-append (error-text failure) " (" (number->string (length left))
                                             " marked item(s) left to retry)")))))))))

(define (agenda-bulk-todo! s b marks)
  (let* ((outlines (map (lambda (mark) (org-source-outline (org-entry-source (cadr mark)))) marks))
         (choices (filter (lambda (choice)
                            (let ((kw (caddr choice)))
                              (or (not kw)
                                  (every (lambda (ol)
                                           (member kw (append (org-outline-todo-keywords ol) (org-outline-done-keywords ol))))
                                         (cdr outlines)))))
                          (agenda-todo-choices (car outlines)))))
    (org-read-choice s "Marked TODO state: " choices
      (lambda (s state) (agenda-bulk-edit! s b marks (agenda-todo-edit state))))))

(define-command (org-agenda-bulk-action s n)
  "Run an action on all marked headings, including marks from filtered rows."
  (let* ((b (current-buffer s)) (marks (hash-table-ref/default (buffer-state b) 'marks '())))
    (if (null? marks) (message! s "No marked agenda items")
        (org-read-choice s "Bulk action: "
          '(("t" "Set TODO state" todo) ("+" "Add tag" add-tag) ("-" "Remove tag" remove-tag)
            ("s" "Schedule" scheduled) ("d" "Set deadline" deadline))
          (lambda (s action)
            (case action
              ((todo) (agenda-bulk-todo! s b marks))
              ((add-tag remove-tag)
               (completing-read s "Tag: " '() #:require-match #f
                 #:accept (lambda (s c)
                            (let ((tag (string-trim (cand->string c))))
                              (unless (string-null? tag)
                                (agenda-bulk-edit! s b marks
                                  (lambda (text ol h)
                                    (let ((tags (org-heading-tags h)))
                                      (org-edit-set-tags text ol h
                                        (if (eq? action 'add-tag) (delete-duplicates (append tags (list tag)))
                                            (filter (lambda (t) (not (string=? t tag))) tags)))))))))))
              (else
               (completing-read s "Date (empty clears): " '() #:require-match #f
                 #:accept (lambda (s c)
                            (let ((input (string-trim (cand->string c))))
                              (agenda-bulk-edit! s b marks
                                (lambda (text ol h)
                                  (let ((ts (and (not (string-null? input))
                                                 (org-parse-relative-date input #:base-ts (heading-existing-planning-ts text ol h action)))))
                                    (unless (or ts (string-null? input)) (error "Invalid date" input))
                                    (org-edit-set-planning text ol h action ts))))))))))))))

(define (agenda-refile-sources)
  (let* ((idx (org-mem-current-index))
         (sources (agenda-collect-sources #:index idx))
         (seen (make-hash-table)))
    (for-each (lambda (m) (hash-table-set! seen (org-source-path (car m)) #t)) sources)
    (append sources
            (filter-map (lambda (path)
                          (and (not (hash-table-ref/default seen path #f))
                               (list (org-mem-file-source idx path) #f #f)))
                        (org-mem-file-paths idx)))))

(define (agenda-refile-candidates d h)
  (append-map
   (lambda (meta)
     (let* ((src (car meta)) (text (org-source-text src)) (ol (org-source-outline src))
            (path (org-source-path src)) (buf (cadr meta))
            (same? (if buf (document=? d (buffer-document buf))
                       (and (document-path d) (equal? path (absolute-path (document-path d)))))))
       (cons (cons (string-append (abbreviate-path path) " (file)") (list meta #f))
             (filter-map
              (lambda (target)
                (let ((start (org-heading-start target)))
                  (and (not (and same? (<= (org-heading-start h) start) (< start (org-heading-subtree-end h))))
                       (cons (string-append (abbreviate-path path) " / " (org-heading-title text target)
                                            "  [" (number->string (+ 1 (org-heading-index target))) "]")
                             (list meta target)))))
              (vector->list (org-outline-headings ol))))))
   (agenda-refile-sources)))

(define (agenda-transfer! d opened? text h td target archive?)
  (let* ((sv (make-view d "user")) (tv (make-view td "user"))
         (rev (document-revision d)) (t-rev (document-revision td))
         (from (org-heading-start h)) (to (org-heading-subtree-end h))
         (content (org-edit-relevel-subtree (org-slice-bytes text from to)
                    (- (if target (+ 1 (org-heading-level target)) 1) (org-heading-level h))))
         (del (list from to ""))
         ;; An archive already holding the subtree (a retry after the
         ;; source failed to save) is not appended to again.
         (insertions (if (and archive? (string-contains (document-string td) content))
                         '()
                         (org-capture-append-edits (document-string td) content #:heading target))))
    (check-movable! text (cdr (org-doc-outline d)) h (and (not archive?) (cdr (org-doc-outline td))))
    (check-editable! sv)
    (check-editable! tv)
    (cond
      ((document=? d td)
       (when (and target (<= from (org-heading-start target)) (< (org-heading-start target) to))
         (error "Cannot refile a subtree into itself"))
       (apply-agenda-source-edits! d sv rev opened? (cons del insertions)))
      (else
       (let ((before (document-string td)))
         (when (pair? insertions) (view-edit-at! tv t-rev insertions "new"))
         (let ((after-insert (document-revision td)))
           (guard (e (#t
                      (unless (and archive? (not (document-dirty? td)))
                        (view-edit-at! tv after-insert (list (list 0 (document-length td) before)) "new"))
                      (raise e)))
             ;; Archive is durable before source removal. Refile leaves both
             ;; buffers open and modified so they can be saved together.
             (when archive? (save-document! td))
             (apply-agenda-source-edits! d sv rev (and archive? opened?) (list del))))
         (unless archive? (add-buffer! d) (add-buffer! td)))))))

(define-command (org-agenda-refile s n)
  "Refile the agenda row's source subtree to an Org file or heading."
  (let ((b (current-buffer s)) (ep (agenda-entry-at s)))
    (if (not ep) (message! s "No agenda item on this line")
        (let-values (((d _opened _text _ol h) (resolve-agenda-target ep)))
          (if (not h) (message! s "Agenda item is stale; press r to refresh")
              (let ((choices (agenda-refile-candidates d h)))
                (completing-read s "Refile to: " (map car choices)
                  #:accept
                  (lambda (s c)
                    (let* ((choice (assoc (cand->string c) choices))
                           (meta (cadr choice)) (target (caddr choice)) (src (car meta))
                           (td (if (cadr meta) (buffer-document (cadr meta))
                                   (file-document (absolute-path (org-source-path src)))))
                           (tpair (org-doc-outline td))
                           (same? (equal? (car tpair) (org-source-text src)))
                           (live (and target (resolve-heading-in-outline src target (car tpair) (cdr tpair) same?))))
                      (let-values (((d opened? text _ol h) (resolve-agenda-target ep)))
                        (cond ((not h) (message! s "Agenda item is stale; press r to refresh"))
                              ((and target (not live)) (message! s "Refile target changed; choose it again"))
                              (else (agenda-transfer! d (and opened? (document=? d td)) text h td live #f)
                                    (agenda-refresh-buffer! b)
                                    (message! s "Refiled agenda item")))))))))))))

(define (agenda-archive! s b ep)
  (let-values (((d opened? text _ol h) (resolve-agenda-target ep)))
    (cond ((not h) (message! s "Agenda item is stale; press r to refresh"))
          ((not (document-path d)) (message! s "Save the source file before archiving"))
          (else
           (let ((td (file-document (string-append (absolute-path (document-path d)) "_archive"))))
             (agenda-transfer! d opened? text h td #f #t)
             (agenda-refresh-buffer! b)
             (message! s "Archived agenda item"))))))

(define-command (org-agenda-archive s n)
  "Archive the agenda row's source subtree to `<file>_archive`."
  (let ((ep (agenda-entry-at s)))
    (if ep (agenda-archive! s (current-buffer s) ep) (message! s "No agenda item on this line"))))

(define-command (org-agenda-archive-with-confirmation s n)
  "Confirm, then archive the agenda row's source subtree."
  (let ((ep (agenda-entry-at s)) (b (current-buffer s)))
    (if (not ep) (message! s "No agenda item on this line")
        (org-read-choice s "Archive this subtree? " '(("n" "No" #f) ("y" "Yes" #t))
          (lambda (s yes?) (when yes? (agenda-archive! s b ep)))))))

;; Keep the active clock discoverable if a TODO change removes its filetag.
(define %agenda-clock-doc #f)

(define (agenda-clock-rows src+meta)
  (let ((meta (make-hash-table)))
    (for-each (lambda (m) (hash-table-set! meta (car m) (cdr m))) src+meta)
    (map (lambda (e)
           (let ((src (org-entry-source e)))
             (cons (cons e (hash-table-ref meta src))
                   (org-clock-records (org-source-text src) (org-source-outline src) (org-entry-heading e)))))
         (org-search-headings #t (map car src+meta)))))

(define (agenda-clock-sources)
  (let ((sources (agenda-collect-sources)))
    (if (and %agenda-clock-doc (document-path %agenda-clock-doc))
        (let ((path (absolute-path (document-path %agenda-clock-doc))))
          (if (any (lambda (m) (equal? (org-source-path (car m)) path)) sources)
              sources
              (let* ((pair (org-doc-outline %agenda-clock-doc)) (b (document-buffer %agenda-clock-doc)))
                (cons (list (make-org-source path (car pair) (cdr pair)) b
                            (and b (document-revision %agenda-clock-doc))) sources))))
        sources)))

(define (agenda-open-clocks)
  (filter-map (lambda (r) (and (any org-clock-open? (cdr r)) (car r)))
              (agenda-clock-rows (agenda-clock-sources))))

(define-command (org-agenda-clock-in s n)
  "Start a clock on the agenda row; clock out of an existing task first."
  (let ((ep (agenda-entry-at s)))
    (cond ((not ep) (message! s "No agenda item on this line"))
          ((pair? (agenda-open-clocks)) (message! s "A clock is already running; clock out or cancel first"))
          (else
           (let-values (((d _opened _text _ol _h) (resolve-agenda-target ep)))
             (when (agenda-edit! s (current-buffer s) ep (lambda (text ol h) (org-edit-clock-in text ol h (local-now))))
               (set! %agenda-clock-doc d)
               (message! s "Clocked in")))))))

(define (agenda-active-clock s use)
  (let* ((eps (agenda-open-clocks)) (current (agenda-entry-at s))
         (here (and current (find (lambda (ep) (equal? (agenda-mark-key (car current)) (agenda-mark-key (car ep)))) eps))))
    (cond (here (use here))
          ((null? eps) (message! s "No running Org clock"))
          ((null? (cdr eps)) (use (car eps)))
          (else (message! s "Several clocks are open; select the task to act on or inspect clocking issues")))))

(define (agenda-finish-clock! s cancel?)
  (agenda-active-clock s
    (lambda (ep)
      (when (agenda-edit! s (current-buffer s) ep (lambda (text ol h) (org-edit-clock-finish text ol h (local-now) cancel?)))
        (set! %agenda-clock-doc #f)
        (message! s (if cancel? "Clock cancelled" "Clocked out"))))))

(define-command (org-agenda-clock-out s n) "Close the running Org clock." (agenda-finish-clock! s #f))
(define-command (org-agenda-clock-cancel s n) "Remove the running Org clock record." (agenda-finish-clock! s #t))
(define-command (org-agenda-clock-goto s n)
  "Visit the heading of the running Org clock."
  (agenda-active-clock s (lambda (ep) (agenda-visit! s ep #f #t #f))))

(define-command (org-agenda-show-clocking-issues s n)
  "List open clock records so multiple running clocks can be resolved."
  (let ((eps (agenda-open-clocks)))
    (if (null? eps) (message! s "No open Org clocks")
        (org-read-choice s "Open clocks: "
          (map (lambda (ep)
                 (let ((e (car ep)))
                   (list #f (string-append (org-source-path (org-entry-source e)) " / " (agenda-entry-title e)) ep))) eps)
          (lambda (s ep) (agenda-visit! s ep #t #t #f))))))

(define (agenda-toggle-extra! s key)
  (when (agenda-calendar-state s)
    (let* ((b (current-buffer s)) (st (buffer-state b)))
      (hash-table-set! st key (not (hash-table-ref/default st key #f)))
      (agenda-refresh-buffer! b))))

(define-command (org-agenda-log-mode s n)
  "Toggle state changes, CLOSED timestamps, habit completions and clocks in the current span."
  (agenda-toggle-extra! s 'show-logs))

(define-command (org-agenda-clockreport-mode s n)
  "Toggle a report of time clocked by heading in the current calendar span."
  (agenda-toggle-extra! s 'clock-report))

(define (agenda-entry-log-events ep records)
  (let* ((entry (car ep)) (src (org-entry-source entry)) (h (org-entry-heading entry))
         (text (org-source-text src)) (ol (org-source-outline src))
         (elems (org-parse-section text (org-heading-body-start h) (org-heading-section-end ol h)))
         (logbook (org-section-logbook elems))
         (closed (heading-existing-planning-ts text ol h 'closed)))
    (append (map (lambda (c) (cons (org-clock-record-start c) (if (org-clock-open? c) "Clock in" "Clocked"))) records)
            (filter-map (lambda (line)
                          (and (eq? 'state (car line)) (cons (cadddr line) (string-append "→ " (cadr line)))))
                        (if logbook (cadddr (org-element-data logbook)) '()))
            (if closed (list (cons closed "Closed")) '())
            (filter-map (lambda (ev)
                          (and (eq? 'habit (org-habit-event-kind ev))
                               (cons (make-org-timestamp #f (org-habit-event-actual-day ev) #:time (org-habit-event-minutes ev))
                                     "Habit")))
                        (org-section-habit-events text ol elems)))))

(define (agenda-extra-row key ep label)
  (row #:key key #:target (target 'org-entry ep)
       (list (list (string-append "  " label) 'org.agenda.cat) "  " (agenda-entry-title (car ep)))))

(define (agenda-log-rows data lo hi)
  (let* ((events (append-map
                  (lambda (r)
                    (filter-map (lambda (log)
                                  (and (<= lo (org-timestamp-day (car log)) (- hi 1)) (cons (car r) log)))
                                (agenda-entry-log-events (car r) (cdr r)))) data))
         (minutes (lambda (event) (+ (* 1440 (org-timestamp-day (cadr event))) (or (org-timestamp-time (cadr event)) 0))))
         (ordered (sort events (lambda (a b) (< (minutes a) (minutes b))))))
    (cons (row #:key "logs:header" '(("  Log" org.agenda.group)))
          (map (lambda (event i)
                 (agenda-extra-row (string-append "logs:" (org-entry-key (caar event)) "|" (number->string i))
                                   (car event) (string-append (format-org-timestamp (cadr event)) "  " (cddr event))))
               ordered (iota (length ordered))))))

(define (agenda-clock-report-rows data lo hi)
  (let* ((now (local-now))
         (sums (filter-map (lambda (r)
                            (let ((m (apply + (map (lambda (rec) (org-clock-window-minutes rec lo hi now)) (cdr r)))))
                              (and (> m 0) (cons (car r) m)))) data))
         (total (apply + (map cdr sums))))
    (cons (row #:key "clocks:header" (list (list (string-append "  Clock report · Total " (org-format-duration total)) 'org.agenda.group)))
          (map (lambda (item)
                 (agenda-extra-row (string-append "clocks:" (org-entry-key (caar item))) (car item) (org-format-duration (cdr item))))
               sums))))

(define (agenda-extra-rows st src+meta day span)
  (let ((logs? (hash-table-ref/default st 'show-logs #f)) (report? (hash-table-ref/default st 'clock-report #f)))
    (if (not (or logs? report?)) '()
        (let ((hi (+ day span))
              (data (filter (lambda (r) (agenda-entry-visible? st (caar r))) (agenda-clock-rows src+meta))))
          (append (if logs? (agenda-log-rows data day hi) '())
                  (if report? (agenda-clock-report-rows data day hi) '()))))))

(define agenda-keys
  '(("RET" org-agenda-switch-to) ("TAB" org-agenda-goto) ("C-i" org-agenda-goto)
    ("SPC" org-agenda-show-and-scroll-up) ("DEL" org-agenda-show-and-scroll-down)
    ("C-SPC" org-agenda-show-and-scroll-up)
    ("n" next-line) ("p" previous-line) ("C-n" next-line) ("C-p" previous-line)
    ("N" org-agenda-next-item) ("P" org-agenda-previous-item)
    ("C-c C-n" org-agenda-next-date-line) ("C-c C-p" org-agenda-previous-date-line)
    ("j" org-agenda-goto-date) ("." org-agenda-goto-today)
    ("f" org-agenda-later) ("b" org-agenda-earlier)
    ("d" org-agenda-day-view) ("w" org-agenda-week-view) ("y" org-agenda-year-view)
    ("v" org-agenda-view-dispatch)
    ("t" org-agenda-todo) ("C-c C-t" org-agenda-todo)
    ("C-S-<right>" org-agenda-todo-nextset) ("C-S-<left>" org-agenda-todo-previousset)
    ("z" org-agenda-add-note) ("C-c C-z" org-agenda-add-note) ("C-c C-o" org-agenda-open-link)
    ("T" org-agenda-show-tags) ("C-c C-x p" org-agenda-set-property) ("C-c C-x a" org-agenda-toggle-archive-tag)
    ("C-c $" org-agenda-archive) ("C-c C-x C-s" org-agenda-archive) ("C-k" org-agenda-kill)
    ("k" org-agenda-capture) ("x" org-agenda-exit) ("Q" org-agenda-exit)
    ("o" delete-other-windows) ("L" recenter-top-bottom)
    ("C-c C-s" org-agenda-schedule) ("C-c C-d" org-agenda-deadline)
    ("S-<right>" org-agenda-do-date-later) ("S-<left>" org-agenda-do-date-earlier)
    ("s" org-save-all-agenda-buffers) ("C-x C-s" org-save-all-agenda-buffers)
    ("," org-agenda-priority) ("C-c ," org-agenda-priority)
    ("+" org-agenda-priority-up) ("-" org-agenda-priority-down)
    ("S-<up>" org-agenda-priority-up) ("S-<down>" org-agenda-priority-down)
    ("e" org-agenda-set-effort) ("C-c C-x e" org-agenda-set-effort)
    (":" org-agenda-set-tags) ("C-c C-q" org-agenda-set-tags)
    ("C-c C-w" org-agenda-refile) ("$" org-agenda-archive) ("a" org-agenda-archive-with-confirmation)
    ("C-c C-x C-a" org-agenda-archive)
    ("m" org-agenda-bulk-mark) ("u" org-agenda-bulk-unmark)
    ("*" org-agenda-bulk-mark-all) ("U" org-agenda-bulk-unmark-all)
    ("M-m" org-agenda-bulk-toggle) ("M-*" org-agenda-bulk-toggle-all) ("%" org-agenda-bulk-mark-regexp)
    ("B" org-agenda-bulk-action)
    ("/" org-agenda-filter) ("\\" org-agenda-filter-by-tag) ("=" org-agenda-filter-by-regexp)
    ("<" org-agenda-filter-by-category) ("_" org-agenda-filter-by-effort)
    ("^" org-agenda-filter-by-top-headline) ("|" org-agenda-filter-remove-all)
    ("C-c j" org-agenda-open-meeting-link) ("C-c h" org-agenda-log-habit)
    ("l" org-agenda-log-mode) ("H" org-agenda-habit-history) ("?" org-agenda-explain)
    ("I" org-agenda-clock-in) ("O" org-agenda-clock-out) ("X" org-agenda-clock-cancel)
    ("J" org-agenda-clock-goto) ("R" org-agenda-clockreport-mode)
    ("C-c C-x C-i" org-agenda-clock-in) ("C-c C-x C-o" org-agenda-clock-out)
    ("C-c C-x C-x" org-agenda-clock-cancel) ("C-c C-x C-j" org-agenda-clock-goto)
    ("r" org-agenda-refresh) ("g" org-agenda-refresh-all)))

(define agenda-local-keys
  '(("d" "date/deadline") ("d d" org-agenda-deadline) ("d s" org-agenda-schedule)
    ("p" "priority") ("p p" org-agenda-priority) ("p u" org-agenda-priority-up) ("p d" org-agenda-priority-down)
    ("c" "clock") ("c i" org-agenda-clock-in) ("c o" org-agenda-clock-out)
    ("c c" org-agenda-clock-cancel) ("c g" org-agenda-clock-goto) ("c r" org-agenda-clockreport-mode)
    ("c s" org-agenda-show-clocking-issues)
    ("q" org-agenda-set-tags) ("r" org-agenda-refile) ("t" org-agenda-todo) ("T" org-agenda-set-todo)))

(define (agenda-prefixed-keys prefix)
  (cons (list prefix "Org Agenda")
        (map (lambda (binding) (list (string-append prefix " " (car binding)) (cadr binding))) agenda-local-keys)))

(define-mode org-agenda-mode
  "A read-only Org agenda whose actions edit the source headings.
\\[org-agenda-todo] changes TODO state, \\[org-agenda-filter] filters the view,
\\[org-agenda-goto-date] jumps to a date, \\[org-agenda-refresh] refreshes,
and \\[org-agenda-log-habit] records a habit completion."
  #:parent 'special-mode
  #:keys (append agenda-keys (agenda-prefixed-keys "C-c l"))
  #:normal (append agenda-keys (agenda-prefixed-keys "SPC m")))

(define (open-agenda-view! s name spec day pred label #:pop [pop? #f])
  (let* ((existing (buffer-named name))
         (b (if (and existing (eq? (buffer-mode existing) 'org-agenda-mode))
                existing
                (make-generated-buffer! name (make-presentation) 'org-agenda-mode #:state (make-hash-table))))
         (st (buffer-state b)))
    (hash-table-set! st 'view-spec spec)
    (hash-table-set! st 'span-kind #f)
    (hash-table-set! st 'today day)
    (hash-table-set! st 'search-pred pred)
    (hash-table-set! st 'search-raw label)
    (hash-table-set! st 'filters '())
    (hash-table-set! st 'marks '())
    (agenda-refresh-buffer! b)
    (if pop? (pop-to-buffer! s b) (show-buffer! s b))))

(define-command (org-agenda-open s n)
  "Open the interactive `*Org Agenda*` day view directly."
  (let ((b (buffer-named "*Org Agenda*")))
    (if (and b (eq? (buffer-mode b) 'org-agenda-mode))
        (begin (agenda-refresh-buffer! b) (pop-to-buffer! s b))
        (open-agenda-view! s "*Org Agenda*" (org-default-day-view) #f #f #f #:pop #t))))

(define (open-agenda-query! s name pred)
  (open-agenda-view! s (string-append "*Org Agenda: " name "*") #f #f pred name))

(define (agenda-dispatch-prompt! s kind)
  (let* ((todo-only? (memq kind '(tags-todo search-todo)))
         (tags? (memq kind '(tags tags-todo)))
         (prompt (cond (tags? "Tags (space separated, -tag excludes, or Org query): ")
                       ((eq? kind 'keyword) "TODO keyword: ")
                       (else "Search Org entries: "))))
    (completing-read
     s prompt (if (eq? kind 'keyword)
                  (delete-duplicates
                   (append-map (lambda (meta)
                                 (let ((ol (org-source-outline (car meta))))
                                   (append (org-outline-todo-keywords ol) (org-outline-done-keywords ol))))
                               (agenda-collect-sources)))
                  '())
     #:require-match #f
     #:accept
     (lambda (s c)
       (let* ((text (string-trim (cand->string c)))
              (pred (cond (tags? (agenda-tag-query text))
                          ((eq? kind 'keyword) (list 'todo text))
                          (else (cons 'text (string-split text))))))
         (unless (string-null? text)
           (open-agenda-query! s text (if todo-only? (list 'and '(open?) pred) pred))))))))

(define (agenda-tag-conjunction text)
  (let ((n (string-length text)))
    (let loop ((i 0) (start 0) (sign #\+) (clauses '()))
      (if (= i n)
          (let ((tag (substring text start i)))
            (cons 'and (reverse (if (string-null? tag) clauses
                                    (cons (if (char=? sign #\-) `(not (tag ,tag)) `(tag ,tag)) clauses)))))
          (let ((ch (string-ref text i)))
            (if (or (char-whitespace? ch) (memv ch '(#\+ #\-)))
                (let ((tag (substring text start i)))
                  (loop (+ i 1) (+ i 1) (if (char-whitespace? ch) (if (= i start) sign #\+) ch)
                        (if (string-null? tag) clauses
                            (cons (if (char=? sign #\-) `(not (tag ,tag)) `(tag ,tag)) clauses))))
                (loop (+ i 1) start sign clauses)))))))

(define (agenda-tag-query text)
  (if (string-prefix? "(" text)
      (read (open-input-string text))
      (cons 'or (map agenda-tag-conjunction (string-split text "|")))))

(define-command (org-agenda-list-todos s n)
  "List open Org TODOs, including tasks without a scheduled date."
  (open-agenda-query! s "All TODOs" '(open?)))

(define-command (org-agenda-tags s n)
  "List Org headings matching a tag expression or Org query."
  (agenda-dispatch-prompt! s 'tags))

(define-command (org-agenda-text-search s n)
  "Search the text of headings and their body across agenda files."
  (agenda-dispatch-prompt! s 'search))

(define (agenda-custom-choices)
  (map (lambda (c)
         (unless (and (list? c) (= (length c) 3) (string? (car c)) (not (string-null? (car c))) (string? (cadr c)))
           (error "Expected (KEY LABEL VIEW) in org-agenda-custom-commands" c))
         (list (car c) (cadr c) (cons 'custom (cdr c))))
       (option #f 'org-agenda-custom-commands)))

(define-command (org-agenda s n)
  "Dispatch to the calendar, TODO list, tag queries, text search, or a custom view."
  (org-read-choice
   s "Org agenda: "
   (append '(("a" "Calendar" calendar) ("t" "All TODOs" todo) ("T" "TODO keyword" keyword)
             ("m" "Tags / property / TODO query" tags) ("M" "Tags query (TODOs only)" tags-todo)
             ("s" "Text search" search) ("S" "Text search (TODOs only)" search-todo)
             ("?" "Flagged entries" flagged))
           (agenda-custom-choices))
   (lambda (s kind)
     (cond ((eq? kind 'calendar)
            (open-agenda-view! s "*Org Agenda*"
                               (agenda-span-spec "Agenda" (max 1 (option #f 'org-agenda-span)))
                               (+ (car (local-now)) (option #f 'org-agenda-start-offset)) #f #f))
           ((eq? kind 'todo) (org-agenda-list-todos s 1))
           ((eq? kind 'flagged) (open-agenda-query! s "Flagged" '(tag "FLAGGED")))
           ((memq kind '(keyword tags tags-todo search search-todo)) (agenda-dispatch-prompt! s kind))
           ((and (pair? kind) (eq? (car kind) 'custom))
            (let ((name (cadr kind)) (view (caddr kind)))
              (if (org-view-spec? view)
                  (open-agenda-view! s (string-append "*Org Agenda: " name "*") view #f #f #f)
                  (open-agenda-query! s name view))))))))

