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


(include "agenda-commands.scm")
