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
;;; the README's decisions). Earlier questions and answers on it are protected; you
;;; write after the last "> ", and an answer goes in above anything you
;;; write meanwhile.

(define agent-root
  ;; The repository this file is in.
  (let ((f (current-filename)))
    (if f (path-parent (path-parent f)) (string-append (home-directory) "/Sync/Code/schemer"))))

(define-option agent-provider 'openai
  "The model provider: openai (GPT), redpill (the TEE provider) or zai.
Takes effect when the harness starts next (agent-restart)."
  '(openai redpill zai))

(define (agent-default-command)
  ;; The harness reads the provider's key from KeePassXC itself.
  (list "env" (string-append "AGENT_PROVIDER=" (symbol->string (option 'agent-provider)))
        "nix" "run" agent-root "--" "--serve"))

(define-option agent-command #f
  "The harness to start, a program and its arguments, or #f for the
default (nix run with the provider). It must speak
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

(define agent-page-ready? #f)
(define agent-pending-editor '())       ; what Alt+A saw, sent with the next message
(define agent-notes '())                ; for the agent with the next message, newest first

(add-hook! 'proposal-answered
  (lambda (note) (set! agent-notes (cons note agent-notes))))

(define (agent-page!)
  ;; The chat page: earlier questions and answers are protected, you type
  ;; after the last "> ", and answers go in above what you type.
  (unless agent-page-ready?
    (set! agent-page-ready? #t)
    (output-buffer agent-buffer)
    (output-input agent-buffer)
    (output-append agent-buffer "> ")))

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

(define-command (agent-ask)
  "Ask the assistant about what you are looking at: turns to the *agent*
page with your cursor and selection noted; write the question and send it
with Ctrl+Enter."
  (let ((editor (editor-context)))
    (agent-page!)
    (unless (agent-page? editor)
      (set! agent-pending-editor editor)
      (output-append agent-buffer (agent-about editor)))
    (agent-turn-to-page)))

(define-command (agent-send-input)
  "Send what you wrote on the *agent* page."
  (let ((text (string-trim-both (output-take-input agent-buffer))))
    (if (string=? text "")
        (message "Agent: write a question after the >")
        (let ((editor (if (null? agent-notes)
                          agent-pending-editor
                          (append agent-pending-editor
                                  (list (cons 'notes (reverse agent-notes)))))))
          (set! agent-pending-editor '())
          (set! agent-notes '())
          (output-append agent-buffer "\n\n")
          (set! agent-busy? #t)
          (agent-send (list 'ask (cons 'text text) (cons 'editor editor)
                            (cons 'tools (ai-tools))))))))

(define-command (agent-ctrl-enter)
  "Ctrl+Enter: send on the *agent* page, accept a proposed edit the cursor
is in, a new line below elsewhere."
  (cond ((agent-page? (editor-context)) (agent-send-input))
        ((proposal-here?) (accept-proposal))
        (else (open-line-below))))

(define-command (agent-stop)
  "Stop the agent's turn at once."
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
  (agent-turn-to-page))

(define-command (agent-restart)
  "End the harness; it starts again with the next question. A turn that
was running continues from its saved chat when you ask again."
  (process-stop agent-process)
  (set! agent-running? #f)
  (set! agent-busy? #f)
  (message "Agent stopped"))

(define (agent-event datum)
  (case (car datum)
    ((text) (output-append agent-buffer (cadr datum)))
    ((tool) (output-append agent-buffer (format "\n[~a ~a]\n" (cadr datum) (caddr datum))))
    ((retry) (message "Agent: ~a; trying again (~a of 3) in ~a s"
                      (cadddr datum) (cadr datum) (caddr datum)))
    ((queued) (message "Agent: added to the running turn"))
    ((done)
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (output-append agent-buffer "\n\n> ")
     (unless (agent-page? (editor-context))
       (message "Agent: the answer is in *agent*")))
    ((stopped)
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (output-append agent-buffer "\n[stopped]\n\n> ")
     (message "Agent: stopped"))
    ((error)
     (set! agent-busy? #f)
     (set-agent-cursor! #f)
     (output-append agent-buffer (format "\n[stopped: ~a]\n\n> " (cadr datum)))
     (message "Agent: ~a" (cadr datum)))
    ((call)
     ;; The agent calls a command: Hubert checks and runs it (ai-call), and
     ;; may ask you first.
     (let* ((id (cadr datum))
            (r (ai-call (caddr datum) (cadddr datum))))
       (agent-send (list 'result id (car r) (cdr r)))))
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
      (set! agent-running? #f)
      (when agent-busy?
        (set! agent-busy? #f)
        (message "Agent: the harness ended (~a)" code)))))

;; Ctrl+Enter sends on the agent page (a Scheme command now instead of the
;; built-in, so it can tell where it is).
(bind! cua-map "Ctrl+Enter" 'agent-ctrl-enter)
(bind! cua-map "Escape" 'agent-escape)

;; The sign in the status line: add agent to set-status-line! to see it.
(define-status-segment (agent)
  (if agent-busy? "agent…" ""))
