;;; Read and edit Org clock records without reserializing their headings.
(require "date.scm")
(require "syntax.scm")
(require "edit.scm")
(require "query.scm")

(provide org-clock-records org-clock-open? org-clock-record-start org-clock-record-end
         org-clock-window-minutes org-clock-stamp org-edit-clock-in org-edit-clock-finish)

(define-record-type org-clock-record
  (make-org-clock-record start end from to indent)
  org-clock-record?
  (start org-clock-record-start)
  (end org-clock-record-end)
  (from org-clock-record-from)
  (to org-clock-record-to)
  (indent org-clock-record-indent))

(define (org-clock-records text outline h)
  "Read heading H's LOGBOOK clock records in TEXT and OUTLINE.
The records retain byte ranges so edits need not rewrite the heading."
  (let* ((limit (org-heading-section-end outline h))
         (elems (org-parse-section text (org-heading-body-start h) limit))
         (drawer (org-section-logbook elems))
         (lines (if drawer (cadddr (org-element-data drawer)) '())))
    (filter-map
     (lambda (e)
       (and (eq? (car e) 'clock)
            (let* ((ts (cadr e)) (end (org-timestamp-end ts))
                   (from (cadddr e))
                   (ci (org-char-index-at-byte text from))
                   (nl (string-contains text "\n" ci))
                   (line (substring text ci (or nl (string-length text))))
                   (indent (or (string-contains line "CLOCK: ") 0))
                   (to (+ from (org-utf8-length line) (if nl 1 0))))
              (and (org-timestamp-time ts) (or (not end) (org-timestamp-time end))
                   (make-org-clock-record ts end from to (substring line 0 indent))))))
     lines)))

(define (org-clock-open? record)
  "Return whether RECORD has not been clocked out."
  (not (org-clock-record-end record)))

(define (org-clock-stamp now)
  "Format day-and-minutes pair NOW as an inactive Org timestamp."
  (format-org-timestamp (make-org-timestamp #f (car now) #:time (cdr now))))

(define (absolute-minutes ts)
  (+ (* (org-timestamp-day ts) 1440) (org-timestamp-time ts)))

(define (org-clock-window-minutes record lo hi now)
  "Return minutes of RECORD overlapping civil days [LO, HI).
Use NOW as the end of a running clock."
  (let ((start (absolute-minutes (org-clock-record-start record)))
        (end (if (org-clock-open? record) (+ (* 1440 (car now)) (cdr now))
                 (absolute-minutes (org-clock-record-end record)))))
    (max 0 (- (min end (* hi 1440)) (max start (* lo 1440))))))

(define (org-edit-clock-in text outline h now)
  "Open an Org clock on heading H in TEXT and OUTLINE at NOW.
Return a byte splice, refusing a second opening on the same heading."
  (when (any org-clock-open? (org-clock-records text outline h))
    (error "This heading already has an open clock"))
  (org-edit-add-logbook-line text outline h (string-append "CLOCK: " (org-clock-stamp now))))

(define (org-edit-clock-finish text outline h now cancel?)
  "Edit the sole open clock on H in TEXT and OUTLINE.
Close it at NOW, or remove it if CANCEL? is true."
  (let ((open (filter org-clock-open? (org-clock-records text outline h))))
    (unless (= (length open) 1) (error "Expected exactly one open clock on this heading"))
    (let* ((rec (car open)) (start (org-clock-record-start rec))
           (duration (- (+ (* 1440 (car now)) (cdr now)) (absolute-minutes start))))
      (when (and (not cancel?) (< duration 0)) (error "Clock-out time precedes clock-in"))
      (list (list (org-clock-record-from rec) (org-clock-record-to rec)
                  (if cancel? ""
                      (string-append (org-clock-record-indent rec) "CLOCK: " (format-org-timestamp start)
                                     "--" (org-clock-stamp now) " => " (org-format-duration duration) "\n")))))))
