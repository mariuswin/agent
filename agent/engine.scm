;;; Guile adaptation of @earendil-works/pi-agent-core 1.8.0,
;;; dist/agent-loop.js (runLoop, sequential tool execution).
;;; MIT License
;;; Copyright (c) 2026 Earendil Inc.
;;;
;;; Permission is hereby granted, free of charge, to any person obtaining a copy
;;; of this software and associated documentation files (the "Software"), to deal
;;; in the Software without restriction, including without limitation the rights
;;; to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
;;; copies of the Software, and to permit persons to whom the Software is
;;; furnished to do so, subject to the following conditions:
;;; The above copyright notice and this permission notice shall be included in all
;;; copies or substantial portions of the Software.
;;;
;;; THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
;;; IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
;;; FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
;;; AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
;;; LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
;;; OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
;;; SOFTWARE.

(define-module (agent engine)
  #:use-module (agent loop)
  #:use-module (agent session)
  #:use-module (agent model)
  #:use-module (agent costs)
  #:use-module (agent context)
  #:use-module (agent store)
  #:use-module (agent http)
  #:use-module (agent tools)
  #:use-module (agent notebook)
  #:use-module (json)
  #:use-module (srfi srfi-1)
  #:export (run-agent! project-context guile-describe))

;; Inspect only procedures already exported by these loaded modules.
;; Never resolve a model-supplied module name or evaluate its input.
(define (guile-describe name)
  (let ((proc
         (and (string? name)
              (any (lambda (module)
                     (any identity
                          (module-map
                           (lambda (sym var)
                             (and (string=? name (symbol->string sym))
                                  (variable-bound? var) (procedure? (variable-ref var))
                                  (variable-ref var)))
                           module)))
                   (map resolve-interface '((agent loop) (agent tools) (agent store)))))))
    (if proc
        (cons 'ok (format #f "~a ~s~%~a" name (procedure-minimum-arity proc)
                          (or (procedure-documentation proc) "No docstring.")))
        '(error . "Unknown exported procedure."))))

(define describe-schema
  '("guile_describe" "Inspect an exported Schemer loop, tools or store procedure by name."
    ((type . "object") (properties . ((name . ((type . "string"))))) (required . #("name")))))

;; Transform the request context. Keep call/result pairs and the disk log
;; intact. Spend the output allowance on the most recent results first.
(define (project-context messages budget)
  (let loop ((rest (reverse messages)) (left budget) (out '()))
    (if (null? rest) out
        (let* ((m (car rest))
               (text (and (eq? (message-role m) 'tool) (message-ref m 'output))))
          (cond
           ((not text) (loop (cdr rest) left (cons m out)))
           ((<= (string-length text) left)
            (loop (cdr rest) (- left (string-length text)) (cons m out)))
           (else
            (loop (cdr rest) 0
                  (cons (make-message 'tool
                          (acons 'output (if (zero? left) "[Earlier output omitted]"
                                             (string-append (substring text 0 left)
                                                            "\n[Output truncated]"))
                                 (alist-delete 'output (cdr m)))) out))))))))

(define* (run-agent! chat #:key (tools '("guile_describe")) (steps 12) (calls 40) (output-budget 16000)
                  (compact-at #f) (keep-recent 24000)
                  (effort (notebook-effort (chat-notebook chat)))
                  (on-tool (const #t)) (on-retry (const #t)) (confirm #f)
                  (resume? #f)
                  (append-input (lambda (text) (add-user-message! chat text)))
                  (steer (const '())) (follow-up (const '()))
                  (stopped? (const #f)) (emit (const #t)))
  "Run a prepared chat. STEER and FOLLOW-UP drain queues of user strings.
Return settled, limited or stopped. Settled makes no claim about verification."
  (unless (and (list? tools) (every string? tools)
               (every (lambda (n) (and (exact-integer? n) (positive? n)))
                      (list steps calls output-budget)))
    (error "Invalid tool list or limits"))
  (when (and compact-at
             (not (and (exact-integer? compact-at) (exact-integer? keep-recent)
                       (< 0 keep-recent compact-at))))
    (error "Expected 0 < keep-recent < compact-at"))
  (define interrupted (pending-calls (chat-messages chat)))
  (define failures (make-hash-table))
  (define halted? #f)
  (define streamed '())
  (when (and (not resume?) (pair? interrupted))
    (error "Resolve unfinished calls before starting a new run"))
  (define (save m)
    ((@@ (agent loop) append-to-chat!) chat m)
    (emit 'message-end m))
  (define (dispatch call)
    (on-tool call)
    (emit 'tool (assq-ref call 'name) (assq-ref call 'args))
    (let ((name (assq-ref call 'name)) (args (assq-ref call 'args)))
      ;; The event callback can yield to the editor or request a stop.
      (cond ((stopped?) '(error . "Cancelled."))
            ((and (equal? name "guile_describe") (member name (current-tools)))
             (guile-describe (false-if-exception (assoc-ref (json-string->scm args) "name"))))
            (else (call-tool name args)))))
  (define (execute call final?)
    (when (and confirm (zero? calls) (not halted?) (not (stopped?)))
      (if (confirm "Tool limit reached. Continue?")
          (set! calls (max-tool-calls))
          (set! halted? #t)))
    (let* ((result (cond ((or halted? (stopped?)) '(error . "Not run: the user stopped the turn."))
                         ((or final? (zero? calls)) '(error . "Tool budget exhausted."))
                         (else (set! calls (1- calls)) (dispatch call))))
           (key (cons (assq-ref call 'name) (assq-ref call 'args)))
           (output (shorten-result (cdr result) (chat-notebook chat) (assq-ref call 'id))))
      (save ((@@ (agent loop) tool-message) call (car result) output))
      (when (and (eq? (car result) 'error) (not halted?) (not (stopped?)))
        (hash-set! failures key (1+ (hash-ref failures key 0)))
        (when (>= (hash-ref failures key) (max-same-failures))
          (if (and confirm (confirm (format #f "~a failed repeatedly. Continue?" (car key))))
              (hash-set! failures key 0)
              (set! halted? #t))))))
  (define (turn pending remaining)
    ;; Draining transfers ownership. A simultaneous stop must not lose
    ;; messages that the server already acknowledged.
    (for-each append-input pending)
    (when (stopped?) (raise-exception (make-cancelled)))
    (emit 'turn-start remaining)
    (when (and compact-at (> remaining 1) (positive? calls))
      (compact-session! chat compact-at keep-recent emit))
    (let* ((final? (or (= remaining 1) (and (not confirm) (zero? calls))))
           (ctx (build-context (project-context (session-history (chat-messages chat)) output-budget)))
           (request (if final?
                        (list (string-append (car ctx) "\nNo tools remain. Report progress and unfinished work.")
                              '() (caddr ctx))
                        (list (car ctx)
                              (if (member "guile_describe" (current-tools))
                                  (cons describe-schema (cadr ctx)) (cadr ctx))
                              (caddr ctx)))))
      (when (stopped?) (raise-exception (make-cancelled)))
      (check-monthly-limit!)
      (set! streamed '())
      (let* ((reply (ask-model (chat-model chat) request #:on-retry on-retry
                               #:on-text (lambda (s)
                                           (set! streamed (cons s streamed))
                                           (emit 'text s))))
             (batch (or (message-ref reply 'calls) '())))
        (set! streamed '())
        (save ((@@ (agent loop) with-cost) chat reply))
        (for-each (lambda (call) (execute call final?)) batch)
        (emit 'turn-end reply)
        (cond ((stopped?) 'stopped)
              ((or final? halted?) 'limited)
              (else
               (let ((next (steer)))
                 (if (or (pair? batch) (pair? next))
                     (turn next (1- remaining))
                     (let ((later (follow-up)))
                       (if (pair? later) (turn later (1- remaining)) 'settled)))))))))
  (parameterize ((reasoning-effort effort)
                 (current-notebook (chat-notebook chat))
                 (current-tools (if (current-tools)
                                    (lset-intersection string=? tools (current-tools)) tools))
                 (current-cancel stopped?) (page-cancelled? stopped?))
    (emit 'agent-start)
    (let ((outcome (with-exception-handler
                       (lambda (e)
                         (if (cancelled? e)
                             (begin
                               (when (pair? streamed)
                                 (save (make-message 'assistant
                                         `((text . ,(string-concatenate-reverse streamed))))))
                               'stopped)
                             (begin (emit 'agent-end 'failed) (raise-exception e))))
                     (lambda ()
                       (for-each (lambda (call) (execute call #f)) interrupted)
                       (cond ((stopped?) 'stopped)
                             (halted? 'limited)
                             (else (turn (steer) steps))))
                     #:unwind? #t)))
      (emit 'agent-end outcome)
      outcome)))
