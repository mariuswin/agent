;;; agent.scm: the assistant in Hubert.
;;;
;;; Load it from ~/.config/hubert/init.scm:
;;;
;;;   (load "/home/marius/Sync/Code/schemer/hubert/agent.scm")
;;;   (bind! global-map "Alt+KeyA" 'agent-ask)
;;;
;;; It binds Ctrl+Enter: on the *agent* page it sends what you wrote, in a
;;; proposed edit it accepts it, elsewhere it still opens a line below.
;;; Escape on the page stops a running turn (agent-stop does it anywhere).
;;; reject-proposal and next-proposal answer and find the agent's edits;
;;; the agent hears your answers with your next message in that chat.
;;;
;;; Hubert starts the harness (bin/agent --serve) as its own process the
;;; first time you ask, and talks to it in Scheme data, one datum per line
;;; (see agent/serve.scm in this repository). The answer streams into the
;;; buffer *agent*, a page of its own (no windows beside yours; see
;;; docs/decisions.md). Earlier questions and answers on it are protected; you
;;; write after the last "> ", and an answer goes in above anything you
;;; write meanwhile. The page reads as Markdown, rendered as your .md files
;;; are (Hubert's render-markup option, on in the paper flavour).

(define agent-root
  ;; The repository this file is in.
  (let ((f (current-filename)))
    (if f (path-parent (path-parent f)) (string-append (home-directory) "/Sync/Code/schemer"))))

(define-option agent-provider 'openai
  "The provider of models named without one (\"gpt-5.2\"): openai (API), chatgpt (plan),
openrouter, redpill (the TEE provider), zai, ollama or llamacpp (local
servers). Takes effect when the harness starts next (agent-restart)."
  '(openai chatgpt openrouter redpill zai ollama llamacpp))

(define-option agent-model #f
  "The model of a folder whose brief names none, as \"provider/model\"
(\"zai/glm-5.1\", \"openrouter/qwen/qwen3-coder\", \"ollama/qwen3\"), or #f
for the provider's default. agent-model sets one folder's model.")

(define-option agent-effort 'default
  "Reasoning effort for ChatGPT and OpenAI when the brief inherits it.
Default leaves the choice to the provider. Takes effect at agent-restart."
  '(default none minimal low medium high xhigh))

(define-option agent-trusted-model "redpill"
  "The model a private folder's chats use, and the only one (see private!).")

(define-option agent-monthly-limit #f
  "Dollars a month; at the limit the agent sends no more requests until you
raise it. #f: no limit.")

(define-option agent-prices #f
  "A file of prices for models the harness has none for: lines of
(\"provider/model\" input cached-input output), dollars per million tokens.")

(define-option agent-instructions #f
  "A file of instructions every chat gets besides the general ones: what the
assistant should know about this machine, or how you like its answers. #f:
none. Takes effect at agent-restart.")

(define agent-private-folders '())

(define (private! . folders)
  "Make FOLDERS private: their chats use only agent-trusted-model, and
what is in them stays out of other chats. Takes effect at agent-restart."
  (set! agent-private-folders (append agent-private-folders folders)))

(define-option agent-session (or (getenv "SCHEMER_SESSION") "main")
  "Named chat in each notebook. Use agent-restart after changing the name.")

(define-option agent-default-edit-mode 'manual
  "Mode when a chat opens. Auto can save files and run shell commands
and live Scheme as you without confirmation, with any model in use.
Stop cancels the turn. Use agent-toggle-edit-mode to change this chat."
  '(manual auto))

(define (agent-default-command)
  ;; The harness reads the providers' keys from passage or KeePassXC itself.
  (append
   (list "env" (string-append "AGENT_PROVIDER=" (symbol->string (option 'agent-provider)))
         (string-append "AGENT_TRUSTED_MODEL=" (option 'agent-trusted-model))
         (string-append "AGENT_PRIVATE=" (join-strings (map expand-home agent-private-folders) ":")))
   (if (option 'agent-model) (list (string-append "AGENT_MODEL=" (option 'agent-model))) '())
   (if (eq? (option 'agent-effort) 'default) '()
       (list (string-append "AGENT_EFFORT=" (symbol->string (option 'agent-effort)))))
   (if (option 'agent-monthly-limit)
       (list (format "AGENT_MONTHLY_LIMIT=~a" (option 'agent-monthly-limit)))
       '())
   (if (option 'agent-prices) (list (string-append "AGENT_PRICES=" (expand-home (option 'agent-prices)))) '())
   (if (option 'agent-instructions)
       (list (string-append "AGENT_INSTRUCTIONS=" (expand-home (option 'agent-instructions))))
       '())
   (list "schemer" "--serve" (option 'agent-session))))

(define-option agent-command #f
  "The harness to start, a program and its arguments, or #f for the
default (schemer from PATH). It must speak
the protocol of agent/serve.scm on stdin and stdout.")

(define agent-process 4711)             ; the process id for Hubert
(define agent-buffer "*agent*")
(define agent-running? #f)
(define agent-window #f)                ; the tab that started the harness, which ends with it
(define (agent-this-window) (and (defined? 'window-id) (window-id))) ; #f in an older Hubert
(define agent-busy? #f)

(define (agent-start!)
  (unless agent-running?
    (set! agent-running? #t)
    (set! agent-window (agent-this-window))
    (apply process-start agent-process (or (option 'agent-command) (agent-default-command)))))

(define (agent-send datum)
  (agent-start!)
  (process-send agent-process (string-append (format "~s" datum) "\n")))

(define agent-pending-editor '())       ; what Alt+A saw, sent with the next message
(define agent-notes '())                ; ((chat . note) ...): for that chat's next message, newest first
(define agent-proposed '())             ; ((file count chat) ...), #f for mixed ownership

(use-modules (ice-9 regex))

;;; A grant lives only in this Hubert process. Never restore it from a
;;; transcript, model output, command line, or a job's environment.
(define agent-auto #f)
(define agent-auto-turn #f)
(define agent-auto-awaiting #f)
(define agent-child #f)
(define agent-child-id 810000)
(define agent-child-deadline 0)

(define (agent-same-chat?)
  (and agent-auto (not agent-view-stale?) (not agent-view-loading?)
       (equal? agent-auto (list (window-id) agent-process agent-view-key))))

(define (agent-live?)
  (and agent-busy? (eq? agent-auto-turn agent-auto) (agent-same-chat?)))

(define (agent-default-auto?)
  (eq? 'auto (option 'agent-default-edit-mode)))

(define (agent-select-auto!)
  (set! agent-auto (list (window-id) agent-process agent-view-key)))

;; The selected mode can survive a stopped turn. Permission to act
;; always ends here, until a fresh send and matching notebook reply.
(define (agent-cancel-turn!)
  (when (and agent-auto-turn (defined? 'cancel-run-scheme)
             (defined? 'run-scheme-waits) (assv-ref run-scheme-waits (window-id)))
    (cancel-run-scheme))
  (set! agent-auto-turn #f)
  (set! agent-auto-awaiting #f)
  (when agent-child
    (agent-child 'exit #f)))

(define* (agent-manual! #:optional reason)
  (when (and agent-auto reason) (message "Schemer: Auto off (~a)" reason))
  (agent-cancel-turn!)
  (set! agent-auto #f))

(define (agent-interrupt!)
  (if (and (agent-default-auto?) (not agent-view-loading?))
      (agent-cancel-turn!)
      (agent-manual!)))

(define-command (agent-toggle-edit-mode)
  "Toggle full Auto for this chat. Auto can save files, run commands, use Git and jj, and evaluate live Scheme as you without further prompts."
  (cond ((agent-call?) #f)
        (agent-auto (agent-manual!) (message "Schemer: manual"))
        ((or agent-busy? agent-view-loading? agent-view-stale? (not agent-view-key)
             (not (agent-page? (editor-context))))
         (message "Open the chat and wait for its history before enabling Auto"))
        (else
         (agent-select-auto!)
         (message "AUTO: file writes, shell and live Scheme enabled for this chat"))))

(define (agent-begin-turn! session)
  (unless agent-busy?
    (set! agent-auto-turn #f)
    (set! agent-auto-awaiting (and session (agent-same-chat?) session))))

(define (agent-check-chat! notebook)
  ;; Only the server knows the actual notebook after resolving the project.
  ;; Stop can arrive before this reply. Ignore the cancelled handshake
  ;; while keeping the selected mode for the next send.
  (when (and agent-auto (or agent-auto-awaiting agent-auto-turn))
    (if (and (agent-same-chat?) (eq? agent-auto-awaiting agent-auto)
             (equal? notebook (car agent-view-key)))
        (set! agent-auto-turn agent-auto)
        (agent-manual! "chat identity changed")))
  (set! agent-auto-awaiting #f))

(define (agent-tools)
  (if (not (agent-same-chat?)) (ai-tools)
      (cons '("shell" "Auto: run COMMAND in the chat's folder as the user, including builds, Git and jj. No further confirmation. Exit status and last 24000 bytes returned." ("command"))
            (map (lambda (item)
                   (cond
                    ((equal? (car item) "propose-edit")
                     (list (car item) "Auto: immediately replace unique OLD with NEW in PATH and save. Use empty OLD for a new or empty file. Never overwrite an unsaved draft." (caddr item)))
                    ((equal? (car item) "run-scheme")
                     (list (car item) "Auto: evaluate Guile CODE in running PART with its full rights and return output and values without further confirmation. Definitions last until PART exits. Use shell for commands and builds." (caddr item)))
                    (else item)))
                 (ai-tools)))))

;; Children use Hubert's process group cleanup. Bound output before sending
;; it to the UI, including a single line from a very large build log.
(define (agent-child! argv input finish)
  (when agent-child (error "A command is already running"))
  (set! agent-child-id (+ 1 agent-child-id))
  (set! agent-child-deadline (+ (now-ms) (if input 30000 1800000)))
  (let ((lines '()) (grant agent-auto))
    (set! agent-child
      (lambda (kind value)
        (if (eq? kind 'line)
            (set! lines (cons value lines))
            (begin
              (set! agent-child #f)
              (process-stop agent-child-id)
              (finish
               (if (and (eq? grant agent-auto) (agent-live?))
                   (cons (if (eqv? value 0) 'ok 'error)
                         (format "Exit ~a~%~a" value (string-join (reverse lines) "\n")))
                   '(error . "Auto stopped.")))))))
    (apply process-start agent-child-id "bash" "-o" "pipefail" "-c"
           "\"$@\" 2>&1 | tail -c 24000" "schemer" argv)
    (when input (process-send agent-child-id (format "~s~%" input)))))

(add-hook! 'tick
  (lambda ()
    (when (and agent-auto (not (output-typed agent-buffer))) (agent-manual! "chat closed"))
    (when (and agent-child (>= (now-ms) agent-child-deadline))
      (agent-child 'exit 124))))
(add-hook! 'process-output
  (lambda (id line)
    (when (and agent-child (eqv? id agent-child-id)) (agent-child 'line line))))
(add-hook! 'process-exit
  (lambda (id code)
    (when (and agent-child (eqv? id agent-child-id)) (agent-child 'exit code))))

(define (agent-argument args name)
  (let ((value (assoc-ref args name)))
    (unless (string? value) (error "Expected a string" name))
    value))

(define (agent-auto-call name args finish)
  (define (arg name) (agent-argument args name))
  (let* ((context (agent-view-context))
         (folder (if (pair? context) (cadar context) (home-directory))))
    (cond
     ((equal? name "shell")
      ;; SSH can still open Hubert's controlling terminal with stdin closed.
      ;; Fail unattended prompts, but keep ssh-agent and Git helpers usable.
      (agent-child! (list "sh" "-c"
                          (string-append "cd \"$1\" && "
                                         "export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=false "
                                         "SSH_ASKPASS_REQUIRE=force SSH_ASKPASS=false && "
                                         "exec sh -c \"$2\" </dev/null")
                          "schemer" folder (arg "command")) #f finish))
     ((equal? name "propose-edit")
      (let* ((path (expand-home (arg "path")))
             (file (if (string-prefix? "/" path) path (string-append folder "/" path)))
             (input (list file (arg "old") (arg "new") (buffer-text file))))
        (when (agent-blocked-path? file) (error "Path unavailable" file))
        (when (> (string-length (format "~s" input)) 1800000)
          (error "Edit too large. Use a smaller change or shell."))
        (agent-child! (list "guile" "--no-auto-compile" "-s"
                            (string-append agent-root "/hubert/write-edit.scm"))
                      input finish)))
     (else
      ;; Only commands explicitly registered as tools may be dispatched.
      ;; In particular the model cannot toggle Auto via the command registry.
      (let ((cmd (find-command (string->symbol name))))
        (finish
         (if (and cmd (eq? (command-ai cmd) 'ask))
             (cons 'ok (result->text
                        (apply (command-proc cmd)
                               (map (lambda (p) (arg (symbol->string p))) (command-params cmd)))))
             (ai-call name args))))))))

(define* (agent-call id name args #:optional page-offset)
  (let ((process agent-process) (chat agent-view-key)
        (proposed (let ((path (and (equal? name "propose-edit") (not (agent-live?)) (assoc-ref args "path"))))
                    (and (string? path)
                         (let ((path (expand-home path)))
                           (if (string-prefix? "/" path) path (string-append (current-directory*) "/" path)))))))
    (define (finish r)
      (when (and proposed (pair? r) (eq? (car r) 'ok)) (agent-note-proposal! proposed chat))
      (when (= process agent-process)
        (agent-send (list 'result id (car r) (cdr r)))))
    (catch #t
      (lambda ()
        (cond
         ((and page-offset (equal? name "read-file") (defined? 'agent-page-reader))
          (let ((page #f))
            (define (read-page p)
              (let ((value (%query (list 'buffer-text p page-offset))))
                (cond ((not value) (set! page (cons 'disk (canonicalize-path p))) "")
                      ((eq? value 'past-end) (error 'read-file "offset is past the end"))
                      ((string? value) value)
                      (else (set! page (cons 'buffer value)) ""))))
            (let ((result (parameterize ((agent-page-reader read-page)) (ai-call name args))))
              (finish (if (and page (eq? (car result) 'ok)) page result)))))
         ((agent-live?)
          (parameterize ((agent-call? #t)) (agent-auto-call name args finish)))
         (else (finish (ai-call name args)))))
      (lambda (key . data) (finish (cons 'error (format "~a ~s" key data)))))))

;;; What you answered goes to the chat that proposed it, with its next
;;; message: a note quotes the file, which may be private or belong to a
;;; project on another model. You may answer while another chat is shown.
(define (agent-real-path path) (or (false-if-exception (canonicalize-path path)) path))

(define (agent-note-proposal! path chat)
  ;; The answer hook identifies the file. When two chats have pending
  ;; edits in it we cannot infer which one should receive a quotation.
  (let* ((path (agent-real-path path)) (entry (assoc path agent-proposed)))
    (if entry
        (set-cdr! entry (list (+ 1 (cadr entry)) (and (equal? chat (caddr entry)) chat)))
        (set! agent-proposed (cons (list path 1 chat) agent-proposed)))))

(define (agent-note-answer! note path)
  (let* ((real (and path (agent-real-path path)))
         (entry (and real (assoc real agent-proposed)))
         (chat (if entry (caddr entry) agent-view-key)))
    (when entry
      (if (= (cadr entry) 1)
          (set! agent-proposed (delq entry agent-proposed))
          (set-car! (cdr entry) (- (cadr entry) 1))))
    (when (and chat
               (not (and path (defined? 'secret-path?) (secret-path? path)))
               (or (not path) (agent-private-chat? chat)
                   (not (or (agent-private-path? path) (agent-private-path? real)))))
      (set! agent-notes (cons (cons chat note) agent-notes)))))

(define (agent-private-chat? chat)
  (and (pair? chat)
       (or (agent-private-path? (car chat))
           (and agent-chat-private? (equal? chat agent-view-key)))))

(define (agent-take-notes!)
  "The notes for the chat shown, oldest first; they are then told."
  (let ((mine? (lambda (e) (equal? (car e) agent-view-key))))
    (let ((notes (reverse (map cdr (filter mine? agent-notes)))))
      (set! agent-notes (filter (lambda (e) (not (mine? e))) agent-notes))
      notes)))

(add-hook! 'proposal-answered
  (lambda (note)
    ;; An older Hubert does not say which file.
    (agent-note-answer! note (and (defined? 'answered-path) (answered-path)))))

(define (agent-visible-editor editor)
  "EDITOR as a chat may see it: of the other open buffers, a private one is
not named unless you look at a private file."
  (let* ((path (lambda (key) (let ((e (assq key editor))) (and e (pair? (cdr e)) (string? (cadr e)) (cadr e)))))
         (here (or (path 'file) (path 'folder)))
         (private? (and here (agent-private-path? here))))
    (define (visible? b)
      (or (not (string? b)) (not (string-prefix? "/" b))
          (and (not (and (defined? 'secret-path?) (secret-path? b)))
               (or private? (not (or (agent-private-path? b)
                                     (agent-private-path? (agent-real-path b))))))))
    (map (lambda (e)
           (if (eq? (car e) 'buffers) (cons 'buffers (filter visible? (cdr e))) e))
         editor)))

(define (agent-page!)
  ;; The chat page: earlier questions and answers are protected, you type
  ;; after the last "> ", and answers go in above what you type.
  ;; Each window owns its buffers. Closing the page also drops its input.
  (unless (output-typed agent-buffer)
    (agent-manual! "chat reopened")
    ;; Started from another tab (agent-notebook there), it would end with
    ;; that one, and its answers would not count as this chat's for Auto.
    (when (and agent-running? (not agent-busy?) (not (equal? agent-window (agent-this-window))))
      (agent-end-harness!))
    (set! agent-view-key #f)
    (set! agent-view-stale? #t)
    (output-buffer agent-buffer)
    (when (defined? 'proposal-chat!) (proposal-chat! agent-buffer))
    (when (defined? 'output-type) (output-type agent-buffer "agent.md"))
    (output-input agent-buffer)
    (agent-write "> ")))

;; What is on the page is Markdown, and a code block or formula left open
;; (an answer cut off, a tool call in the middle) would take in everything
;; below it. So the page's writer keeps track of what is open and ends it
;; before it writes anything of its own.
(define agent-line "")                  ; the page's last line so far
(define agent-blank 2)                  ; line breaks the page ends with
(define agent-open #f)                  ; what ends the open block, or #f

(define (agent-fence line)
  ;; The ``` or ~~~ (or longer) LINE starts with, or #f.
  (let ((m (string-match "^[ \t]*(```+|~~~+)" line)))
    (and m (match:substring m 1))))

(define (agent-track-line! line)
  ;; As Hubert finds blocks (scan in render/src/markup.rs).
  (define (opens? open close)
    (let ((t (string-trim line)))
      (and (string-prefix? open t)
           (not (string-contains t close (string-length open))))))
  (cond ((not agent-open)
         (set! agent-open (or (agent-fence line)
                              (and (opens? "$$" "$$") "$$")
                              (and (opens? "\\[" "\\]") "\\]"))))
        ((if (member agent-open '("$$" "\\]"))
             (string-contains line agent-open)
             (agent-fence line))
         (set! agent-open #f))))

(define (agent-track! text)
  (string-for-each
   (lambda (c)
     (cond ((char=? c #\newline)
            (agent-track-line! agent-line)
            (set! agent-line "")
            (set! agent-blank (+ agent-blank 1)))
           (else
            (set! agent-line (string-append agent-line (string c)))
            (set! agent-blank 0))))
   text))

(define (agent-write text)
  "Add TEXT to the page."
  (unless (string=? text "")
    (agent-track! text)
    (output-append agent-buffer text)))

(define (agent-break! breaks)
  "End an open block and the line; at least BREAKS line breaks (2: a blank
line) then end the page."
  (when (and agent-open (not (string=? agent-line "")))
    (agent-write "\n"))
  (when agent-open
    (agent-write (string-append agent-open "\n")))
  (when (< agent-blank breaks)
    (agent-write (make-string (- breaks agent-blank) #\newline))))

(define (agent-prompt!)
  (agent-break! 2)
  (agent-write "> "))

(define (agent-tool-line name args)
  ;; One line in code: the tool and the file it works on, else its
  ;; arguments cut short (the chat's file has them in full).
  (define (number-field key)
    (let ((match (string-match (string-append "\"" key "\"[ \t]*:[ \t]*\"?(-?[0-9]+)") args)))
      (and match (match:substring match 1))))
  (let* ((m (string-match "\"path\"[ \t]*:[ \t]*\"(([^\"\\]|\\\\.)*)\"" args))
         (what (cond (m (abbreviate (match:substring m 1)))
                     ((string=? args "{}") "")
                     ((> (string-length args) 80) (string-append (substring args 0 80) "…"))
                     (else args)))
         (offset (and m (equal? name "read-file") (number-field "offset")))
         (limit (and m (equal? name "read-file") (number-field "limit")))
         (line (string-trim-both
                (string-append name " " what
                               (if offset (string-append " offset=" offset) "")
                               (if limit (string-append " limit=" limit) "")))))
    (string-append "`" (string-map (lambda (c) (if (memv c '(#\` #\newline)) #\' c)) line) "`")))

(define agent-tool-last? #f)            ; is a tool's line the page's last?

(define (agent-in-tab thunk)
  "Run THUNK in the tab that has the page, or in a new one."
  (if (defined? 'turn-to-page)
      (turn-to-page agent-buffer thunk #f)
      (thunk)))                         ; an older Hubert: in this window

(define (agent-turn-to-page)
  (agent-page!)
  (output-buffer agent-buffer #t)
  (goto-char 1000000000))               ; the end, where you type

(define (agent-about editor)
  ;; "[file, lines 3-5] " for the selection Alt+A saw, or "".
  (let ((sel (assq 'selection editor))
        (lines (assq 'lines editor))
        (where (let ((f (assq 'file editor)) (n (assq 'name editor)))
                 (cond ((and f (string? (cadr f))) (abbreviate (cadr f)))
                       (n (cadr n))
                       (else #f)))))
    (cond ((and sel lines where)
           (format "[~a, lines ~a-~a] " where (+ 1 (cadr lines)) (+ 1 (caddr lines))))
          (where (format "[~a] " where))
          (else ""))))

(define (agent-page? editor)
  (let ((n (assq 'name editor)))
    (and n (equal? (cadr n) agent-buffer)
         (let ((f (assq 'file editor))) (not (and f (cadr f)))))))

;; The page belongs to one named notebook at a time. Match replies to
;; the request that opened it, even when two project switches race.
(define agent-view 0)
(define agent-view-key #f)
(define agent-view-editor '())
(define agent-drafts '())
(define agent-view-loading? #f)
(define agent-view-stale? #t)
(define agent-job-lines '())
(define agent-live-jobs '())

(define (agent-detach-view!)
  ;; The page and unsent draft outlive a harness. Retain the notebook
  ;; key until the next successful history reply identifies its owner.
  (set! agent-view (+ 1 agent-view))
  (set! agent-view-loading? #f)
  (set! agent-view-stale? #t)
  (set! agent-job-lines '())
  (set! agent-live-jobs '()))

(define (agent-history! editor)
  (when (not agent-busy?)
    (set! agent-view (+ 1 agent-view))
    (set! agent-view-loading? #t)
    ;; Retain only the location. A large selection is needed once.
    (set! agent-view-editor (filter (lambda (item) (memq (car item) '(file folder))) editor))
    (agent-send (list 'history (cons 'generation agent-view) (cons 'editor agent-view-editor)))))

(define (agent-history-row row)
  (let ((role (car row)) (text (cadr row)))
    (string-append (cond ((eq? role 'user) "> ")
                         ((eq? role 'assistant) "") (else "Job · "))
                   text "\n\n")))

(define (agent-restore! generation notebook name rows pending)
  (when (= generation agent-view)
    (when (and agent-auto (not (equal? agent-view-key (cons notebook name))))
      (agent-manual! "chat changed"))
    (set! agent-view-loading? #f)
    (set! agent-live-jobs (map car pending))
    (let ((draft (output-typed agent-buffer)) (key (cons notebook name)))
      (when (and draft (not agent-busy?))
        (when (or agent-view-stale? (not (equal? key agent-view-key)))
          ;; Store only nonempty drafts for inactive notebooks.
          (when (and agent-view-key (not (equal? key agent-view-key)))
            (let ((next (or (assoc-ref agent-drafts key) '("" 0))))
              (set! agent-drafts
                (filter (lambda (item) (not (member (car item) (list key agent-view-key))))
                        agent-drafts))
              (unless (string-null? (car draft))
                (set! agent-drafts (cons (cons agent-view-key draft) agent-drafts)))
              (set! draft next)))
          (set! agent-view-key key)
          (set! agent-view-stale? #f)
          (when (agent-default-auto?) (agent-select-auto!))
          (set! agent-open #f)
          (set! agent-line "")
          (set! agent-blank 2)
          (set! agent-tool-last? #f)
          (output-clear agent-buffer)
          (output-append agent-buffer
            (string-append
             (format "Session ~a · ~a\n\n" name (abbreviate notebook))
             (apply string-append (map agent-history-row rows))
             (apply string-append
                    (map (lambda (item) (format "[running ~a] ~a\n" (car item) (cadr item))) pending))))
          (output-input agent-buffer)
          (agent-write "> ")
          (output-set-input agent-buffer (car draft) (or (cadr draft) (string-length (car draft)))))
        (when (pair? agent-pending-editor) (agent-write (agent-about agent-pending-editor)))))))

(define (agent-job-update! generation id state text)
  (when (and (= generation agent-view) (output-typed agent-buffer))
    (when id
      (set! agent-live-jobs (filter (lambda (job) (not (equal? id job))) agent-live-jobs))
      (when (eq? state 'running) (set! agent-live-jobs (cons id agent-live-jobs))))
    (let ((line (if (eq? state 'finished) text
                    (format "[~a~a] ~a" state (if id (string-append " " id) "") text))))
      ;; Append above the editable input. Never clear or refocus the
      ;; page for a job event, even when the cursor is reading history.
      (if agent-busy?
          (set! agent-job-lines (cons line agent-job-lines))
          (begin (output-append agent-buffer (string-append "\n" line "\n\n> "))
                 (message "Agent: ~a" (car (string-split line #\newline))))))))

(define (agent-view-context)
  ;; Subsequent questions on the chat page keep the original folder,
  ;; without repeating a stale selection.
  (let ((folder (assq 'folder agent-view-editor)) (file (assq 'file agent-view-editor)))
    (cond ((and folder (string? (cadr folder))) (list folder))
          ((and file (string? (cadr file))) (list (list 'folder (path-parent (cadr file)))))
          (else '()))))

(define-command (agent-ask)
  "Ask the assistant about what you are looking at: turns to the *agent*
page with your cursor and selection noted; write the question and send it
with Ctrl+Enter."
  (let* ((editor (editor-context)) (here? (agent-page? editor)))
    (agent-in-tab
     (lambda ()
       (cond (here? (agent-page!))
             (agent-busy? (message "Agent: a turn is running; what you were looking at is not taken along"))
             (else
              (agent-page!)
              (set! agent-pending-editor editor)
              (agent-history! editor)
              (when (and (defined? 'output-folder) (pair? (agent-view-context)))
                (output-folder agent-buffer (cadar (agent-view-context))))))
       (agent-turn-to-page)))))

(define-command (agent-send-input)
  "Send what you wrote on the *agent* page."
  (when (and agent-view-stale? (not agent-view-loading?))
    (agent-history! agent-view-editor))
  (when agent-view-loading? (error 'agent-send-input "Waiting for chat history"))
  (let* ((session agent-auto)
         (typed (output-take-input agent-buffer))
         (text (string-trim-both typed)))
    (if (string=? text "")
        (message "Agent: write a question after the >")
        (let* ((seen (agent-visible-editor agent-pending-editor))
               (notes (agent-take-notes!))
               (editor (if (null? notes) seen (append seen (list (cons 'notes notes))))))
          (agent-begin-turn! session)
          (set! agent-pending-editor (agent-view-context))
          (agent-track! typed)
          (agent-break! 2)
          (set! agent-busy? #t)
          (agent-send (append (list 'ask (cons 'text text) (cons 'editor editor)
                                    (cons 'tools (agent-tools)))
                              (agent-environment editor)))))))

(define-command (agent-ctrl-enter)
  "Ctrl+Enter: send on the *agent* page, accept a proposed edit the cursor
is in, a new line below elsewhere."
  (cond ((agent-page? (editor-context)) (agent-send-input))
        ((proposal-here?) (accept-proposal))
        (else (open-line-below))))

(define-command (agent-stop)
  "Stop the agent's turn at once."
  (agent-interrupt!)
  (if agent-busy?
      (agent-send '(stop))
      (message "Agent: nothing to stop")))

(define-command (agent-escape)
  "Escape: stop a running turn on the *agent* page, else collapse the
selection."
  (if (and agent-busy? (agent-page? (editor-context)))
      (agent-stop)
      (collapse-selection)))

(define-command (agent-show)
  "Turn to the *agent* page."
  (let ((editor (editor-context)))
    (agent-in-tab
     (lambda ()
       (agent-turn-to-page)
       (when (and agent-view-stale? (not agent-view-loading?))
         (set! agent-pending-editor
           (if (and (agent-page? editor) (pair? agent-view-editor)) agent-view-editor editor))
         (agent-history! agent-pending-editor))))))

(define (agent-target)
  (let ((editor (editor-context)))
    (if (and (agent-page? editor) (pair? (agent-view-context)))
        (agent-view-context) editor)))

(define-command (agent-model model)
  "Choose the model of this folder's chats, as \"provider/model\" (written
on the #+MODEL: line of its brief)."
  (agent-send (list 'model model (cons 'editor (agent-target)))))

(define-command (agent-effort)
  "Choose reasoning effort for this folder. Model support varies."
  (let* ((editor (editor-context))
         (target (if (and (agent-page? editor) (pair? agent-pending-editor))
                     agent-pending-editor editor))
         (level (pick "Reasoning effort" 'items
                      (cons* (candidate "inherit" "inherit" "Use the harness setting")
                             (candidate "default" "default" "Let the provider decide")
                             (map (lambda (s) (candidate s s))
                                  '("none" "minimal" "low" "medium" "high" "xhigh"))))))
    (when level (agent-send (list 'effort level (cons 'editor target))))))

(define-command (agent-new-chat)
  "Start a new chat in this folder: the brief is brought up to date, the
chat goes to the notebook's old/ folder, and the next question starts from
the brief alone."
  (if agent-busy?
      (message "Agent: a turn is running; stop it first (agent-stop)")
      (begin
        (agent-manual! "new chat")
        (message "Agent: starting a new chat")
        (agent-send (list 'new-chat (cons 'editor (agent-target)))))))

(define-command (agent-notebook)
  "Show this folder's notebook: brief.org, tasks.org, inbox.org, the chat,
old chats and jobs."
  (agent-send (list 'notebook (cons 'editor (agent-target)))))

(define (agent-environment editor)
  ;; ((environment "NAME=VALUE" ...)) of the project in EDITOR, for a job's
  ;; shell: only one you allowed Hubert to load, and only once it has.
  (let* ((entry (lambda (key) (let ((e (assq key editor))) (and e (pair? (cdr e)) (string? (cadr e)) (cadr e)))))
         (path (or (entry 'file) (entry 'folder)))
         (vars (and path (defined? 'known-environment) (known-environment path))))
    (if vars (list (cons 'environment vars)) '())))

(define-command (agent-start-job task done-when check)
  "Start a background job on TASK in this folder's project: it works alone
on a copy and reports back with a diff. DONE-WHEN says when it is done.
CHECK is a command that proves it, such as make check: it runs in the copy
at the end and its result is in the report; leave it empty for none."
  (let* ((current (editor-context))
         (editor (if (and (agent-page? current)
                          (pair? agent-view-editor))
                     (agent-view-context) current)))
    (agent-send (append (list 'job (cons 'task task) (cons 'done-when done-when) (cons 'check check))
                        (agent-environment editor)
                        (list (cons 'editor editor))))))

(define-command (agent-accept-job)
  "Take a finished or stopped job: its changes become proposals in your
buffers, to accept or reject one by one. The job is the one whose folder
you are in, else this folder's newest. Edit its diff.patch first to take less."
  (agent-send (list 'accept-job (cons 'editor (agent-target)))))

(define-command (agent-restart)
  "End the harness; it starts again with the next question. A turn that
was running continues from its saved chat when you ask again."
  (agent-manual! "restart")
  (agent-end-harness!)
  (set! agent-busy? #f)
  (agent-detach-view!)
  (message "Agent stopped"))

(define (agent-end-harness!)
  (process-stop agent-process)
  (set! agent-process (+ agent-process 1))
  (set! agent-running? #f))

(define (agent-end-turn! note)
  ;; NOTE (or #f) on a line of its own, then room for the next question.
  (set! agent-tool-last? #f)
  (when note
    (agent-break! 2)
    (agent-write note))
  (for-each (lambda (line) (agent-break! 2) (agent-write line)) (reverse agent-job-lines))
  (set! agent-job-lines '())
  (agent-prompt!))

(define (agent-propose path old new)
  ;; Hubert asks first when the change gives the agent more to do (#:ai);
  ;; an older one only proposes.
  (let ((chat agent-view-key)
        (r ((if (defined? 'propose-for-agent) propose-for-agent propose) path old new)))
    (when (integer? r) (agent-note-proposal! path chat))
    r))

(define (agent-event datum)
  (define was-auto? agent-auto)
  (define (revoked?) (and was-auto? (not agent-auto)))
  (cond ((eq? (car datum) 'new-chat) (agent-manual!))
        ((memq (car datum) '(stopped error)) (agent-interrupt!))
        ((eq? (car datum) 'done)
         (set! agent-auto-turn #f) (set! agent-auto-awaiting #f)))
  (case (car datum)
    ((history) (apply agent-restore! (cdr datum)))
    ((job-update) (apply agent-job-update! (cdr datum)))
    ((text)
     (when agent-tool-last?
       (set! agent-tool-last? #f)
       (agent-break! 2))
     (agent-write (cadr datum)))
    ((tool)
     (agent-break! (if agent-tool-last? 1 2))
     (agent-write (agent-tool-line (cadr datum) (caddr datum)))
     (set! agent-tool-last? #t))
    ((retry) (message "Agent: ~a; trying again (~a of 3) in ~a s"
                      (cadddr datum) (cadr datum) (caddr datum)))
    ((queued) (message "Agent: added to the running turn"))
    ((done)
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (agent-end-turn! (and (pair? (cdr datum)) (format "[~a]" (cadr datum))))
     (unless (agent-page? (editor-context))
       (message "Agent: the answer is in *agent*")))
    ((stopped)
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (agent-end-turn! (if (revoked?) "[stopped, Auto off]" "[stopped]"))
     (message "Agent: stopped"))
    ((error)
     (when agent-view-loading? (agent-detach-view!))
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (agent-end-turn! (format "[stopped~a: ~a]" (if (revoked?) ", Auto off" "") (cadr datum)))
     (message "Agent: ~a" (cadr datum)))
    ((status) (set! agent-status (cdr datum)))
    ((chat) (set! agent-chat-private? (and (caddr datum) #t))
            (agent-check-chat! (cadr datum)))
    ((new-chat)
     (agent-page!)
     (agent-detach-view!)
     (agent-end-turn! "[new chat, from the brief]")
     (agent-history! agent-view-editor)
     (message "Agent: new chat"))
    ((note) (message "Agent: ~a" (cadr datum)))
    ((notebook) (open-folder (cadr datum)))
    ((job-done)
     (message "Agent: job ~a: ~a (report.org in ~a)" (cadddr datum) (caddr datum)
              (abbreviate (cadr datum))))
    ((proposals)
     ;; A job's diff, made into proposals; what did not fit is told.
     (let* ((dir (cadr datum))
            (changes (caddr datum))
            (skipped (cadddr datum))
            (failures (filter-map (lambda (c)
                                    (let ((r (agent-propose (car c) (cadr c) (caddr c))))
                                      (and (string? r) (format "~a: ~a" (abbreviate (car c)) r))))
                                  changes)))
       (agent-send (list 'job-accepted dir failures))
       (message "Agent: ~a proposals from the job~a~a" (- (length changes) (length failures))
                (if (null? failures) "" (format "; did not fit: ~a" (join-strings failures "; ")))
                (if (null? skipped) "" (format "; ~a" (join-strings skipped "; "))))))
    ((call)
     ;; The agent calls a command: Hubert checks and runs it (ai-call), and
     ;; may ask you first.
     (agent-call (cadr datum) (caddr datum) (cadddr datum)
                 (let ((extra (cddddr datum)))
                   (and (= (length extra) 2) (eq? (car extra) 'disk-page)
                        (integer? (cadr extra)) (cadr extra)))))
    ((confirm)
     (let ((yes (or (agent-live?) (confirm "The agent asks" (caddr datum) "Go on"))))
       (agent-send (list 'answer (cadr datum) yes))))
    (else (log-line "agent: unknown event ~s" datum))))

(add-hook! 'process-output
  (lambda (id line)
    (when (eqv? id agent-process)
      (let ((datum (false-if-exception (read (open-input-string line)))))
        (if (pair? datum)
            (agent-event datum)
            (log-line "agent: ~a" line))))))

(add-hook! 'process-exit
  (lambda (id code)
    (when (eqv? id agent-process)
      (agent-manual! "service exited")
      (set! agent-process (+ agent-process 1))
      (set! agent-running? #f)
      (agent-detach-view!)
      (when agent-busy?
        (set! agent-busy? #f)
        (message "Agent: the harness ended (~a)" code)))))

;; Ctrl+Enter sends on the agent page (a Scheme command now instead of the
;; built-in, so it can tell where it is).
(bind! cua-map "Ctrl+Enter" 'agent-ctrl-enter)
(bind! cua-map "Escape" 'agent-escape)

;; The status line: add agent to set-status-line! to see it. It shows the
;; folder's model and effort, the size and cost of its chat, and what the month cost
;; when there is a limit: "glm-5.1 12k $0.04", "agent… gpt-5.2 high 48k $0.31
;; month $12.10/50".
(define agent-status '())               ; from the harness's (status ...) events

(define (agent-status-ref key) (let ((e (assq key agent-status))) (and e (cdr e))))

(define (agent-money x) (format "$~,2f" x))

(define (agent-status-text)
  (let ((model (agent-status-ref 'model)))
    (if (not model)
        (if agent-busy? "agent…" "")
        (let* ((short (let ((i (string-index model #\/)))
                        (if i (substring model (+ i 1) (string-length model)) model)))
               (tokens (or (agent-status-ref 'tokens) 0))
               (cost (agent-status-ref 'cost))
               (limit (agent-status-ref 'limit))
               (jobs (if (and agent-view-key
                              (equal? (car agent-view-key) (agent-status-ref 'notebook)))
                         (length agent-live-jobs)
                         (or (agent-status-ref 'jobs) 0))))
          (join-strings
           (filter (lambda (s) (not (string=? s "")))
                   (list (if agent-busy? "agent…" "")
                         (if (agent-status-ref 'private) (string-append short " (private)") short)
                         (or (agent-status-ref 'effort) "")
                         (if (> tokens 0) (format "~ak" (quotient (+ tokens 500) 1000)) "")
                         (if (and cost (> tokens 0))
                             (string-append (agent-money cost) (if (agent-status-ref 'cost-known) "" "+?"))
                             "")
                         (if limit
                             (format "month ~a/~a" (agent-money (or (agent-status-ref 'month) 0)) limit)
                             "")
                         (if (> jobs 0) (format "jobs ~a" jobs) "")))
           " ")))))

(define-status-segment (agent)
  (string-append (cond ((agent-same-chat?) "AUTO ")
                       ((and agent-view-key (not agent-view-stale?)) "MANUAL ")
                       (else ""))
                 (agent-status-text)))

;; The numbers follow the folder you are in, while the harness runs: at
;; once when what you look at changes (current-changed), and on the tick.
(define agent-status-folder #f)

(define (agent-refresh-status! . path)
  (when agent-running?
    (let* ((p (and (pair? path) (string? (car path)) (car path)))
           ;; A buffer without a file ("*agenda*") keeps the folder.
           (dir (cond ((and p (> (string-length p) 0) (char=? (string-ref p 0) #\/))
                       (false-if-exception
                        (project-root (if (false-if-exception (file-is-directory? p)) p (path-parent p)))))
                      (p #f)
                      (else (false-if-exception (project-root (current-directory*)))))))
      (when (and dir (not (equal? dir agent-status-folder)))
        (set! agent-status-folder dir)
        (agent-send (list 'status (cons 'editor (list (list 'folder dir)))))))))

(add-hook! 'current-changed agent-refresh-status!)
(add-hook! 'tick (lambda () (agent-refresh-status!)))

;;; Kinds: the briefs of all folders, (q 'brief "picker"), and the jobs,
;;; (q 'job (field 'state "running")). A job is a folder: open it to see
;;; its conversation and report, delete it to stop the job.

(define (agent-chats-folder)
  (or (getenv "AGENT_CHATS") (string-append (home-directory) "/chats")))

(define (agent-private-header? path)
  ;; Same spellings and first 31 lines as (agent notebook) org-keyword.
  (exists (lambda (line)
            (and (string-match "^(#\\+)?private:[ \t]*(t|yes|true)[ \t]*$" (string-downcase line)) #t))
          (read-lines path 31)))

(define (agent-private-brief? path)
  ;; A brief in the notebook of a private folder, or one that says so.
  (let ((home (home-directory)))
    (or
     (agent-private-header? path)
     (exists (lambda (f)
              (let* ((f (expand-home f))
                     (mirror (if (under? f home)
                                 (string-append (agent-chats-folder) (substring f (string-length home) (string-length f)))
                                 (string-append (agent-chats-folder) "/root" f))))
                (under? path mirror)))
            agent-private-folders))))

;;; Private folders stay out of other chats: Hubert's guard keeps them from
;;; read-file, propose-edit and q while the agent works for a chat that is
;;; not private. The harness says at each turn whose chat it is.

(define agent-chat-private? #f)

(define agent-private-cache (make-hash-table))

(define (agent-brief-private? dir)
  ;; A brief can be replaced or marked private within the same second.
  (let* ((brief (string-append dir "/brief.org"))
         (st (false-if-exception (stat brief))))
    (and st
         (let ((stamp (list (stat:ino st) (stat:mtime st) (stat:mtimensec st) (stat:size st)))
               (cached (hash-ref agent-private-cache dir)))
           (if (and cached (equal? (car cached) stamp))
               (cdr cached)
               (let ((private? (agent-private-header? brief)))
                 (hash-set! agent-private-cache dir (cons stamp private?))
                 private?))))))

(define (agent-private-path? path)
  ;; In a private folder, in its notebook, or in a notebook whose brief
  ;; says it is private.
  (let ((chats (agent-chats-folder)))
    (or (exists (lambda (f) (under? path (expand-home f))) agent-private-folders)
        (and (not (under? path chats)) (agent-private-by-brief? path))
        (and (under? path chats)
             (or (agent-private-brief-path? path)
                 (let loop ((dir (if (file-is-directory?* path) path (path-parent path))))
                   (and (under? dir chats)
                        (or (agent-brief-private? dir)
                            (and (not (string=? dir chats)) (loop (path-parent dir)))))))))))

(define (file-is-directory?* p) (false-if-exception (file-is-directory? p)))

(define (agent-private-by-brief? path)
  ;; In a project whose brief, in its notebook, says it is private.
  (let ((home (home-directory)) (chats (agent-chats-folder)))
    (let loop ((dir path))
      (cond ((member dir (list home "/" "")) #f)
            ((agent-brief-private? (if (under? dir home)
                                       (string-append chats (substring dir (string-length home) (string-length dir)))
                                       (string-append chats "/root" dir)))
             #t)
            (else (loop (path-parent dir)))))))

(define (agent-private-brief-path? path)
  ;; Under the notebook (mirror) of a private folder.
  (let ((home (home-directory)))
    (exists (lambda (f)
              (let ((f (expand-home f)))
                (under? path (if (under? f home)
                                 (string-append (agent-chats-folder) (substring f (string-length home) (string-length f)))
                                 (string-append (agent-chats-folder) "/root" f)))))
            agent-private-folders)))

(add-agent-path-guard!
 (lambda (path)
   (and (not agent-chat-private?) (agent-private-path? path))))

(define-kind 'brief
  #:paths (lambda ()
            (filter (lambda (p) (string=? (path-last p) "brief.org"))
                    (walk-files (agent-chats-folder) '("brief.org"))))
  #:fields (lambda (path)
             (let ((project (path-last (path-parent path))))
               (if (and (agent-call?) (agent-private-brief? path))
                   ;; The agent sees a private folder's brief by name only.
                   `((title . ,project) (project . ,project) (private . #t) (text . ""))
                   (let ((lines (read-lines path 30)))
                     `((title . ,(note-title path lines))
                       (project . ,project)
                       (related . ,(let ((r (exists (lambda (l) (and (string-prefix? "#+RELATED:" l)
                                                                       (substring l 10 (string-length l))))
                                                    lines)))
                                     (if r (split-tags r) '())))
                       (changed . ,(mtime path))))))))

(define (agent-org-keyword lines key)
  (let ((prefix (string-append "#+" key ":")))
    (exists (lambda (l) (and (string-prefix? prefix l)
                             (string-trim-both (substring l (string-length prefix) (string-length l)))))
            lines)))

(define-kind 'job
  #:paths (lambda ()
            (filter (lambda (p) (string=? (path-last p) "job.org"))
                    (walk-files (agent-chats-folder) '("job.org"))))
  #:fields (lambda (path)
             (if (and (agent-call?) (agent-private-brief? path))
                 `((title . ,(path-last (path-parent path))) (private . #t) (text . ""))
                 (let ((lines (read-lines path 12)))
                   `((title . ,(or (agent-org-keyword lines "TITLE") (path-last (path-parent path))))
                     (state . ,(or (agent-org-keyword lines "STATE") ""))
                     (folder . ,(or (agent-org-keyword lines "FOLDER") ""))
                     (started . ,(or (agent-org-keyword lines "STARTED") ""))
                     (changed . ,(mtime path)))))))
