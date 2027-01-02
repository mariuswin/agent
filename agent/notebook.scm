;;; (agent notebook): briefs, tasks, the inbox, and the git history of ~/chats.
;;;
;;; A notebook is a folder under ~/chats that mirrors one of your folders:
;;;
;;;   brief.org     what matters now, one page at most; its #+RELATED: line
;;;                 names related projects, #+MODEL: the model of its chats,
;;;                 #+PRIVATE: t makes the notebook private
;;;   tasks.org     tasks, Org headings with TODO NEXT WAITING | DONE CANCELLED
;;;   inbox.org     notes from other notebooks (and from you): TODO until read
;;;   current.scm   the chat, one message per line
;;;   old/          archived chats
;;;   jobs/         background jobs started here
;;;
;;; All of them are plain files you may edit; the agent changes brief.org
;;; and tasks.org only where their text is as it last saw it.

(define-module (agent notebook)
  #:use-module (agent store)
  #:use-module (agent tools)
  #:use-module (agent providers)
  #:use-module (ice-9 match)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-11)
  #:export (current-notebook
            read-text write-text!
            org-keyword
            brief-file brief-text brief-related brief-model set-brief-model!
            notebook-effort effort-levels set-brief-effort!
            brief-max-lines brief-max-chars
            notebook-model-name notebook-private?
            notebook-name notebooks find-notebook
            brief-snapshot brief-message
            open-tasks
            inbox-new take-inbox! leave-note!
            notebook-edit!
            brief-stale?
            org-time
            commit-chats!))

;; The notebook of the running turn, for the notebook's tools.
(define current-notebook (make-parameter #f))

;;; Files

(define (read-text file)
  (if (file-exists? file)
      (call-with-input-file file get-string-all #:encoding "UTF-8")
      ""))

(define (write-text! file text)
  "Write TEXT to FILE through a temporary file, so it is never half written.
FILE keeps its permissions (a script a job edits still runs)."
  (mkdir-p (dirname file))
  ;; A job can already have a file or link called FILE.tmp. Create our
  ;; own file beside the destination, private until the write succeeds.
  (let* ((old (false-if-exception (stat file)))
         (tmp (string-append (dirname file) "/.schemer-XXXXXX"))
         (port (mkstemp! tmp "we")))
    (dynamic-wind
      (const #t)
      (lambda ()
        (set-port-encoding! port "UTF-8")
        (display text port)
        (force-output port)
        (when old (chmod port (logand #o777 (stat:perms old))))
        (close-port port)
        (rename-file tmp file))
      (lambda ()
        (unless (port-closed? port) (close-port port))
        (false-if-exception (delete-file tmp))))))

(define (lines text) (string-split text #\newline))

(define (org-time)
  (strftime "[%Y-%m-%d %a %H:%M]" (localtime (current-time))))

(define (org-keyword text key)
  "The value of #+KEY: (or a plain KEY: line among the first lines) in
TEXT, or #f."
  (let ((rx (make-regexp (string-append "^(#\\+)?" key ":[ \t]*(.*)$") regexp/icase)))
    (let loop ((ls (lines text)) (n 0))
      (cond ((or (null? ls) (> n 30)) #f)
            ((regexp-exec rx (car ls))
             => (lambda (m) (string-trim-both (match:substring m 2))))
            (else (loop (cdr ls) (1+ n)))))))

;;; Briefs

;; One page.
(define brief-max-lines (make-parameter 60))
(define brief-max-chars (make-parameter 5000))

(define (brief-file notebook) (string-append notebook "/brief.org"))
(define (brief-text notebook) (read-text (brief-file notebook)))

(define (split-names s)
  (filter (lambda (n) (not (string-null? n)))
          (map string-trim-both (string-split (string-map (lambda (c) (if (char=? c #\,) #\space c)) s)
                                              #\space))))

(define (brief-related notebook)
  "The names on the brief's #+RELATED: line."
  (let ((v (org-keyword (brief-text notebook) "RELATED")))
    (if v (split-names v) '())))

(define (brief-model notebook)
  "The model named on the brief's #+MODEL: line, or #f."
  (let ((v (org-keyword (brief-text notebook) "MODEL")))
    (and v (not (string-null? v)) v)))

(define effort-levels '("none" "minimal" "low" "medium" "high" "xhigh"))

(define (notebook-effort notebook)
  "A concrete Responses effort, or #f to omit reasoning.effort."
  (let* ((level (string-downcase (or (org-keyword (brief-text notebook) "EFFORT") "")))
         (global (string-downcase (or (getenv "AGENT_EFFORT") ""))))
    (cond ((member level effort-levels) level)
          ((string=? level "default") #f)
          ((member global effort-levels) global)
          (else #f))))

(define (set-brief-effort! notebook level)
  (unless (member level (cons* "inherit" "default" effort-levels))
    (error "unknown reasoning effort" level))
  (set-brief-keyword! notebook "EFFORT" level))

(define (set-brief-model! notebook name)
  (set-brief-keyword! notebook "MODEL" name))

(define (set-brief-keyword! notebook key name)
  (let* ((text (brief-text notebook))
         (ls (if (string-null? text) '() (lines text)))
         (rx (make-regexp (string-append "^(#\\+)?" key ":") regexp/icase))
         (line (string-append "#+" key ": " name)))
    (write-text!
     (brief-file notebook)
     (string-join
      (cond ((any (lambda (l) (regexp-exec rx l)) ls)
             (map (lambda (l) (if (regexp-exec rx l) line l)) ls))
            ((null? ls)
             (list (string-append "#+TITLE: " (notebook-name notebook)) line ""))
            (else
             ;; After the keyword lines at the top.
             (let-values (((head tail) (span (lambda (l) (string-prefix? "#+" l)) ls)))
               (append head (list line) tail))))
      "\n"))))

(define (notebook-name notebook)
  "The name a notebook goes by: its folder's last part (home for ~/chats)."
  (if (string=? notebook (chats-folder))
      "home"
      (basename notebook)))

(define skipped-folders '("old" "jobs" "results" "costs" ".git"))

(define (notebooks)
  "Every notebook under ~/chats: the folders with a brief, a chat or jobs."
  (let ((out '()))
    (let walk ((dir (chats-folder)) (depth 0))
      (when (or (file-exists? (string-append dir "/brief.org"))
                (file-exists? (string-append dir "/current.scm"))
                (file-exists? (string-append dir "/jobs")))
        (set! out (cons dir out)))
      (when (< depth 8)
        (for-each
         (lambda (name)
           (let ((p (string-append dir "/" name)))
             (unless (or (member name '("." ".."))
                         (member name skipped-folders)
                         (string-prefix? "." name))
               (when (eq? 'directory (false-if-exception (stat:type (lstat p))))
                 (walk p (1+ depth))))))
         (or (false-if-exception (scandir dir)) '()))))
    (sort out string<?)))

(define (find-notebook name)
  "The notebook NAME means: a folder (~ allowed) or a notebook's name.
Returns the notebook, or raises an error for the model."
  (let ((path (expand-home name)))
    (cond
     ((and (absolute-file-name? path) (file-exists? path) (file-is-directory? path))
      (notebook-folder path))
     (else
      (let ((matches (filter (lambda (nb) (string=? (notebook-name nb) name)) (notebooks))))
        (match matches
          ((nb) nb)
          (() (tool-error "There is no notebook named ~a; give the project's folder instead." name))
          (many (tool-error "~a is ambiguous: ~{~a~^, ~}; give the project's folder."
                            name (map notebook-project many)))))))))

(define (head-lines text n)
  ;; The first N lines of TEXT that say something (no #+ keywords).
  (let loop ((ls (lines text)) (acc '()))
    (cond ((or (null? ls) (= (length acc) n)) (reverse acc))
          ((or (string-null? (string-trim-both (car ls)))
               (string-prefix? "#+" (car ls))
               (string-match "^(Related|Model):" (car ls)))
           (loop (cdr ls) acc))
          (else (loop (cdr ls) (cons (car ls) acc))))))

(define brief-template
  "#+TITLE: NAME
#+RELATED:
* Goal
* State
* Decided
* Next
* Open")

(define* (brief-snapshot notebook #:key (private? (notebook-private? notebook)))
  "What a new chat starts from: where its notebook is, the brief, the open
tasks, and the first lines of the related projects' briefs. A chat that
is not private sees only the names of private projects."
  (let* ((brief (brief-text notebook))
         (project (notebook-project notebook))
         (tasks (open-tasks notebook))
         (related (brief-related notebook)))
    (string-join
     (filter
      identity
      (list
       (format #f "Folder: ~a. Its notebook: ~a (brief.org, tasks.org, inbox.org)."
               project notebook)
       (if (string-null? (string-trim-both brief))
           (string-append "There is no brief yet. If a brief is requested, use this form:\n"
                          (regexp-substitute/global #f "NAME" brief-template
                                                    'pre (notebook-name notebook) 'post))
           (string-append "The brief (brief.org):\n" (string-trim-right brief)))
       (and (pair? tasks)
            (string-append "Open tasks (tasks.org):\n"
                           (string-join (map (lambda (t) (string-append "- " t)) tasks) "\n")))
       (and (pair? related)
            (string-append
             "Related projects (the first lines of their briefs):\n"
             (string-join
              (map (lambda (name)
                     (let ((nb (false-if-exception (find-notebook name))))
                       (cond
                        ((not nb) (format #f "~a: no notebook yet" name))
                        ((and (not private?) (notebook-private? nb))
                         (format #f "~a (~a): private" name (notebook-project nb)))
                        (else
                         (let ((head (head-lines (brief-text nb) 5)))
                           (format #f "~a (~a):~a" name (notebook-project nb)
                                   (if (null? head)
                                       " no brief yet"
                                       (string-append "\n  " (string-join head "\n  ")))))))))
                   related)
              "\n")))))
     "\n\n")))

(define (brief-message notebook)
  "The first message of a new chat: the brief as it is now."
  `(brief (text . ,(brief-snapshot notebook))
          (time . ,(current-time))))

;;; The model

(define (notebook-private? notebook)
  "Whether NOTEBOOK is private: its folder is (AGENT_PRIVATE, private! in
Hubert), or its brief says #+PRIVATE: t."
  (or (private-folder? (notebook-project notebook))
      (brief-says-private? (brief-text notebook))))

(define (brief-says-private? text)
  (let ((v (org-keyword text "PRIVATE")))
    (and v (member (string-downcase v) '("t" "yes" "true")) #t)))

(define (notebook-model-name notebook)
  "The model NOTEBOOK's chats use: the trusted model in a private folder,
else the one on the brief's #+MODEL: line, else the default."
  (if (notebook-private? notebook)
      (trusted-model-name)
      (or (let ((m (brief-model notebook))) (and m (normalize-model-name m)))
          (default-model-name))))

;; A chat that is not private does not see private folders, nor their
;; notebooks, in the harness's own tools (read_file). A brief that says
;; #+PRIVATE: t makes its project's folder private too, with all in it.
(define (private-by-brief? path)
  (let ((home (home-folder)))
    (let loop ((dir path))
      (cond ((or (string=? dir home) (string=? dir "/") (string=? dir ".")) #f)
            ((brief-says-private? (brief-text (mirror dir))) #t)
            (else (loop (dirname dir)))))))

(define (private-path? path)
  (or (private-folder? path)
      (and (not (under? path (chats-folder))) (private-by-brief? path))
      (and (under? path (chats-folder))
           (let ((nb (notebook-folder (if (false-if-exception (file-is-directory? path))
                                          path (dirname path)))))
             (and (not (string=? nb (chats-folder))) (notebook-private? nb))))))

(set-extra-blocked!
 (lambda (path)
   (let ((nb (current-notebook)))
     (and nb (not (notebook-private? nb)) (private-path? path)))))

;;; Tasks

(define open-task-rx (make-regexp "^\\*+[ \t]+(TODO|NEXT|WAITING)[ \t]+(.*)$"))

(define (open-tasks notebook)
  "The headings of tasks.org that are TODO, NEXT or WAITING."
  (filter-map (lambda (l)
                (let ((m (regexp-exec open-task-rx l)))
                  (and m (string-append (match:substring m 1) " "
                                        (string-trim-both (match:substring m 2))))))
              (lines (read-text (string-append notebook "/tasks.org")))))

;;; The inbox

(define (inbox-file notebook) (string-append notebook "/inbox.org"))

(define new-note-rx (make-regexp "^\\*[ \t]+TODO[ \t]+(.*)$"))

(define (inbox-entries text)
  ;; ((index-of-heading . (title . body)) ...) for the TODO entries.
  (let loop ((ls (lines text)) (i 0) (acc '()) (cur #f))
    (define (close acc cur)
      (if cur
          (cons (list (car cur) (cadr cur)
                      (string-trim-both
                       (string-join
                        (remove (lambda (l) (string-match "^[ \t]*:[A-Za-z_]+:" l))
                                (reverse (cddr cur)))
                        "\n")))
                acc)
          acc))
    (cond
     ((null? ls) (reverse (close acc cur)))
     ((string-prefix? "* " (car ls))
      (let ((m (regexp-exec new-note-rx (car ls))))
        (loop (cdr ls) (1+ i) (close acc cur)
              (and m (list i (string-trim-both (match:substring m 1)))))))
     (cur (loop (cdr ls) (1+ i) acc (append (list (car cur) (cadr cur)) (cons (car ls) (cddr cur)))))
     (else (loop (cdr ls) (1+ i) acc #f)))))

(define (inbox-new notebook)
  "The unread notes in NOTEBOOK's inbox: a list of (title body)."
  (map cdr (inbox-entries (read-text (inbox-file notebook)))))

(define (take-inbox! notebook)
  "The unread notes as text for the next message, or #f; they are marked
DONE (with the time read) in inbox.org."
  (let* ((file (inbox-file notebook))
         (text (read-text file))
         (entries (inbox-entries text)))
    (and (pair? entries)
         (let* ((done (map car entries))
                (ls (lines text))
                (new (append-map
                      (lambda (l i)
                        (if (memv i done)
                            (list (regexp-substitute #f (regexp-exec new-note-rx l)
                                                     'pre "* DONE " 1 'post)
                                  (string-append "CLOSED: " (org-time)))
                            (list l)))
                      ls (iota (length ls)))))
           (write-text! file (string-join new "\n"))
           (string-append
            "Notes left for this notebook (inbox.org; now marked done):\n"
            (string-join
             (map (match-lambda
                    ((_ title body)
                     (string-append "- " title (if (string-null? body) "" (string-append "\n  " (string-join (lines body) "\n  "))))))
                  entries)
             "\n"))))))

(define* (leave-note! to text #:key (from (current-notebook))
                      (sender (if from (notebook-name from) "you")))
  "Leave TEXT as a note in notebook TO's inbox. Returns TO."
  (when (and from (notebook-private? from) (not (notebook-private? to)))
    (tool-error "This chat is private; its notes stay out of ~a, which is not." (notebook-name to)))
  (let* ((file (inbox-file to))
         (old (read-text file))
         (ls (lines (string-trim-both text)))
         (title (let ((t (car ls))) (if (> (string-length t) 80) (string-append (substring t 0 77) "...") t)))
         (body (if (> (string-length (car ls)) 80) ls (cdr ls)))
         (entry (string-join
                 (append
                  (list (string-append "* TODO " title)
                        ":PROPERTIES:"
                        (string-append ":FROM:     " sender)
                        (string-append ":CREATED:  " (org-time))
                        ":END:")
                  body)
                 "\n")))
    (write-text! file
                 (string-append
                  (if (string-null? old)
                      (string-append "#+TITLE: Inbox of " (notebook-name to) "\n")
                      (if (string-suffix? "\n" old) old (string-append old "\n")))
                  entry "\n"))
    to))

;;; Changing the notebook's files

(define (count-occurrences text part)
  (let loop ((start 0) (n 0))
    (let ((i (string-contains text part start)))
      (if i (loop (+ i (max 1 (string-length part))) (1+ n)) n))))

(define (notebook-edit! notebook file old new)
  "Replace OLD, which must occur once, with NEW in FILE (brief.org or
tasks.org) of NOTEBOOK; an empty OLD writes a new or empty file. Returns
a short note, or raises an error for the model."
  (unless (member file '("brief.org" "tasks.org"))
    (tool-error "edit-notebook changes brief.org or tasks.org, not ~a." file))
  (let* ((path (string-append notebook "/" file))
         (text (read-text path))
         (result
          (cond
           ((string-null? old)
            (unless (string-null? (string-trim-both text))
              (tool-error "~a is not empty; copy the text you change into old. It reads now:\n~a" file text))
            new)
           (else
            (match (count-occurrences text old)
              (1 (let ((i (string-contains text old)))
                   (string-append (substring text 0 i) new
                                  (substring text (+ i (string-length old))))))
              (0 (tool-error "old is not in ~a (the user may have changed it; their version wins). It reads now:\n~a" file text))
              (n (tool-error "old occurs ~a times in ~a; add lines around it." n file)))))))
    (when (and (string=? file "brief.org")
               (brief-says-private? text) (not (brief-says-private? result)))
      (tool-error "The brief's #+PRIVATE: line stays; only the user removes it."))
    (when (string=? file "brief.org")
      (let ((n (length (lines (string-trim-right result)))))
        (when (or (> n (brief-max-lines)) (> (string-length result) (brief-max-chars)))
          (tool-error "The brief would be ~a lines, ~a characters; it is one page at most (~a lines, ~a characters). Drop old items: the chats still hold them."
                      n (string-length result) (brief-max-lines) (brief-max-chars)))))
    (write-text! path result)
    (format #f "Changed ~a." file)))

(define (brief-stale? messages)
  "Whether work was done in MESSAGES after the brief last changed: a tool
call other than edit-notebook on brief.org since the last such edit."
  (let loop ((ms (reverse messages)))
    (match ms
      (() #f)
      ((m . rest)
       (let ((calls (if (eq? (car m) 'assistant) (or (assq-ref (cdr m) 'calls) '()) '())))
         (cond ((any (lambda (c) (and (string=? (assq-ref c 'name) "edit-notebook")
                                      (string-contains (or (assq-ref c 'args) "") "brief.org")))
                     calls)
                #f)
               ((pair? calls) #t)
               (else (loop rest))))))))

;;; The notebook's tools (kept beside Hubert's)

(define (arg args name)
  (let ((v (assoc-ref args name)))
    (if (or (not v) (eq? v 'null)) #f v)))

(define (need args name)
  (or (arg args name) (tool-error "~a is missing" name)))

(define-tool "edit-notebook"
  "Change this folder's notebook: FILE is brief.org (what matters now, one page at most: Goal, State, Decided, Next, Open) or tasks.org (Org headings: * TODO title, NEXT, WAITING, DONE). OLD must occur exactly once and is replaced with NEW; an empty OLD writes a new file. The user may have changed the file: their text wins, so change only what is out of date."
  '((type . "object")
    (properties . ((file . ((type . "string") (enum . #("brief.org" "tasks.org"))))
                   (old . ((type . "string")))
                   (new . ((type . "string")))))
    (required . #("file" "old" "new")))
  (lambda (args)
    (notebook-edit! (or (current-notebook) (tool-error "no notebook"))
                    (need args "file") (or (arg args "old") "") (or (arg args "new") "")))
  #:keep? #t)

(define-tool "leave-note"
  "Leave a note for another project's chat: it reads the note at its next turn. PROJECT is a notebook's name (the project folder's last part, as on the brief's #+RELATED: line) or the project's folder. TEXT: the first line is its title."
  '((type . "object")
    (properties . ((project . ((type . "string")))
                   (text . ((type . "string")))))
    (required . #("project" "text")))
  (lambda (args)
    (let ((to (find-notebook (need args "project"))))
      (when (equal? to (current-notebook))
        (tool-error "That is this notebook."))
      (leave-note! to (need args "text"))
      (format #f "Left the note in ~a/inbox.org." to)))
  #:keep? #t)

;;; History: ~/chats is a git repository

(define (quiet-git dir . args)
  ;; Runs git in DIR with its output thrown away (stdout may be the
  ;; protocol to Hubert). Returns #t when it succeeded.
  (zero? (status:exit-val
          (apply system* "sh" "-c" "cd \"$1\" && shift && exec git \"$@\" >/dev/null 2>&1"
                 "sh" dir args))))

(define backup-lock (make-mutex))

(define (commit-chats! message)
  "Make a local snapshot without requiring a global Git identity."
  (with-mutex backup-lock
    (let ((dir (chats-folder)))
      (when (file-exists? dir)
        (unless (file-exists? (string-append dir "/.git"))
          (quiet-git dir "init" "-q")
          (unless (file-exists? (string-append dir "/.gitignore"))
            (write-text! (string-append dir "/.gitignore")
                         "# Large tool results and transient state.\nresults/\n*.tmp\n.schemer-queue/\n")))
        ;; Never add a notebook to an enclosing repository on init failure.
        (and (file-exists? (string-append dir "/.git"))
             (quiet-git dir "add" "-A")
             (or (quiet-git dir "diff" "--cached" "--quiet" "--exit-code")
                 (apply quiet-git dir
                        (append
                         (if (and (quiet-git dir "var" "GIT_AUTHOR_IDENT")
                                  (quiet-git dir "var" "GIT_COMMITTER_IDENT"))
                             '()
                             '("-c" "user.name=Schemer" "-c" "user.email=schemer@localhost"))
                         (list "-c" "commit.gpgSign=false" "-c" "core.hooksPath=/dev/null"
                               "commit" "-q" "-m" message)))))))))
