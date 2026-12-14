;;; Shell marks are hints about displayed text. Never interpret a label as
;;; input. Remember row identity as well as position to detect redraws.
(define-record-type transcript
  (%transcript phase entries serial) transcript?
  (phase phase phase-set!) (entries transcript-entries entries-set!)
  (serial serial serial-set!))

(define-record-type shell-entry
  (%entry id label output status directory) shell-entry?
  (id entry-id) (label entry-label) (output entry-output)
  (status entry-status) (directory entry-directory))

(define (make-transcript)
  "Return an empty, bounded shell transcript, newest entry first."
  (%transcript #f '() 0))

(define (visible-text row start)
  (let ((plain (or (terminal-row-plain row) (and (terminal-row-runs row) (car (terminal-row-runs row)))))
        (wrap (continuation row)))
    (if plain (substring plain (min start (string-length plain)))
        (let* ((cells (terminal-row-cells row)) (out (open-output-string))
               (end (or wrap (vector-length cells))))
          (do ((i start (+ i 1))) ((>= i end))
            (let ((cell (vector-ref cells i)))
              (cond ((not cell) (display " " out))
                    ((pair? cell) (display (if (assq 'conceal (cdr cell)) " " (car cell)) out)))))
          (let ((text (get-output-string out))) (if wrap text (string-trim-right text)))))))

;; Walk back from the cursor. Soft wraps aren't newlines. Include the
;; cursor row for programs that don't print a final newline.
(define (capture t mark budget)
  (let* ((end (terminal-history-end t)) (last (+ end (terminal-y t)))
         (first (terminal-history-start t)) (start (max first (boundary-index mark))))
    (let loop ((i last) (left budget) (parts '()))
      (cond ((< i start) "[screen redrawn]\n")
            ((<= left 0) (apply string-append "[output truncated]\n" parts))
            (else
             (let* ((row (if (< i end) (terminal-history-row t i) (terminal-row t (- i end))))
                    (marked? (eq? row (boundary-row mark)))
                    (text (visible-text row (if marked? (boundary-column mark) 0)))
                    (line (if (or (= i last) (continuation row)) text (string-append text "\n"))))
               (cond ((> (string-length line) left)
                      (apply string-append "[output truncated]\n"
                             (substring line (- (string-length line) left)) parts))
                     (marked? (apply string-append line parts))
                     ((and (= i first) (< (boundary-index mark) first))
                      (apply string-append "[scrollback truncated]\n" line parts))
                     (else (loop (- i 1) (- left (string-length line)) (cons line parts))))))))))

(define (transcript-event! log t kind value directory)
  "Record a shell event KIND with VALUE at DIRECTORY on terminal T in LOG.
Return a completed entry only for a matching command end."
  (define (mark)
    (let ((m (make-boundary (terminal-row t (terminal-y t))
                            (+ (terminal-x t) (if (wrap? (active t)) 1 0))
                            (+ (terminal-history-end t) (terminal-y t)))))
      (boundary-set! t m) m))
  (let ((p (phase log)))
    (cond ((terminal-alternate? t) #f)
          ((eq? kind 'prompt) (phase-set! log (list 'prompt (mark))) #f)
          ((and (eq? kind 'command-start) p (eq? (car p) 'prompt))
           (let ((label (string-trim (capture t (cadr p) 512))))
             (phase-set! log (list 'running (mark) label directory)) #f))
          ((and (eq? kind 'command-end) p (eq? (car p) 'running))
           (phase-set! log #f)
           (boundary-set! t #f)
           (let* ((id (+ 1 (serial log)))
                  (entry (%entry id (caddr p) (capture t (cadr p) 65536) value (cadddr p)))
                  (old (transcript-entries log)))
             (serial-set! log id)
             (entries-set! log (cons entry (if (>= (length old) 32) (take old 31) old)))
             entry))
          (else #f))))
