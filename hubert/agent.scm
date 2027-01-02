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
;;; the agent hears your answers with your next message.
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

(define-option agent-pi-session (getenv "SCHEMER_PI_SESSION")
  "Optional experimental session name. Applies at agent-restart with a
Schemer checkout that supports --serve-pi. Leave unset for normal chats.")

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
   ;; An installed harness (Schemium's schemer package), else this
   ;; repository through Nix.
   (cond ((option 'agent-pi-session)
          => (lambda (name) (list "schemer" "--serve-pi" name)))
         ((search-path (parse-path (or (getenv "PATH") "")) "schemer")
          (list "schemer" "--serve"))
         (else (list "nix" "run" agent-root "--" "--serve")))))

(define-option agent-command #f
  "The harness to start, a program and its arguments, or #f for the
default (schemer from PATH, else nix run on this repository). It must speak
the protocol of agent/serve.scm on stdin and stdout.")

(define agent-process 4711)             ; the process id for Hubert
(define agent-buffer "*agent*")
(define agent-running? #f)
(define agent-busy? #f)

(define (agent-start!)
  (unless agent-running?
    (set! agent-running? #t)
    (apply process-start agent-process (or (option 'agent-command) (agent-default-command)))))

(define (agent-send datum)
  (agent-start!)
  (process-send agent-process (string-append (format "~s" datum) "\n")))

(define agent-pending-editor '())       ; what Alt+A saw, sent with the next message
(define agent-notes '())                ; for the agent with the next message, newest first

(use-modules (ice-9 regex))

;;; Session Auto. Identity matters: turning off and back on while a
;;; command is suspended must never revive the old permission.
(define agent-auto #f)                  ; window, root, Git directory identity
(define agent-origin #f)                ; captured with agent-pending-editor
(define agent-auto-turn #f)
(define agent-auto-awaiting #f)

(define (agent-manual!)
  (set! agent-auto #f)
  (set! agent-origin #f)
  (set! agent-auto-turn #f)
  (set! agent-auto-awaiting #f))

(define (agent-scope dir)
  (false-if-exception
   (let* ((w (window-id)) (root (project-root dir))
          (git (lstat (string-append root "/.git"))))
     (and (exact-integer? w) (not (equal? root "/"))
          (equal? dir (canonicalize-path dir))
          (or (equal? root dir) (string-prefix? (string-append root "/") dir))
          (eq? 'directory (stat:type git))
          (not (agent-blocked-path? root)) (not (agent-private-path? root))
          (not (under? root (agent-chats-folder)))
          (not (string-match "/[.](ssh|gnupg|config|local|aws)(/|$)" root))
          (list w root (stat:dev git) (stat:ino git))))))

(define (agent-editor-scope editor)
  (false-if-exception
   (let* ((file (assq 'file editor)) (folder (assq 'folder editor))
          (p (and file (cadr file))))
     (cond ((and p (not folder) (equal? p (canonicalize-path p))
                 (not (agent-blocked-path? p)))
            (agent-scope (path-parent p)))
           ((and folder (not p)) (agent-scope (cadr folder)))
           (else #f)))))

(define (agent-check-scope!)
  (when (and agent-auto
             (not (false-if-exception
                   (and (equal? agent-auto (agent-scope (current-directory*)))
                        (let ((editor (editor-context)))
                          (or (agent-page? editor)
                              (equal? agent-auto (agent-editor-scope editor))))))))
    (agent-manual!))
  agent-auto)

;; Even if a second switch has overtaken the first, the first event
;; still invalidates the session. Only the chat page inherits a scope.
(add-hook! 'current-changed
  (lambda (path)
    (when (and (agent-check-scope!) (not (equal? path agent-buffer))
               (not (false-if-exception
                     (and (equal? path (canonicalize-path path))
                          (equal? agent-auto
                                  (agent-scope (if (file-is-directory? path) path (path-parent path))))))))
      (agent-manual!))))
(add-hook! 'tick agent-check-scope!)

(define-command (agent-toggle-edit-mode)
  "Toggle AUTO for direct edits from this project and window. Never saves."
  (cond ((or (not (defined? 'agent-call?)) (agent-call?)) #f)
        (agent-auto (agent-manual!) (message "Agent: manual edits"))
        ((or agent-busy?
             (not (defined? 'answer-proposal-by-id)) (not (procedure? answer-proposal-by-id))
             (not (defined? 'propose-for-agent)) (not (procedure? propose-for-agent)))
         (message "Agent: AUTO unavailable"))
        (else
         (let ((editor (editor-context)))
           (set! agent-auto (if (agent-page? editor) agent-origin (agent-editor-scope editor))))
         (if (agent-check-scope!)
             (message "Agent: AUTO in ~a" (cadr agent-auto))
             (message "Agent: open a project file first")))))

(define (agent-begin-turn! editor session)
  (set! agent-auto-turn #f)
  (if (and session (eq? session agent-auto) (not agent-busy?)
           (not (agent-call?)) (equal? agent-origin session)
           (equal? session (agent-editor-scope editor)) (agent-check-scope!))
      (set! agent-auto-awaiting (list 'turn))
      (agent-manual!))
  (set! agent-origin #f))

(define (agent-check-chat! notebook)
  (when agent-auto
    (let ((root (cadr agent-auto)) (home (home-directory)))
      (if (and agent-auto-awaiting (not agent-chat-private?) (agent-check-scope!)
               (equal? notebook
                       (string-append (agent-chats-folder)
                                      (if (string-prefix? (string-append home "/") root)
                                          (substring root (string-length home))
                                          (string-append "/root" root)))))
          (set! agent-auto-turn agent-auto-awaiting)
          (agent-manual!)))
    (set! agent-auto-awaiting #f)))

(define (agent-live? turn)
  (and turn (eq? turn agent-auto-turn) agent-busy? (agent-check-scope!)))

;; Bound both Git time and output. Compare the raw blob (no filters,
;; external diffs or stat cache) with BOTH index and HEAD. Run in a
;; child Guile under timeout; never wait for Git in Hubert.
(define agent-clean-program
  '(begin
     (use-modules (ice-9 popen) (ice-9 textual-ports) (ice-9 regex))
     (define root (cadr (command-line)))
     (define file (caddr (command-line)))
     (define (git . args)
       (let* ((p (apply open-pipe* OPEN_READ "git" "--literal-pathspecs"
                        "--no-optional-locks" "--no-replace-objects" "--no-lazy-fetch"
                        "-c" "core.fsmonitor=false" "-C" root args))
              (s (get-string-n p 1024)))
         (unless (and (zero? (close-pipe p)) (string? s) (< (string-length s) 1024))
           (exit 1))
         s))
     (let* ((hash (git "hash-object" "--no-filters" "--" file))
            (oid (string-drop-right hash 1)))
       (unless (and (string-match "^([0-9a-f]{40}|[0-9a-f]{64})$" oid)
                    (equal? (git "rev-parse" "--show-toplevel") (string-append root "\n"))
                    (equal? (git "ls-files" "-v" "--stage" "--" file)
                            (string-append "H 100644 " oid " 0\t" file "\n"))
                    (equal? (git "ls-tree" "HEAD" "--" file)
                            (string-append "100644 blob " oid "\t" file "\n")))
         (exit 1)))
     (display "clean\n")))

(define agent-check-id 810000)
(define agent-check #f)
(define agent-clean? #f)
(define agent-deadline 0)

(define (agent-check-git root file finish)
  (set! agent-check-id (+ agent-check-id 1))
  (set! agent-clean? #f)
  (set! agent-deadline (+ (now-ms) 3000))
  (process-start agent-check-id "env" "-i" (string-append "PATH=" (getenv "PATH"))
                 "GIT_CONFIG_NOSYSTEM=1" "GIT_TERMINAL_PROMPT=0" "LC_ALL=C"
                 "timeout" "-k" "1" "2" "guile" "--no-auto-compile" "-c"
                 (format "~s" agent-clean-program) root file)
  (set! agent-check finish))

(add-hook! 'process-output
  (lambda (id line)
    (when (and agent-check (eqv? id agent-check-id))
      (set! agent-clean? (if (or agent-clean? (not (equal? line "clean"))) 'invalid #t)))))

(define (agent-finish-check! ok?)
  (let ((finish agent-check))
    (set! agent-check #f)
    (finish ok?)))

(add-hook! 'process-exit
  (lambda (id code)
    (when (and agent-check (eqv? id agent-check-id))
      (agent-finish-check! (and (eqv? code 0) (eq? agent-clean? #t)
                                (< (now-ms) agent-deadline))))))
(add-hook! 'tick
  (lambda ()
    (when (and agent-check (>= (now-ms) agent-deadline))
      (process-stop agent-check-id)
      (agent-finish-check! #f))))

;; Positive list of simple paths and edits, then veto risky contexts in
;; BOTH versions (including tokens assembled across the replacement).
(define (agent-risk? s)
  (string-match
   (string-append "secret|credential|password|passwd|token|key|auth|private|passphrase|certificate|"
                  "config|settings|permission|grant|command|#:ai|agent-call|ai-call|ai-tools|"
                  "allow|deny|privilege|capabilit|define-option|set-option|bind!|acl|consent|"
                  "guix|package|flake|guile|init[.]|rc[.]scm|[.]env|api[_-]?key|encrypt|"
                  "manifest|profile|environment|policy|access|sudo|chmod|chown|"
                  "system[*! (]|spawn|exec|shell|process-|eval|hook|sandbox|trust|#!|begin_src|load |open-pipe|run-|curl |wget ")
   (string-downcase s)))

(define (agent-file-stamp root path)
  (let* ((rel (substring path (+ 1 (string-length root)))) (s (lstat path)))
    (and (string-prefix? (string-append root "/") path)
         (string-match "^([a-zA-Z0-9_-]+/)*[a-zA-Z0-9_-]+[.](scm|md|txt|org)$" rel)
         (not (string-match "(^|/)(agents?|claude|hubert|ai|tools?|prompts?|brief|env|pass|keys?|ssh|system|home|host|build|setup)[./]"
                            (string-downcase rel)))
         (not (agent-risk? rel)) (not (agent-blocked-path? path))
         (not (agent-private-path? path))
         (equal? path (canonicalize-path path))
         (equal? agent-auto (agent-scope (path-parent path)))
         (eq? 'regular (stat:type s)) (= 1 (stat:nlink s))
         (= #o644 (stat:perms s)) (< 0 (stat:size s) 65536)
         (list (stat:dev s) (stat:ino s) (stat:size s)
               (stat:ctime s) (stat:ctimensec s)))))

(define (agent-snapshot turn path old new)
  (and (agent-live? turn)
       (not (equal? old new)) (not (string-null? (string-trim-both old)))
       (every (lambda (s) (and (< (string-length s) 512)
                               (string-match "^[A-Za-z0-9 ,._-]+$" s))) (list old new))
       (let* ((root (cadr agent-auto)) (stamp (agent-file-stamp root path))
              (before (and stamp (call-with-input-file path
                                   (lambda (port)
                                     (set-port-encoding! port "UTF-8")
                                     (set-port-conversion-strategy! port 'error)
                                     ((@ (ice-9 textual-ports) get-string-n) port 65536)))))
              (at (and before (string-contains before old)))
              (after (and at (string-append (substring before 0 at) new
                                            (substring before (+ at (string-length old)))))))
         (and at (not (string-contains before old (+ at 1)))
              (not (string-index before #\nul))
              (not (agent-risk? before)) (not (agent-risk? after))
              (equal? before (or (buffer-text path) before))
              (list turn root path old new stamp before after)))))

;; Revalidate on both sides of the asynchronous Git check. Hubert makes
;; the final check atomically with removing the marks, not another edit.
(define (agent-try-answer id finish turn root path old new stamp before after)
  (define (unchanged?)
    (and (agent-live? turn)
         (equal? stamp (agent-file-stamp root path))
         (equal? after (buffer-text path))))
  (define (checked clean?)
    (finish
     (false-if-exception
      (and clean? (unchanged?)
           (equal? (answer-proposal-by-id id #t before) (list path old new new #t))
           (cons 'ok (format "AUTO accepted proposal ~a in ~a (not saved)." id path))))))
  (and (exact-integer? id) (> id 0) (unchanged?) (not agent-check)
       (begin (agent-check-git root (substring path (+ 1 (string-length root))) checked) #t)))

;; Observe only the dynamic extent of this direct ai-call, including
;; across Hubert's suspend/resume. Do not replace the registered command,
;; parse its prose, or re-run a proposal to get its number.
(define agent-observe (make-parameter #f))
(when (defined? 'propose-for-agent)
  (let ((original propose-for-agent))
    (set! propose-for-agent
          (lambda (path old new)
            (let* ((observe (agent-observe))
                   (record (and observe (false-if-exception (observe path old new))))
                   (id (original path old new)))
              (when record (record id))
              id)))))

(define* (agent-call id name args #:optional page-offset)
  (let ((turn agent-auto-turn) (process agent-process)
        (count 0) (snapshot #f) (number #f))
    (define (observe path old new)
      (set! count (+ 1 count))
      (and (= count 1) (= 3 (length args)) (string? (assoc-ref args "path"))
           (equal? old (assoc-ref args "old")) (equal? new (assoc-ref args "new"))
           (begin
             (set! snapshot (agent-snapshot turn path old new))
             (lambda (id) (set! number id)))))
    (let ((r (parameterize ((agent-observe (and turn (equal? name "propose-edit") observe)))
               (if (and page-offset (equal? name "read-file") (defined? 'agent-page-reader))
                   (let ((page #f))
                     (define (read-page p)
                       (let ((value (%query (list 'buffer-text p page-offset))))
                         (cond ((not value) (set! page (cons 'disk (canonicalize-path p))) "")
                               ((eq? value 'past-end) (error 'read-file "offset is past the end"))
                               ((string? value) value)
                               (else (set! page (cons 'buffer value)) ""))))
                     (let ((result (parameterize ((agent-page-reader read-page)) (ai-call name args))))
                       (if (and page (eq? (car result) 'ok)) page result)))
                   (ai-call name args)))))
      (define (finish accepted)
        (when (= process agent-process)
          (let ((result (or accepted r)))
            (agent-send (list 'result id (car result) (cdr result))))))
      (unless (and snapshot (= count 1) (eq? 'ok (car r))
                   (false-if-exception (apply agent-try-answer number finish snapshot)))
        (finish #f)))))

(add-hook! 'proposal-answered
  (lambda (note) (set! agent-notes (cons note agent-notes))))

(define (agent-page!)
  ;; The chat page: earlier questions and answers are protected, you type
  ;; after the last "> ", and answers go in above what you type.
  ;; Each window owns its buffers. Closing the page also drops its input.
  (unless (output-typed agent-buffer)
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
  (let* ((m (string-match "\"path\"[ \t]*:[ \t]*\"(([^\"\\]|\\\\.)*)\"" args))
         (what (cond (m (abbreviate (match:substring m 1)))
                     ((string=? args "{}") "")
                     ((> (string-length args) 80) (string-append (substring args 0 80) "…"))
                     (else args)))
         (line (string-trim-both (string-append name " " what))))
    (string-append "`" (string-map (lambda (c) (if (memv c '(#\` #\newline)) #\' c)) line) "`")))

(define agent-tool-last? #f)            ; is a tool's line the page's last?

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
  (when (and (option 'agent-pi-session) (not agent-busy?))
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
              (set! draft next))
            (set! agent-notes '()))
          (set! agent-view-key key)
          (set! agent-view-stale? #f)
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
  ;; without repeating a stale selection or approving another Auto edit.
  (let ((folder (assq 'folder agent-view-editor)) (file (assq 'file agent-view-editor)))
    (cond ((and folder (string? (cadr folder))) (list folder))
          ((and file (string? (cadr file))) (list (list 'folder (path-parent (cadr file)))))
          (else '()))))

(define-command (agent-ask)
  "Ask the assistant about what you are looking at: turns to the *agent*
page with your cursor and selection noted; write the question and send it
with Ctrl+Enter."
  (let ((editor (editor-context)))
    (when (and agent-busy? (option 'agent-pi-session) (not (agent-page? editor)))
      (error 'agent-ask "Wait for the running turn or stop it before switching projects"))
    (agent-page!)
    (unless (agent-page? editor)
      (set! agent-origin (and (defined? 'agent-call?) (not (agent-call?)) (agent-editor-scope editor)))
      (when (and agent-origin (defined? (quote output-folder))) (output-folder agent-buffer (cadr agent-origin)))
      (set! agent-pending-editor editor)
      (if (option 'agent-pi-session) (agent-history! editor)
          (agent-write (agent-about editor))))
    (agent-turn-to-page)))

(define-command (agent-send-input)
  "Send what you wrote on the *agent* page."
  (when (and (option 'agent-pi-session) agent-view-stale? (not agent-view-loading?))
    (agent-history! agent-view-editor))
  (when agent-view-loading? (error 'agent-send-input "Waiting for chat history"))
  (let* ((session agent-auto)
         (typed (output-take-input agent-buffer))
         (text (string-trim-both typed)))
    (if (string=? text "")
        (message "Agent: write a question after the >")
        (let ((editor (if (null? agent-notes)
                          agent-pending-editor
                          (append agent-pending-editor
                                  (list (cons 'notes (reverse agent-notes)))))))
          (agent-begin-turn! editor session)
          (set! agent-pending-editor (if (option 'agent-pi-session) (agent-view-context) '()))
          (set! agent-notes '())
          (agent-track! typed)
          (agent-break! 2)
          (set! agent-busy? #t)
          (agent-send (append (list 'ask (cons 'text text) (cons 'editor editor)
                                    (cons 'tools (ai-tools)))
                              (agent-environment editor)))))))

(define-command (agent-ctrl-enter)
  "Ctrl+Enter: send on the *agent* page, accept a proposed edit the cursor
is in, a new line below elsewhere."
  (cond ((agent-page? (editor-context)) (agent-send-input))
        ((proposal-here?) (accept-proposal))
        (else (open-line-below))))

(define-command (agent-stop)
  "Stop the agent's turn at once."
  (agent-manual!)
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
    (agent-turn-to-page)
    (when (and (option 'agent-pi-session) agent-view-stale?)
      (set! agent-pending-editor
        (if (and (agent-page? editor) (pair? agent-view-editor)) agent-view-editor editor))
      (agent-history! agent-pending-editor))))

(define-command (agent-model model)
  "Choose the model of this folder's chats, as \"provider/model\" (written
on the #+MODEL: line of its brief)."
  (agent-send (list 'model model (cons 'editor (editor-context)))))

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
  (agent-manual!)
  (if agent-busy?
      (message "Agent: a turn is running; stop it first (agent-stop)")
      (begin
        (message "Agent: starting a new chat")
        (agent-send (list 'new-chat (cons 'editor (editor-context)))))))

(define-command (agent-notebook)
  "Show this folder's notebook: brief.org, tasks.org, inbox.org, the chat,
old chats and jobs."
  (agent-send (list 'notebook (cons 'editor (editor-context)))))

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
         (editor (if (and (option 'agent-pi-session) (agent-page? current)
                          (pair? agent-view-editor))
                     (agent-view-context) current)))
    (agent-send (append (list 'job (cons 'task task) (cons 'done-when done-when) (cons 'check check))
                        (agent-environment editor)
                        (list (cons 'editor editor))))))

(define-command (agent-accept-job)
  "Take a finished or stopped job: its changes become proposals in your
buffers, to accept or reject one by one. The job is the one whose folder
you are in, else this folder's newest. Edit its diff.patch first to take less."
  (agent-send (list 'accept-job (cons 'editor (editor-context)))))

(define-command (agent-restart)
  "End the harness; it starts again with the next question. A turn that
was running continues from its saved chat when you ask again."
  (agent-manual!)
  (process-stop agent-process)
  (set! agent-process (+ agent-process 1))
  (set! agent-running? #f)
  (set! agent-busy? #f)
  (agent-detach-view!)
  (message "Agent stopped"))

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
  ((if (defined? 'propose-for-agent) propose-for-agent propose) path old new))

(define (agent-event datum)
  (when (memq (car datum) '(done error stopped new-chat))
    (set! agent-auto-turn #f) (set! agent-auto-awaiting #f))
  (when (memq (car datum) '(new-chat queued)) (agent-manual!))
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
     (agent-end-turn! #f)
     (unless (agent-page? (editor-context))
       (message "Agent: the answer is in *agent*")))
    ((stopped)
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (agent-end-turn! "[stopped]")
     (message "Agent: stopped"))
    ((error)
     (when agent-view-loading? (agent-detach-view!))
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (agent-end-turn! (format "[stopped: ~a]" (cadr datum)))
     (message "Agent: ~a" (cadr datum)))
    ((status) (set! agent-status (cdr datum)))
    ((chat) (set! agent-chat-private? (and (caddr datum) #t))
            (agent-check-chat! (cadr datum)))
    ((new-chat)
     (agent-page!)
     (agent-end-turn! "[new chat, from the brief]")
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
     (let ((yes (confirm "The agent asks" (caddr datum) "Go on")))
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
      (agent-manual!)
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
;; folder's model, the size and cost of its chat, and what the month cost
;; when there is a limit: "glm-5.1 12k $0.04", "agent… gpt-5.2 48k $0.31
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
               (jobs (if (and (option 'agent-pi-session) agent-view-key
                              (equal? (car agent-view-key) (agent-status-ref 'notebook)))
                         (length agent-live-jobs)
                         (or (agent-status-ref 'jobs) 0))))
          (join-strings
           (filter (lambda (s) (not (string=? s "")))
                   (list (if agent-busy? "agent…" "")
                         (if (agent-status-ref 'private) (string-append short " (private)") short)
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
  (string-append (if agent-auto "AUTO " "") (agent-status-text)))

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

(define (agent-private-brief? path)
  ;; A brief in the notebook of a private folder, or one that says so.
  (let ((home (home-directory)))
    (or
     (exists (lambda (l) (string-match "^#\\+private:[ \t]*(t|yes|true)[ \t]*$" (string-downcase l)))
             (read-lines path 30))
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

(define agent-private-cache (make-hash-table)) ; notebook folder -> (mtime . private?)

(define (agent-brief-private? dir)
  ;; Whether DIR/brief.org says #+PRIVATE: t (read again when it changed).
  (let* ((brief (string-append dir "/brief.org"))
         (m (mtime brief)))
    (and (> m 0)
         (let ((c (hash-ref agent-private-cache dir)))
           (if (and c (= (car c) m))
               (cdr c)
               (let ((v (and (exists (lambda (l) (string-match "^#\\+private:[ \t]*(t|yes|true)[ \t]*$"
                                                               (string-downcase l)))
                                     (read-lines brief 30))
                             #t)))
                 (hash-set! agent-private-cache dir (cons m v))
                 v))))))

(define (agent-private-path? path)
  ;; In a private folder, in its notebook, or in a notebook whose brief
  ;; says it is private.
  (let ((chats (agent-chats-folder)))
    (or (exists (lambda (f) (under? path (expand-home f))) agent-private-folders)
        (and (under? path chats)
             (or (agent-private-brief-path? path)
                 (let loop ((dir (if (file-is-directory?* path) path (path-parent path))))
                   (and (under? dir chats)
                        (or (agent-brief-private? dir)
                            (and (not (string=? dir chats)) (loop (path-parent dir)))))))))))

(define (file-is-directory?* p) (false-if-exception (file-is-directory? p)))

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
