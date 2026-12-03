;;; Org mode: outline editing, task state transitions, highlighting,
;;; visual indentation, checkboxes and link navigation, built on
;;; lisp/org/{date,syntax,edit}.scm.

(import (techne editor))
(require "../../lisp/org/date.scm")
(require "../../lisp/org/syntax.scm")
(require "../../lisp/org/edit.scm")
(require "../../lisp/org/habit.scm")
(require "../../lisp/org/query.scm")
(require "../../lisp/org/clock.scm")
(require "../../lisp/org/mem.scm")
(require "../../lisp/org/capture.scm")
(require "../../lisp/org/babel.scm")
(require "../../lisp/org/export.scm")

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
  '()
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
  "Extra agenda choices, each (KEY LABEL VIEW).
VIEW is an `org-view-spec` for a calendar, or an Org query predicate
for a list of headings."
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


(include "editing.scm")
(include "agenda.scm")
(include "roam-mode.scm")
