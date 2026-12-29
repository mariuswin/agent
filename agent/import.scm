;;; (agent import): the first briefs, once, from pi-one.
;;;
;;;   agent --import-pi [--dry-run] [HUB]       HUB defaults to ~/.pi/hub
;;;
;;; For each of pi-one's nodes with a folder (graph.sqlite), the notebook
;;; of that folder gets:
;;;
;;;   brief.org   from the node's summary (L1, split into Goal, State,
;;;               Decided, Next, Open), its decisions and preferences that
;;;               still hold, the last words of its newest session, and its
;;;               recent sessions; #+RELATED: from the graph's edges and
;;;               parents; #+PRIVATE: t for a private node
;;;   tasks.org   the open tasks of HUB/tasks/SLUG.org, as they are
;;;   inbox.org   notes for the node that were never delivered
;;;
;;; A file that exists is left alone, so running it again changes nothing.
;;; Nodes in one project share its notebook. A folder that is not a
;;; project gets a notebook of its own. The home node is left out: it was
;;; private, and the home notebook is not.

(define-module (agent import)
  #:use-module (agent store)
  #:use-module (agent notebook)
  #:use-module (json)
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 textual-ports)
  #:use-module (ice-9 binary-ports)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:export (import-pi
            split-summary org-open-tasks session-last-words import-notebook))

;;; Reading the graph

(define-syntax-rule (false-if-exception* expr default)
  (catch #t (lambda () expr) (lambda _ default)))

(define (sql db query)
  "The rows of QUERY on sqlite file DB, as alists."
  (let* ((port (open-pipe* OPEN_READ "sqlite3" "-readonly" "-json" db query))
         (out (get-string-all port))
         (status (close-pipe port)))
    (unless (zero? (status:exit-val status))
      (error "sqlite3 failed on" db query))
    (if (string-null? (string-trim-both out))
        '()
        (vector->list (json-string->scm out)))))

(define (ref row key)
  (let ((v (assoc-ref row key)))
    (if (or (not v) (eq? v 'null)) #f v)))

;;; The summary

(define labels
  ;; Label in pi-one's summaries -> section of the brief.
  '(("Goal" . "Goal") ("State" . "State") ("Key outcomes" . "State") ("Outcomes" . "State")
    ("Key decisions" . "Decided") ("Decisions" . "Decided") ("Decided" . "Decided")
    ("Open next steps" . "Next") ("Next steps" . "Next") ("Next" . "Next")
    ("Open questions" . "Open") ("Open" . "Open")))

(define label-rx
  (make-regexp
   (string-append "(^|[.;] +)("
                  (string-join (map car labels) "|")
                  "):[ \t]*")))

(define (split-summary text)
  "TEXT (a summary such as \"Goal: ... State: ... Open: ...\") as a list of
(section . text), in the brief's order. Text before any label is State."
  (let loop ((start 0) (section "State") (acc '()))
    (let ((m (regexp-exec label-rx text start)))
      (if (not m)
          (finish (cons (cons section (substring text start)) acc))
          (loop (match:end m)
                (assoc-ref labels (match:substring m 2))
                (cons (cons section (string-append (substring text start (match:start m))
                                                   (if (string-null? (match:substring m 1)) "" ".")))
                      acc))))))

(define (finish parts)
  (let ((parts (filter (lambda (p) (not (string-null? (string-trim-both (cdr p))))) (reverse parts))))
    (filter-map
     (lambda (section)
       (let ((texts (filter-map (lambda (p) (and (string=? (car p) section) (string-trim-both (cdr p))))
                                parts)))
         (and (pair? texts) (cons section (string-join texts " ")))))
     '("Goal" "State" "Decided" "Next" "Open"))))

;;; Tasks

(define open-heading-rx (make-regexp "^\\*[ \t]+(TODO|NEXT|WAITING)[ \t]"))

(define (org-open-tasks text)
  "The header (#+ lines before the first heading) and the level-1 entries
of TEXT that are TODO, NEXT or WAITING, with everything under them; #f
when there are none."
  (let* ((ls (string-split text #\newline))
         (header (take-while (lambda (l) (not (string-prefix? "* " l))) ls))
         (rest (drop ls (length header))))
    (let loop ((ls rest) (keep? #f) (acc '()))
      (cond
       ((null? ls)
        (and (pair? acc)
             (string-append
              (string-join (filter (lambda (l) (string-prefix? "#+" l)) header) "\n")
              "\n\n"
              (string-trim-right (string-join (reverse acc) "\n"))
              "\n")))
       ((string-prefix? "* " (car ls))
        (let ((k (and (regexp-exec open-heading-rx (car ls)) #t)))
          (loop (cdr ls) k (if k (cons (car ls) acc) acc))))
       (keep? (loop (cdr ls) #t (cons (car ls) acc)))
       (else (loop (cdr ls) #f acc))))))

;;; Sessions

(define (file-tail file n)
  "The last N bytes of FILE as text (from a line start)."
  (call-with-input-file file
    (lambda (port)
      (let ((size (stat:size (stat file))))
        (when (> size n) (seek port (- size n) SEEK_SET))
        (let ((text (utf8->string* (get-bytevector-all port))))
          (if (> size n)
              (let ((i (string-index text #\newline)))
                (if i (substring text (1+ i)) text))
              text))))
    #:binary #t))

(define (utf8->string* bv)
  (if (eof-object? bv) ""
      (false-if-exception* (utf8->string bv) "")))

(define (assistant-text obj)
  ;; The text parts of an assistant message in a pi or Claude Code line.
  (let* ((msg (or (ref obj "message") obj))
         (role (and (pair? msg) (ref msg "role")))
         (content (and (pair? msg) (ref msg "content"))))
    (and (equal? role "assistant")
         (vector? content)
         (let ((texts (filter-map (lambda (part)
                                    (and (pair? part) (equal? (ref part "type") "text")
                                         (ref part "text")))
                                  (vector->list content))))
           (and (pair? texts) (string-join texts "\n"))))))

(define (session-last-words file)
  "The last longer text the assistant wrote in session FILE (JSON lines),
or #f."
  (and (file-exists? file)
       (let* ((lines (reverse (string-split (file-tail file 3000000) #\newline))))
         (let loop ((ls lines) (fallback #f))
           (if (null? ls)
               fallback
               (let* ((obj (false-if-exception* (json-string->scm (car ls)) #f))
                      (text (and (pair? obj) (assistant-text obj))))
                 (cond ((and text (> (string-length text) 300)) text)
                       (else (loop (cdr ls) (or fallback text))))))))))

(define (cut-lines text max-lines max-chars)
  (let* ((ls (filter (lambda (l) (not (string-null? (string-trim-both l))))
                     (string-split text #\newline)))
         (ls (if (> (length ls) max-lines) (append (list-head ls max-lines) '("...")) ls))
         (t (string-join ls "\n")))
    (if (> (string-length t) max-chars) (string-append (substring t 0 max-chars) "...") t)))

(define (org-escape-heading text)
  ;; Lines of quoted text must not start Org headings.
  (string-join (map (lambda (l) (if (string-prefix? "*" l) (string-append " " l) l))
                    (string-split text #\newline))
               "\n"))

;;; Which notebook

(define (git-top dir home)
  (let loop ((d dir))
    (cond ((or (string=? d home) (string=? d "/")) #f)
          ((file-exists? (string-append d "/.git")) d)
          (else (loop (dirname d))))))

(define (import-notebook cwd)
  "The notebook a node with folder CWD goes into: its project's, or a
notebook of the folder's own when it is not in a project."
  (let ((home (home-folder))
        (dir (or (false-if-exception (canonicalize-path cwd)) cwd)))
    (mirror (or (git-top dir home) dir))))

;;; Writing

(define (date-of iso) (if (and iso (>= (string-length iso) 10)) (substring iso 0 10) "?"))

(define (capitalize text)
  (if (string-null? text) text
      (string-append (string (char-upcase (string-ref text 0))) (substring text 1))))

(define (brief-for nb main others related private? items sessions last-words)
  (let* ((sections (split-summary (or (ref main "summary_l1") (ref main "summary_l0") "")))
         (decided (filter-map (lambda (i)
                                (let ((t (ref i "text")))
                                  (and t (string-append "- " (cut-lines t 1 240)))))
                              (list-head items (min 6 (length items)))))
         (section (lambda (name)
                    (let ((text (assoc-ref sections name))
                          (extra (if (string=? name "Decided") decided '())))
                      (and (or text (pair? extra))
                           (string-join
                            (append (list (string-append "* " name))
                                    (if text (list (capitalize (cut-lines text 12 1400))) '())
                                    extra)
                            "\n"))))))
    (string-join
     (filter
      identity
      (append
       (list (string-append "#+TITLE: " (notebook-name nb))
             (string-append "#+RELATED: " (string-join related ", "))
             (and private? "#+PRIVATE: t")
             (string-append "#+IMPORTED: from pi-one's node " (ref main "slug")
                            ", " (strftime "%Y-%m-%d" (localtime (current-time)))))
       (map section '("Goal" "State" "Decided" "Next" "Open"))
       (list
        (and (pair? others)
             (string-join
              (cons "* Also here"
                    (map (lambda (o) (string-append "- " (ref o "slug") ": "
                                                    (cut-lines (or (ref o "summary_l0") "") 2 300)))
                         others))
              "\n"))
        (and last-words
             (string-append "* Last session (" (date-of (ref (car sessions) "updated_at")) ")\n"
                            (org-escape-heading (cut-lines last-words 10 1200))))
        (and (pair? sessions)
             (string-join
              (cons "* Sessions"
                    (map (lambda (s)
                           (format #f "- ~a ~a: ~a (~a messages) [[file:~a]]"
                                   (date-of (ref s "updated_at")) (ref s "tool")
                                   (cut-lines (or (ref s "title") (ref s "first_prompt") "") 1 70)
                                   (or (ref s "messages") 0) (ref s "path")))
                         sessions))
              "\n")))))
     "\n")))

(define (trim-to-page text)
  ;; One page: the lines past the limit go (the sessions come last).
  (let ((ls (string-split text #\newline)))
    (string-join (if (> (length ls) (brief-max-lines)) (list-head ls (brief-max-lines)) ls) "\n")))

(define* (import-pi #:key (hub (string-append (home-folder) "/.pi/hub")) dry-run?
                    (say (lambda (fmt . args) (apply format #t fmt args) (newline))))
  "Write the first briefs, tasks and inboxes from pi-one's HUB. Returns the
list of notebooks written."
  (let* ((db (string-append hub "/graph.sqlite"))
         (nodes (sql db "select * from node where cwd is not null and status <> 'archived' and merged_into is null order by last_active desc"))
         (by-id (map (lambda (n) (cons (ref n "id") n)) nodes))
         (edges (sql db "select from_id, to_id from edge"))
         (home (home-folder))
         (written '()))
    (define (notebook-of n) (import-notebook (ref n "cwd")))
    (define groups
      ;; notebook -> nodes, most recently active first
      (fold (lambda (n acc)
              (let ((nb (notebook-of n)))
                (if (assoc nb acc)
                    (map (lambda (e) (if (equal? (car e) nb) (append e (list n)) e)) acc)
                    (append acc (list (list nb n))))))
            '()
            (filter (lambda (n)
                      (let ((cwd (ref n "cwd")))
                        (cond ((string=? cwd home)
                               (say "skip ~a: the home folder (its node was private)" (ref n "slug")) #f)
                              ((not (file-exists? cwd))
                               (say "skip ~a: ~a is gone" (ref n "slug") cwd) #f)
                              (else #t))))
                    nodes)))
    (define (related-of members nb private?)
      (let* ((ids (map (lambda (n) (ref n "id")) members))
             (others (append
                      (filter-map (lambda (e)
                                    (cond ((member (ref e "from_id") ids) (ref e "to_id"))
                                          ((member (ref e "to_id") ids) (ref e "from_id"))
                                          (else #f)))
                                  edges)
                      (filter-map (lambda (n) (ref n "parent_id")) members)
                      (filter-map (lambda (n) (and (member (ref n "parent_id") ids) (ref n "id")))
                                  nodes)
                      ;; Projects the summaries name.
                      (let ((text (string-join (filter-map (lambda (n) (or (ref n "summary_l2") (ref n "summary_l1")))
                                                           members)
                                               " ")))
                        (filter-map (lambda (n)
                                      (let ((slug (ref n "slug")))
                                        (and (>= (string-length slug) 4)
                                             (equal? (ref n "kind") "coding")
                                             (not (member (ref n "id") ids))
                                             (regexp-exec (make-regexp (string-append "(^|[^a-z0-9-])"
                                                                                      (regexp-quote slug)
                                                                                      "($|[^a-z0-9-])")
                                                                       regexp/icase)
                                                          text)
                                             (ref n "id"))))
                                    nodes))))
             (names (filter-map
                     (lambda (id)
                       (let ((n (assoc-ref by-id id)))
                         (and n (not (string=? (ref n "cwd") home))
                              (file-exists? (ref n "cwd"))
                              ;; A private project stays out of other briefs.
                              (or private? (not (eqv? 1 (ref n "private"))))
                              (let ((other (notebook-of n)))
                                (and (not (equal? other nb)) (notebook-name other))))))
                     others)))
        (delete-duplicates names)))
    (for-each
     (match-lambda
       ((nb main . others)
        (let* ((members (cons main others))
               (ids (map (lambda (n) (ref n "id")) members))
               (in-ids (string-join (map (lambda (i) (string-append "'" i "'")) ids) ","))
               (private? (any (lambda (n) (eqv? 1 (ref n "private"))) members))
               (items (sql db (string-append "select text from item where node_id in (" in-ids
                                             ") and kind in ('decision','preference') and superseded_by is null order by created_at desc")))
               (sessions (sql db (string-append "select * from session_source where node_id in (" in-ids
                                                ") order by updated_at desc limit 5")))
               (last-words (and (pair? sessions) (session-last-words (ref (car sessions) "path"))))
               (brief (trim-to-page (brief-for nb main others (related-of members nb private?) private? items
                                               sessions last-words)))
               (tasks (filter-map (lambda (n)
                                    (let ((f (string-append hub "/tasks/" (ref n "slug") ".org")))
                                      (and (file-exists? f) (org-open-tasks (read-text f)))))
                                  members))
               (notes (sql db (string-append "select * from node_note where node_id in (" in-ids
                                             ") and delivered_at is null order by created_at"))))
          (define (put! name text)
            (let ((file (string-append nb "/" name)))
              (cond ((file-exists? file) (say "keep ~a" file))
                    (dry-run? (say "would write ~a" file))
                    (else (write-text! file text) (say "wrote ~a" file)))))
          (put! "brief.org" (string-append brief "\n"))
          (when (pair? tasks)
            (put! "tasks.org" (string-join tasks "\n")))
          (when (pair? notes)
            (if (or dry-run? (file-exists? (string-append nb "/inbox.org")))
                (say "~a ~a/inbox.org: ~a notes" (if dry-run? "would write" "keep") nb (length notes))
                (begin
                  (for-each (lambda (note)
                              (leave-note! nb (ref note "text") #:from #f
                                           #:sender (or (ref note "sender") "pi-one")))
                            notes)
                  (say "wrote ~a/inbox.org: ~a notes" nb (length notes)))))
          (set! written (cons nb written)))))
     groups)
    (let ((private (delete-duplicates
                    (append
                     (filter-map (lambda (n) (and (eqv? 1 (ref n "private"))
                                                  (not (string=? (ref n "cwd") home))
                                                  (ref n "cwd")))
                                 nodes)
                     ;; pi-one's private folders
                     (let ((policy (string-append hub "/policy.json")))
                       (if (file-exists? policy)
                           (map expand-home
                                (vector->list (or (ref (call-with-input-file policy json->scm) "private") #())))
                           '()))))))
      (when (pair? private)
        (say "\nThe briefs of private nodes say #+PRIVATE: t. To keep these folders private (pi-one's private nodes and folders), add to init.scm:\n(private!~{ ~s~})"
             (map (lambda (p) (if (string-prefix? (string-append home "/") p)
                                  (string-append "~" (substring p (string-length home)))
                                  p))
                  private))))
    (unless dry-run?
      (commit-chats! "Import the first briefs from pi-one"))
    (reverse written)))
