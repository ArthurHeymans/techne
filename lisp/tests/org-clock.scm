(import (techne test))
(require "../org/date.scm")
(require "../org/syntax.scm")
(require "../org/edit.scm")
(require "../org/clock.scm")

(define (apply-clock text edit)
  (let* ((ol (org-parse-outline text)) (h (vector-ref (org-outline-headings ol) 0)))
    (org-apply-edits text (edit text ol h))))

(define-test "Org clock edit and report across midnight"
  (let* ((day (parse-iso-date "2032-02-28"))
         (start (cons day 1410)) (end (cons (+ day 1) 60))
         (source "* TODO Réveil\n:LOGBOOK:\n- State \"TODO\" [2032-02-28 Sat 20:00]\n:END:\nRest\n")
         (clocked (apply-clock source (lambda (text ol h) (org-edit-clock-in text ol h start))))
         (finished (apply-clock clocked (lambda (text ol h) (org-edit-clock-finish text ol h end #f))))
         (ol (org-parse-outline finished))
         (rec (car (org-clock-records finished ol (vector-ref (org-outline-headings ol) 0)))))
    (check "range was closed" #f (org-clock-open? rec))
    (check-true "elapsed duration written" (and (string-contains finished " => 1:30\n") #t))
    (check "first day minutes" 30 (org-clock-window-minutes rec day (+ day 1) end))
    (check "second day minutes" 60 (org-clock-window-minutes rec (+ day 1) (+ day 2) end))
    (check "cancel restores original content" source
           (apply-clock clocked (lambda (text ol h) (org-edit-clock-finish text ol h end #t))))))

(define-test "clocks outside LOGBOOK are read too"
  (let* ((text "* TODO Task\nCLOCK: [2032-02-28 Sat 08:00]\n:CLOCKS:\n  CLOCK: [2032-02-27 Fri 08:00]--[2032-02-27 Fri 09:00] =>  1:00\n:END:\n* Next\n")
         (ol (org-parse-outline text))
         (recs (org-clock-records text ol (vector-ref (org-outline-headings ol) 0))))
    (check "both" 2 (length recs))
    (check "the bare one is open" #t (org-clock-open? (car recs)))
    (check "closing it edits its line"
           "* TODO Task\nCLOCK: [2032-02-28 Sat 08:00]--[2032-02-28 Sat 09:30] => 1:30\n:CLOCKS:\n  CLOCK: [2032-02-27 Fri 08:00]--[2032-02-27 Fri 09:00] =>  1:00\n:END:\n* Next\n"
           (apply-clock text (lambda (text ol h) (org-edit-clock-finish text ol h (cons (parse-iso-date "2032-02-28") 570) #f))))))
