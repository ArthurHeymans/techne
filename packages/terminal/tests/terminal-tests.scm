(import (techne) (techne terminal))
(import (techne test))

(define esc (string #\x1b))
(define (csi tail) (string-append esc "[" tail))
(define (row-text r)
  (apply string-append (filter-map (lambda (c) (cond ((pair? c) (car c)) ((not c) " ") (else #f)))
                                   (vector->list (terminal-row-cells r)))))
(define (row t y) (row-text (terminal-row t y)))
(define (cells t y) (terminal-row-cells (terminal-row t y)))
(define (feed t . pieces) (for-each (lambda (s) (terminal-feed! t s)) pieces))

(define-test "command marks delimit displayed text across scrolling and split reads"
  (define log (make-transcript))
  (define t (make-terminal 3 12 #:history 8 #:reflow #t
              #:event (lambda (k v) (transcript-event! log t k v "/work/"))))
  (define (osc s) (feed t esc "]133;" s "\x07;"))
  (osc "D;1") (osc "A") (feed t "$ seq 5\r\n") (osc "C")
  (feed t "1\r\n2\r\n3\r\n4\r\n5\r\n") (osc "D;0") (osc "D;1")
  (osc "A") (feed t "$ fail\r\n") (osc "C")
  (feed t (csi "31m") "a bad result!" (csi "0m")) (osc "D;bad") (osc "D;2")
  (check "labels, status, soft wrap, no final newline and no prompt leakage"
         '((2 "$ fail" 2 "a bad result!") (1 "$ seq 5" 0 "1\n2\n3\n4\n5\n"))
         (map (lambda (e) (list (entry-id e) (entry-label e) (entry-status e) (entry-output e)))
              (transcript-entries log))))

(define-test "a transcript marks evicted lines and ignores alternate screen prompts"
  (define log (make-transcript))
  (define dir "/before/")
  (define t (make-terminal 2 12 #:history 2 #:reflow #t
              #:event (lambda (k v) (transcript-event! log t k v dir))))
  (define (osc s) (feed t esc "]133;" s "\x07;"))
  (osc "A") (feed t "$ job\r\n") (osc "C")
  (set! dir "/after/")
  (feed t (csi "?1049h") "private") (osc "A") (osc "C") (osc "D;1")
  (feed t (csi "?1049l") "a\r\nb\r\nc\r\nd\r\ne\r\n") (osc "D;0")
  (let ((e (car (transcript-entries log))))
    (check "original directory and retained output only"
           '(1 "/before/" "[scrollback truncated]\nc\nd\ne\n")
           (list (entry-id e) (entry-directory e) (entry-output e)))))

(define-test "transcript marks use cell columns, not string offsets or whole rows"
  (define log (make-transcript))
  (define t (make-terminal 4 20 #:reflow #t))
  (define (event kind) (transcript-event! log t kind 0 "/"))
  (feed t "界e\x301;") (event 'prompt) (feed t "$ echo") (event 'command-start)
  (feed t "result")
  (let ((e (event 'command-end)))
    (check "prompt after unterminated output" "$ echo" (entry-label e))
    (check "output starts mid-row" "result" (entry-output e))))

(define-test "transcript retains styled spaces across wraps and resize"
  (define log (make-transcript))
  (define t (make-terminal 3 4 #:reflow #t))
  (define (event kind) (transcript-event! log t kind 0 "/"))
  (event 'prompt) (feed t "$ a\r\n") (event 'command-start)
  (feed t (csi "31m") "ab  cd" (csi "0m"))
  (check "soft wrap" "ab  cd" (entry-output (event 'command-end)))
  (feed t "\r\n") (event 'prompt) (feed t "$ b\r\n") (event 'command-start)
  (feed t "abc") (terminal-resize! t 3 8)
  (check "live row" "abc" (entry-output (event 'command-end)))
  (feed t "\r\n") (event 'prompt) (feed t "$ c\r\n") (event 'command-start)
  (feed t "one two three\r\n2\r\n3\r\n4\r\n") (terminal-resize! t 3 5)
  (check "reflowed history" "one two three\n2\n3\n4\n" (entry-output (event 'command-end))))

(define-test "resize keeps a mid-row boundary across history and the live grid"
  (define log (make-transcript))
  (define t (make-terminal 2 6 #:reflow #t))
  (define (event kind) (transcript-event! log t kind 0 "/"))
  (event 'prompt) (feed t "$ ") (event 'command-start)
  (feed t "abcdef\r\n")
  (terminal-resize! t 2 4)
  (terminal-resize! t 2 10)
  (check "logical line without prompt" "abcdef\n" (entry-output (event 'command-end))))

(define-test "transcript follows cursor clamping and edits past an old wrap"
  (define log (make-transcript))
  (define t (make-terminal 3 8 #:reflow #t))
  (define (event kind) (transcript-event! log t kind 0 "/"))
  (event 'prompt) (feed t "12345") (event 'command-start)
  (terminal-resize! t 3 4) (feed t "X")
  (check "first character at clamped cursor" "X" (entry-output (event 'command-end)))
  (feed t "\r\n") (event 'prompt) (event 'command-start)
  (feed t "abcdef") (terminal-resize! t 3 10)
  (feed t (csi "1A") (csi "5G") "XY界" (csi "1B"))
  (check "extension after widening" "abcdXY界ef" (entry-output (event 'command-end))))

(define-test "colored log lines stay compact until an edit needs cells"
  (define t (make-terminal 3 80 #:reflow #t))
  (feed t (csi "32m") "[1.234] " (csi "0m") "device: " (csi "33m") "ready" (csi "0m"))
  (assert-equal "[1.234] device: ready" (car (terminal-row-runs (terminal-row t 0))))
  (feed t "\rXY")
  (assert-equal "XY.234] device: ready" (substring (row t 0) 0 21))
  (check "unchanged styles" '(2 #f 3)
         (map (lambda (i) (let ((fg (assq 'fg (cdr (vector-ref (cells t 0) i))))) (and fg (cdr fg)))) '(3 10 17)))
  (feed t "\r\n" (csi "8m") "hidden" (csi "0m") " visible")
  (assert-false (terminal-row-runs (terminal-row t 1))))

(define-test "wrapping, split sequences, and cell editing"
  (let ((t (make-terminal 3 6)))
    (feed t "hello!" "X")
    (check "delayed wrap" '("hello!" "X     " 1 1) (list (row t 0) (row t 1) (terminal-y t) (terminal-x t)))
    (feed t (csi "1;") "3H" "!" (csi "2P"))
    (check "split cursor sequence and delete" "he!!  " (row t 0))
    (feed t (csi "2@") "Z" (csi "0K"))
    (check "insert and erase" "he!Z  " (row t 0))
    (feed t (csi "2J") (csi "H") "界e\x301;" (string #\return))
    (check "wide and combining cells" '("界" tail "e\x301;" #f #f #f)
           (map (lambda (c) (if (pair? c) (car c) c)) (vector->list (cells t 0))))
    (feed t (csi "2G") "z")
    (check "editing wide tail also erases lead" " ze\x301;   " (row t 0))
    (feed t "\r" esc "(0lqk" esc "(B!")
    (check "DEC line drawing" "┌─┐!  " (row t 0))))

(define-test "history, alternate screen, and resizing"
  (let ((t (make-terminal 2 4 #:history 2)))
    (feed t "a\r\nb\r\nc\r\nd\r\ne")
    (check "bounded history" '(1 3 "b   " "c   " "d   " "e   ")
           (list (terminal-history-start t) (terminal-history-end t)
                 (row-text (terminal-history-row t 1)) (row-text (terminal-history-row t 2)) (row t 0) (row t 1)))
    (feed t (csi "?1049h") "alt\r\n123\r\n456")
    (check "no history on alternate screen" '(#t 3 3 "123 ")
           (list (terminal-alternate? t) (terminal-history-start t) (terminal-history-end t) (row t 0)))
    (feed t (csi "?1049l"))
    (check "main survives alternate" '(#f 1 "d   " "e   " 1 1)
           (list (terminal-alternate? t) (terminal-history-start t) (row t 0) (row t 1) (terminal-x t) (terminal-y t)))
    (terminal-resize! t 1 2)
    (check "resize retains the cursor row" '("e " "d   " 0 1)
           (list (row t 0) (row-text (terminal-history-row t 3)) (terminal-y t) (terminal-x t)))
    (feed t (csi "3J"))
    (check "erase saved lines" (terminal-history-end t) (terminal-history-start t))))

(define-test "origin mode and scroll margins"
  (let ((t (make-terminal 4 8)))
    (feed t "a\r\nb\r\nc\r\nd" (csi "2;3r") (csi "?6h") (csi "2;1H") "z\r\nx")
    (check "origin and scroll margins" '("a       " "z       " "x       " "d       " 0)
           (list (row t 0) (row t 1) (row t 2) (row t 3) (terminal-history-end t)))))

(define-test "rendition, terminal replies, input, and control strings"
  (let* ((replies '()) (t (make-terminal 2 8 #:reply (lambda (s) (set! replies (cons s replies))))))
    (feed t (csi "31;48;5;231;1m") "a" (csi "38:2::10:20:30m") "b" (csi "m") "c")
    (check "SGR fg" '(fg . 1) (assq 'fg (cdr (vector-ref (cells t 0) 0))))
    (check "SGR indexed bg" '(bg . 231) (assq 'bg (cdr (vector-ref (cells t 0) 0))))
    (check "colon RGB" '(fg 10 20 30) (assq 'fg (cdr (vector-ref (cells t 0) 1))))
    (check "empty SGR resets" '() (cdr (vector-ref (cells t 0) 2)))
    (feed t (csi "6n") (csi "18t"))
    (check "cursor and geometry replies" (list (csi "1;4R") (csi "8;2;8t")) (reverse replies))
    (check "arrows" (csi "A") (terminal-key t "<up>"))
    (feed t (csi "?1;2004h"))
    (check "application arrows" (string-append esc "OA") (terminal-key t "<up>"))
    (check "modified arrows" (csi "1;6D") (terminal-key t "C-S-<left>"))
    (check "frontend backtab" (csi "Z") (terminal-key t "<backtab>"))
    (check "control key" (string #\x03) (terminal-key t "C-c"))
    (check "bracketed paste strips escape controls and normalizes newlines"
           (string-append (csi "200~") "a\rb[201~" (csi "201~"))
           (terminal-paste t (string-append "a\r\nb" (csi "201~"))))
    (feed t (csi "?25;1;2004l"))
    (check "reset private modes" '(#f #f #f) (map (lambda (m) (terminal-mode? t m)) '(cursor application-cursor bracketed-paste)))
    (feed t (csi "?25h"))
    (check "show cursor again" #t (terminal-mode? t 'cursor))
    (feed t esc "]2;A title" esc "\\" esc "]52;c;ignored\x07;" esc "Pignored" esc "\\" "!")
    (check "only OSC titles are acted on" '("A title" "abc!    ") (list (terminal-title t) (row t 0)))
    (feed t (csi (make-string 400 #\9)) "m" esc "]2;" (make-string 2048 #\x) "\x07;" "Z")
    (check "overlong CSI and OSC recover" '("A title" "abc!Z   ") (list (terminal-title t) (row t 0)))))

(define (dcs body) (string-append esc "P" body esc "\\"))

(define-test "DCS checksums, margin reports, and soft reset"
  (let* ((replies '()) (t (make-terminal 4 8 #:reply (lambda (s) (set! replies (cons s replies))))))
    (feed t "A" (csi "41;1;1;1;1;1*y") (csi "42;1;1;2;1;2*y"))
    (feed t (csi "1;2H") (csi "@") (csi "43;1;1;2;1;2*y"))
    (check "checksums distinguish written, untouched and inserted cells"
           (map dcs '("41!~FFBF" "42!~10000" "43!~FFE0")) (reverse replies))
    (set! replies '())
    (feed t (csi "?69h") (csi "2;6s") (csi "2;3r") (csi "?6h") (csi "?69$p")
          esc "P$q" "s" esc "\\" (dcs "$qr") (dcs "$qunknown"))
    (check "bounded DCS reports margins and unknown settings"
           (list (csi "?69;1$y") (dcs "1$r2;6s") (dcs "1$r2;3r") (dcs "0$r")) (reverse replies))
    (feed t (csi "!p"))
    (check "soft reset preserves screen and cursor but resets margins" '("A       " 1 1 #f)
           (list (row t 0) (terminal-y t) (terminal-x t) (terminal-mode? t 'origin)))))

(define-test "rectangle operations, selective erase, and double-width rows"
  (let ((t (make-terminal 3 8)))
    (feed t (csi "65;1;1;2;4$x") (csi "1;1;2;4;1;2;3;1$v"))
    (check "overlapping rectangle copies snapshot the source" '("AAAA    " "AAAAAA  " "  AAAA  ")
           (map (lambda (y) (row t y)) '(0 1 2)))
    (feed t (csi "1;1H") (csi "1\"q") "D" (csi "0\"q") esc "V" "I" esc "W" (csi "?2K"))
    (check "selective erase preserves DEC and ISO cells" "DI      " (row t 0))
    (feed t (csi "2K"))
    (check "ordinary erase preserves only ISO cells" " I      " (row t 0))
    (feed t (csi "3;8H") esc "#6")
    (check "double-width line limits cursor to half the grid" '(#t 3)
           (list (terminal-row-double-width? (terminal-row t 2)) (terminal-x t)))
    (terminal-resize! t 3 6)
    (check "resize clamps cursor to the new double-width edge" 2 (terminal-x t))
    (feed t (csi "2;6H") (csi "S"))
    (check "scroll clamps the cursor if a double-width row moves under it" '(1 2)
           (list (terminal-y t) (terminal-x t)))))

(define-test "child-requested dimensions and full reset"
  (let* ((sizes '()) (t (make-terminal 5 80 #:resize (lambda (r c) (set! sizes (cons (list r c) sizes))))))
    (feed t (csi "8;12;40t") (csi "?3h") esc "c")
    (check "child-requested dimensions propagate and RIS resets wide columns"
           '((12 40) (12 132) (12 80)) (reverse sizes))))

(define-test "escape cancels an overlong OSC"
  (let ((t (make-terminal 2 8)))
    (feed t "old" esc "]2;" (make-string 1100 #\x) esc "c" "NEW")
    (check "a new escape cancels even a discarded OSC" "NEW     " (row t 0))))

(define (screen-signature t)
  (list (terminal-x t) (terminal-y t) (terminal-alternate? t)
        (terminal-title t) (terminal-history-start t) (terminal-history-end t)
        (map terminal-row-cells (vector->list (terminal-history-slice t (terminal-history-start t) (terminal-history-end t))))
        (map (lambda (i) (cells t i)) (iota (terminal-rows t)))))

(define (feed-in-pieces text width history)
  (let* ((replies '())
         (t (make-terminal 4 12 #:history history #:reply (lambda (s) (set! replies (cons s replies)))))
         (length (string-length text)))
    (do ((from 0 (+ from width))) ((>= from length))
      (terminal-feed! t text #:start from #:end (min (+ from width) length)))
    (cons (screen-signature t) (reverse replies))))

(define-test "chunked feed agrees with single-character input"
  (for-each
   (lambda (text)
     (for-each
      (lambda (history)
        (let ((reference (feed-in-pieces text 1 history)))
          (check "fast paths agree with single-character input"
                 #t (every (lambda (n) (equal? reference (feed-in-pieces text n history)))
                           (list 2 5 16 (string-length text))))))
      '(0 3 80)))
   (list (string-append "\r\nabc\r\nxyz\r\n" (string-join (map number->string (iota 50)) "\r\n") "\r\npartial")
         (string-append (csi "38;5;215m") "color one\r\n" (csi "0m") "ordinarymoretext\r\n"
                        (csi "2;1H") "ab界cd" (csi "44m") (csi "2;3H") "AB"
                        (csi "3;1H") "界" (csi "3;1H") "Xy" (csi "48;5;7m")
                        (csi "2J") (csi "H") "Résumé " (csi "7G") "ae\x301;" (csi "6n")
                        (csi "?7l") "this wraps only once" (dcs "$qm"))
         (string-append (csi "?1049h") "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8"))))

(define-test "history reflow preserves wide cells and hard boundaries"
  (let ((t (make-terminal 2 4 #:history 10 #:reflow #t)))
    (feed t "ab界cd\r\nmore\r\nlast\r\n")
    (terminal-resize! t 2 8)
    (let* ((start (terminal-history-start t)) (end (terminal-history-end t))
           (rows (terminal-history-slice t start end)))
      (check "saved soft wraps join without splitting wide cells" "ab界cd  " (row-text (vector-ref rows 0)))
      (check "hard line boundaries survive reflow" "more    " (row-text (vector-ref rows 1))))))
