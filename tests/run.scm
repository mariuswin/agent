;;; The harness's tests: guile -L . tests/run.scm  (or make check)

(use-modules (srfi srfi-64)
             (ice-9 popen)
             (srfi srfi-1)
             (ice-9 match)
             (ice-9 rdelim)
             (json)
             (agent store)
             (agent tools)
             (agent context)
             (agent model)
             (agent loop)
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

(test-group "read_file"
  (test-equal "reads a file" '(ok . "Hello from the test file.\nSecond line.")
    (call-tool "read_file" (scm->json-string `((path . ,hello)))))
  (test-equal "reads part of a file" '(ok . "Second line.\n[lines 2-2 of 2]")
    (call-tool "read_file" (scm->json-string `((path . ,hello) (offset . 2) (limit . 1)))))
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
              (test-assert "the model gets the first lines" (string-prefix? "line 0 of" sent))
              (test-assert "and the path" (string-contains sent "results/big1.txt"))
              (test-assert "not the rest" (< (string-length sent) 4000))
              (test-assert "the whole result is saved"
                (file-exists? (string-append (chat-notebook chat) "/results/big1.txt"))))))))))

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
        (let ((port (open-pipe* OPEN_BOTH "env" "OPENAI_API_KEY=test-key"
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
          (let ((first-request (first (requests))))
            (test-equal "Hubert's tools are offered, in order" '("eval-scheme" "read-file")
              (map (lambda (t) (assoc-ref t "name")) (vector->list (assoc-ref first-request "tools"))))
            (test-equal "with string parameters" #("code")
              (assoc-ref (assoc-ref (vector-ref (assoc-ref first-request "tools") 0) "parameters")
                         "required")))
          (test-equal "Hubert's result goes to the model" "(\"Moving the picker to Guile\")"
            (assoc-ref (car (outputs (second (requests)))) "output"))
          (close-port port))))))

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

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "agent")
(system* "rm" "-rf" tmp)
(exit (zero? failures))
