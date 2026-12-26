;;; agent.scm: the assistant in Hubert (build step 2).
;;;
;;; Load it from ~/.config/hubert/init.scm:
;;;
;;;   (load "/home/marius/Sync/Code/agent/hubert/agent.scm")
;;;   (bind! global-map "Alt+KeyA" 'agent-ask)
;;;
;;; Hubert starts the harness (bin/agent --serve) as its own process the
;;; first time you ask, and talks to it in Scheme data, one datum per line
;;; (see agent/serve.scm in this repository). The answer streams into the
;;; read-only buffer *agent*, a page of its own: asking does not bring it
;;; forward (no windows beside yours; see DEVIATIONS.md).

(define agent-root
  ;; The repository this file is in.
  (let ((f (current-filename)))
    (if f (path-parent (path-parent f)) (string-append (home-directory) "/Sync/Code/agent"))))

(define-option agent-provider 'openai
  "The model provider: openai (GPT), redpill (the TEE provider) or zai.
Takes effect when the harness starts next (agent-restart)."
  '(openai redpill zai))

(define (agent-default-command)
  (let ((key (case (option 'agent-provider)
               ((redpill) "REDPILL_API_KEY")
               ((zai) "ZAI_API_KEY")
               (else "OPENAI_API_KEY"))))
    (list "app-secret" "run" key "--"
          "env" (string-append "AGENT_PROVIDER=" (symbol->string (option 'agent-provider)))
          "nix" "run" agent-root "--" "--serve")))

(define-option agent-command #f
  "The harness to start, a program and its arguments, or #f for the
default (app-secret with the provider's key, then nix run). It must speak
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

(define (agent-show-question text editor)
  (let* ((sel (assq 'selection editor))
         (lines (assq 'lines editor))
         (where (let ((f (assq 'file editor)) (n (assq 'name editor)))
                  (cond ((and f (string? (cadr f))) (abbreviate (cadr f)))
                        (n (cadr n))
                        (else #f)))))
    (output-append agent-buffer
                   (string-append
                    "\n> " text "\n"
                    (cond ((and sel lines where)
                           (format "  (selection: ~a, lines ~a-~a)\n"
                                   where (+ 1 (cadr lines)) (+ 1 (caddr lines))))
                          (where (format "  (in ~a)\n" where))
                          (else ""))
                    "\n"))))

(define-command (agent-ask)
  "Ask the assistant. Your cursor, selection and open buffers go with the
question; the answer streams into the *agent* buffer, which stays where it
is until you turn to it (agent-show)."
  (let ((editor (editor-context)))
    (let ((text (read-string "Ask")))
      (when (and text (not (string=? text "")))
        (agent-show-question text editor)
        (set! agent-busy? #t)
        (message "Agent: answering (agent-show turns to it)")
        (agent-send (list 'ask (cons 'text text) (cons 'editor editor)))))))

(define-command (agent-show)
  "Show the *agent* buffer."
  (output-buffer agent-buffer #t))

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
     (output-append agent-buffer "\n")
     (message "Agent: the answer is in *agent*"))
    ((error)
     (set! agent-busy? #f)
     (output-append agent-buffer (format "\n[stopped: ~a]\n" (cadr datum)))
     (message "Agent: ~a" (cadr datum)))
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

;; The sign in the status line: add agent to set-status-line! to see it.
(define-status-segment (agent)
  (if agent-busy? "agent…" ""))
