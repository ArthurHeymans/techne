;;; Native Org-mode: outline editing, agenda, habits, capture, roam nodes, and Babel.
(package org
  (editor "editor.scm"
    (bootstrap "bootstrap.scm")
    (commands
      (org-agenda "Choose an Org agenda view.")
      (org-agenda-open "Open `*Org Agenda*` directly.")
      (org-agenda-list-todos "List open Org TODOs.")
      (org-agenda-tags "Match an Org tags query.")
      (org-agenda-text-search "Search Org entries by text.")
      (org-capture "Capture an Org entry, daily note, or meeting note.")
      (org-node-find "Find and visit an Org node.")
      (org-node-insert-link "Insert an `id:` link to an Org node.")
      (org-node-backlinks "Show Org backlinks to the current node.")
      (org-node-visit-random "Visit a random Org node.")
      (org-node-grep "Search full text across indexed Org files.")
      (org-search "Search Org headings.")
      (org-open-meeting-link "Open a meeting link at point."))))
