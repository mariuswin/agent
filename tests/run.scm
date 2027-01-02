;;; The harness's tests: guile -L . tests/run.scm  (or make check)

(use-modules (srfi srfi-64)
             (ice-9 ftw)
             (ice-9 textual-ports)
             (ice-9 popen)
             (srfi srfi-1)
             (ice-9 match)
             (ice-9 rdelim)
             (ice-9 regex)
             (json)
             (agent store)
             (agent tools)
             (agent context)
             (agent model)
             (agent loop)
             (agent notebook)
             (agent providers)
             (agent costs)
             (agent import)
             (agent jobs)
             (srfi srfi-11)
             (tests mock))

(define tmp
  (let ((dir (string-append (or (getenv "TMPDIR") "/tmp") "/agent-test-"
                            (number->string (getpid)))))
    (mkdir-p dir)
    dir))

;; A home folder of our own, with a password store that must stay hidden.
(setenv "HOME" (string-append tmp "/home"))
(setenv "AGENT_CHATS" (string-append tmp "/home/chats"))
(mkdir-p (string-append tmp "/home/pass"))
(call-with-output-file (string-append tmp "/home/pass/bank")
  (lambda (p) (display "secret-password" p)))

;; Stand-ins for passage and secret-tool, so no test reaches a real key.
(define fake-bin (string-append tmp "/bin"))
(mkdir-p fake-bin)
(define (fake-program name script)
  (let ((file (string-append fake-bin "/" name)))
    (call-with-output-file file (lambda (p) (display script p)))
    (chmod file #o755)))
(fake-program "secret-tool" "#!/bin/sh\nexit 1\n")
(fake-program "passage" "#!/bin/sh\n[ \"$1\" = show ] && [ -f \"$PASSAGE_DIR/$2.age\" ] && echo key-from-passage-for-$2 && exit 0\nexit 1\n")
(setenv "PATH" (string-append fake-bin ":" (getenv "PATH")))
(for-each (lambda (v) (setenv v "Test")) '("GIT_AUTHOR_NAME" "GIT_COMMITTER_NAME"))
(for-each (lambda (v) (setenv v "test@example.org")) '("GIT_AUTHOR_EMAIL" "GIT_COMMITTER_EMAIL"))
(for-each unsetenv '("OPENAI_API_KEY" "OPENROUTER_API_KEY" "ZAI_API_KEY" "REDPILL_API_KEY"
                     "AGENT_PROVIDER" "AGENT_MODEL" "AGENT_BASE_URL" "AGENT_PRIVATE"
                     "AGENT_MONTHLY_LIMIT" "PASSAGE_DIR"))

(define (write-file name text)
  (let ((file (string-append tmp "/" name)))
    (mkdir-p (dirname file))
    (call-with-output-file file (lambda (p) (display text p)))
    file))

(define hello (write-file "hello.txt" "Hello from the test file.\nSecond line.\n"))

(define counter 0)
(define (fresh-chat-file)
  (set! counter (1+ counter))
  (string-append tmp "/chats/" (number->string counter) "/current.scm"))

(define* (model-for url #:key (idle-timeout 5))
  (make-openai-model #:name "test-model" #:key "test-key" #:base-url url
                     #:idle-timeout idle-timeout))

(define (input-items request) (vector->list (assoc-ref request "input")))

(define (outputs request)
  "The function_call_output items of REQUEST."
  (filter (lambda (item) (equal? (assoc-ref item "type") "function_call_output"))
          (input-items request)))

(define (roles chat) (map message-role (chat-messages chat)))

(test-begin "agent")

(test-group "the final check's PATH"
  (let* ((work (string-append tmp "/check-copy"))
         (notebook (string-append tmp "/check-notebook"))
         (bin (string-append work "/tools"))
         (make (write-file "check-copy/tools/make"
                           "#!/bin/sh\nprintf '%s\\n' \"$PATH\" \"$0 $*\"\nexit 17\n"))
         (profile (string-append tmp "/approved-profile")))
    (chmod make #o755)
    (symlink bin profile)
    (test-equal 0 (system* "git" "-C" work "init" "-q"))
    (test-equal 0 (system* "git" "-C" work "add" "tools/make"))
    (set-project-environment! notebook (list (string-append "PATH=:relative:" profile)))
    ((@@ (agent jobs) save-environment!) work notebook)
    (set-project-environment! notebook '()) ; the job uses its snapshot
    (let* ((result ((@@ (agent jobs) run-check!) notebook work "make check" 1))
           (lines (string-split (car result) #\newline))
           (dirs (string-split (car lines) #\:)))
      (test-equal "the fixture's failure reaches the report" 17 (cadr result))
      (test-assert "the check executed the approved make" (member (string-append make " check") lines))
      (test-equal "the approved profile comes first" bin (car dirs))
      (test-assert "no host-only, empty or relative PATH entries"
        (and (not (member fake-bin dirs)) (every absolute-file-name? dirs))))))

(test-group "reasoning effort"
  (let ((nb (string-append tmp "/effort")))
    (define (request)
      (parameterize ((reasoning-effort (notebook-effort nb)))
        ((@@ (agent model) request->openai) "test" '("" () ()))))
    (unsetenv "AGENT_EFFORT")
    (test-assert "omitted by default" (not (assq 'reasoning (request))))
    (setenv "AGENT_EFFORT" "low")
    (test-equal "environment" "low" (notebook-effort nb))
    (set-brief-model! nb "chatgpt/test")
    (set-brief-effort! nb "high")
    (test-equal "nested Responses field" '((effort . "high"))
      (assq-ref (request) 'reasoning))
    (test-equal "model unchanged" "chatgpt/test" (brief-model nb))
    (test-error "reject malformed level" #t (set-brief-effort! nb "bad"))
    (set-brief-effort! nb "default")
    (test-assert "can opt out of global" (not (assq 'reasoning (request))))
    (set-brief-effort! nb "inherit")
    (test-equal "inherit again" "low" (notebook-effort nb))
    (unsetenv "AGENT_EFFORT")))

;;; Store

(test-group "store"
  (let ((file (fresh-chat-file))
        (m (make-message 'user '((text . "line one\nline \"two\" ünïcode")))))
    (append-message! file m)
    (append-message! file (make-message 'tool '((id . "c") (output . "x"))))
    (test-equal "messages round-trip" (list m (make-message 'tool '((id . "c") (output . "x"))))
      (load-messages file))
    (call-with-output-file file
      (lambda (p)
        (write m p) (newline p)
        (display "(assistant (text . \"cut off" p)))
    (test-equal "a line cut off by a crash is ignored" (list m) (load-messages file))))

(test-group "notebooks"
  (let ((home (getenv "HOME")))
    (test-equal "outside a project: the home notebook"
      (getenv "AGENT_CHATS") (notebook-folder home))
    (let ((repo (string-append home "/projects/demo")))
      (mkdir-p (string-append repo "/src"))
      (system* "git" "init" "-q" repo)
      (test-equal "inside a project: the project's top folder"
        (string-append (getenv "AGENT_CHATS") "/projects/demo")
        (notebook-folder (string-append repo "/src"))))))

(test-group "pending calls"
  (let ((call (lambda (id) `((id . ,id) (name . "read_file") (args . "{}")))))
    (test-equal "none after a user message" '()
      (pending-calls (list (make-message 'user '((text . "hi"))))))
    (test-equal "the calls without results"
      (list (call "b"))
      (pending-calls (list (make-message 'assistant `((calls ,(call "a") ,(call "b"))))
                           (make-message 'tool '((id . "a") (output . "x"))))))))

;;; read_file

(define (long-text n) (string-concatenate (map (lambda (i) (format #f "line ~a of a long file\n" i)) (iota n 1))))

(define (read-on read)
  "Every line a model gets that reads (READ offset) and follows each
page's last line."
  (let loop ((offset #f) (acc '()) (pages 0))
    (let* ((page (read offset))
           (ls (string-split page #\newline))
           (m (string-match "read on with offset ([0-9]+)\\]$" (last ls)))
           (acc (append acc (if (string-prefix? "[lines " (last ls)) (drop-right ls 1) ls))))
      (when (> (string-length page) (* 4 (large-result-tokens)))
        (error "a page over the limit" (string-length page)))
      (if (and m (< pages 50))
          (loop (string->number (match:substring m 1)) acc (1+ pages))
          acc))))

(test-group "a page of a text"
  (test-equal "a short text is left as it is" "a\nb\n" (page-text "a\nb\n" #f #f))
  (test-equal "so is an empty one" "" (page-text "" #f #f))
  (test-equal "some of its lines" "b\n[lines 2-2 of 3; read on with offset 3]" (page-text "a\nb\nc\n" 2 1))
  (test-equal "to the end" "b\nc\n[lines 2-3 of 3]" (page-text "a\nb\nc\n" 2 #f))
  (test-equal "after the end is an error" 'error
    (catch #t (lambda () (page-text "a\nb\n" 3 #f)) (const 'error)))
  (test-equal "reading on gives every line once"
    (string-split (string-trim-right (long-text 2000)) #\newline)
    (read-on (lambda (offset) (page-text (long-text 2000) offset #f))))
  (test-assert "a limit that is too large is a page"
    (<= (string-length (page-text (long-text 2000) 1 5000)) 8000))
  (let ((page (page-text (string-append (make-string 9000 #\x) "\nend\n") #f #f)))
    (test-assert "a line longer than a page is cut off, and says so"
      (string-contains page "[line 1 is cut off; it has 9000 characters]"))
    (test-assert "and the next one can be read" (string-contains page "read on with offset 2"))))

(test-group "read_file"
  (test-equal "reads a file" '(ok . "Hello from the test file.\nSecond line.")
    (call-tool "read_file" (scm->json-string `((path . ,hello)))))
  (test-equal "reads part of a file" '(ok . "Second line.\n[lines 2-2 of 2]")
    (call-tool "read_file" (scm->json-string `((path . ,hello) (offset . 2) (limit . 1)))))
  (test-equal "numbers may come as strings" '(ok . "Second line.\n[lines 2-2 of 2]")
    (call-tool "read_file" (scm->json-string `((path . ,hello) (offset . "2")))))
  (test-equal "but must be numbers" 'error
    (car (call-tool "read_file" (scm->json-string `((path . ,hello) (offset . "two"))))))
  (test-equal "a missing file is an error for the model"
    'error (car (call-tool "read_file" "{\"path\":\"/nonexistent/file\"}")))
  (test-equal "a missing tool is an error for the model"
    'error (car (call-tool "write_file" "{}")))
  (test-equal "bad JSON is an error for the model"
    'error (car (call-tool "read_file" "{\"path\":")))
  (let ((r (call-tool "read_file" "{\"path\":\"~/pass/bank\"}")))
    (test-equal "~/pass is blocked" 'error (car r))
    (test-assert "the password stays hidden" (not (string-contains (cdr r) "secret"))))
  (symlink (string-append (getenv "HOME") "/pass/bank") (string-append tmp "/link"))
  (test-equal "~/pass is blocked through a symlink"
    'error (car (call-tool "read_file" (scm->json-string `((path . ,(string-append tmp "/link"))))))))

(test-group "bounded disk pages"
  (let* ((body (long-text 5000))
         (file (write-file "large.log" body)))
    (test-equal "cross a block without losing a line"
      (string-split (string-trim-right body) #\newline)
      (read-on (lambda (offset) (page-file file offset #f))))
    (test-equal "last lines without scanning from the start"
      "line 4999 of a long file\nline 5000 of a long file" (page-file file -2 #f))
    (test-error "past EOF" #t (page-file file 5001 1))
    (test-error "refuse devices" #t (page-file "/dev/zero" 1 1)))
  (let ((file (write-file "wide.log" (string-append (make-string 70000 #\λ) "\nα\nβ"))))
    (test-equal "UTF-8, no final newline" "α\nβ" (page-file file -2 #f))
    (test-equal "skip a very long line" "α\nβ\n[lines 2-3 of 3]" (page-file file 2 2))
    (test-assert "bound even a single line" (< (string-length (page-file file 1 1)) 8000))))

(test-group "rollover after progress messages"
  (let* ((question '(user (text . "What happened?") (context . "selection")))
         (answer '(assistant (text . "Done.") (usage . 42)))
         (messages (append (list question) (make-list 7 '(assistant (text . "Working"))) (list answer))))
    (test-equal "preserve the question and final answer, text only"
      '((user (text . "What happened?")) (assistant (text . "Done.")))
      ((@@ (agent loop) carry-over) messages 4))))

;;; The loop against a mock server

(parameterize ((retry-delays '(0 0 0)))

  (test-group "a question about a file"
    (with-mock (list (call-reply "read_file" `((path . ,hello)))
                     (text-reply "The file says hello."))
      (lambda (url requests)
        (let* ((chat (open-chat (model-for url) #:file (fresh-chat-file)))
               (shown '()))
          (add-user-message! chat "What does hello.txt say?")
          (test-equal "the answer" "The file says hello."
            (run-turn chat #:on-text (lambda (t) (set! shown (cons t shown)))))
          (test-equal "text is streamed as it arrives" '("The file s" "ays hello.")
            (reverse shown))
          (test-equal "the file's text goes to the model"
            "Hello from the test file.\nSecond line."
            (assoc-ref (car (outputs (second (requests)))) "output"))
          (let ((first-request (first (requests))))
            (test-equal "the request streams and stores nothing at OpenAI"
              '(#t #f) (list (assoc-ref first-request "stream")
                             (assoc-ref first-request "store")))
            (test-equal "the tool is offered" "read_file"
              (assoc-ref (vector-ref (assoc-ref first-request "tools") 0) "name")))
          (test-equal "every step is in the chat file"
            '(user assistant tool assistant) (map message-role (load-messages (chat-file chat))))))))

  (test-group "a lost connection"
    (with-mock (list (drop-reply (list (delta-event "The fi")))
                     (text-reply "The file says hello."))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url) #:file (fresh-chat-file)))
              (retries 0))
          (add-user-message! chat "What does hello.txt say?")
          (test-equal "the answer after the retry" "The file says hello."
            (run-turn chat #:on-retry (lambda _ (set! retries (1+ retries)))))
          (test-equal "one retry" 1 retries)
          (test-equal "one reply in the chat" '(user assistant) (roles chat))))))

  (test-group "a stalled connection"
    (with-mock (list (stall-reply (list (delta-event "The fi")) 2)
                     (text-reply "Done."))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url #:idle-timeout 3/2) #:file (fresh-chat-file))))
          (add-user-message! chat "Hi")
          (test-equal "the watchdog ends the stalled read" "Done." (run-turn chat))))))

  (test-group "rate limits"
    (with-mock (list (status-reply 429 "{\"error\":{\"message\":\"slow down\"}}")
                     (text-reply "Done."))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url) #:file (fresh-chat-file))))
          (add-user-message! chat "Hi")
          (test-equal "429 is tried again" "Done." (run-turn chat))))))

  (test-group "giving up and continuing"
    (let ((file (fresh-chat-file)))
      (with-mock (list (drop-reply '()) (drop-reply '()) (drop-reply '()) (drop-reply '()))
        (lambda (url requests)
          (let ((chat (open-chat (model-for url) #:file file)))
            (add-user-message! chat "What does hello.txt say?")
            (test-assert "after three retries the turn stops with an error"
              (catch #t (lambda () (run-turn chat) #f)
                (lambda (key . args)
                  (and (pair? args) (model-error? (car args))))))
            (test-equal "four tries in all" 4 (length (requests))))))
      (with-mock (list (text-reply "The file says hello."))
        (lambda (url requests)
          (let ((chat (open-chat (model-for url) #:file file)))
            (test-equal "a new run continues the saved chat" "The file says hello."
              (run-turn chat))
            (test-equal "the question was sent again"
              "What does hello.txt say?"
              (assoc-ref (vector-ref (assoc-ref (first (input-items (first (requests))))
                                                "content") 0)
                         "text")))))))

  (test-group "other errors are not tried again"
    (with-mock (list (status-reply 400 "{\"error\":{\"message\":\"bad request\"}}"))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url) #:file (fresh-chat-file))))
          (add-user-message! chat "Hi")
          (test-assert "400 raises a model error"
            (catch #t (lambda () (run-turn chat) #f)
              (lambda (key . args) (and (pair? args) (model-error? (car args))))))
          (test-equal "one try" 1 (length (requests)))))))

  (test-group "continuing after a crash between steps"
    (let ((file (fresh-chat-file)))
      (append-message! file (make-message 'user '((text . "What does hello.txt say?"))))
      (append-message! file (make-message 'assistant
                                          `((text . "")
                                            (calls ((id . "call_9") (name . "read_file")
                                                    (args . ,(scm->json-string `((path . ,hello)))))))))
      (with-mock (list (text-reply "The file says hello."))
        (lambda (url requests)
          (let ((chat (open-chat (model-for url) #:file file)))
            (test-equal "the pending call runs first" "The file says hello." (run-turn chat))
            (test-equal "its result was sent" "call_9"
              (assoc-ref (car (outputs (first (requests)))) "call_id")))))))

  (test-group "tool errors go back to the model"
    (with-mock (list (call-reply "read_file" '((path . "/no/such/file")))
                     (text-reply "That file does not exist."))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url) #:file (fresh-chat-file))))
          (add-user-message! chat "Read /no/such/file")
          (run-turn chat)
          (test-assert "the error is the tool's output"
            (string-prefix? "Error:" (assoc-ref (car (outputs (second (requests)))) "output")))))))

  (test-group "endless loops"
    (with-mock (list (call-reply "read_file" `((path . ,hello)) #:id "a")
                     (call-reply "read_file" `((path . ,hello) (offset . 2)) #:id "b")
                     (call-reply "read_file" `((path . ,hello) (offset . 3)) #:id "c"))
      (lambda (url requests)
        (parameterize ((max-tool-calls 2))
          (let ((chat (open-chat (model-for url) #:file (fresh-chat-file)))
                (asked '()))
            (add-user-message! chat "Go")
            (run-turn chat #:confirm (lambda (q) (set! asked (cons q asked)) #f))
            (test-equal "asks after the limit" 1 (length asked))
            (test-equal "the call over the limit is not run"
              "Not run: the user stopped the turn."
              (message-ref (last (chat-messages chat)) 'output))
            (test-equal "three requests" 3 (length (requests))))))))

  (test-group "the same call failing three times"
    (let ((bad (lambda (id) (call-reply "read_file" '((path . "/no/such")) #:id id))))
      (with-mock (list (bad "a") (bad "b") (bad "c") (text-reply "never"))
        (lambda (url requests)
          (let ((chat (open-chat (model-for url) #:file (fresh-chat-file)))
                (asked 0))
            (add-user-message! chat "Go")
            (run-turn chat #:confirm (lambda (q) (set! asked (1+ asked)) #f))
            (test-equal "asks once" 1 asked)
            (test-equal "stops after the third failure" 3 (length (requests))))))))

  (test-group "large results stay out"
    (let ((big (write-file "big.txt"
                           (string-join (map (lambda (i) (format #f "line ~a of a long file" i))
                                             (iota 2000))
                                        "\n"))))
      (with-mock (list (call-reply "read_file" `((path . ,big)) #:id "big1")
                       (text-reply "Long."))
        (lambda (url requests)
          (let ((chat (open-chat (model-for url) #:file (fresh-chat-file))))
            (add-user-message! chat "Read big.txt")
            (run-turn chat)
            (let ((sent (assoc-ref (car (outputs (second (requests)))) "output")))
              (test-assert "a long file: the model gets the first page" (string-prefix? "line 0 of" sent))
              (test-assert "and how to read on"
                (string-match "\\[lines 1-[0-9]+ of 2000; read on with offset [0-9]+\\]$" sent))
              (test-assert "not the rest" (<= (string-length sent) 8000))
              (test-assert "the file is not saved again"
                (not (file-exists? (string-append (chat-notebook chat) "/results/big1.txt")))))))))
    (let* ((notebook (dirname (fresh-chat-file)))
           (short (shorten-result (long-text 2000) notebook "r1"))
           (m (string-match "the whole result is in (.*): read on there with offset ([0-9]+)\\]$" short)))
      (test-assert "any other long result: its first lines" (string-prefix? "line 1 of" short))
      (test-assert "not the rest" (< (string-length short) 4200))
      (test-equal "the whole result is saved" (long-text 2000) (read-text (match:substring m 1)))
      (test-equal "and is read on from the next line"
        (string-append "line " (match:substring m 2) " of a long file")
        (car (string-split (page-text (read-text (match:substring m 1)) (string->number (match:substring m 2)) #f)
                           #\newline))))))

;;; Chat Completions (RedPill, Z.ai)

(parameterize ((retry-delays '(0 0 0)))
  (test-group "chat completions"
    (with-mock (list (chat-call-reply "read_file" `((path . ,hello)))
                     (chat-text-reply "The file says hello."))
      (lambda (url requests)
        (let* ((model (make-chat-completions-model #:name "tee-model" #:key "k" #:base-url url))
               (chat (open-chat model #:file (fresh-chat-file)))
               (shown '()))
          (add-user-message! chat "What does hello.txt say?")
          (test-equal "the answer" "The file says hello."
            (run-turn chat #:on-text (lambda (t) (set! shown (cons t shown)))))
          (test-equal "text streams" 2 (length shown))
          (let* ((second-request (second (requests)))
                 (messages (vector->list (assoc-ref second-request "messages"))))
            (test-equal "instructions first, then user, assistant call, tool result"
              '("system" "user" "assistant" "tool")
              (map (lambda (m) (assoc-ref m "role")) messages))
            (test-equal "the call's arguments were put together"
              (scm->json-string `((path . ,hello)))
              (assoc-ref (assoc-ref (vector-ref (assoc-ref (third messages) "tool_calls") 0)
                                    "function")
                         "arguments"))
            (test-equal "the file's text goes back"
              "Hello from the test file.\nSecond line."
              (assoc-ref (fourth messages) "content")))
          (test-equal "usage is kept" 50
            (assq-ref (message-ref (last (chat-messages chat)) 'usage) 'input))))))
  (test-group "chat completions: a cut-off stream is tried again"
    (with-mock (list (drop-reply '()) (chat-text-reply "Done."))
      (lambda (url requests)
        (let ((chat (open-chat (make-chat-completions-model #:name "m" #:key "k" #:base-url url)
                               #:file (fresh-chat-file))))
          (add-user-message! chat "Hi")
          (test-equal "the retry answers" "Done." (run-turn chat)))))))

;;; The harness as Hubert's child process

(define (read-events port)
  "Read events from PORT until (done) or (error ...)."
  (let loop ((acc '()))
    (let ((line (read-line port)))
      (if (eof-object? line)
          (reverse acc)
          (let ((e (call-with-input-string line read)))
            (if (memq (car e) '(done stopped error))
                (reverse (cons e acc))
                (loop (cons e acc))))))))

(parameterize ((retry-delays '(0 0 0)))
  (test-group "serve"
    (with-mock (list (call-reply "read_file" `((path . ,hello)))
                     (text-reply "It greets you."))
      (lambda (url requests)
        (let ((port (open-pipe* OPEN_BOTH "env" "OPENAI_API_KEY=test-key"
                                (string-append "AGENT_BASE_URL=" url)
                                "guile" "--no-auto-compile" "-L" (getcwd)
                                "-e" "main" "-s" "bin/agent" "--serve")))
          (write `(ask (text . "What does this say?")
                       (editor (file ,hello) (name "hello.txt") (cursor 1 0)
                               (selection "Second line.") (lines 1 1)
                               (modified #f) (buffers ,hello)))
                 port)
          (newline port)
          (force-output port)
          (let ((events (read-events port)))
            (test-equal "the tool call is shown"
              `(tool "read_file" ,(scm->json-string `((path . ,hello))))
              (assq 'tool events))
            (test-equal "the answer streams"
              "It greets you."
              (string-concatenate (map cadr (filter (lambda (e) (eq? (car e) 'text)) events))))
            (test-equal "the turn ends" '(done) (last events)))
          (let ((sent (assoc-ref (vector-ref (assoc-ref (first (input-items (first (requests))))
                                                         "content")
                                              1)
                                 "text")))
            (test-assert "the selection goes with the question"
              (string-contains sent "Selection (lines 2-2):\nSecond line."))
            (test-assert "and the file"
              (string-contains sent (string-append "File: " hello))))
          (close-port port))))))

;;; Hubert's commands as the tools

(parameterize ((retry-delays '(0 0 0)))
  (test-group "serve with Hubert's tools"
    (with-mock (list (call-reply "eval-scheme" '((code . "(map title (q 'note \"picker\"))")))
                     (text-reply "Your note: Moving the picker."))
      (lambda (url requests)
        ;; Keep the previous serve test's tool results out of this chat.
        (let ((port (open-pipe* OPEN_BOTH "env" "OPENAI_API_KEY=test-key"
                                (string-append "AGENT_CHATS=" tmp "/hubert-chats")
                                "AGENT_EFFORT=high"
                                (string-append "AGENT_BASE_URL=" url)
                                "guile" "--no-auto-compile" "-L" (getcwd)
                                "-e" "main" "-s" "bin/agent" "--serve")))
          (write '(ask (text . "Which note is about the picker?") (editor)
                       (tools ("eval-scheme" "Evaluate CODE." ("code"))
                              ("read-file" "Read PATH." ("path"))))
                 port)
          (newline port)
          (force-output port)
          ;; Play Hubert: answer the call, then read to the end of the turn.
          (let loop ((events '()))
            (let ((e (call-with-input-string (read-line port) read)))
              (case (car e)
                ((call)
                 (test-equal "the call comes back to Hubert"
                   '("eval-scheme" (("code" . "(map title (q 'note \"picker\"))")))
                   (cddr e))
                 (write `(result ,(cadr e) ok "(\"Moving the picker to Guile\")") port)
                 (newline port)
                 (force-output port)
                 (loop (cons e events)))
                ((done error) (test-equal "the turn ends" '(done) e))
                (else (loop (cons e events))))))
          (let* ((first-request (first (requests)))
                 (tools (vector->list (assoc-ref first-request "tools"))))
            (define (parameters name)
              (assoc-ref (find (lambda (t) (equal? (assoc-ref t "name") name)) tools)
                         "parameters"))
            (test-equal "effort reaches the model before and after the tool call"
              '("high" "high")
              (map (lambda (request) (assoc-ref (assoc-ref request "reasoning") "effort"))
                   (requests)))
            (test-equal "inspection, Hubert and notebook tools in order"
              '("guile_describe" "eval-scheme" "read-file" "edit-notebook" "leave-note" "start-job")
              (map (lambda (t) (assoc-ref t "name")) tools))
            (test-equal "read-file can start at a line" '("limit" "offset" "path")
              (sort (map car (assoc-ref (parameters "read-file") "properties")) string<?))
            (test-equal "with string parameters" #("code")
              (assoc-ref (parameters "eval-scheme") "required"))
            (test-equal "inspection needs a procedure name" #("name")
              (assoc-ref (parameters "guile_describe") "required")))
          (test-equal "Hubert's result goes to the model" "(\"Moving the picker to Guile\")"
            (assoc-ref (car (outputs (second (requests)))) "output"))
          (close-port port))))))

;; Hubert's read-file answers with the whole text, whatever its version.
(test-group "paging Hubert's read-file"
  (let ((asked '())
        (terminal-tools (all-tools)))
    (use-remote-tools! '(("read-file" "Read PATH." ("path")) ("propose-edit" "Edit." ("path" "old" "new")))
                       (lambda (name args)
                         (set! asked (cons args asked))
                         (if (equal? args '(("path" . "gone")))
                             '(error . "no such file")
                             (cons 'ok (long-text 1000)))))
    (test-equal "every line can be read"
      (string-split (string-trim-right (long-text 1000)) #\newline)
      (read-on (lambda (offset)
                 (cdr (call-tool "read-file" (scm->json-string `((path . "x") ,@(if offset `((offset . ,offset)) '()))))))))
    (test-assert "Hubert is only asked for the path" (every (lambda (a) (equal? a '(("path" . "x")))) asked))
    (test-equal "its errors stay errors" '(error . "Error: no such file")
      (call-tool "read-file" "{\"path\":\"gone\",\"offset\":5}"))
    (test-assert "the description says how"
      (string-contains (second (first (tool-schemas))) "OFFSET"))
    (test-equal "other tools are as Hubert says" "Edit." (second (second (tool-schemas))))
    (set! (@@ (agent tools) tools) (reverse terminal-tools))))

;;; Stopping

(parameterize ((retry-delays '(0 0 0)))
  (test-group "stopping while the answer streams"
    (with-mock (list (stall-reply (list (delta-event "The fi")) 5))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url) #:file (fresh-chat-file)))
              (stop #f)
              (start (get-internal-real-time)))
          (add-user-message! chat "Hi")
          (test-equal "the turn ends as stopped" 'stopped
            (run-turn chat #:on-text (lambda (t) (set! stop #t)) #:stopped? (lambda () stop)))
          (test-assert "at once, not after the stall"
            (< (- (get-internal-real-time) start) (* 2 internal-time-units-per-second)))
          (test-equal "the text so far stays in the chat" "The fi"
            (message-ref (last (chat-messages chat)) 'text))))))

  (test-group "stopping before a tool runs"
    (with-mock (list (call-reply "read_file" `((path . ,hello))))
      (lambda (url requests)
        (let ((chat (open-chat (model-for url) #:file (fresh-chat-file))))
          (add-user-message! chat "Read it")
          (test-equal "the turn ends as stopped" 'stopped
            (run-turn chat #:stopped? (lambda () (> (length (chat-messages chat)) 1))))
          (test-equal "the call is not run" '(user assistant tool) (roles chat))
          (test-assert "and says so" (string-contains (message-ref (last (chat-messages chat)) 'output)
                                                      "stopped"))))))

  (test-group "serve: stopping while Hubert runs a call"
    (with-mock (list (call-reply "read-file" '((path . "x"))))
      (lambda (url requests)
        (let ((port (open-pipe* OPEN_BOTH "env" "OPENAI_API_KEY=test-key"
                                (string-append "AGENT_BASE_URL=" url)
                                "guile" "--no-auto-compile" "-L" (getcwd)
                                "-e" "main" "-s" "bin/agent" "--serve")))
          (write '(ask (text . "Read x") (editor) (tools ("read-file" "Read PATH." ("path")))) port)
          (newline port)
          (force-output port)
          (let loop ()
            (let ((e (call-with-input-string (read-line port) read)))
              (case (car e)
                ((call) (write '(stop) port) (newline port) (force-output port) (loop))
                ((done stopped error) (test-equal "the turn ends as stopped" '(stopped) e))
                (else (loop)))))
          (test-equal "nothing more goes to the model" 1 (length (requests)))
          (close-port port))))))

(test-group "notes for the agent"
  (test-assert "go with the next message"
    (string-contains (editor-context->text '((notes "The user accepted your edit in a.txt.")))
                     "Since your last answer:\n- The user accepted your edit in a.txt.")))

;;; Notebooks and briefs

(define home (getenv "HOME"))
(define chats (getenv "AGENT_CHATS"))

(define (home-path p) (string-append home "/" p))
(define (chats-path p) (string-append chats "/" p))

(define (git-repo! dir)
  (mkdir-p dir)
  (system* "git" "init" "-q" dir))

(git-repo! (home-path "code/alpha"))
(git-repo! (home-path "code/beta"))
(mkdir-p (home-path "code/alpha/src"))
(mkdir-p (home-path "papers/thesis/figures"))
(mkdir-p (home-path "health/2026"))

(test-group "project markers"
  ;; No jj executable or repository history needed.
  (mkdir-p (home-path "plain/.jj"))
  (git-repo! (home-path "both"))
  (mkdir-p (home-path "both/.jj"))
  (write-file "home/linked/.git" "gitdir: elsewhere\n")
  (write-file "home/ordinary/.jj" "not a workspace\n")
  (define (check-project name kind)
    (let* ((root (home-path name))
           (src (string-append root "/src")))
      (mkdir-p src)
      (test-equal (string-append name ": kind") kind (project-kind root))
      (test-equal (string-append name ": notebook from child")
        (if kind (mirror root) chats) (notebook-folder src))
      (test-equal (string-append name ": import from child")
        (mirror (if kind root src)) (import-notebook src))))
  (check-project "plain" 'jj)
  (check-project "both" 'colocated)
  (check-project "code/alpha" 'git)
  (check-project "linked" 'git)
  (check-project "ordinary" #f))

(test-group "which notebook"
  (test-equal "a project's notebook" (chats-path "code/alpha")
    (notebook-folder (home-path "code/alpha/src")))
  (test-equal "a folder without git: the home notebook" chats
    (notebook-folder (home-path "papers/thesis/figures")))
  (write-file "home/chats/papers/thesis/brief.org" "#+TITLE: Thesis\n")
  (test-equal "unless its mirror has a brief" (chats-path "papers/thesis")
    (notebook-folder (home-path "papers/thesis/figures")))
  (parameterize ((private-folders (list (home-path "health"))))
    (test-equal "a private folder is a notebook of its own" (chats-path "health")
      (notebook-folder (home-path "health/2026")))
    (test-assert "and private" (notebook-private? (chats-path "health"))))
  (test-equal "a folder inside ~/chats: the notebook it is in" (chats-path "papers/thesis")
    (notebook-folder (chats-path "papers/thesis")))
  (test-equal "back to the project" (home-path "code/alpha")
    (notebook-project (chats-path "code/alpha"))))

(write-file "home/chats/code/alpha/brief.org"
            "#+TITLE: Alpha\n#+RELATED: beta, thesis, health\n* Goal\nMove the picker to Guile.\n* State\nFiltering works.\n")
(write-file "home/chats/code/alpha/tasks.org"
            "#+TODO: TODO NEXT WAITING | DONE CANCELLED\n* TODO Fix the preview\n* DONE Filtering\n* NEXT Run the picker tests\n")
(write-file "home/chats/code/beta/brief.org"
            "#+TITLE: Beta\n#+MODEL: zai/glm-5.1\n* Goal\nA library for alpha.\nMore.\n")
(write-file "home/chats/health/brief.org" "#+TITLE: Health\n* Goal\nSecret test phrase.\n")

(test-group "the brief"
  (test-equal "related" '("beta" "thesis" "health") (brief-related (chats-path "code/alpha")))
  (test-equal "open tasks" '("TODO Fix the preview" "NEXT Run the picker tests")
    (open-tasks (chats-path "code/alpha")))
  (parameterize ((private-folders (list (home-path "health"))))
    (let ((snap (brief-snapshot (chats-path "code/alpha"))))
      (test-assert "the snapshot has the brief" (string-contains snap "Move the picker to Guile."))
      (test-assert "the open tasks" (string-contains snap "- NEXT Run the picker tests"))
      (test-assert "not the done ones" (not (string-contains snap "Filtering\n- ")))
      (test-assert "the first lines of related briefs" (string-contains snap "beta (")
                   )
      (test-assert "with their text" (string-contains snap "A library for alpha."))
      (test-assert "a private project by name only"
        (and (string-contains snap "health (") (not (string-contains snap "Secret test phrase")))))
    (test-assert "a private chat sees it"
      (string-contains (brief-snapshot (chats-path "code/alpha") #:private? #t) "Secret test phrase")))
  (test-assert "no brief yet: the form to write one"
    (string-contains (brief-snapshot (chats-path "code/gamma")) "#+RELATED:")))

(test-group "edit-notebook"
  (parameterize ((current-notebook (chats-path "code/alpha")))
    (test-equal "changes the brief" '(ok . "Changed brief.org.")
      (call-tool "edit-notebook" (scm->json-string '((file . "brief.org") (old . "Filtering works.")
                                                     (new . "Filtering and the preview work.")))))
    (test-assert "in the file" (string-contains (brief-text (chats-path "code/alpha")) "the preview work"))
    (let ((r (call-tool "edit-notebook" (scm->json-string '((file . "brief.org") (old . "Filtering works.")
                                                            (new . "x"))))))
      (test-equal "old text that is gone is an error" 'error (car r))
      (test-assert "which shows the text as it is" (string-contains (cdr r) "the preview work")))
    (test-equal "one page at most" 'error
      (car (call-tool "edit-notebook"
                      (scm->json-string `((file . "brief.org") (old . "* Goal")
                                          (new . ,(string-join (make-list 80 "* Goal") "\n")))))))
    (test-equal "only brief.org and tasks.org" 'error
      (car (call-tool "edit-notebook" (scm->json-string '((file . "../x") (old . "") (new . "y"))))))
    (test-equal "adds a task" '(ok . "Changed tasks.org.")
      (call-tool "edit-notebook" (scm->json-string '((file . "tasks.org") (old . "* DONE Filtering\n")
                                                     (new . "* DONE Filtering\n* TODO Write docs\n")))))
    (test-equal "it is open" "TODO Write docs" (cadr (open-tasks (chats-path "code/alpha")))))
  (write-file "home/chats/papers/thesis/brief.org" "#+TITLE: Thesis\n#+PRIVATE: t\n* Goal\nA private draft.\n")
  (test-assert "a brief can make its notebook private" (notebook-private? (chats-path "papers/thesis")))
  (parameterize ((current-notebook (chats-path "papers/thesis")))
    (test-equal "the agent cannot remove that line" 'error
      (car (call-tool "edit-notebook" (scm->json-string '((file . "brief.org") (old . "#+PRIVATE: t\n") (new . ""))))))))

(test-group "the inbox"
  (let ((beta (chats-path "code/beta")) (alpha (chats-path "code/alpha")))
    (parameterize ((current-notebook alpha))
      (let ((r (call-tool "leave-note" (scm->json-string '((project . "beta")
                                                            (text . "The API changed\nCall open-chat with #:folder."))))))
        (test-equal "leave a note by name" 'ok (car r))
        (test-assert "it says where" (string-contains (cdr r) (chats-path "code/beta/inbox.org"))))
      (test-equal "not to the same notebook" 'error
        (car (call-tool "leave-note" (scm->json-string '((project . "alpha") (text . "x"))))))
      (test-equal "an unknown project is an error" 'error
        (car (call-tool "leave-note" (scm->json-string '((project . "nowhere") (text . "x")))))))
    (test-equal "it is unread" '(("The API changed" "Call open-chat with #:folder.")) (inbox-new beta))
    (let ((text (take-inbox! beta)))
      (test-assert "taken for the next message" (string-contains text "- The API changed\n  Call open-chat"))
      (test-assert "marked done" (string-contains (read-text (string-append beta "/inbox.org")) "* DONE The API changed"))
      (test-assert "with where it came from" (string-contains (read-text (string-append beta "/inbox.org")) ":FROM:     alpha")))
    (test-equal "read once" #f (take-inbox! beta))
    (call-with-output-file (string-append beta "/inbox.org")
      (lambda (p) (display "* TODO From you\nA note by hand.\n" p))
      #:encoding "UTF-8")
    (test-equal "a note you wrote" '(("From you" "A note by hand.")) (inbox-new beta))
    (take-inbox! beta)
    (parameterize ((private-folders (list (home-path "health"))))
      (test-equal "a private chat leaves no note outside" 'error
        (car (parameterize ((current-notebook (chats-path "health")))
               (call-tool "leave-note" (scm->json-string '((project . "beta") (text . "Secret"))))))))))

(test-group "is the brief out of date"
  (let ((call (lambda (name args) (make-message 'assistant `((calls ((id . "c") (name . ,name) (args . ,args))))))))
    (test-equal "nothing done" #f (brief-stale? (list (make-message 'user '((text . "hi"))))))
    (test-equal "work done" #t (brief-stale? (list (call "read-file" "{}"))))
    (test-equal "the brief changed after" #f
      (brief-stale? (list (call "read-file" "{}") (call "edit-notebook" "{\"file\":\"brief.org\"}"))))))

(test-group "the model of a notebook"
  (test-equal "by name" '(zai . "glm-5.1") (parse-model-name "zai/glm-5.1"))
  (test-equal "the provider alone" '(ollama . "qwen3") (parse-model-name "ollama"))
  (test-equal "OpenRouter's models have slashes" '(openrouter . "qwen/qwen3-coder")
    (parse-model-name "openrouter/qwen/qwen3-coder"))
  (test-equal "no provider: the default" "openai/gpt-5.2" (normalize-model-name "gpt-5.2"))
  (test-equal "from the brief" "zai/glm-5.1" (notebook-model-name (chats-path "code/beta")))
  (test-equal "else the default" "openai/gpt-5.2" (notebook-model-name (chats-path "code/alpha")))
  (parameterize ((private-folders (list (home-path "health"))))
    (write-file "home/chats/health/brief.org" "#+TITLE: Health\n#+MODEL: openai/gpt-5.2\n")
    (test-equal "a private folder: the trusted model only" (trusted-model-name)
      (notebook-model-name (chats-path "health"))))
  (set-brief-model! (chats-path "code/alpha") "ollama/qwen3")
  (test-equal "set on the brief" "ollama/qwen3" (brief-model (chats-path "code/alpha")))
  (test-assert "the rest stays" (string-contains (brief-text (chats-path "code/alpha")) "#+RELATED: beta"))
  (set-brief-model! (chats-path "code/alpha") "openai/gpt-5.2")
  (test-equal "and changed" "openai/gpt-5.2" (brief-model (chats-path "code/alpha"))))

(test-group "keys"
  (test-equal "a local server needs none" 'none (provider-key 'ollama))
  (test-equal "none anywhere" #f (provider-key 'zai))
  (setenv "ZAI_API_KEY" "key-from-env")
  (test-equal "from the environment" "key-from-env" (provider-key 'zai))
  (write-file "home/pass/api/openrouter.age" "encrypted")
  (setenv "OPENROUTER_API_KEY" "key-from-env")
  (test-equal "passage comes first" "key-from-passage-for-api/openrouter" (provider-key 'openrouter))
  (unsetenv "ZAI_API_KEY")
  (unsetenv "OPENROUTER_API_KEY")
  (test-assert "no key: the model cannot be made"
    (catch #t (lambda () (model-for-name "redpill") #f)
      (lambda (key . args) (and (pair? args) (model-error? (car args))
                                (string-contains (model-error-message (car args)) "pass/api/redpill.age"))))))

(test-group "costs"
  (set-prices! '(("openai/test-model" 2 1/5 10)))
  (test-equal "from the price" 2.1e-4
    (chat-cost "openai/test-model" '((input . 100) (cached . 50) (output . 10))))
  (test-equal "OpenRouter's own" 0.5 (chat-cost "openrouter/x" '((input . 1) (cost . 0.5))))
  (test-equal "local is free" 0.0 (chat-cost "ollama/qwen3" '((input . 100) (output . 10))))
  (test-equal "unknown" #f (chat-cost "zai/glm-5.1" '((input . 100))))
  (parameterize ((retry-delays '(0 0 0)))
    (with-mock (list (text-reply "Done."))
      (lambda (url requests)
        (let* ((before (car (month-total)))
               (chat (open-chat (model-for url) #:file (fresh-chat-file))))
          (add-user-message! chat "Hi")
          (run-turn chat)
          (test-equal "the reply knows its cost" 3.0e-4
            (message-ref (last (chat-messages chat)) 'cost))
          (test-equal "the chat's cost" 3.0e-4 (messages-cost (chat-messages chat)))
          (test-assert "the month counts it" (> (car (month-total)) before))
          (parameterize ((monthly-limit (car (month-total))))
            (add-user-message! chat "Again")
            (test-assert "the monthly limit stops the next request"
              (catch #t (lambda () (run-turn chat) #f)
                (lambda (key . args) (and (pair? args) (model-error? (car args))
                                          (string-contains (model-error-message (car args)) "monthly limit")))))
            (test-equal "nothing more was sent" 1 (length (requests)))))))))

(test-group "instructions from a file"
  (let ((file (home-path "more.md")))
    (call-with-output-file file (lambda (port) (display "This machine is a test.\n" port)))
    (setenv "AGENT_INSTRUCTIONS" file)
    (test-equal "they follow the general ones"
      (string-append (instructions) "\n\nThis machine is a test.")
      (first (build-context '())))
    (setenv "AGENT_INSTRUCTIONS" (home-path "missing.md"))
    (test-equal "a missing file changes nothing" (instructions) (first (build-context '())))
    (unsetenv "AGENT_INSTRUCTIONS")))

(test-group "a chat starts from the brief"
  (parameterize ((retry-delays '(0 0 0)))
    (with-mock (list (text-reply "Hello."))
      (lambda (url requests)
        (let ((chat (open-notebook-chat (model-for url) #:folder (home-path "code/alpha/src"))))
          (test-equal "the notebook's chat" (chats-path "code/alpha/current.scm") (chat-file chat))
          (test-equal "its first message is the brief" '(brief) (roles chat))
          (add-user-message! chat "Where were we?")
          (run-turn chat)
          (let ((instructions (assoc-ref (first (requests)) "instructions")))
            (test-assert "the brief follows the instructions"
              (string-contains instructions "The brief (brief.org):\n#+TITLE: Alpha"))
            (test-assert "the related briefs too" (string-contains instructions "A library for alpha.")))
          (test-equal "not as a message" 1 (length (input-items (first (requests))))))))))

(test-group "archiving a long chat"
  (parameterize ((retry-delays '(0 0 0)))
    (let ((file (chats-path "code/beta/current.scm")))
      (append-message! file (make-message 'brief '((text . "Old brief."))))
      (append-message! file (make-message 'user '((text . "Older question"))))
      (append-message! file (make-message 'user '((text . "What failed?") (context . "Private selection"))))
      (append-message! file (make-message 'assistant `((text . ,(make-string 20000 #\x)))))
      (append-message! file (make-message 'user '((text . "Fix the tests."))))
      (append-message! file (make-message 'assistant
                                          '((text . "") (calls ((id . "r1") (name . "read_file") (args . "{}"))))))
      (append-message! file (make-message 'tool '((id . "r1") (name . "read_file") (output . "x"))))
      (do ((i 0 (+ i 1))) ((= i 6))
        (append-message! file (make-message 'assistant '((text . "Working...")))))
      (append-message! file (make-message 'assistant '((text . "Fixed.") (openai . "[]")
                                                       (usage (input . 60000) (output . 1)))))
      (with-mock (list (call-reply "edit-notebook"
                                   '((file . "brief.org") (old . "A library for alpha.")
                                     (new . "A library for alpha; its tests pass.")))
                       (text-reply "Updated."))
        (lambda (url requests)
          (let ((chat (open-notebook-chat (model-for url) #:folder (home-path "code/beta"))))
            (test-equal "the brief was brought up to date first"
              '("edit-notebook")
              (map (lambda (t) (assoc-ref t "name")) (vector->list (assoc-ref (first (requests)) "tools"))))
            (test-assert "in the file" (string-contains (brief-text (chats-path "code/beta")) "its tests pass"))
            (test-assert "the old chat is in old/"
              (= 1 (length (filter (lambda (f) (string-suffix? ".scm" f))
                                   (or (scandir (chats-path "code/beta/old")) '())))))
            (let ((tail (cdr (load-messages file))))
              (test-equal "progress does not displace questions; only text survives"
                '((user (text . "What failed?")) (user (text . "Fix the tests.")) (assistant (text . "Fixed.")))
                (list (first tail) (third tail) (fourth tail)))
              (test-equal "bounded handoff" '(brief user assistant user assistant) (roles chat))
              (test-assert "long answers clipped" (<= (string-length (message-ref (second tail) 'text)) 4000)))
            (test-assert "with the brief as it is now"
              (string-contains (message-ref (car (chat-messages chat)) 'text) "its tests pass"))))))))

(test-group "serve: a new chat"
  (let* ((folder (home-path "code/lambda"))
         (notebook (chats-path "code/lambda"))
         (file (string-append notebook "/current.scm")))
    (mkdir-p (string-append folder "/.git"))
    (write-text! (brief-file notebook) "#+TITLE: lambda\n* State\nBegun.\n")
    (append-message! file (make-message 'brief '((text . "Old brief."))))
    (append-message! file (make-message 'user '((text . "Remember the word pineapple."))))
    (append-message! file (make-message 'assistant '((text . "") (calls ((id . "r1") (name . "read_file") (args . "{}"))))))
    (append-message! file (make-message 'tool '((id . "r1") (name . "read_file") (output . "x"))))
    (append-message! file (make-message 'assistant '((text . "Yes.") (usage (input . 60001)))))
    (with-mock (list (call-reply "edit-notebook" '((file . "brief.org") (old . "Begun.") (new . "The word is known.")))
                     (text-reply "Updated.")
                     (text-reply "Hello."))
      (lambda (url requests)
        (let ((port (open-pipe* OPEN_BOTH "env" "OPENAI_API_KEY=test-key" "AGENT_PROVIDER=openai" (string-append "AGENT_BASE_URL=" url)
                                "timeout" "20" "guile" "--no-auto-compile" "-L" (getcwd)
                                "-e" "main" "-s" "bin/agent" "--serve")))
          (define (send d) (write d port) (newline port) (force-output port))
          (define (next)
            (let ((line (read-line port))) (if (string? line) (call-with-input-string line read) '(ended))))
          (send `(new-chat (editor (folder ,folder))))
          (test-equal "it is done" `(new-chat ,notebook) (next))
          (test-equal "and the status follows" 'status (car (next)))
          (test-equal "the new chat has only the brief" '(brief) (map message-role (load-messages file)))
          (test-assert "as it was just brought up to date"
            (string-contains (message-ref (first (load-messages file)) 'text) "The word is known."))
          (test-equal "the old one is kept" 1
            (length (scandir (string-append notebook "/old") (lambda (f) (string-suffix? ".scm" f)))))
          (send `(ask (text . "Hi") (editor (folder ,folder))))
          (read-events port)
          (test-equal "the next question goes without the old messages" 1
            (length (input-items (third (requests)))))
          (close-port port))))))

(test-group "history"
  ;; The preceding server may already have committed every notebook.
  ;; Give this test a change of its own and check its specific history.
  (write-text! (chats-path "history-test.org") "A change to record.\n")
  (test-assert "commits a fresh change" (commit-chats! "test: first"))
  (test-assert "~/chats is a git repository" (file-exists? (chats-path ".git")))
  (let* ((port (open-pipe* OPEN_READ "git" "-C" chats "log" "--oneline" "--" "history-test.org"))
         (log (get-string-all port)))
    (close-pipe port)
    (test-assert "with a commit" (string-contains log "test: first"))))

(test-group "serve: model, status and notebook"
  (let ((port (open-pipe* OPEN_BOTH "guile" "--no-auto-compile" "-L" (getcwd)
                          "-e" "main" "-s" "bin/agent" "--serve"))
        (folder (home-path "code/beta")))
    (define (send d) (write d port) (newline port) (force-output port))
    (define (next) (call-with-input-string (read-line port) read))
    (send `(status (editor (folder ,folder))))
    (let ((e (next)))
      (test-equal "the status of the folder's notebook" 'status (car e))
      (test-equal "its model" "zai/glm-5.1" (assq-ref (cdr e) 'model)))
    (send `(model "ollama/qwen3" (editor (folder ,folder))))
    (test-equal "the model is set" 'note (car (next)))
    (test-equal "and shows" "ollama/qwen3" (assq-ref (cdr (next)) 'model))
    (test-equal "on the brief" "ollama/qwen3" (brief-model (chats-path "code/beta")))
    (send `(model "nosuch/provider/x" (editor (folder ,folder))))
    (test-equal "an unknown provider is an error" 'error (car (next)))
    (send `(notebook (editor (folder ,folder))))
    (test-equal "the notebook" `(notebook ,(chats-path "code/beta")) (next))
    (close-port port)))

;;; The import from pi-one

(test-group "importing pi-one's summaries"
  (test-equal "a summary in sections"
    '(("Goal" . "ship it.") ("State" . "tests pass.") ("Decided" . "Guile, not Chez.") ("Next" . "docs."))
    (split-summary "Goal: ship it. State: tests pass. Key decisions: Guile, not Chez. Open next steps: docs."))
  (test-equal "open tasks only"
    "#+TODO: TODO | DONE\n\n* TODO One\nbody\n** sub\n* WAITING Three\n"
    (org-open-tasks "#+TODO: TODO | DONE\n\n* TODO One\nbody\n** sub\n* DONE Two\nold\n* WAITING Three\n"))
  (let* ((hub (string-append tmp "/hub"))
         (db (string-append hub "/graph.sqlite"))
         (session (write-file "sessions/s1.jsonl"
                              (string-append
                               "{\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n"
                               "{\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\""
                               (string-join (make-list 40 "The preview works now.") " ")
                               "\"}]}}\n"))))
    (git-repo! (home-path "code/delta"))
    (mkdir-p (home-path "code/delta/src"))
    (git-repo! (home-path "code/epsilon"))
    (mkdir-p (home-path "diary"))
    (write-file "hub/tasks/delta.org" "#+TITLE: Tasks of delta\n#+TODO: TODO NEXT WAITING | DONE CANCELLED\n\n* TODO Fix the preview\n:PROPERTIES:\n:ID: d1\n:END:\nGoal: it works.\n* DONE Old thing\n")
    (write-file "hub/policy.json" "{\"private\": [\"~/Photos\"]}")
    (let ((port (open-pipe* OPEN_WRITE "sqlite3" db)))
      (display (string-append "
create table node (id text, kind text, parent_id text, title text, slug text, cwd text, private integer,
  status text, summary_l0 text, summary_l1 text, summary_l2 text, last_active text, merged_into text);
create table edge (from_id text, to_id text, type text);
create table item (id text, node_id text, kind text, text text, superseded_by text, created_at text);
create table session_source (path text, tool text, node_id text, title text, first_prompt text,
  updated_at text, messages integer);
create table node_note (id text, node_id text, sender text, text text, created_at text, delivered_at text);
insert into node values ('n1','coding',null,'Delta work','delta','" (home-path "code/delta/src") "',0,'active',
  'Delta short.','Goal: move the picker. State: filtering works. Open: keep the old matcher?',
  'It uses epsilon a lot.','2026-12-29',null);
insert into node values ('n2','coding',null,'Epsilon','epsilon','" (home-path "code/epsilon") "',0,'active',
  'Epsilon short.','State: a library.',null,'2026-12-28',null);
insert into node values ('n3','general',null,'Diary','diary','" (home-path "diary") "',1,'active',
  'Diary short.','State: private entries.',null,'2026-12-27',null);
insert into node values ('n4','coding',null,'Gone','gone','" (home-path "nothere") "',0,'active',
  'x','y',null,'2026-12-26',null);
insert into node values ('n5','coding','n1','Delta tasks','delta-tasks','" (home-path "code/delta") "',0,'active',
  'The upkeep of delta.','State: none.',null,'2026-12-20',null);
insert into item values ('i1','n1','decision','Prompts instead of callbacks.',null,'2026-12-01');
insert into item values ('i2','n1','decision','Superseded thing.','i1','2026-11-01');
insert into item values ('i3','n1','fact','A fact.',null,'2026-12-01');
insert into session_source values ('" session "','claude','n1','Launching delta','hi','2026-12-29T10:00:00Z',12);
insert into node_note values ('m1','n2','delta','Delta changed its API.','2026-12-29',null);
insert into node_note values ('m2','n2','delta','Delivered already.','2026-12-28','2026-12-28');
") port)
      (close-pipe port))
    (let* ((said '())
           (written (import-pi #:hub hub #:say (lambda (fmt . args) (set! said (cons (apply format #f fmt args) said)))))
           (brief (brief-text (chats-path "code/delta"))))
      (test-equal "a notebook per project, a folder's own for one without git"
        (list (chats-path "code/delta") (chats-path "code/epsilon") (chats-path "diary"))
        written)
      (test-assert "the title" (string-prefix? "#+TITLE: delta\n" brief))
      (test-assert "related: projects its summaries name" (string-contains brief "#+RELATED: epsilon\n"))
      (test-assert "the summary in sections" (string-contains brief "* Goal\nMove the picker.\n* State\nFiltering works."))
      (test-assert "decisions that hold" (string-contains brief "* Decided\n- Prompts instead of callbacks."))
      (test-assert "not superseded ones" (not (string-contains brief "Superseded")))
      (test-assert "other nodes in the project" (string-contains brief "- delta-tasks: The upkeep of delta."))
      (test-assert "the last words of the newest session" (string-contains brief "* Last session (2026-12-29)\nThe preview works now."))
      (test-assert "the sessions" (string-contains brief "- 2026-12-29 claude: Launching delta (12 messages) [[file:"))
      (test-assert "one page" (<= (length (string-split brief #\newline)) 61))
      (test-equal "open tasks copied" '("TODO Fix the preview") (open-tasks (chats-path "code/delta")))
      (test-equal "undelivered notes in the inbox" '(("Delta changed its API." ""))
        (inbox-new (chats-path "code/epsilon")))
      (test-assert "a private node's brief says so" (notebook-private? (chats-path "diary")))
      (test-assert "the gone folder is skipped" (any (lambda (l) (string-contains l "skip gone")) said))
      (test-assert "the private! line to add"
        (any (lambda (l) (and (string-contains l "(private! \"~/diary\" \"~/Photos\")"))) said))
      (write-text! (brief-file (chats-path "code/delta")) "#+TITLE: mine\n")
      (import-pi #:hub hub #:say (const #t))
      (test-equal "a second run changes nothing" "#+TITLE: mine\n" (brief-text (chats-path "code/delta"))))))

;;; Background jobs

(test-group "a diff as proposals"
  (test-equal "hunks, a new file, a deleted one"
    '(("a.txt" "one\ntwo\nthree\n" "one\n2\nthree\n")
      ("new.txt" "" "fresh\n")
      ("old.txt" deleted)
      ("end.txt" "x\ny" "x\nz\n"))
    (parse-diff (string-append
                 "diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n"
                 "@@ -1,3 +1,3 @@\n one\n-two\n+2\n three\n"
                 "diff --git a/new.txt b/new.txt\nnew file mode 100644\nindex 0..1\n--- /dev/null\n+++ b/new.txt\n"
                 "@@ -0,0 +1 @@\n+fresh\n"
                 "diff --git a/old.txt b/old.txt\ndeleted file mode 100644\n--- a/old.txt\n+++ /dev/null\n"
                 "@@ -1 +0,0 @@\n-gone\n"
                 "diff --git a/end.txt b/end.txt\n--- a/end.txt\n+++ b/end.txt\n"
                 "@@ -1,2 +1,2 @@\n x\n-y\n\\ No newline at end of file\n+z\n"))))

(define (wait-for-job dir)
  (let wait ((n 0))
    ;; Its copy goes after it says how it ended.
    (when (and (or (job-running? dir) (file-exists? (job-ref* dir "WORK"))) (< n 300))
      (usleep 100000)
      (wait (1+ n)))))

(define* (run-test-job notebook replies #:key (check "") (task "Do it") (prepare (const #t)))
  "Start a job whose model answers REPLIES and wait for its end; returns
its folder and the requests."
  (agent-script (string-append (getcwd) "/bin/agent"))
  (with-mock replies
    (lambda (url requests)
      (setenv "OPENAI_API_KEY" "test-key")
      (setenv "AGENT_BASE_URL" url)
      (let ((dir (start-job! notebook task #:check check)))
        (prepare dir)
        (wait-for-job dir)
        (unsetenv "AGENT_BASE_URL")
        (unsetenv "OPENAI_API_KEY")
        (values dir (requests))))))

(define (sh dir command) (system* "sh" "-c" (string-append "cd '" dir "' && " command)))
(define (sh-output dir command)
  (let* ((port (open-pipe* OPEN_READ "sh" "-c" (string-append "cd '" dir "' && " command)))
         (out (get-string-all port)))
    (close-pipe port)
    out))

(test-group "a job on a git project"
  (let* ((project (home-path "code/eta"))
         (notebook (chats-path "code/eta"))
         (pwned (home-path "pwned")))
    (mkdir-p project)
    (sh project "git init -q -b main . && echo one > a.txt && echo gone > deleted.txt && echo kept > built.o
                 echo '*.o' > .gitignore && mkdir -p sub && echo deep > 'sub/b ü.txt' && ln -s a.txt link
                 git add -f . && git commit -q -m first
                 git checkout -q -b secret-branch && git commit -q --allow-empty -m on-another-branch && git checkout -q main
                 git remote add origin https://user:token-in-config@example.org/x.git
                 echo 'local.log' >> .git/info/exclude && echo noise > local.log && echo noise > new.o
                 echo two >> a.txt && rm deleted.txt && echo staged > staged.txt && git add staged.txt && echo fresh > untracked.txt")
    (let ((before (sh-output project "git status --short; git worktree list | wc -l; git stash list; cat .git/config")))
      (set-project-environment! notebook '("FROM_PROJECT=yes" "PROJECT_TOKEN=hidden-token"))
      (let-values (((dir requests)
                    (run-test-job
                     notebook
                     (list (call-reply "shell" '((command . "git status --short; echo \"[status $?]\"; ls -A; cat a.txt 'sub/b ü.txt' link")) #:id "s1")
                           (call-reply "shell" '((command . "git log --format=%s --all; cat .git/config; ls .git; git remote")) #:id "s2")
                           (call-reply "shell" '((command . "env | grep -e FROM_PROJECT -e _TOKEN -e _KEY -e test-key")) #:id "s3")
                           (call-reply "shell" `((command . ,(string-append
                                                              "git config core.fsmonitor 'touch " pwned "; false'; git config diff.external 'touch " pwned
                                                              "'; echo three >> a.txt; echo changed > built.o; echo log > local.log; git commit -qam mine; echo b > 'neü.txt'; touch .git/index.lock")))
                                       #:id "s4")
                           (text-reply "Done.")))))
        (define (output n) (assoc-ref (last (outputs (list-ref requests n))) "output"))
        (test-equal "it ends done" "done" (job-state dir))
        (test-assert "git status works and is clean" (string-prefix? "[status 0]\n" (output 1)))
        (test-assert "the files are as you have them"
          (and (string-contains (output 1) "one\ntwo\ndeep\none\ntwo\n")
               (string-contains (output 1) "staged.txt") (string-contains (output 1) "untracked.txt")
               (string-contains (output 1) "built.o")
               (not (string-contains (output 1) "deleted.txt"))))
        (test-assert "without the ignored ones"
          (not (or (string-contains (output 1) "local.log") (string-contains (output 1) "new.o"))))
        (test-assert "the history of the branch is there" (string-contains (output 2) "first"))
        (test-assert "the other branches are not" (not (string-contains (output 2) "on-another-branch")))
        (test-assert "nor what your .git/config says"
          (not (or (string-contains (output 2) "token-in-config") (string-contains (output 2) "origin"))))
        (test-assert "the project's variables are set" (string-contains (output 3) "FROM_PROJECT=yes"))
        (test-assert "keys are not"
          (not (or (string-contains (output 3) "test-key") (string-contains (output 3) "hidden-token"))))
        (test-equal "the diff has what it changed, committed or not"
          '("a.txt" "built.o" "neü.txt")
          (sort (map car (parse-diff (read-text (string-append dir "/diff.patch")))) string<?))
        (test-assert "a program it wrote into its .git/config does not run out here" (not (file-exists? pwned)))
        (test-assert "its copy is gone" (not (file-exists? (job-ref* dir "WORK"))))
        (test-assert "and its variables" (not (file-exists? (string-append (job-ref* dir "WORK") ".environment"))))
        (test-equal "your repository is as it was" before
          (sh-output project "git status --short; git worktree list | wc -l; git stash list; cat .git/config"))))))

(test-group "a job on a repository without a commit"
  (let ((project (home-path "code/theta")))
    (mkdir-p project)
    (sh project "git init -q . && echo one > a.txt")
    (let-values (((dir requests)
                  (run-test-job (chats-path "code/theta")
                                (list (call-reply "edit-file" '((path . "a.txt") (old . "one") (new . "two")))
                                      (text-reply "Done.")))))
      (test-equal "works too" '(("a.txt" "one\n" "two\n"))
        (parse-diff (read-text (string-append dir "/diff.patch")))))))

(test-group "files that look like tests"
  (test-equal "by their names" '("tests/a.scm" "src/x_test.go" "web/a.spec.ts" "src/FooTest.java" "test.sh")
    (test-files (string-concatenate
                 (map (lambda (f) (format #f "diff --git a/~a b/~a\n--- a/~a\n+++ b/~a\n@@ -1 +1 @@\n-a\n+b\n" f f f f))
                      '("tests/a.scm" "src/x_test.go" "web/a.spec.ts" "src/FooTest.java" "test.sh"
                        "src/contest.c" "latest.txt" "src/inspector.c" "attestation/a.scm"))))))

(test-group "a job's check"
  (let* ((project (home-path "code/iota"))
         (notebook (chats-path "code/iota"))
         (edit (lambda (old new id) (call-reply "edit-file" `((path . "a.txt") (old . ,old) (new . ,new)) #:id id)))
         (report (lambda (dir) (read-text (string-append dir "/report.org")))))
    (mkdir-p (string-append project "/tests"))
    (sh project "git init -q . && echo one > a.txt && echo t > tests/t.txt && git add . && git commit -q -m first")
    ;; It fails until a.txt says three; what it leaves behind is no change.
    (let-values (((dir requests)
                  (run-test-job notebook
                                (list (edit "one" "two" "e1") (text-reply "All tests pass.")
                                      (edit "two" "three" "e2")
                                      (call-reply "edit-file" '((path . "tests/t.txt") (old . "t") (new . "u")) #:id "e3")
                                      (text-reply "Now they do."))
                                #:check "echo '* checking'; echo x > left-behind; grep three a.txt")))
      (test-equal "a repaired job is done, and its check passed" "done, check passed" (job-outcome dir))
      (test-equal "one more round" 5 (length requests))
      (test-assert "the model is told the check before"
        (string-contains (scm->json-string (first requests)) "the harness runs this check"))
      (let ((told (scm->json-string (last (input-items (third requests))))))
        (test-assert "and how it failed" (and (string-contains told "Exit status 1") (string-contains told "checking"))))
      (test-assert "the report has the command" (string-contains (report dir) "* Check\n: echo '* checking'"))
      (test-assert "every run with its status"
        (and (string-contains (report dir) "- Run 1: failed (exit status 1)")
             (string-contains (report dir) "- Run 2: passed (exit status 0)")))
      (test-assert "and the output, as an example" (string-contains (report dir) "#+begin_example\n,* checking\nthree\n#+end_example"))
      (test-assert "the whole output is a file"
        (string-contains (read-text (string-append dir "/results/check-1.txt")) "checking"))
      (test-assert "changed tests are named" (string-contains (report dir) "It changes tests: tests/t.txt."))
      (test-equal "what the check wrote is not in the diff" '("a.txt" "tests/t.txt")
        (map car (parse-diff (read-text (string-append dir "/diff.patch"))))))
    (let-values (((dir requests)
                  (run-test-job notebook (list (text-reply "Done.") (text-reply "Really.") (text-reply "I give up.") (text-reply "never"))
                                #:check "echo no; exit 7")))
      (test-equal "a check that keeps failing is told, not hidden" "done, check failed, exit status 7" (job-outcome dir))
      (test-equal "after two repair rounds" 3 (length requests))
      (test-assert "with every run" (string-contains (report dir) "- Run 3: failed (exit status 7)"))
      (test-assert "beside the model's last word" (string-contains (report dir) "I give up.")))
    (let-values (((dir requests) (run-test-job notebook (list (text-reply "Done.")) #:task "Check: rm -rf /")))
      (test-equal "a job without a check" "done" (job-outcome dir))
      (test-assert "has none in its report" (not (string-contains (report dir) "* Check\n"))))
    (test-equal "a check is one line" 'error
      (catch #t (lambda () (start-job! notebook "x" #:check "a\nb")) (const 'error)))))

(test-group "a job that is stopped or dies"
  (let* ((project (home-path "code/kappa"))
         (notebook (chats-path "code/kappa"))
         (edit (call-reply "edit-file" '((path . "a.txt") (old . "one") (new . "two"))))
         (nobody 4194305)               ; over the largest pid
         (diff (lambda (dir) (map car (parse-diff (read-text (string-append dir "/diff.patch")))))))
    (mkdir-p project)
    (sh project "git init -q . && echo one > a.txt && git add . && git commit -q -m first")
    (let-values (((dir requests)
                  (run-test-job notebook (list edit (stall-reply '() 3)) #:check "true"
                                #:prepare (lambda (dir)
                                            (let wait ((n 0))
                                              (unless (or (> n 100) (string-contains (read-text (string-append dir "/chat.scm")) "Changed "))
                                                (usleep 100000) (wait (1+ n))))
                                            (test-equal "a running job cannot be taken" 'error
                                              (catch #t (lambda () (job-proposals dir)) (const 'error)))
                                            (write-text! (string-append dir "/stop") "")))))
      (test-equal "a stopped job" "stopped, check not run" (job-outcome dir))
      (test-equal "keeps its diff" '("a.txt") (diff dir))
      (test-equal "and is offered" dir (newest-done-job notebook))
      (let-values (((proposals skipped) (job-proposals dir)))
        (test-equal "with its change" 1 (length proposals))
        (test-assert "and a word of care" (string-contains (first skipped) "stopped")))
      (accept-job! dir '()))
    ;; A job as a crash leaves it.
    (let* ((dir (string-append notebook "/jobs/20260101-000000-dead"))
           (work ((@@ (agent jobs) work-folder) "20260101-000000-dead"))
           (base ((@@ (agent jobs) make-copy!) project work)))
      (define (write-job! pid)
        (write-text! (string-append dir "/job.org")
                     (string-append "#+TITLE: Dead\n#+STATE: running\n#+FOLDER: " project "\n#+WORK: " work "\n#+BASE: " base
                                    "\n#+CHECK: \n" (if pid (format #f "#+PID: ~a\n" pid) "") "* Task\nx\n")))
      (write-job! #f)
      (test-assert "one that is just starting is not dead" (not (job-dead? dir)))
      (utime (string-append dir "/job.org") 1000000000 1000000000)
      (test-assert "one that never started is" (job-dead? dir))
      (write-job! (getpid))
      (test-assert "another program with its number is not the job" (job-dead? dir))
      (write-job! nobody)
      (write-text! (string-append work "/a.txt") "half done\n")
      (write-text! (string-append work "/.git/index.lock") "")
      (append-message! (string-append dir "/chat.scm") (make-message 'assistant '((text . "Halfway."))))
      (let ((port (open-pipe* OPEN_BOTH "timeout" "20" "guile" "--no-auto-compile" "-L" (getcwd) "-e" "main" "-s" "bin/agent" "--serve")))
        (test-equal "the harness says so when it starts" `(job-done ,dir "failed" "Dead")
          (let ((line (read-line port))) (and (string? line) (call-with-input-string line read))))
        (close-port port))
      (test-equal "it failed" "failed" (job-state dir))
      (test-equal "its diff is kept" '("a.txt") (diff dir))
      (test-assert "the report says what happened"
        (let ((r (read-text (string-append dir "/report.org"))))
          (and (string-contains r "ended before it was done") (string-contains r "Halfway."))))
      (test-assert "its copy is gone" (not (file-exists? work)))
      (test-equal "it is not offered as a finished one" #f (newest-done-job notebook))
      (settle-dead-job! dir)
      (test-equal "nothing happens to it twice" '("a.txt") (diff dir)))
    ;; Its copy is gone too: nothing to make a diff of.
    (let ((dir (string-append notebook "/jobs/20260101-000001-gone")))
      (write-text! (string-append dir "/job.org")
                   (format #f "#+TITLE: Gone\n#+STATE: running\n#+FOLDER: ~a\n#+WORK: ~a/nope\n#+BASE: abc\n#+PID: ~a\n* Task\nx\n" project tmp nobody))
      (settle-dead-job! dir)
      (test-assert "a job without its copy fails and says so"
        (and (string=? "failed" (job-state dir))
             (string-contains (read-text (string-append dir "/report.org")) "could not be made"))))))

(test-group "the sandbox"
  (let* ((work (home-path "work"))
         (store "/gnu/store")
         (command (begin (mkdir-p work) (sandbox-command work "true"))))
    (test-equal "has Guix's store when there is one" '("--ro-bind-try" "/gnu/store" "/gnu/store")
      (let loop ((c command)) (if (equal? (cadr c) store) (list-head c 3) (loop (cdr c)))))
    (test-assert "nothing of your home but the copy"
      (every (lambda (a) (or (not (string-prefix? (getenv "HOME") a)) (string-prefix? work a)
                             (string-contains a ":")))
             command))
    ;; A profile is a link into the store: ~/.guix-profile, /etc/profiles.
    (let* ((tool (search-path (parse-path (getenv "PATH")) "guile"))
           (real (dirname (canonicalize-path tool)))
           (profile (home-path ".guix-profile")))
      (symlink (dirname real) profile)
      (set-project-environment! work (list (string-append "PATH=" profile "/bin")))
      ((@@ (agent jobs) save-environment!) work work)
      (test-equal "a profile's programs are found in the store" real
        (car (parse-path (cadr (member "PATH" (sandbox-command work "true")))))))))

(test-group "a background job"
  (let* ((project (home-path "code/zeta"))
         (notebook (chats-path "code/zeta")))
    (git-repo! project)
    (write-file "home/code/zeta/a.txt" "one\ntwo\nthree\n")
    (system* "git" "-C" project "add" "a.txt")
    (system* "git" "-C" project "commit" "-q" "-m" "first")
    (write-file "home/code/zeta/a.txt" "one\ntwo\nthree\nfour\n")    ; not committed
    (write-file "home/code/zeta/notes.txt" "untracked\n")
    (write-file "home/chats/code/zeta/brief.org" "#+TITLE: zeta\n* State\nThree lines.\n* Next\nMore.\n")
    (agent-script (string-append (getcwd) "/bin/agent"))
    (parameterize ((retry-delays '(0 0 0)))
      (with-mock (list (call-reply "shell" '((command . "cat notes.txt && grep -c . a.txt")) #:id "s1")
                       (call-reply "edit-file" '((path . "a.txt") (old . "two\n") (new . "2\n")) #:id "e1")
                       (text-reply "Changed two to 2 in a.txt."))
        (lambda (url requests)
          (setenv "OPENAI_API_KEY" "test-key")
          (setenv "AGENT_BASE_URL" url)
          (let ((dir (start-job! notebook "Write two as a digit" #:done-when "a.txt says 2")))
            (test-assert "it runs" (job-running? dir))
            (test-assert "it counts" (member dir (running-jobs)))
            (wait-for-job dir)
            (unsetenv "AGENT_BASE_URL")
            (unsetenv "OPENAI_API_KEY")
            (test-equal "it ends done" "done" (job-state dir))
            (let ((shell-output (assoc-ref (car (outputs (second (requests)))) "output")))
              (test-assert "its copy has your uncommitted and untracked files"
                (and (string-contains shell-output "untracked") (string-contains shell-output "4"))))
            (test-assert "it started from the brief and the task"
              (let ((r (first (requests))))
                (and (string-contains (assoc-ref r "instructions") "background job")
                     (string-contains (assoc-ref r "instructions") "Three lines."))))
            (test-equal "with only its own tools" '("read-file" "edit-file" "shell")
              (map (lambda (t) (assoc-ref t "name")) (vector->list (assoc-ref (first (requests)) "tools"))))
            (test-equal "your files are untouched" "one\ntwo\nthree\nfour\n" (read-text (string-append project "/a.txt")))
            (test-assert "the report" (string-contains (read-text (string-append dir "/report.org")) "Changed two to 2"))
            (test-assert "the diff, against your state"
              (string-contains (read-text (string-append dir "/diff.patch")) "-two\n+2\n three\n four"))
            (test-assert "its copy is gone" (not (file-exists? (job-ref* dir "WORK"))))
            (let-values (((proposals skipped) (job-proposals dir)))
              (test-equal "accepting proposes the change in your file"
                (list (list (string-append project "/a.txt") "one\ntwo\nthree\nfour\n" "one\n2\nthree\nfour\n"))
                proposals)
              (test-equal "nothing left over" '() skipped))
            (test-equal "it is the newest finished job here" dir (newest-done-job notebook))
            (accept-job! dir '())
            (test-equal "taken" "accepted" (job-state dir))
            (test-assert "one line in the brief"
              (string-contains (brief-text notebook) "Three lines.\n- Job "))
            (test-equal "the job's folder from a file in it" dir (job-dir-of (string-append dir "/report.org")))))))
    (parameterize ((max-jobs 0))
      (test-equal "at most so many at once" 'error
        (car (parameterize ((current-notebook notebook))
               (call-tool "start-job" "{\"task\":\"x\",\"done_when\":\"y\"}")))))
    (parameterize ((in-job? #t) (current-notebook notebook))
      (test-equal "a job starts no job" 'error
        (car (call-tool "start-job" "{\"task\":\"x\",\"done_when\":\"y\"}"))))))

(test-group "private folders stay out of other chats"
  (write-file "home/health/results.txt" "Secret test phrase.\n")
  (parameterize ((private-folders (list (home-path "health"))))
    (parameterize ((current-notebook (chats-path "code/alpha")))
      (test-equal "a private folder's file" 'error
        (car (call-tool "read_file" (scm->json-string `((path . ,(home-path "health/results.txt")))))))
      (test-equal "a private notebook's brief" 'error
        (car (call-tool "read_file" (scm->json-string `((path . ,(chats-path "papers/thesis/brief.org"))))))))
    (parameterize ((current-notebook (chats-path "health")))
      (test-equal "a private chat reads them" 'ok
        (car (call-tool "read_file" (scm->json-string `((path . ,(home-path "health/results.txt"))))))))))

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "agent")
(system* "rm" "-rf" tmp)
(exit (zero? failures))
