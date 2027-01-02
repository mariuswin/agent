;;; hubert/agent.scm against Hubert's own Scheme, with the editor played
;;; by stubs (as in Hubert's scheme/tests/run.scm). HUBERT is Hubert's
;;; checkout (default ~/Sync/Code/hubert); without it only the offline Auto tests run.
;;; Run: guile --no-auto-compile -s tests/hubert.scm  (make check runs it)

(use-modules (srfi srfi-64) (ice-9 match))

(define hubert (or (getenv "HUBERT")
                   (string-append (or (getenv "HOME") "") "/Sync/Code/hubert")))
(define here (dirname (current-filename)))

(unless (zero? (system* "guile" "--no-auto-compile" "-s" (string-append here "/auto.scm"))) (exit 1))

(unless (file-exists? (string-append hubert "/scheme/hubert/core.scm"))
  (display "tests/hubert.scm: no Hubert checkout; Auto ran with stubs, skipping integration tests\n")
  (exit 0))

(define tmp (string-append (or (getenv "TMPDIR") "/tmp") "/schemer-hubert-test-" (number->string (getpid))))
(define home (string-append tmp "/home"))
(define (mkdir-p d) (unless (file-exists? d) (mkdir-p (dirname d)) (mkdir d)))
(define (write-file path text)
  (mkdir-p (dirname path))
  (call-with-output-file path (lambda (p) (display text p))))

(write-file (string-append home "/chats/code/alpha/brief.org")
            "#+TITLE: Alpha\n#+RELATED: beta, gamma\n* Goal\nMove the picker.\n")
(write-file (string-append home "/chats/notes/brief.org")
            "#+TITLE: Notes\n#+PRIVATE: t\n* Goal\nAnother secret.\n")
(write-file (string-append home "/chats/health/brief.org")
            "#+TITLE: Health\n* Goal\nSecret test phrase.\n")

;; The editor, played by stubs.
(define requests '())
(define sent '())                       ; what went to the harness
(define (%request d)
  (set! requests (cons d requests))
  (when (eq? (car d) 'process-send)
    (set! sent (cons (call-with-input-string (caddr d) read) sent))))
(define (%query q)
  (case (car q)
    ((home) home)
    ((buffer-text) (and (string-suffix? "/unsaved" (cadr q))
                        (if (pair? (cddr q)) (list (caddr q) "draft") "draft")))
    ((current-directory) (string-append home "/code/alpha"))
    ((project-root) (string-append home "/code/alpha"))
    ((editor-context) `((file ,(string-append home "/code/alpha/a.scm")) (name "a.scm")))
    (else #f)))
(define (%log s) #t)
(define (%set-keymaps d) #t)
(define (hubert-condition->string c)
  (call-with-output-string (lambda (p) (write c p))))

(for-each (lambda (f) (load (string-append hubert "/scheme/hubert/" f)))
          '("core.scm" "kinds.scm" "ai.scm" "keys.scm" "ui.scm"))
(load (string-append here "/../hubert/agent.scm"))

(test-begin "hubert")
(unsetenv "AGENT_CHATS")
(test-equal "home notebook" (string-append home "/chats") (agent-chats-folder))
(setenv "AGENT_CHATS" (string-append tmp "/separate"))
(test-equal "isolated notebook" (string-append tmp "/separate") (agent-chats-folder))
(unsetenv "AGENT_CHATS")
(set-option! 'agent-session "work")
(test-assert "named session preserves provider settings"
  (let ((cmd (agent-default-command)))
    (and (member "AGENT_TRUSTED_MODEL=redpill" cmd)
         (equal? (member "schemer" cmd) '("schemer" "--serve" "work")))))
(set-option! 'agent-session "main")
(test-equal "the installed command always uses the session engine"
  '("schemer" "--serve" "main") (member "schemer" (agent-default-command)))

(test-group "the command that starts the harness"
  (set-option! 'agent-model "zai/glm-5.1")
  (set-option! 'agent-monthly-limit 50)
  (private! "~/health")
  (let ((cmd (agent-default-command)))
    (test-assert "the model" (member "AGENT_MODEL=zai/glm-5.1" cmd))
    (test-assert "the limit" (member "AGENT_MONTHLY_LIMIT=50" cmd))
    (test-assert "the private folders" (member (string-append "AGENT_PRIVATE=" home "/health") cmd))))

(test-group "agent-effort"
  (let ((original pick) (before sent) (answer #f) (items #f))
    (dynamic-wind
      (lambda ()
        (set! pick (lambda (title key choices)
                     (set! items choices) answer)))
      (lambda ()
        (test-equal "no free-text prompt" '() (command-params (find-command 'agent-effort)))
        (agent-effort)
        (test-equal "cancel sends nothing" before sent)
        (test-equal "all choices" '("inherit" "default" "none" "minimal" "low" "medium" "high" "xhigh")
                    (map (lambda (item) (vector-ref item 1)) items))
        (set! answer "high")
        (agent-effort)
        (test-equal "send selected effort" (list 'effort "high" (cons 'editor (editor-context))) (car sent)))
      (lambda () (set! pick original)))))

(test-group "agent-model"
  (agent-model "ollama/qwen3")
  (match (car sent)
    (('model name ('editor . ctx))
     (test-equal "goes to the harness with the folder" "ollama/qwen3" name))
    (other (test-assert "goes to the harness" #f))))

(test-group "the page"
  (define page "")
  (define (%append! t) (set! page (string-append page t)))
  (set! output-append (lambda (name text) (%append! text)))
  (set! output-take-input (lambda (name) (%append! "a question") "a question"))
  (define (events . es)
    ;; What a turn writes, after its question.
    (agent-send-input)
    (set! page "")
    (for-each agent-event es)
    page)
  (set! requests '())
  (agent-page!)
  (test-assert "is Markdown" (member '(output-type "*agent*" "agent.md") requests))
  (test-equal "starts with the prompt" "> " page)
  (let ((original output-typed))
    (set! output-typed (lambda (_) (list "draft" 5)))
    (set! requests (list))
    (agent-page!)
    (test-equal "preserve an existing draft" (list) requests)
    (set! output-typed (lambda (_) #f))
    (set! page "")
    (agent-page!)
    (test-assert "enable input on a reopened page" (member (quote (output-input "*agent*")) requests))
    (test-equal "prompt in another window" "> " page)
    (set! output-typed original))
  (set! agent-view-stale? #f)
  (agent-send-input)
  (test-equal "a blank line after the question" "> a question\n\n" page)
  (test-equal "tool calls are lines of code, set off by blank lines"
    (string-append "Let me see.\n\n`read-file ~/a.md`\n`propose-edit ~/a.md`\n\nDone.\n\n> ")
    (events '(text "Let me ") '(text "see.")
            `(tool "read-file" ,(format "{\"path\": \"~a/a.md\"}" home))
            `(tool "propose-edit" ,(format "{\"old\": \"| `x` |\", \"path\":\"~a/a.md\"}" home))
            '(text "Done.") '(done)))
  (test-equal "requested range distinguishes successive reads"
    "`read-file a offset=76 limit=59`"
    (agent-tool-line "read-file" "{\"path\": \"a\", \"limit\":59, \"offset\": 76}"))
  (test-equal "tail offset"
    "`read-file b offset=-12`"
    (agent-tool-line "read-file" "{\"offset\":\"-12\",\"path\":\"b\"}"))
  (test-equal "budget notice closes the turn normally"
    "Done.\n\n[Tool budget reached.]\n\n> "
    (events '(text "Done.") '(done "Tool budget reached.")))
  (test-equal "arguments without a path are cut short, without backticks"
    (string-append "`q " (make-string 80 #\') "…`")
    (agent-tool-line "q" (make-string 200 #\`)))
  (test-equal "a table keeps its lines"
    "| a |\n|---|\n| 1 |\n\n> "
    (events '(text "| a |\n|-") '(text "--|\n| 1 |\n") '(done)))
  (test-equal "a code block cut off is ended before the prompt"
    "````scheme\n(foo\n````\n\n[stopped]\n\n> "
    (events '(text "````sch") '(text "eme\n(foo") '(stopped)))
  (test-equal "and one that is whole is left alone"
    "```\n$$\n```\n\n> "
    (events '(text "```\n$$\n```") '(done)))
  (test-equal "so is an open formula" "$$\nx + y\n$$\n\n[stopped: no]\n\n> "
    (events '(text "$$\nx + y\n") '(error "no")))
  (test-equal "a formula on one line is not open" "$$x$$\n\n> "
    (events '(text "$$x$$") '(done)))
  (test-equal "LaTeX's brackets too" "\\[\na\n\\]\n\n> "
    (events '(text "\\[\na") '(done))))

(test-group "the status line"
  (agent-event '(status (model . "zai/glm-5.1") (tokens . 12345) (cost . 0.04) (cost-known . #t)
                        (month . 3.5) (limit . 50) (jobs . 0) (private . #f)))
  (test-equal "model, size, cost, month" "glm-5.1 12k $0.04 month $3.50/50"
    ((cdr (assq 'agent *status-segments*))))
  (agent-event '(status (model . "redpill/phala/x") (tokens . 0) (cost . 0) (cost-known . #t)
                        (limit . #f) (jobs . 2) (private . #t)))
  (test-equal "private, jobs" "phala/x (private) jobs 2" ((cdr (assq 'agent *status-segments*)))))

(test-group "the brief kind"
  (test-equal "finds briefs" '("Alpha")
    (map title (q 'brief "picker")))
  (test-equal "their related projects" '("beta" "gamma")
    (record-ref (car (q 'brief "Alpha")) 'related))
  (parameterize ((agent-call? #t))
    (test-equal "a chat that is not private does not find private briefs" '()
      (q 'brief "Secret"))
    (test-equal "neither by name" '()
      (map title (q 'brief (lambda (r) (record-ref r 'private)))))
    (test-equal "nor one that says #+PRIVATE: t" '() (q 'brief "Another secret"))
    (test-assert "nor read them"
      (agent-blocked-path? (string-append home "/chats/notes/brief.org")))
    (test-assert "nor a private folder's files"
      (agent-blocked-path? (string-append home "/health/2026/x.txt")))
    (test-assert "other files it may"
      (not (agent-blocked-path? (string-append home "/chats/code/alpha/brief.org")))))
  (agent-event '(chat "/n" #t))
  (parameterize ((agent-call? #t))
    (test-equal "a private chat finds them by name" '("health" "notes")
      (sort (map title (q 'brief (lambda (r) (record-ref r 'private)))) string<?))
    (test-assert "and reads them"
      (not (agent-blocked-path? (string-append home "/health/2026/x.txt")))))
  (agent-event '(chat "/n" #f)))

(write-file (string-append home "/chats/code/alpha/jobs/20261229-1-fix/job.org")
            "#+TITLE: Fix the preview\n#+STATE: done\n#+FOLDER: /x\n* Task\nFix it.\n")

(test-group "a new chat"
  (define page "")
  (set! output-append (lambda (name text) (set! page (string-append page text))))
  (agent-new-chat)
  (test-equal "asks the harness for one" 'new-chat (caar sent))
  (set! agent-busy? #t)
  (let ((before (length sent)))
    (agent-new-chat)
    (test-equal "not while a turn runs" before (length sent)))
  (set! agent-busy? #f)
  (agent-event '(new-chat "/n"))
  (test-assert "the page shows where it starts" (string-suffix? "[new chat, from the brief]\n\n> " page)))

(test-group "jobs"
  (test-equal "are a kind" '(("Fix the preview" . "done"))
    (map (lambda (r) (cons (title r) (record-ref r 'state))) (q 'job)))
  (agent-start-job "Fix the preview" "the tests pass" "make check")
  (test-equal "start one" '(job (task . "Fix the preview") (done-when . "the tests pass") (check . "make check"))
    (list-head (car sent) 4))
  (test-equal "without an environment Hubert has not loaded" #f (assq 'environment (cdar sent)))
  (let ((context editor-context))
    (set! editor-context (lambda () '((file "/x/a.scm"))))
    (module-define! (current-module) 'known-environment (lambda (path) (and (string=? path "/x/a.scm") '("CC=gcc"))))
    (agent-start-job "Fix the preview" "the tests pass" "make check")
    (test-equal "with the project's own when it has" '(environment "CC=gcc") (assq 'environment (cdar sent)))
    (module-define! (current-module) 'known-environment (lambda (path) #f))
    (set! editor-context context))
  (let ((proposed '()))
    (set! propose (lambda (path old new)
                    (set! proposed (cons path proposed))
                    (if (string=? old "missing") "OLD does not occur" 1)))
    (agent-event '(proposals "/j" (("/p/a" "x" "y") ("/p/b" "missing" "z")) ("delete c by hand")))
    (test-equal "accepting proposes each change" '("/p/b" "/p/a") proposed)
    (let ((by '()))
      (module-define! (current-module) 'propose-for-agent (lambda (path old new) (set! by (cons path by)) 1))
      (agent-event '(proposals "/j" (("/p/c" "x" "y")) ()))
      (test-equal "through Hubert's question about #:ai" '("/p/c") by)
      (set! sent (cdr sent)))
    (test-equal "and says which did not fit" '(job-accepted "/j" ("/p/b: OLD does not occur"))
      (car sent))))

(test-group "the status follows what you look at"
  (set! agent-running? #t)
  (set! sent '())
  (run-hook 'current-changed (string-append home "/code/beta/x.scm"))
  (test-equal "asks for the new folder's status"
    `(status (editor (folder ,(string-append home "/code/alpha"))))
    (car sent))
  (run-hook 'current-changed "*agenda*")
  (test-equal "a buffer without a file changes nothing" 1 (length sent))
  (run-hook 'current-changed (string-append home "/code/alpha/y.scm"))
  (test-equal "nor the same project" 1 (length sent))
  (set! agent-running? #f))

(test-group "disk paging handshake"
  (let ((path (string-append home "/code/alpha/log")))
    (define (read-result name . capability)
      (agent-event `(call 42 "read-file" (("path" . ,name)) ,@capability))
      (car sent))
    (write-file path "old client")
    (test-equal "old client" '(result 42 ok "old client") (read-result path))
    (test-equal "authorized disk path" (list 'result 42 'disk path) (read-result path 'disk-page 1))
    (test-equal "draft takes priority" '(result 42 buffer (3 "draft")) (read-result "unsaved" 'disk-page 3))
    (test-equal "path guard still applies" 'error (caddr (read-result "~/pass/bank" 'disk-page 1)))))

(test-group "Session page"
  (define page "")
  (set! output-append (lambda (_ text) (set! page (string-append page text))))
  (set-option! 'agent-session "work")
  (set! output-typed (lambda (_) '("draft" 2)))
  (set! agent-busy? #f)
  (set! agent-view 7)
  (set! agent-pending-editor '())
  (set! requests '())
  (set! page "")
  (agent-event '(history 6 "/stale" "work" ((user "stale")) ()))
  (test-equal "ignore old history response" "" page)
  (agent-event '(history 7 "/alpha" "work" ((user "question") (assistant "answer")) (("A" "build"))))
  (test-assert "visible conversation" (string-contains page "> question\n\nanswer"))
  (test-assert "pending job" (string-contains page "[running A] build"))
  (test-assert "restore draft and cursor" (member '(output-set-input "*agent*" "draft" 2) requests))
  (set! page "")
  (set! requests '())
  (agent-event '(job-update 6 "wrong" finished "wrong project"))
  (agent-event '(job-update 7 "A" finished "build passed"))
  (test-equal "only matching jobs" "\nbuild passed\n\n> " page)
  (test-assert "no focus or draft changes"
    (not (any (lambda (req) (memq (car req) '(output-clear output-set-input output-buffer))) requests)))
  (set! agent-view 8)
  (agent-event '(history 8 "/beta" "work" () ()))
  (test-assert "private draft stays behind" (member '(output-set-input "*agent*" "" 0) requests))
  (set! requests '())
  (set! agent-view 9)
  (agent-event '(history 9 "/alpha" "work" () ()))
  (test-assert "return restores draft" (member '(output-set-input "*agent*" "draft" 2) requests))
  (set! agent-busy? #t)
  (agent-event '(job-update 9 "secret" finished "alpha result"))
  (agent-restart)
  (set! requests '())
  (set! page "")
  (set! output-typed (lambda (_) '("alpha only" 4)))
  (set! agent-view 10)
  (agent-event '(history 10 "/gamma" "work" ((user "gamma question")) ()))
  (agent-event '(done))
  (test-assert "restart keeps the draft with its original notebook"
    (member '(output-set-input "*agent*" "" 0) requests))
  (test-assert "deferred results never cross a restart" (not (string-contains page "alpha result")))
  (set! agent-view 11)
  (set! output-typed (lambda (_) '("" 0)))
  (set! requests '())
  (agent-event '(history 11 "/alpha" "work" () ()))
  (test-assert "return gets latest draft after restart"
    (member '(output-set-input "*agent*" "alpha only" 4) requests)))

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "hubert")
(system* "rm" "-rf" tmp)
(exit (zero? failures))
