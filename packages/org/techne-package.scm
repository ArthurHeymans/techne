;;; Native Org-mode: outline editing, agenda, habits, capture, roam nodes, and Babel.
(package org
  (editor "editor.scm"
    (commands
      (org-agenda "Dispatch to an Org agenda view.")
      (org-agenda-open "Open the interactive `*Org Agenda*` day view directly.")
      (org-agenda-list-todos "List open Org TODOs, including tasks without a scheduled date.")
      (org-agenda-tags "List Org headings matching a tag expression or Org query.")
      (org-agenda-text-search "Search the text of headings and their body across agenda files.")
      (org-capture "Capture a daily note, meeting note, new ID-node, node entry, or TODO.")
      (org-node-find "Find an Org ID-node by title or alias, or create a new timestamped node.")
      (org-node-insert-link "Insert an `[[id:...][...]]` link to an Org node at point.")
      (org-node-backlinks "Show all Org backlinks pointing to the current heading or file `:ID:`.")
      (org-node-visit-random "Jump to a random Org ID-node in the `org-mem` index.")
      (org-node-grep "Search text across all Org files indexed by `org-mem`.")
      (org-search "Search Org headings using a tag or a Scheme query predicate.")
      (org-open-meeting-link "Open a meeting link in the current Org entry."))
    (modes
      (org-mode "Outline-based notes management and organizer."
        #:parent text-mode
        #:files (".org")))
    (keys
      (emacs
        (prefix "C-c o" "open")
        (prefix "C-c n" "notes")
        (prefix "C-c N" "org-node")
        ("C-c o A" org-agenda-open)
        ("C-c n a" org-agenda)
        ("C-c n t" org-agenda-list-todos)
        ("C-c n m" org-agenda-tags)
        ("C-c n v" org-agenda-text-search)
        ("C-c X" org-capture)
        ("C-c N f" org-node-find)
        ("C-c N i" org-node-insert-link)
        ("C-c N b" org-node-backlinks)
        ("C-c N r" org-node-visit-random)
        ("C-c N g" org-node-grep)
        ("C-c N s" org-search))
      (modal
        (prefix "SPC o" "open")
        (prefix "SPC n" "notes")
        (prefix "SPC N" "org-node")
        ("SPC o A" org-agenda-open)
        ("SPC n a" org-agenda)
        ("SPC n t" org-agenda-list-todos)
        ("SPC n m" org-agenda-tags)
        ("SPC n v" org-agenda-text-search)
        ("SPC X" org-capture)
        ("SPC N f" org-node-find)
        ("SPC N i" org-node-insert-link)
        ("SPC N b" org-node-backlinks)
        ("SPC N r" org-node-visit-random)
        ("SPC N g" org-node-grep)
        ("SPC N s" org-search)))))
