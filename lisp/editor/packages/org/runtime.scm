;;; Org mode: outline editing, task state transitions, highlighting,
;;; visual indentation, checkboxes and link navigation, built on
;;; lisp/org/{date,syntax,edit}.scm.

(import (techne editor))
(require "../../../org/date.scm")
(require "../../../org/syntax.scm")
(require "../../../org/edit.scm")
(require "../../../org/habit.scm")
(require "../../../org/query.scm")
(require "../../../org/clock.scm")
(require "../../../org/mem.scm")
(require "../../../org/capture.scm")
(require "../../../org/babel.scm")
(require "../../../org/export.scm")

;; ----- Options (loaded on demand with Org runtime) -----

(define-option org-directory "~/org/"
  "Root directory for Org files."
  #:type 'string)

(define-option org-agenda-files '()
  "List of Org file paths included in the agenda.
When empty, open `org-mode` buffers are queried."
  #:type '(list-of string))

(define-option org-mem-watch-dirs '()
  "Directories watched by `org-mem` (defaults to `org-directory`)."
  #:type '(list-of string))

(define-option org-daily-directory "~/org/roam/daily/"
  "Directory for daily and meeting notes created by `org-capture`."
  #:type 'string)

(define-option org-default-agenda-files
  '("9e_work.org" "cal.org" "aheymans_cal.org" "gedeelde_cal.org")
  "Org filenames under `org-directory` always included in the agenda."
  #:type '(list-of string))

(define-option org-todo-keywords
  '(("TODO(t)" "PROJ(p)" "LOOP(r)" "STRT(s)" "WAIT(w)" "HOLD(h)" "IDEA(i)" "|" "DONE(d)" "KILL(k)" "REVIEW")
    ("[ ](T)" "[-](S)" "[?](W)" "|" "[X](D)")
    ("|" "OKAY(o)" "YES(y)" "NO(n)"))
  "The TODO keyword sequences of a file without #+TODO lines.
Each lists keywords as a #+TODO line does, and Emacs's
`org-todo-keywords`: the open ones, \"|\", the done ones, each with its
fast-selection key and logging in parentheses, as \"WAIT(w@/!)\".
\\[org-todo] cycles through a heading's sequence, or with fast keys
asks for one. The default is Doom Emacs's, with REVIEW done."
  #:type '(list-of (list-of string)))

(define-option org-habit-show-all-today #f
  "Whether every classic habit shows on today's agenda.
Without it a `STYLE: habit` heading shows once its SCHEDULED date has
come, so marking it done takes it off today's agenda, as in Org."
  #:type 'boolean)

;; Call THUNK with the Org options the agenda's evaluator reads.
(define (with-agenda-options thunk)
  (parameterize ((org-habit-show-all-today (option #f 'org-habit-show-all-today))
                 (org-habit-today (car (local-now))))
    (thunk)))

(define-option org-log-done 'time
  "What to record when a task enters a DONE state: `time`, `note` or #f."
  #:type '(one-of time note #f))

(define-option org-log-into-drawer "LOGBOOK"
  "Drawer name for state-change logs, or #f to log directly in the body."
  #:type '(or (one-of #f) string))

(define-option org-indent-indentation-per-level 2
  "Visual indentation spaces per heading level in `org-indent-mode`."
  #:type 'natural)

(define-option org-hide-leading-stars #t
  "Whether leading stars of Org headings blend into the background."
  #:type 'boolean)

(define-option org-effort-values
  '("0:05" "0:10" "0:15" "0:20" "0:30" "0:45" "1:00" "1:30" "2:00" "3:00" "4:00" "5:00" "6:00" "7:00")
  "Suggested values when setting a heading's EFFORT property."
  #:type '(list-of string))

(define-option org-auto-revert-interval 2000
  "Polling interval in milliseconds for `org-auto-revert-mode`."
  #:type 'natural)

(define-option org-day-start-hour 0
  "Hour of day (0-23) when a logical habit day starts.
Set to e.g. 4 so late-night completions count toward the evening."
  #:type 'natural)

(define-option org-workday-minutes 480
  "Daily capacity in minutes used for agenda effort budgeting."
  #:type 'natural)

(define-option org-auto-todo-filetag #t
  "Auto-maintain `todo` in `#+filetags:` on save under `org-directory`."
  #:type 'boolean)

(define-option org-agenda-span 10
  "Number of days in the dispatcher's default calendar view."
  #:type 'natural)

(define-option org-agenda-start-offset -3
  "Days relative to today at which the dispatcher's calendar starts."
  #:type 'integer)

(define-option org-agenda-custom-commands '()
  "Extra agenda choices, each (KEY LABEL VIEW). VIEW is an `org-view-spec`
for a calendar, or an Org query predicate for a list of headings."
  #:type 'any)

(define-option org-agenda-hide-tags '("todo")
  "Tag names hidden when rendering rows in `*Org Agenda*`."
  #:type '(list-of string))

(define-option org-meeting-default-title "microsoft_daily"
  "Default meeting name suggested by `org-capture` meeting notes."
  #:type 'string)

(define-option org-meeting-default-participants "Arthur Heymans"
  "Default participants value for `org-capture` meeting notes."
  #:type 'string)

(define-option org-hide-link-brackets #t
  "Conceal `[[url][desc]]` link markup in Org buffers."
  #:type 'boolean)

(define-option org-hide-emphasis-markers #t
  "Conceal Org emphasis markers (`*bold*`, `/italic/`, `~code~`)."
  #:type 'boolean)

(define-option org-capture-use-draft #t
  "Open an editable `*Org Capture*` draft buffer before committing."
  #:type 'boolean)

(define-option org-cycle-global-at-bob #f
  "Cycle global visibility when `org-cycle` runs before the first heading."
  #:type 'boolean)

(define-option org-startup-folded 'showall
  "Initial visibility when opening an Org buffer.
`showall` (default, or `nofold`) shows all headings and text with drawers
folded, `overview` (or `fold`) shows only top-level headings, `content`
shows all headings, `show2levels`..`show5levels` show headings up to that
level, and `showeverything` shows everything including drawers and blocks.
Per-file `#+STARTUP:` lines override this."
  #:type '(one-of showall nofold overview fold content showeverything
                  show2levels show3levels show4levels show5levels))

(define-option org-cycle-hide-drawer-startup #t
  "Fold Org drawers (`:PROPERTIES:`, `:LOGBOOK:`, etc.) by default on open."
  #:type 'boolean)

(define-option org-cycle-hide-block-startup #f
  "Fold Org blocks (`#+begin_...` / `#+end_...`) by default on open."
  #:type 'boolean)

;; ----- Faces -----

(define-face org "Org mode text.")
(define-face org.heading "An Org heading." #:weight 'bold)
(define-face org.heading.1 "A level-1 Org heading." #:inherit 'org.heading #:fg 'mauve #:height 1.25)
(define-face org.heading.2 "A level-2 Org heading." #:inherit 'org.heading #:fg 'blue #:height 1.15)
(define-face org.heading.3 "A level-3 Org heading." #:inherit 'org.heading #:fg 'sky #:height 1.05)
(define-face org.heading.4 "A level-4 Org heading." #:inherit 'org.heading #:fg 'teal)
(define-face org.heading.5 "A level-5 Org heading." #:inherit 'org.heading #:fg 'green)
(define-face org.heading.6 "A level-6 or deeper Org heading." #:inherit 'org.heading #:fg 'yellow)
(define-face org.stars.leading "Leading stars hidden on an Org heading." #:fg 'base)
(define-face org.todo "An open Org TODO keyword." #:fg 'red #:weight 'bold)
(define-face org.todo.review "An Org REVIEW keyword." #:fg 'sky #:weight 'bold)
(define-face org.todo.active "An Org keyword of work going on, as STRT." #:inherit 'org.todo #:fg 'blue)
(define-face org.todo.onhold "An Org keyword of work waiting, as WAIT and HOLD." #:inherit 'org.todo #:fg 'peach)
(define-face org.todo.project "An Org PROJ keyword." #:inherit 'org.todo #:fg 'teal)
(define-face org.todo.cancel "An Org keyword of work dropped, as KILL and NO." #:inherit 'org.todo #:fg 'overlay2)
(define-face org.done "A completed Org DONE keyword." #:fg 'green #:weight 'bold #:strike #t)
(define-face org.priority "An Org priority cookie such as [#A]." #:fg 'peach #:weight 'bold)
(define-face org.tag "Org heading tags." #:fg 'overlay2)
(define-face org.planning "An Org planning keyword (SCHEDULED, DEADLINE, CLOSED)." #:fg 'overlay2 #:weight 'bold)
(define-face org.timestamp.active "An active Org timestamp <...>." #:fg 'blue)
(define-face org.timestamp.inactive "An inactive Org timestamp [...]." #:fg 'overlay)
(define-face org.drawer "An Org drawer delimiter (:PROPERTIES:, :LOGBOOK:, :END:)." #:fg 'overlay #:weight 'bold)
(define-face org.property.key "An Org property name." #:fg 'teal)
(define-face org.property.value "An Org property value." #:fg 'subtext)
(define-face org.keyword "An Org keyword line (#+TITLE:, #+NAME:, etc.)." #:fg 'overlay2)
(define-face org.block.delimiter "An Org block delimiter (#+begin_... / #+end_...)." #:fg 'overlay #:bg 'mantle #:extend #t)
(define-face org.block.body "The body of an Org source or example block." #:bg 'mantle #:extend #t)
(define-face org.code "Inline Org ~code~." #:fg 'peach #:bg 'surface0)
(define-face org.verbatim "Inline Org =verbatim=." #:fg 'yellow #:bg 'surface0)
(define-face org.bold "Bold Org *text*." #:weight 'bold)
(define-face org.italic "Italic Org /text/." #:slant 'italic)
(define-face org.underline "Underlined Org _text_." #:underline 'line)
(define-face org.strike "Struck-through Org +text+." #:strike #t #:fg 'overlay)
(define-face org.markup "Faint Org inline markup delimiters." #:fg 'surface)
(define-face org.link "An Org link." #:fg 'blue #:underline 'line)
(define-face org.list.bullet "An Org plain list bullet." #:fg 'peach #:weight 'bold)
(define-face org.checkbox "An unchecked Org checkbox [ ] or [-]." #:fg 'yellow #:weight 'bold)
(define-face org.checkbox.done "A checked Org checkbox [X]." #:fg 'green #:weight 'bold)
(define-face org.cookie "An Org statistics cookie [1/3] or [33%]." #:fg 'teal #:weight 'bold)
(define-face org.table "An Org table." #:fg 'sky)
(define-face org.table.rule "An Org table horizontal rule line." #:fg 'overlay)
(define-face org.comment "An Org comment line." #:fg 'overlay #:slant 'italic)
(define-face org.rule "An Org horizontal rule." #:fg 'surface)
(define-face org.indent "Visual indentation prefix in `org-indent-mode`." #:fg 'surface)
(define-face org.agenda.header "Day title in `*Org Agenda*`." #:fg 'mauve #:weight 'bold #:height 1.2)
(define-face org.agenda.group "Group heading in `*Org Agenda*`." #:fg 'peach #:weight 'bold #:height 1.1)
(define-face org.agenda.budget "Effort and capacity summary in `*Org Agenda*`." #:fg 'sky)
(define-face org.agenda.budget.over "Over-capacity warning in `*Org Agenda*`." #:fg 'red #:weight 'bold)
(define-face org.agenda.habit.ok "Satisfied or on-track habit status." #:fg 'green)
(define-face org.agenda.habit.risk "At-risk habit status." #:fg 'yellow #:weight 'bold)
(define-face org.agenda.habit.must "Must-today habit status." #:fg 'peach #:weight 'bold)
(define-face org.agenda.habit.missed "Missed or over-limit habit status." #:fg 'red #:weight 'bold)
(define-face org.agenda.habit.strip "Period strip in `*Org Agenda*`." #:fg 'overlay2)
(define-face org.agenda.rule "Subtle divider rule in `*Org Agenda*`." #:fg 'surface2)
(define-face org.agenda.grid "Time-grid hour row in `*Org Agenda*`." #:fg 'overlay)
(define-face org.agenda.now "Current-time marker in `*Org Agenda*`." #:fg 'yellow #:weight 'bold)
(define-face org.agenda.cat "Category column in `*Org Agenda*`." #:fg 'green)
(define-face org.agenda.cat.past "Overdue category column in `*Org Agenda*`." #:fg 'peach)
(define-face org.agenda.effort "Effort column in `*Org Agenda*`." #:fg 'teal)
(define-face org.agenda.todo.badge "TODO pill badge in `*Org Agenda*`." #:fg 'base #:bg 'red #:weight 'bold)
(define-face org.agenda.review.badge "REVIEW pill badge in `*Org Agenda*`." #:fg 'base #:bg 'sky #:weight 'bold)
(define-face org.agenda.done.badge "DONE pill badge in `*Org Agenda*`." #:fg 'base #:bg 'green #:weight 'bold)
(define-face org.agenda.active.badge "STRT and [-] pill badge in `*Org Agenda*`." #:fg 'base #:bg 'blue #:weight 'bold)
(define-face org.agenda.onhold.badge "WAIT, HOLD and [?] pill badge in `*Org Agenda*`." #:fg 'base #:bg 'peach #:weight 'bold)
(define-face org.agenda.project.badge "PROJ pill badge in `*Org Agenda*`." #:fg 'base #:bg 'teal #:weight 'bold)
(define-face org.agenda.cancel.badge "KILL and NO pill badge in `*Org Agenda*`." #:fg 'base #:bg 'overlay2 #:weight 'bold)
(define-face org.agenda.prio.a "Priority #A badge in `*Org Agenda*`." #:fg 'base #:bg 'mauve #:weight 'bold)
(define-face org.agenda.prio.b "Priority #B badge in `*Org Agenda*`." #:fg 'base #:bg 'peach #:weight 'bold)
(define-face org.agenda.prio.c "Priority #C badge in `*Org Agenda*`." #:fg 'text #:bg 'surface2 #:weight 'bold)
(define-face org.agenda.tag.badge "Right-aligned tag pill in `*Org Agenda*`." #:fg 'base #:bg 'blue #:weight 'bold)
(define-face org.agenda.habit.bar.ok "On-track habit bar in `*Org Agenda*`." #:fg 'base #:bg 'green #:weight 'bold)
(define-face org.agenda.habit.bar.risk "At-risk habit bar in `*Org Agenda*`." #:fg 'base #:bg 'yellow #:weight 'bold)
(define-face org.agenda.habit.bar.must "Must-today habit bar in `*Org Agenda*`." #:fg 'base #:bg 'peach #:weight 'bold)
(define-face org.agenda.habit.bar.miss "Missed/overdue habit bar in `*Org Agenda*`." #:fg 'base #:bg 'red #:weight 'bold)

;; ----- Per-document outline cache (keyed by document revision) -----

(define %org-cache (make-hash-table))

(define (doc-todo-sequences d)
  (option (document-buffer d) 'org-todo-keywords))

(define (org-doc-outline d)
  (let* ((seqs (doc-todo-sequences d))
         (rev (document-revision d))
         (ckey (list rev seqs))
         (cached (hash-table-ref/default %org-cache d #f)))
    (if (and cached (equal? (car cached) ckey))
        (cdr cached)
        (let* ((text (document-string d))
               (ol (org-parse-outline text #:todo-sequences seqs)))
          (hash-table-set! %org-cache d (cons ckey (cons text ol)))
          (cons text ol)))))

;; Per-document revision-keyed caches so cursor/arrow-key navigation does not
;; re-parse sections or recompute highlights/conceals/inlays on every frame.
(define %org-section-cache (make-hash-table))
(define %org-layer-cache (make-hash-table))
(define %org-conceal-cache (make-hash-table))
(define %org-indent-inlay-cache (make-hash-table))
(define %org-indent-proj-cache (make-hash-table))

(define (org-cached-section d text bstart sec-end)
  (let* ((rev (document-revision d))
         (entry (hash-table-ref/default %org-section-cache d #f))
         (tbl (if (and entry (equal? (car entry) rev))
                  (cdr entry)
                  (let ((fresh (make-hash-table)))
                    (hash-table-set! %org-section-cache d (cons rev fresh))
                    fresh)))
         (key (cons bstart sec-end))
         (hit (hash-table-ref/default tbl key #f)))
    (if hit
        hit
        (let ((elems (org-parse-section text bstart sec-end)))
          (hash-table-set! tbl key elems)
          elems))))

(add-hook! 'buffer-killed 'org-cache-cleanup
           (lambda (s b)
             (when (buffer? b)
               (let ((d (buffer-document b)))
                 (hash-table-delete! %org-cache d)
                 (hash-table-delete! %org-section-cache d)
                 (hash-table-delete! %org-layer-cache d)
                 (hash-table-delete! %org-conceal-cache d)
                 (hash-table-delete! %org-indent-inlay-cache d)
                 (hash-table-delete! %org-indent-proj-cache d)))))

;; ----- Per-view folding (headings, drawers, blocks) -----
;;
;; Fold state is keyed per view and stores stable heading identities
;; (level, title, occurrence) rather than raw byte offsets, so folds
;; survive edits and external reloads cleanly. Element overrides
;; ('folded / 'unfolded) are orthogonal to heading visibility, matching
;; Emacs Org: drawers default to folded (when org-cycle-hide-drawer-startup
;; is enabled) and stay folded across TAB / S-TAB heading cycling.

(define %org-view-folds (make-hash-table))

(define (org-startup-tokens ol)
  (append-map
   (lambda (kv)
     (if (string=? (car kv) "STARTUP")
         (map string-downcase (string-split (cdr kv)))
         '()))
   (org-outline-keywords ol)))

(define (normalize-startup-mode mode)
  (case mode
    ((fold) 'overview)
    ((nofold) 'showall)
    (else mode)))

;; Return (values startup-mode hide-drawers? hide-blocks?) for document D / outline OL.
(define (org-effective-startup d ol)
  (let* ((b (document-buffer d))
         (mode (normalize-startup-mode (if b (option b 'org-startup-folded) 'showall)))
         (hide-drawers (if b (option b 'org-cycle-hide-drawer-startup) #t))
         (hide-blocks (if b (option b 'org-cycle-hide-block-startup) #f))
         (explicit-drawers? #f)
         (explicit-blocks? #f))
    (for-each
     (lambda (tok)
       (cond
         ((or (string=? tok "overview") (string=? tok "fold")) (set! mode 'overview))
         ((string=? tok "content") (set! mode 'content))
         ((or (string=? tok "showall") (string=? tok "nofold")) (set! mode 'showall))
         ((string=? tok "showeverything") (set! mode 'showeverything))
         ((string=? tok "show2levels") (set! mode 'show2levels))
         ((string=? tok "show3levels") (set! mode 'show3levels))
         ((string=? tok "show4levels") (set! mode 'show4levels))
         ((string=? tok "show5levels") (set! mode 'show5levels))
         ((string=? tok "hidedrawers") (set! hide-drawers #t) (set! explicit-drawers? #t))
         ((string=? tok "nohidedrawers") (set! hide-drawers #f) (set! explicit-drawers? #t))
         ((string=? tok "hideblocks") (set! hide-blocks #t) (set! explicit-blocks? #t))
         ((string=? tok "nohideblocks") (set! hide-blocks #f) (set! explicit-blocks? #t))))
     (org-startup-tokens ol))
    (when (eq? mode 'showeverything)
      (unless explicit-drawers? (set! hide-drawers #f))
      (unless explicit-blocks? (set! hide-blocks #f)))
    (values mode hide-drawers hide-blocks)))

;; Compute stable identity keys for every heading in OL.
(define (heading-identity-keys text ol)
  (let* ((hs (org-outline-headings ol))
         (n (vector-length hs))
         (keys (make-vector n))
         (seen (make-hash-table)))
    (let loop ((i 0))
      (when (< i n)
        (let* ((h (vector-ref hs i))
               (base (cons (org-heading-level h) (org-heading-title text h)))
               (occ (hash-table-ref/default seen base 0)))
          (hash-table-set! seen base (+ occ 1))
          (vector-set! keys i (list (car base) (cdr base) occ))
          (loop (+ i 1)))))
    keys))

(define (clear-hash-table! tbl)
  (for-each (lambda (k) (hash-table-delete! tbl k)) (hash-table-keys tbl)))

(define (apply-level-visibility! h-tbl ol keys max-level)
  (clear-hash-table! h-tbl)
  (let* ((hs (org-outline-headings ol))
         (len (vector-length hs)))
    (let loop ((i 0))
      (when (< i len)
        (let* ((h (vector-ref hs i))
               (lvl (org-heading-level h))
               (pidx (org-heading-parent h))
               (plvl (if pidx (org-heading-level (vector-ref hs pidx)) 0)))
          (cond
            ((and (> lvl max-level) (< plvl max-level))
             (hash-table-set! h-tbl (vector-ref keys i) 'hidden))
            ((and (= lvl max-level) (< plvl max-level))
             (hash-table-set! h-tbl (vector-ref keys i) 'folded))
            ((< lvl max-level)
             (hash-table-set! h-tbl (vector-ref keys i) 'body-only))))
        (loop (+ i 1))))))

(define (apply-startup-visibility-to! st d)
  (let* ((pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (hs (org-outline-headings ol))
         (len (vector-length hs))
         (keys (heading-identity-keys text ol))
         (h-tbl (vector-ref st 0))
         (e-tbl (vector-ref st 1)))
    (clear-hash-table! h-tbl)
    (clear-hash-table! e-tbl)
    (let-values (((mode _hd _hb) (org-effective-startup d ol)))
      (case mode
        ((overview)
         (let loop ((i 0))
           (when (< i len)
             (when (not (org-heading-parent (vector-ref hs i)))
               (hash-table-set! h-tbl (vector-ref keys i) 'folded))
             (loop (+ i 1))))
         (vector-set! st 2 'overview))
        ((content)
         (let loop ((i 0))
           (when (< i len)
             (hash-table-set! h-tbl (vector-ref keys i) 'body-only)
             (loop (+ i 1))))
         (vector-set! st 2 'contents))
        ((show2levels) (apply-level-visibility! h-tbl ol keys 2) (vector-set! st 2 'contents))
        ((show3levels) (apply-level-visibility! h-tbl ol keys 3) (vector-set! st 2 'contents))
        ((show4levels) (apply-level-visibility! h-tbl ol keys 4) (vector-set! st 2 'contents))
        ((show5levels) (apply-level-visibility! h-tbl ol keys 5) (vector-set! st 2 'contents))
        (else
         (vector-set! st 2 'show-all))))
    (vector-set! st 3 #f)))

(define (view-fold-state v)
  (let* ((id (view-id v))
         (st (hash-table-ref/default %org-view-folds id #f)))
    (if st
        st
        (let ((fresh (vector (make-hash-table) (make-hash-table) 'show-all #f)))
          ;; #(heading-states element-overrides global-state cached-folds)
          (hash-table-set! %org-view-folds id fresh)
          (apply-startup-visibility-to! fresh (view-document v))
          fresh))))

(define (heading-state-table v) (vector-ref (view-fold-state v) 0))
(define (element-fold-table v) (vector-ref (view-fold-state v) 1))
(define (view-global-visibility v) (vector-ref (view-fold-state v) 2))
(define (set-view-global-visibility! v st) (vector-set! (view-fold-state v) 2 st))
(define (invalidate-view-folds! v) (vector-set! (view-fold-state v) 3 #f))

;; Return list of (element-key . element) for foldable elements in ELEMS.
;; Drawers are keyed by (section-key 'drawer DNAME occ) so inserting :PROPERTIES:
;; above :LOGBOOK: preserves each drawer's fold override independently.
(define (section-fold-elements elems section-key)
  (let ((drawer-counts (make-hash-table)))
    (let loop ((es elems) (b-ord 0) (acc '()))
      (if (null? es)
          (reverse acc)
          (let* ((el (car es))
                 (kind (org-element-kind el)))
            (cond
              ((eq? kind 'drawer)
               (let* ((dname (car (org-element-data el)))
                      (occ (hash-table-ref/default drawer-counts dname 0)))
                 (hash-table-set! drawer-counts dname (+ occ 1))
                 (loop (cdr es) b-ord (cons (cons (list section-key 'drawer dname occ) el) acc))))
              ((memq kind '(src-block block))
               (loop (cdr es) (+ b-ord 1) (cons (cons (list section-key kind b-ord) el) acc)))
              (else
               (loop (cdr es) b-ord acc))))))))

(define (element-folded? e-tbl ek kind hide-drawers? hide-blocks?)
  (let ((ov (hash-table-ref/default e-tbl ek #f)))
    (cond
      ((eq? ov 'folded) #t)
      ((eq? ov 'unfolded) #f)
      ((eq? kind 'drawer) hide-drawers?)
      (else hide-blocks?))))

(define (element-fold-range el)
  (let* ((kind (org-element-kind el))
         (hdr-end (if (eq? kind 'drawer)
                      (cadr (org-element-data el))
                      (list-ref (org-element-data el) 2)))
         (fold-from (min (+ hdr-end 1) (org-element-end el))))
    (and (< fold-from (org-element-end el))
         (list fold-from (org-element-end el)))))

;; Matches Emacs Org: drawers toggle only on their opening `:NAME:` line;
;; blocks toggle on their opening `#+begin_...` or closing `#+end_...` line.
;; TAB inside a drawer or block body indents instead of folding.
(define (point-on-element-toggle-line? el text p)
  (let ((kind (org-element-kind el))
        (s (org-element-start el))
        (e (org-element-end el)))
    (if (eq? kind 'drawer)
        (let ((hdr-end (cadr (org-element-data el))))
          (and (>= p s) (<= p hdr-end)))
        (let* ((data (org-element-data el))
               (hdr-end (list-ref data 2))
               (body-end (list-ref data 4))
               (end-line-max (if (and (> e 0) (string=? (org-slice-bytes text (- e 1) e) "\n"))
                                 (- e 1)
                                 e)))
          (or (and (>= p s) (<= p hdr-end))
              (and (>= p body-end) (<= p end-line-max)))))))

(define (collect-section-element-folds d text start end section-key e-tbl hide-drawers? hide-blocks? acc)
  (if (and (< start end) (or hide-drawers? hide-blocks? (> (hash-table-size e-tbl) 0)))
      (let loop ((items (section-fold-elements (org-cached-section d text start end) section-key))
                 (a acc))
        (if (null? items)
            a
            (let* ((ek (caar items))
                   (el (cdar items))
                   (kind (org-element-kind el)))
              (if (element-folded? e-tbl ek kind hide-drawers? hide-blocks?)
                  (let ((rng (element-fold-range el)))
                    (loop (cdr items) (if rng (cons rng a) a)))
                  (loop (cdr items) a)))))
      acc))

;; Merge sorted (from to) fold ranges.
(define (merge-fold-ranges ranges)
  (let ((sorted (sort (filter (lambda (r) (< (car r) (cadr r))) ranges)
                      (lambda (a b) (or (< (car a) (car b))
                                        (and (= (car a) (car b)) (< (cadr a) (cadr b))))))))
    (let loop ((rs sorted) (acc '()))
      (if (null? rs)
          (reverse acc)
          (let ((cur (car rs)))
            (if (and (pair? acc) (<= (car cur) (cadr (car acc))))
                (loop (cdr rs) (cons (list (caar acc) (max (cadr (car acc)) (cadr cur))) (cdr acc)))
                (loop (cdr rs) (cons cur acc))))))))

(define (org-view-folds v)
  (let* ((d (view-document v))
         (st (view-fold-state v))
         (b (document-buffer d))
         (rev (document-revision d))
         (ckey (list rev
                     (if b (option b 'org-startup-folded) 'showall)
                     (if b (option b 'org-cycle-hide-drawer-startup) #t)
                     (if b (option b 'org-cycle-hide-block-startup) #f)))
         (cached (vector-ref st 3)))
    (if (and cached (equal? (car cached) ckey))
        (cdr cached)
        (let* ((h-tbl (vector-ref st 0))
               (e-tbl (vector-ref st 1))
               (pair (org-doc-outline d))
               (text (car pair))
               (ol (cdr pair)))
          (let-values (((_mode hide-drawers? hide-blocks?) (org-effective-startup d ol)))
            (let ((res
                   (if (and (= (hash-table-size h-tbl) 0)
                            (= (hash-table-size e-tbl) 0)
                            (not hide-drawers?)
                            (not hide-blocks?))
                       '()
                       (let* ((hs (org-outline-headings ol))
                              (n (vector-length hs))
                              (keys (heading-identity-keys text ol))
                              (first-h-start (if (> n 0)
                                                 (org-heading-start (vector-ref hs 0))
                                                 (org-utf8-length text)))
                              (acc (collect-section-element-folds
                                    d text 0 first-h-start 'zeroth e-tbl hide-drawers? hide-blocks? '())))
                         (let loop ((i 0) (acc acc))
                           (if (>= i n)
                               (merge-fold-ranges acc)
                               (let* ((h (vector-ref hs i))
                                      (k (vector-ref keys i))
                                      (mode (hash-table-ref/default h-tbl k #f))
                                      (bstart (org-heading-body-start h))
                                      (sec-end (org-heading-section-end ol h))
                                      (sub-end (org-heading-subtree-end h))
                                      (acc (cond
                                             ((eq? mode 'hidden)
                                              (let ((hstart (org-heading-start h)))
                                                (if (< hstart sub-end) (cons (list hstart sub-end) acc) acc)))
                                             ((eq? mode 'folded)
                                              (if (< bstart sub-end) (cons (list bstart sub-end) acc) acc))
                                             ((eq? mode 'body-only)
                                              (if (< bstart sec-end) (cons (list bstart sec-end) acc) acc))
                                             ;; 'children leaves the heading's own body visible (matching Emacs Org);
                                             ;; direct children carry their own 'folded state.
                                             (else acc)))
                                      (acc (if (or (eq? mode 'hidden) (eq? mode 'folded) (eq? mode 'body-only))
                                               acc
                                               (collect-section-element-folds
                                                d text bstart sec-end k e-tbl hide-drawers? hide-blocks? acc))))
                                 (loop (+ i 1) acc))))))))
              (vector-set! st 3 (cons ckey res))
              res))))))

(define (pos-hidden-in? folds pos)
  (any (lambda (f) (and (<= (car f) pos) (< pos (cadr f)))) folds))

(define (normalize-point-visible! s)
  (let* ((v (session-view s))
         (folds (org-view-folds v))
         (p (point s))
         (f (find (lambda (r) (and (<= (car r) p) (< p (cadr r)))) folds)))
    (when f
      (let ((hdr (if (> (car f) 0) (line-start (doc s) (- (car f) 1)) 0)))
        (move! s (lambda (_) hdr))))))

;; ----- Highlighting layer -----

(define (heading-level-face level)
  (case level
    ((1) 'org.heading.1)
    ((2) 'org.heading.2)
    ((3) 'org.heading.3)
    ((4) 'org.heading.4)
    ((5) 'org.heading.5)
    (else 'org.heading.6)))

(define-option org-todo-keyword-faces
  '(("[-]" org.todo.active) ("STRT" org.todo.active) ("[?]" org.todo.onhold) ("WAIT" org.todo.onhold)
    ("HOLD" org.todo.onhold) ("PROJ" org.todo.project) ("NO" org.todo.cancel) ("KILL" org.todo.cancel)
    ("REVIEW" org.todo.review))
  "The faces of particular TODO keywords, each (keyword face).
Other keywords are drawn `org.todo`, or `org.done` when done. The
default is Doom Emacs's, as its `org-todo-keyword-faces`."
  #:type '(list-of (list-of (or string symbol) #:min 2 #:max 2)))

(define (todo-keyword-face ol kw)
  (cond
    ((assoc kw (option #f 'org-todo-keyword-faces)) => cadr)
    ((member kw (org-outline-done-keywords ol)) 'org.done)
    (else 'org.todo)))

(define (inline-highlights inlines)
  (append-map
   (lambda (in)
     (let ((k (org-inline-kind in))
           (s (org-inline-start in))
           (e (org-inline-end in))
           (d (org-inline-data in)))
       (case k
         ((link)
          (let ((desc-s (list-ref d 1))
                (desc-e (list-ref d 2)))
            (if desc-s
                ;; [[target][desc]] -> dim target/brackets, highlight desc as link
                (list (list s desc-s 'org.markup)
                      (list desc-s desc-e 'org.link)
                      (list desc-e e 'org.markup))
                (list (list s e 'org.link)))))
         ((timestamp-active) (list (list s e 'org.timestamp.active)))
         ((timestamp-inactive) (list (list s e 'org.timestamp.inactive)))
         ((cookie) (list (list s e 'org.cookie)))
         ((footnote) (list (list s e 'org.link)))
         ((bold italic underline strike code verbatim)
          (let ((face (case k
                        ((bold) 'org.bold)
                        ((italic) 'org.italic)
                        ((underline) 'org.underline)
                        ((strike) 'org.strike)
                        ((code) 'org.code)
                        ((verbatim) 'org.verbatim))))
            (list (list s (+ s 1) 'org.markup)
                  (list (+ s 1) (- e 1) face)
                  (list (- e 1) e 'org.markup))))
         (else '()))))
   inlines))

(define (element-highlights text el from to)
  (let ((k (org-element-kind el))
        (s (org-element-start el))
        (e (org-element-end el))
        (d (org-element-data el)))
    (if (or (<= e from) (>= s to))
        '()
        (case k
          ((planning)
           (append-map
            (lambda (entry)
              (let ((ks (list-ref entry 1))
                    (ke (list-ref entry 2))
                    (ts-s (list-ref entry 3))
                    (ts-e (list-ref entry 4))
                    (ts (list-ref entry 5)))
                (list (list ks ke 'org.planning)
                      (list ts-s ts-e (if (org-timestamp-active? ts) 'org.timestamp.active 'org.timestamp.inactive)))))
            (car d)))
          ((drawer)
           (let* ((dname (car d))
                  (hdr-end (cadr d))
                  (ftr-start (caddr d))
                  (entries (cadddr d))
                  (base (list (list s hdr-end 'org.drawer)
                              (list ftr-start e 'org.drawer))))
             (if (string=? dname "PROPERTIES")
                 (append base
                         (append-map (lambda (p)
                                       (list (list (- (list-ref p 1) 1) (+ (list-ref p 2) 1) 'org.property.key)
                                             (list (list-ref p 3) (list-ref p 4) 'org.property.value)))
                                     entries))
                 (append base (inline-highlights (org-parse-inline text (max (+ hdr-end 1) from) (min ftr-start to)))))))
          ((src-block block)
           (let ((body-start (list-ref d 3))
                 (body-end (list-ref d 4)))
             (list (list s body-start 'org.block.delimiter)
                   (list body-start body-end 'org.block.body)
                   (list body-end e 'org.block.delimiter))))
          ((table)
           (list (list (max s from) (min e to) 'org.table)))
          ((list-item)
           (let* ((b-start (list-ref d 1))
                  (b-end (list-ref d 2))
                  (cb-start (list-ref d 4))
                  (cb-end (list-ref d 5))
                  (cb-state (list-ref d 6))
                  (c-start (list-ref d 7))
                  (base (list (list b-start b-end 'org.list.bullet)))
                  (cb-hl (if cb-start
                             (list (list cb-start cb-end (if (eq? cb-state 'on) 'org.checkbox.done 'org.checkbox)))
                             '()))
                  (inlines (inline-highlights (org-parse-inline text (max c-start from) (min e to)))))
             (append base cb-hl inlines)))
          ((keyword) (list (list s e 'org.keyword)))
          ((comment) (list (list s e 'org.comment)))
          ((rule) (list (list s e 'org.rule)))
          ((paragraph) (inline-highlights (org-parse-inline text (max s from) (min e to))))
          (else '())))))

(define (org-highlight-layer d from to)
  (let* ((rev (document-revision d))
         (b (document-buffer d))
         (seqs (doc-todo-sequences d))
         (hide-stars? (if b (option b 'org-hide-leading-stars) #t))
         (ckey (list rev from to hide-stars? seqs))
         (cached (hash-table-ref/default %org-layer-cache d #f)))
    (if (and cached (equal? (car cached) ckey))
        (cdr cached)
        (let* ((pair (org-doc-outline d))
               (text (car pair))
               (ol (cdr pair))
               (hs (org-outline-headings ol))
               (n (vector-length hs))
               (first-h-start (if (> n 0) (org-heading-start (vector-ref hs 0)) (org-utf8-length text)))
               (acc '())
               (push! (lambda (x) (set! acc (cons x acc))))
               (push-all! (lambda (xs) (for-each (lambda (x) (set! acc (cons x acc))) xs))))
          ;; Preamble elements if visible
          (when (< from first-h-start)
            (for-each (lambda (el) (push-all! (element-highlights text el from to)))
                      (org-cached-section d text 0 first-h-start)))
          ;; Headings intersecting [from, to)
          (let* ((start-h (org-heading-at ol from))
                 (start-idx (if start-h (org-heading-index start-h) 0)))
            (let loop ((i start-idx))
              (when (< i n)
                (let* ((h (vector-ref hs i))
                       (hstart (org-heading-start h))
                       (hlen-end (org-heading-line-end h))
                       (bstart (org-heading-body-start h))
                       (sec-end (org-heading-section-end ol h)))
                  (when (< hstart to)
                    ;; Headline highlights
                    (when (< from hlen-end)
                      (let* ((lvl (org-heading-level h))
                             (sr (org-heading-stars-range h))
                             (kr (org-heading-keyword-range h))
                             (pr (org-heading-priority-range h))
                             (tr (org-heading-title-range h))
                             (tgr (org-heading-tags-range h)))
                        (push! (list hstart hlen-end (heading-level-face lvl)))
                        (when (and hide-stars? (> lvl 1))
                          (push! (list (car sr) (- (cdr sr) 1) 'org.stars.leading)))
                        (when kr
                          (push! (list (car kr) (cdr kr) (todo-keyword-face ol (org-heading-keyword h)))))
                        (when pr
                          (push! (list (car pr) (cdr pr) 'org.priority)))
                        (when tgr
                          (push! (list (car tgr) (cdr tgr) 'org.tag)))
                        ;; Inline objects in heading title (links, cookies, timestamps)
                        (when (< (car tr) (cdr tr))
                          (push-all! (inline-highlights (org-parse-inline text (car tr) (cdr tr)))))))
                    ;; Section body elements if visible
                    (when (and (< bstart sec-end) (< from sec-end) (> to bstart))
                      (for-each (lambda (el) (push-all! (element-highlights text el from to)))
                                (org-cached-section d text bstart sec-end)))
                    (loop (+ i 1)))))))
          (let ((res (reverse acc)))
            (hash-table-set! %org-layer-cache d (cons ckey res))
            res)))))

;; ----- org-indent-mode: visual indentation via inlays + hangs -----

(define (org-indent-level-spaces b level)
  (let ((per (if b (option b 'org-indent-indentation-per-level) 2)))
    (max 0 (* (- level 1) per))))

(define (src-block-rail-at elems ls)
  ;; Return "┌ ", "│ ", "└ ", or #f if LS is a line of a src-block in ELEMS.
  (let loop ((es elems))
    (if (null? es)
        #f
        (let ((el (car es)))
          (if (and (eq? (org-element-kind el) 'src-block)
                   (>= ls (org-element-start el))
                   (< ls (org-element-end el)))
              (let* ((data (org-element-data el))
                     (hdr-end (list-ref data 2))
                     (body-end (list-ref data 4)))
                (cond
                  ((<= ls hdr-end) "┌ ")
                  ((>= ls body-end) "└ ")
                  (else "│ ")))
              (loop (cdr es)))))))

(define (org-indent-inlays d from to)
  (let* ((rev (document-revision d))
         (b (document-buffer d))
         (per (if b (option b 'org-indent-indentation-per-level) 2))
         (ckey (list rev from to per))
         (cached (hash-table-ref/default %org-indent-inlay-cache d #f)))
    (if (and cached (equal? (car cached) ckey))
        (cdr cached)
        (let* ((pair (org-doc-outline d))
               (text (car pair))
               (ol (cdr pair))
               (hs (org-outline-headings ol))
               (n (vector-length hs))
               (start-h (org-heading-at ol from))
               (start-idx (if start-h (org-heading-index start-h) 0))
               (res
                (let loop ((i start-idx) (acc '()))
                  (if (>= i n)
                      (reverse acc)
                      (let* ((h (vector-ref hs i))
                             (hstart (org-heading-start h))
                             (bstart (org-heading-body-start h))
                             (sec-end (org-heading-section-end ol h))
                             (lvl (org-heading-level h)))
                        (if (>= hstart to)
                            (reverse acc)
                            (let* ((h-pad (org-indent-level-spaces b lvl))
                                   (body-pad (+ h-pad lvl 1))
                                   (acc (if (and (> h-pad 0) (>= hstart from) (< hstart to))
                                            (cons (list hstart (make-string h-pad #\space) 'org.indent) acc)
                                            acc))
                                   ;; Walk visible body lines; add org-modern-indent style rails on src blocks.
                                   (acc
                                    (if (and (> body-pad 0) (< bstart sec-end) (< from sec-end) (> to bstart))
                                        (let* ((pad-str (make-string body-pad #\space))
                                               (elems (org-cached-section d text bstart sec-end))
                                               (vis-end (min sec-end to))
                                               (first-p (max bstart from))
                                               (ls0 (line-start d first-p))
                                               (start-ls (if (< ls0 first-p)
                                                             (let ((le (line-end d ls0)))
                                                               (if (< le vis-end) (+ le 1) vis-end))
                                                             ls0)))
                                          (let lloop ((ls start-ls) (a acc))
                                            (if (>= ls vis-end)
                                                a
                                                (let* ((le (line-end d ls))
                                                       (rail (src-block-rail-at elems ls))
                                                       (a1 (cons (list ls pad-str 'org.indent) a))
                                                       (a2 (if rail (cons (list ls rail 'org.block.delimiter) a1) a1)))
                                                  (lloop (if (< le vis-end) (+ le 1) vis-end) a2)))))
                                        acc)))
                              (loop (+ i 1) acc))))))))
          (hash-table-set! %org-indent-inlay-cache d (cons ckey res))
          res))))

(define (org-indent-projections d from to)
  ;; Hanging indent for wrapped lines under heading titles and list items.
  (let* ((rev (document-revision d))
         (ckey (list rev from to))
         (cached (hash-table-ref/default %org-indent-proj-cache d #f)))
    (if (and cached (equal? (car cached) ckey))
        (cdr cached)
        (let* ((pair (org-doc-outline d))
               (text (car pair))
               (ol (cdr pair))
               (hs (org-outline-headings ol))
               (n (vector-length hs))
               (start-h (org-heading-at ol from))
               (start-idx (if start-h (org-heading-index start-h) 0))
               (res
                (let loop ((i start-idx) (acc '()))
                  (if (>= i n)
                      (reverse acc)
                      (let* ((h (vector-ref hs i))
                             (hstart (org-heading-start h))
                             (bstart (org-heading-body-start h))
                             (sec-end (org-heading-section-end ol h)))
                        (if (>= hstart to)
                            (reverse acc)
                            (let* ((tr (org-heading-title-range h))
                                   (acc1 (if (and (>= hstart from) (< (car tr) (cdr tr)))
                                             (cons (list 'hang hstart (car tr)) acc)
                                             acc))
                                   ;; Also emit hangs for list items so wrapped bullets align under text.
                                   (acc2
                                    (if (and (< bstart sec-end) (< from sec-end) (> to bstart))
                                        (let ((elems (org-cached-section d text bstart sec-end)))
                                          (let eloop ((es elems) (a acc1))
                                            (if (null? es)
                                                a
                                                (let ((el (car es)))
                                                  (if (and (eq? (org-element-kind el) 'list-item)
                                                           (>= (org-element-start el) from)
                                                           (< (org-element-start el) to))
                                                      (let* ((ld (org-element-data el))
                                                             (hang-at (min (list-ref ld 7) (org-element-end el))))
                                                        (eloop (cdr es)
                                                               (if (> hang-at (org-element-start el))
                                                                   (cons (list 'hang (org-element-start el) hang-at) a)
                                                                   a)))
                                                      (eloop (cdr es) a))))))
                                        acc1)))
                              (loop (+ i 1) acc2))))))))
          (hash-table-set! %org-indent-proj-cache d (cons ckey res))
          res))))



(define (inline-conceals-in text from to hide-links? hide-emph? acc)
  (let loop ((ins (org-parse-inline text from to)) (a acc))
    (if (null? ins)
        a
        (let* ((in (car ins))
               (k (org-inline-kind in))
               (s (org-inline-start in))
               (e (org-inline-end in))
               (d (org-inline-data in)))
          (cond
            ((and hide-links? (eq? k 'link))
             (let ((ds (list-ref d 1))
                   (de (list-ref d 2))
                   (ts (list-ref d 3))
                   (te (list-ref d 4)))
               (cond
                 ((and ds de (> ds s) (< de e))
                  (loop (cdr ins) (cons (list 'conceal de e) (cons (list 'conceal s ds) a))))
                 ((and ts te (= (- ts s) 2) (= (- e te) 2))
                  (loop (cdr ins) (cons (list 'conceal te e) (cons (list 'conceal s ts) a))))
                 (else (loop (cdr ins) a)))))
            ((and hide-emph? (memq k '(bold italic underline strike code verbatim)) (>= (- e s) 3))
             (loop (cdr ins) (cons (list 'conceal (- e 1) e) (cons (list 'conceal s (+ s 1)) a))))
            (else (loop (cdr ins) a)))))))

(define (org-conceal-projections d from to)
  ;; Inline concealment for Org links and emphasis markers in [from, to).
  (let* ((buf (document-buffer d))
         (hide-links? (option buf 'org-hide-link-brackets))
         (hide-emph? (option buf 'org-hide-emphasis-markers)))
    (if (and (not hide-links?) (not hide-emph?))
        '()
        (let* ((rev (document-revision d))
               (ckey (list rev from to hide-links? hide-emph?))
               (cached (hash-table-ref/default %org-conceal-cache d #f)))
          (if (and cached (equal? (car cached) ckey))
              (cdr cached)
              (let* ((pair (org-doc-outline d))
                     (text (car pair))
                     (ol (cdr pair))
                     (hs (org-outline-headings ol))
                     (n (vector-length hs))
                     (acc '()))
                ;; Preamble before first heading
                (let ((pre-end (if (> n 0) (org-heading-start (vector-ref hs 0)) (org-utf8-length text))))
                  (when (and (< from pre-end) (> to 0))
                    (for-each
                     (lambda (el)
                       (when (and (memq (org-element-kind el) '(paragraph list-item))
                                  (< (org-element-start el) to)
                                  (> (org-element-end el) from))
                         (set! acc (inline-conceals-in text (org-element-start el) (org-element-end el) hide-links? hide-emph? acc))))
                     (org-cached-section d text 0 pre-end))))
                ;; Headings and sections overlapping [from, to)
                (let* ((start-h (org-heading-at ol from))
                       (start-idx (if start-h (org-heading-index start-h) 0)))
                  (let loop ((i start-idx))
                    (when (< i n)
                      (let* ((h (vector-ref hs i))
                             (hstart (org-heading-start h)))
                        (when (< hstart to)
                          (let ((tr (org-heading-title-range h))
                                (bstart (org-heading-body-start h))
                                (sec-end (org-heading-section-end ol h)))
                            (when (and (< (car tr) (cdr tr)) (>= (cdr tr) from) (<= (car tr) to))
                              (set! acc (inline-conceals-in text (car tr) (cdr tr) hide-links? hide-emph? acc)))
                            (when (and (< bstart sec-end) (< from sec-end) (> to bstart))
                              (for-each
                               (lambda (el)
                                 (when (and (memq (org-element-kind el) '(paragraph list-item))
                                            (< (org-element-start el) to)
                                            (> (org-element-end el) from))
                                   (set! acc (inline-conceals-in text (org-element-start el) (org-element-end el) hide-links? hide-emph? acc))))
                               (org-cached-section d text bstart sec-end))))
                          (loop (+ i 1)))))))
                (let ((res (reverse acc)))
                  (hash-table-set! %org-conceal-cache d (cons ckey res))
                  res)))))))

(define-minor-mode org-indent-mode
  "Visually indent Org headings and body text according to outline level."
  #:inlays org-indent-inlays
  #:projections org-indent-projections)

;; ----- Target resolution (links and headings) -----

(define (org-link-at-point d pos)
  (let* ((ls (line-start d pos))
         (le (line-end d pos))
         (text (document-string d))
         (inlines (org-parse-inline text ls le)))
    (find (lambda (in) (and (eq? (org-inline-kind in) 'link)
                            (<= (org-inline-start in) pos)
                            (< pos (org-inline-end in))))
          inlines)))

(define (org-target-at b pos)
  (let* ((d (buffer-document b))
         (link (org-link-at-point d pos)))
    (and link
         (let ((raw (car (org-inline-data link))))
           (cond
             ((string-prefix? "file:" raw)
              (target 'file (substring raw 5)))
             ((or (string-prefix? "https://" raw) (string-prefix? "http://" raw))
              (target 'url raw))
             (else (target 'org-link raw)))))))

;; ----- Editing command helpers -----

(define (org-current-heading s)
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (h (org-heading-at (cdr pair) (point s))))
    (unless h (error "Not on an Org heading"))
    (values (car pair) (cdr pair) h)))

(define (org-apply-session-edits! s edits)
  (when (pair? edits)
    (edit! s edits 'new)))

;; Prompt in the minibuffer and apply edits against the originating view & revision.
(define (org-prompt-edit! s prompt initial candidates make-edits)
  (let* ((v (session-view s))
         (d (view-document v))
         (base-rev (document-revision d)))
    (completing-read s prompt candidates
                     #:initial initial
                     #:require-match #f
                     #:accept
                     (lambda (s cand)
                       (let* ((input (if (string? cand) cand (candidate-text cand)))
                              (edits (make-edits input)))
                         (when (pair? edits)
                           (check-editable! v)
                           (view-edit-at! v base-rev edits "new")))))))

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

;; ----- Knowledge graph (org-mem / org-node), auto todo-filetag & capture -----

(define (org-visit-node! s nd)
  (let* ((path (org-mem-node-path nd))
         (pos (org-mem-node-pos nd))
         (d (file-document (absolute-path path))))
    (show-document! s d)
    (move! s (lambda (_) (min pos (document-length (doc s)))))))

(define (unique-node-path dir title)
  ;; Allocate a non-existent filename so a same-second collision never drops the new ID.
  (let ((base (org-node-filename dir title)))
    (if (not (path-exists? base))
        base
        (let ((stem (if (string-suffix? ".org" base)
                        (substring base 0 (- (string-length base) 4))
                        base)))
          (let loop ((n 2))
            (let ((cand (string-append stem "-" (number->string n) ".org")))
              (if (not (path-exists? cand)) cand (loop (+ n 1)))))))))

(define (org-create-node! title)
  (let* ((dir (org-resolved-directory))
         (_ (make-directory dir))
         (path (unique-node-path dir title))
         (nid (org-new-id))
         (content (org-new-node-content title #:id nid))
         (d (file-document (absolute-path path)))
         (v (make-view d "user")))
    (view-edit-at! v (document-revision d) (list (list 0 0 content)) "new")
    (save-document! d)
    (let ((pair (org-doc-outline d)))
      (when %org-mem
        (org-mem-update-file! %org-mem (absolute-path path) (car pair) (cdr pair) #:live #f)))
    (values d nid path)))

(define (node-choice-candidates idx)
  ;; Build disambiguated (display-label . org-mem-node) alist including aliases.
  (let* ((raw '())
         (counts (make-hash-table))
         (add! (lambda (lbl nd)
                 (hash-table-set! counts lbl (+ 1 (hash-table-ref/default counts lbl 0)))
                 (set! raw (cons (cons lbl nd) raw)))))
    (for-each
     (lambda (nd)
       (let* ((title (org-mem-node-title nd))
              (opath (org-mem-node-outline-path nd))
              (suffix (if (pair? opath)
                          (string-append "  (" (string-join opath " / ") ")")
                          ""))
              (lbl (string-append title suffix)))
         (add! lbl nd)
         (for-each (lambda (al) (add! (string-append al "  → " title) nd))
                   (org-mem-node-aliases nd))))
     (org-mem-all-nodes idx))
    (let* ((pass1
            (map (lambda (p)
                   (let ((lbl (car p))
                         (nd (cdr p)))
                     (if (> (hash-table-ref/default counts lbl 0) 1)
                         (cons (string-append lbl "  [" (abbreviate-path (org-mem-node-path nd)) "]") nd)
                         p)))
                 (reverse raw)))
           (counts2 (make-hash-table)))
      (for-each (lambda (p)
                  (hash-table-set! counts2 (car p) (+ 1 (hash-table-ref/default counts2 (car p) 0))))
                pass1)
      (map (lambda (p)
             (let ((lbl (car p))
                   (nd (cdr p)))
               (if (> (hash-table-ref/default counts2 lbl 0) 1)
                   (cons (string-append lbl " @" (number->string (org-mem-node-pos nd))) nd)
                   p)))
           pass1))))

(define-command (org-mem-refresh s n)
  "Resync the in-memory `org-mem` index across watched directories."
  (set! %org-mem #f)
  (let* ((idx (org-mem-current-index))
         (st (org-mem-stats idx)))
    (message! s (string-append "org-mem indexed " (number->string (car st))
                               " files, " (number->string (cdr st)) " nodes"))))

(define-command (org-update-todo-tag s n)
  "Sync `todo` in `#+filetags:` with open TODOs in this buffer."
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (edits (org-edit-update-todo-filetag (car pair) (cdr pair))))
    (if (null? edits)
        (message! s "Filetags already up to date")
        (begin
          (org-apply-session-edits! s edits)
          (message! s "Updated #+filetags: todo")))))

(add-hook! 'before-save 'org-auto-todo-filetag
           (lambda (s d)
             (let ((b (document-buffer d))
                   (p (document-path d)))
               (when (and b p
                          (eq? (buffer-mode b) 'org-mode)
                          (option b 'org-auto-todo-filetag)
                          (path-in-dir? p (org-resolved-directory)))
                 (let* ((pair (org-doc-outline d))
                        (edits (org-edit-update-todo-filetag (car pair) (cdr pair))))
                   (when (pair? edits)
                     (let ((v (make-view d "user")))
                       (view-edit-at! v (document-revision d) edits "new"))))))))

(add-hook! 'document-saved 'org-mem-on-save
           (lambda (s d)
             (let ((b (document-buffer d))
                   (p (document-path d)))
               (when (and b p %org-mem (eq? (buffer-mode b) 'org-mode))
                 (let ((pair (org-doc-outline d)))
                   (org-mem-update-file! %org-mem (absolute-path p) (car pair) (cdr pair) #:live #f))))))

(define (cand->string cand)
  (if (string? cand) cand (candidate-text cand)))

(define-command (org-node-find s n)
  "Find an Org ID-node by title or alias, or create a new timestamped node."
  (let* ((idx (org-mem-current-index))
         (cands (node-choice-candidates idx))
         (labels (map car cands)))
    (completing-read s "Node: " labels
                     #:require-match #f
                     #:accept
                     (lambda (s cand)
                       (let* ((choice (cand->string cand))
                              (trimmed (string-trim choice)))
                         (unless (string=? trimmed "")
                           (let ((hit (assoc choice cands)))
                             (if hit
                                 (org-visit-node! s (cdr hit))
                                 (let-values (((d _nid _path) (org-create-node! trimmed)))
                                   (show-document! s d)
                                   (move! s (lambda (_) (document-length (doc s))))
                                   (message! s (string-append "Created node: " trimmed)))))))))))

(define-command (org-node-insert-link s n)
  "Insert an `[[id:...][...]]` link to an Org node at point."
  (let* ((orig-v (session-view s))
         (orig-d (view-document orig-v))
         (orig-rev (document-revision orig-d))
         (orig-pos (view-pos orig-v))
         (idx (org-mem-current-index))
         (cands (node-choice-candidates idx))
         (labels (map car cands)))
    (completing-read s "Link to node: " labels
                     #:require-match #f
                     #:accept
                     (lambda (s cand)
                       (let* ((choice (cand->string cand))
                              (trimmed (string-trim choice)))
                         (unless (string=? trimmed "")
                           (check-editable! orig-v)
                           (if (not (= (document-revision orig-d) orig-rev))
                               (message! s "Buffer changed; link insertion cancelled")
                               (let* ((hit (assoc choice cands))
                                      (created-path #f)
                                      (id+title
                                       (if hit
                                           (cons (org-mem-node-id (cdr hit))
                                                 (org-mem-node-title (cdr hit)))
                                           (let-values (((_d nid npath) (org-create-node! trimmed)))
                                             (set! created-path npath)
                                             (cons nid trimmed))))
                                      (link-text (string-append "[[id:" (car id+title) "][" (cdr id+title) "]]")))
                                 (guard (e (#t
                                            (when created-path
                                              (guard (_ (#t #f)) (delete-file created-path)))
                                            (raise e)))
                                   (view-edit-at! orig-v orig-rev (list (list orig-pos orig-pos link-text)) "new"))))))))))

(define-command (org-node-visit-random s n)
  "Jump to a random Org ID-node in the `org-mem` index."
  (let* ((idx (org-mem-current-index))
         (all (org-mem-all-nodes idx))
         (len (length all)))
    (if (= len 0)
        (message! s "No Org nodes indexed")
        (let ((nd (list-ref all (modulo (current-milliseconds) len))))
          (org-visit-node! s nd)
          (message! s (string-append "Random node: " (org-mem-node-title nd)))))))

(define (current-node-id-at s)
  (let* ((d (doc s))
         (pair (org-doc-outline d))
         (text (car pair))
         (ol (cdr pair))
         (h (org-heading-at ol (point s)))
         (hid (and h (org-heading-property text ol h "ID"))))
    (or hid (org-file-prop ol "ID"))))

(define (backlink-at s)
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (table (and (hash-table? st) (hash-table-ref/default st 'table #f)))
         (r (and table (row-at (buffer-document b) table (point s))))
         (t (and r (row-target r))))
    (and t (eq? (target-kind t) 'org-backlink) (target-value t))))

(define-command (org-backlinks-goto s n)
  "Jump to the source location of the Org backlink at point."
  (let ((lk (backlink-at s)))
    (if (not lk)
        (message! s "No backlink on this line")
        (let ((d (file-document (absolute-path (org-mem-link-source-path lk)))))
          (show-document! s d)
          (move! s (lambda (_) (min (org-mem-link-pos lk) (document-length (doc s)))))))))

(define-mode org-backlinks-mode
  "Interactive lens of backlinks targeting an Org ID-node.
\\[org-backlinks-goto] jumps to the citing node."
  #:parent 'special-mode
  #:keys '(("RET" org-backlinks-goto))
  #:normal '(("RET" org-backlinks-goto)))

(define-command (org-node-backlinks s n)
  "Show all Org backlinks pointing to the current heading or file `:ID:`."
  (if (not (eq? (buffer-mode (session-buffer s)) 'org-mode))
      (message! s "Not in an Org buffer")
      (let ((nid (current-node-id-at s)))
    (if (not nid)
        (message! s "Current heading/file has no :ID: property")
        (let* ((idx (org-mem-current-index))
               (nd (org-mem-find-node idx nid))
               (title (if nd (org-mem-node-title nd) nid))
               (links (org-mem-backlinks idx nid))
               (rows
                (append
                 (list (row #:key "header:bl"
                            (list (list (string-append "Backlinks to " title " (" (number->string (length links)) ")")
                                        'org.agenda.header)))
                       (row #:key "sep:bl" ""))
                 (if (null? links)
                     (list (row #:key "empty:bl" (list (list "  (no backlinks)" 'org.keyword))))
                     (let loop ((ls links) (i 0) (acc '()))
                       (if (null? ls)
                           (reverse acc)
                           (let ((lk (car ls)))
                             (loop (cdr ls) (+ i 1)
                                   (cons (row #:key (string-append "bl:" (number->string i))
                                              #:target (target 'org-backlink lk)
                                              (list (list (string-append "  " (org-mem-link-source-title lk) "  ") 'org.heading.2)
                                                    (list (org-mem-link-context lk) 'org.keyword)))
                                         acc))))))))
               (st (make-hash-table))
               (d (make-presentation))
               (table (present! d rows))
               (buf (make-generated-buffer! "*Org Backlinks*" d 'org-backlinks-mode #:state st)))
          (hash-table-set! st 'table table)
          (pop-to-buffer! s buf))))))

(define (org-mem-grep-hits idx query)
  ;; Return list of org-mem-link records for every line matching QUERY (case-insensitive).
  (let* ((qlow (string-downcase query))
         (files-tbl (org-mem-index-files idx))
         (hits '()))
    (for-each
     (lambda (path)
       (let* ((f (hash-table-ref files-tbl path))
              (txt (org-mem-file-text f))
              (title (org-mem-file-title f))
              (len (string-length txt)))
         (let loop ((pos 0) (byte-pos 0))
           (when (< pos len)
             (let* ((nl (let scan ((i pos))
                          (cond ((>= i len) len)
                                ((char=? (string-ref txt i) #\newline) i)
                                (else (scan (+ i 1))))))
                    (line (substring txt pos nl))
                    (next-pos (if (< nl len) (+ nl 1) len))
                    (line-bytes (bytevector-length (string->utf8 (substring txt pos next-pos)))))
               (when (string-contains (string-downcase line) qlow)
                 (set! hits (cons (make-org-mem-link path #f title query byte-pos (string-trim line))
                                  hits)))
               (loop next-pos (+ byte-pos line-bytes)))))))
     (sort (hash-table-keys files-tbl) string<?))
    (reverse hits)))

(define-command (org-node-grep s n)
  "Search text across all Org files indexed by `org-mem`."
  (completing-read
   s "Grep Org nodes: " '()
   #:require-match #f
   #:accept
   (lambda (s cand)
     (let ((q (string-trim (cand->string cand))))
       (unless (string=? q "")
         (let* ((idx (org-mem-current-index))
                (hits (org-mem-grep-hits idx q))
                (rows
                 (append
                  (list (row #:key "header:grep"
                             (list (list (string-append "Org Grep: \"" q "\" (" (number->string (length hits)) " matches)")
                                         'org.agenda.header)))
                        (row #:key "sep:grep" ""))
                  (if (null? hits)
                      (list (row #:key "empty:grep" (list (list "  (no matches)" 'org.keyword))))
                      (let loop ((hs hits) (i 0) (acc '()))
                        (if (null? hs)
                            (reverse acc)
                            (let ((lk (car hs)))
                              (loop (cdr hs) (+ i 1)
                                    (cons (row #:key (string-append "grep:" (number->string i))
                                               #:target (target 'org-backlink lk)
                                               (list (list (string-append "  " (org-mem-link-source-title lk) "  ") 'org.heading.2)
                                                     (list (org-mem-link-context lk) 'org.keyword)))
                                          acc))))))))
                (st (make-hash-table))
                (d (make-presentation))
                (table (present! d rows))
                (buf (make-generated-buffer! "*Org Grep*" d 'org-backlinks-mode #:state st)))
           (hash-table-set! st 'table table)
           (pop-to-buffer! s buf)))))))

(define %capture-draft-prefix "# Org Capture (C-c C-c to commit, C-c C-k to cancel)\n")

(define (strip-capture-header txt)
  (if (string-prefix? "# Org Capture " txt)
      (let ((nl (string-index txt #\newline)))
        (if nl (substring txt (+ nl 1)) ""))
      txt))

(define-command (org-capture-finalize s n)
  "Commit the active `*Org Capture*` draft to its target and return."
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (commit (and (hash-table? st) (hash-table-ref/default st 'capture-commit #f)))
         (ret (and (hash-table? st) (hash-table-ref/default st 'capture-return #f))))
    (if (not commit)
        (message! s "Not in an Org capture draft buffer")
        (let ((body (strip-capture-header (document-string (doc s)))))
          (unless (eq? (commit s body) #f)
            (when (and ret (buffer-document ret))
              (show-buffer! s ret))
            (when b (drop-buffer! s b)))))))

(define-command (org-capture-kill s n)
  "Discard the active `*Org Capture*` draft without modifying the target."
  (let* ((b (current-buffer s))
         (st (and b (buffer-state b)))
         (ret (and (hash-table? st) (hash-table-ref/default st 'capture-return #f))))
    (when (and ret (buffer-document ret))
      (show-buffer! s ret))
    (when b (drop-buffer! s b))
    (message! s "Capture cancelled")))

(define-minor-mode org-capture-mode
  "Minor mode for editing an `*Org Capture*` draft buffer."
  #:keys '(("C-c C-c" org-capture-finalize)
           ("C-c C-k" org-capture-kill))
  #:normal '(("SPC m c" org-capture-finalize)
             ("SPC m k" org-capture-kill)))

(define (open-capture-draft! s label initial-body commit-fn)
  (let* ((ret (current-buffer s))
         (hdr (string-append "# Org Capture: " label " — C-c C-c to commit, C-c C-k to cancel\n"))
         (d (make-document (string-append hdr initial-body)))
         (st (make-hash-table))
         (buf (make-generated-buffer! "*Org Capture*" d 'org-mode #:state st)))
    (hash-table-set! st 'capture-commit commit-fn)
    (hash-table-set! st 'capture-return ret)
    (show-buffer! s buf)
    (unless (option buf 'org-capture-mode)
      (toggle-mode! s 'org-capture-mode))
    (move! s (lambda (_) (document-length (doc s))))
    (message! s "Edit capture draft: C-c C-c to commit, C-c C-k to cancel")))

(define (capture-into-file! s path header-thunk body-text #:heading [h #f] #:save [save? #f])
  (let* ((abs (absolute-path path))
         (parent (let loop ((i (- (string-length abs) 1)))
                   (cond ((< i 0) #f)
                         ((char=? (string-ref abs i) #\/) (substring abs 0 i))
                         (else (loop (- i 1)))))))
    (when (and parent (> (string-length parent) 0))
      (make-directory parent))
    (let* ((d (file-document abs))
           (v (make-view d "user")))
      (when (= (document-length d) 0)
        (let ((hdr (header-thunk)))
          (when (and hdr (> (string-length hdr) 0))
            (view-edit-at! v (document-revision d) (list (list 0 0 hdr)) "new"))))
      (let* ((txt (document-string d))
             (edits (org-capture-append-edits txt body-text #:heading h))
             (insert-pos (car (car edits))))
        (view-edit-at! v (document-revision d) edits "new")
        (when save? (save-document! d))
        (let ((pair (org-doc-outline d)))
          (when %org-mem
            (org-mem-update-file! %org-mem abs (car pair) (cdr pair) #:live (not save?))))
        (show-document! s d)
        (move! s (lambda (_) (min (+ insert-pos (org-utf8-length body-text)) (document-length (doc s)))))))))

(define-command (org-capture s n)
  "Capture a daily note, meeting note, new ID-node, node entry, or TODO."
  (let ((templates '("d — Daily note"
                     "m — Meeting note"
                     "n — New node"
                     "r — Capture into node"
                     "t — Quick TODO (daily)"))
        (use-draft? (option (current-buffer s) 'org-capture-use-draft)))
    (completing-read
     s "Capture template: " templates
     #:require-match #f
     #:accept
     (lambda (s cand)
       (let ((choice (cand->string cand)))
         (cond
           ((or (string=? choice "d") (string-prefix? "d " choice))
            (completing-read
             s "Daily heading: " '()
             #:require-match #f
             #:accept
             (lambda (s tcand)
               (let* ((title (cand->string tcand))
                      (day (car (local-now)))
                      (path (org-capture-daily-path (org-resolved-daily-directory) day))
                      (body (string-append "* " (string-trim title) "\n")))
                 (if use-draft?
                     (open-capture-draft! s "Daily note" body
                                          (lambda (s final-body)
                                            (capture-into-file! s path
                                                                (lambda () (org-capture-daily-header day))
                                                                final-body)
                                            (message! s "Captured daily note")))
                     (begin
                       (capture-into-file! s path (lambda () (org-capture-daily-header day)) body)
                       (message! s "Captured daily note")))))))
           ((or (string=? choice "t") (string-prefix? "t " choice))
            (completing-read
             s "TODO: " '()
             #:require-match #f
             #:accept
             (lambda (s tcand)
               (let* ((title (cand->string tcand))
                      (day (car (local-now)))
                      (path (org-capture-daily-path (org-resolved-daily-directory) day))
                      (body (string-append "* TODO " (string-trim title) "\n")))
                 (if use-draft?
                     (open-capture-draft! s "Quick TODO" body
                                          (lambda (s final-body)
                                            (capture-into-file! s path
                                                                (lambda () (org-capture-daily-header day))
                                                                final-body)
                                            (message! s "Captured TODO")))
                     (begin
                       (capture-into-file! s path (lambda () (org-capture-daily-header day)) body)
                       (message! s "Captured TODO")))))))
           ((or (string=? choice "m") (string-prefix? "m " choice))
            (let ((def-title (option #f 'org-meeting-default-title))
                  (def-part (option #f 'org-meeting-default-participants)))
              (completing-read
               s (string-append "Meeting (" def-title "): ") (list def-title)
               #:require-match #f
               #:accept
               (lambda (s mcand)
                 (let* ((mtitle (cand->string mcand))
                        (t (if (string=? (string-trim mtitle) "") def-title (string-trim mtitle))))
                   (completing-read
                    s (string-append "Participants (" def-part "): ") (list def-part)
                    #:require-match #f
                    #:accept
                    (lambda (s pcand)
                      (let* ((part (cand->string pcand))
                             (p (if (string=? (string-trim part) "") def-part (string-trim part)))
                             (np (local-now))
                             (day (car np))
                             (path (org-capture-meeting-path (org-resolved-daily-directory) day t))
                             (body (org-capture-meeting-entry t p np)))
                        (if use-draft?
                            (open-capture-draft! s (string-append "Meeting: " t) body
                                                 (lambda (s final-body)
                                                   (capture-into-file! s path
                                                                       (lambda () (org-capture-daily-header day))
                                                                       final-body)
                                                   (message! s (string-append "Captured meeting: " t))))
                            (begin
                              (capture-into-file! s path (lambda () (org-capture-daily-header day)) body)
                              (message! s (string-append "Captured meeting: " t))))))))))))
           ((or (string=? choice "n") (string-prefix? "n " choice))
            (completing-read
             s "New node title: " '()
             #:require-match #f
             #:accept
             (lambda (s tcand)
               (let ((t (string-trim (cand->string tcand))))
                 (unless (string=? t "")
                   (let-values (((d _nid _path) (org-create-node! t)))
                     (show-document! s d)
                     (move! s (lambda (_) (document-length (doc s))))
                     (message! s (string-append "Created node: " t))))))))
           ((or (string=? choice "r") (string-prefix? "r " choice))
            (let* ((idx (org-mem-current-index))
                   (cands (node-choice-candidates idx)))
              (completing-read
               s "Target node: " (map car cands)
               #:require-match #f
               #:accept
               (lambda (s ncand)
                 (let* ((nchoice (cand->string ncand))
                        (hit (assoc nchoice cands)))
                   (if (not hit)
                       (message! s "Node not found")
                       (let ((nd (cdr hit)))
                         (completing-read
                          s "Entry heading: " '()
                          #:require-match #f
                          #:accept
                          (lambda (s tcand)
                            (let* ((title (cand->string tcand))
                                   (target-path (org-mem-node-path nd))
                                   (nid (org-mem-node-id nd))
                                   (file-node? (not (org-mem-node-heading-index nd)))
                                   (resolve-target
                                    (lambda ()
                                      (let* ((d (file-document (absolute-path target-path)))
                                             (pair (org-doc-outline d)))
                                        (if file-node?
                                            (and (equal? (org-file-prop (cdr pair) "ID") nid) 'file)
                                            (find-unique-heading-by-id (car pair) (cdr pair) nid)))))
                                   (initial-target (resolve-target)))
                              (if (not initial-target)
                                  (message! s (if file-node?
                                                  "Capture target file node is stale or missing"
                                                  "Capture target heading is missing or ambiguous"))
                                  (let* ((stars (if file-node? "*" (make-string (+ (org-heading-level initial-target) 1) #\*)))
                                         (body (string-append stars " " (string-trim title) "\n"))
                                         (commit!
                                          (lambda (s final-body)
                                            (let ((t (resolve-target)))
                                              (if (not t)
                                                  (begin
                                                    (message! s (if file-node?
                                                                    "Capture target file node is stale or missing"
                                                                    "Capture target heading is missing or ambiguous"))
                                                    #f)
                                                  (begin
                                                    (if file-node?
                                                        (capture-into-file! s target-path (lambda () "") final-body)
                                                        (capture-into-file! s target-path (lambda () "") final-body #:heading t))
                                                    (message! s (string-append "Captured into " (org-mem-node-title nd)))
                                                    #t))))))
                                    (if use-draft?
                                        (open-capture-draft! s (string-append "Node: " (org-mem-node-title nd)) body commit!)
                                        (commit! s body))))))))))))))
           (else (message! s (string-append "Unknown capture template: " choice)))))))))

;; ----- Major mode definition -----

(define-mode org-mode
  "Outline-based notes management and organizer.
\\[org-cycle] folds or unfolds headings and drawers, \\[org-shifttab]
cycles global visibility, \\[org-todo] changes the TODO state,
\\[org-ctrl-c-ctrl-c] toggles checkboxes, \\[org-meta-return] inserts a
heading, and \\[org-open-at-point] follows links."
  #:parent 'text-mode
  #:files '(".org")
  #:layer org-highlight-layer
  #:projections org-conceal-projections
  #:folds org-view-folds
  #:target-at org-target-at
  #:keys '(("TAB" org-cycle)
           ("S-TAB" org-shifttab)
           ("<backtab>" org-shifttab)
           ("C-c C-r" org-reveal)
           ("C-c C-n" org-next-visible-heading)
           ("C-c C-p" org-previous-visible-heading)
           ("C-c C-f" org-forward-heading-same-level)
           ("C-c C-b" org-backward-heading-same-level)
           ("C-c C-u" org-up-heading)
           ("C-c C-t" org-todo)
           ("C-c ," org-priority)
           ("C-c C-s" org-schedule)
           ("C-c C-d" org-deadline)
           ("C-c C-q" org-set-tags)
           ("C-c C-x" "org-extra")
           ("C-c C-x p" org-set-property)
           ("C-c C-x e" org-set-effort)
           ("C-c C-x i" org-id-get-create)
           ("C-c C-x C-a" org-archive-subtree)
           ("C-c C-z" org-add-note)
           ("C-c C-w" org-refile)
           ("C-c C-e" org-export)
           ("C-c '" org-edit-special)
           ("C-c C-v" "org-babel")
           ("C-c C-v e" org-babel-execute-src-block)
           ("C-c C-v b" org-babel-execute-buffer)
           ("C-c C-v t" org-babel-tangle)
           ("C-c C-v k" org-babel-remove-result)
           ("C-c C-c" org-ctrl-c-ctrl-c)
           ("C-c C-o" org-open-at-point)
           ("C-c j" org-open-meeting-link)
           ("C-c h" org-habit-log)
           ("C-c a" org-agenda-open)
           ("C-c n a" org-agenda)
           ("C-c n t" org-agenda-list-todos)
           ("C-c n m" org-agenda-tags)
           ("C-c n v" org-agenda-text-search)
           ("C-c c" org-capture)
           ("C-c ?" org-explain-in-agenda)
           ("C-c n" "org-node")
           ("C-c n f" org-node-find)
           ("C-c n i" org-node-insert-link)
           ("C-c n b" org-node-backlinks)
           ("C-c n r" org-node-visit-random)
           ("C-c n g" org-node-grep)
           ("C-c n s" org-search)
           ("M-RET" org-meta-return)
           ("M-S-RET" org-insert-todo-heading)
           ("C-RET" org-insert-heading-respect-content)
           ("S-<left>" org-shift-left)
           ("S-<right>" org-shift-right)
           ("S-<up>" org-shift-up)
           ("S-<down>" org-shift-down)
           ("C-S-<right>" org-shift-control-right)
           ("C-S-<left>" org-shift-control-left)
           ("M-<left>" org-do-promote)
           ("M-<right>" org-do-demote)
           ("M-S-<left>" org-promote-subtree)
           ("M-S-<right>" org-demote-subtree)
           ("M-<up>" org-move-subtree-up)
           ("M-<down>" org-move-subtree-down))
  #:normal '(("TAB" org-cycle)
             ("S-TAB" org-shifttab)
             ("<backtab>" org-shifttab)
             ("z a" org-cycle)
             ("z R" org-reveal)
             ("g j" org-forward-heading-same-level)
             ("g k" org-backward-heading-same-level)
             ("g h" org-up-heading)
             ("SPC m" "org")
             ("SPC m t" org-todo)
             ("SPC m p" org-priority)
             ("SPC m s" org-schedule)
             ("SPC m d" org-deadline)
             ("SPC m q" org-set-tags)
             ("SPC m o" org-open-at-point)
             ("SPC m j" org-open-meeting-link)
             ("SPC m h" org-habit-log)
             ("SPC m a" org-agenda)
             ("SPC m c" org-capture)
             ("SPC m ?" org-explain-in-agenda)
             ("SPC m x" org-ctrl-c-ctrl-c)
             ("SPC m b" "babel")
             ("SPC m b e" org-babel-execute-src-block)
             ("SPC m b b" org-babel-execute-buffer)
             ("SPC m b t" org-babel-tangle)
             ("SPC m b k" org-babel-remove-result)
             ("SPC m '" org-edit-special)
             ("SPC m r" org-refile)
             ("SPC m A" org-archive-subtree)
             ("SPC m e" org-export)
             ("SPC N" "org-node")
             ("SPC N f" org-node-find)
             ("SPC N i" org-node-insert-link)
             ("SPC N b" org-node-backlinks)
             ("SPC N r" org-node-visit-random)
             ("SPC N g" org-node-grep)
             ("SPC X" org-capture)
             ("M-RET" org-meta-return)
             ("C-RET" org-insert-heading-respect-content)
             ("M-<left>" org-do-promote)
             ("M-<right>" org-do-demote)
             ("M-S-<left>" org-promote-subtree)
             ("M-S-<right>" org-demote-subtree)
             ("M-<up>" org-move-subtree-up)
             ("M-<down>" org-move-subtree-down)))


