;;; (agent serve): the harness as Hubert's child process.
;;;
;;; Hubert writes one request per line to stdin, and the harness writes one
;;; event per line to stdout, all as Scheme data:
;;;
;;;   requests                              events
;;;   (ask (text . "...") (editor . CTX)    (text "...")       streamed answer
;;;        (tools . TOOLS))                 (tool NAME ARGS)   a tool runs
;;;   (answer ID #t)                        (call ID NAME ARGS) run it, Hubert
;;;   (result ID ok|error TEXT)             (retry N SECONDS REASON)
;;;                                         (confirm ID QUESTION)
;;;                                         (queued)  (done)  (error MESSAGE)
;;;
;;; CTX is Hubert's (editor-context). TOOLS is Hubert's (ai-tools), a list
;;; of (name doc (param ...)): with it the tools are Hubert's commands, and
;;; every call goes back to Hubert as (call ...), which checks it and
;;; answers (result ...). A message sent while a turn runs is added after
;;; the current tool calls. The harness ends when stdin closes.

(define-module (agent serve)
  #:use-module (agent loop)
  #:use-module (agent model)
  #:use-module (agent context)
  #:use-module (agent store)
  #:use-module (agent tools)
  #:use-module (ice-9 match)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 threads)
  #:use-module (srfi srfi-1)
  #:export (serve))

(define out-lock (make-mutex))

(define (emit . datum)
  (with-mutex out-lock
    (write datum)
    (newline)
    (force-output)))

;; Answers to (confirm ID QUESTION), delivered by the reading thread.
(define answers (make-hash-table))
(define answer-lock (make-mutex))
(define answer-ready (make-condition-variable))
(define next-question 0)

(define (next-id!)
  (with-mutex answer-lock
    (set! next-question (1+ next-question))
    next-question))

(define (wait-answer id)
  (with-mutex answer-lock
    (let wait ()
      (let ((a (hash-ref answers id 'none)))
        (if (eq? a 'none)
            (begin (wait-condition-variable answer-ready answer-lock) (wait))
            (begin (hash-remove! answers id) a))))))

(define (ask-user question)
  (let ((id (next-id!)))
    (emit 'confirm id question)
    (eq? (wait-answer id) #t)))

(define (call-hubert name args)
  ;; Hubert runs the command and answers (result ID STATUS TEXT).
  (let ((id (next-id!)))
    (emit 'call id name args)
    (match (wait-answer id)
      (((and status (or 'ok 'error)) . text) (cons status text))
      (other (cons 'error (format #f "bad result from Hubert: ~s" other))))))

(define current-tools #f)

(define (deliver-answer! id value)
  (with-mutex answer-lock
    (hash-set! answers id value)
    (broadcast-condition-variable answer-ready)))

;; Messages that arrive while a turn runs.
(define queue-lock (make-mutex))
(define queue '())                      ; newest first: (text . editor)
(define running? #f)

(define (take-queue!)
  (with-mutex queue-lock
    (let ((q (reverse queue))) (set! queue '()) q)))

(define (editor-folder editor)
  (let ((file (assq-ref* editor 'file))
        (folder (assq-ref* editor 'folder)))
    (cond ((string? folder) folder)
          ((string? file) (dirname file))
          (else (getcwd)))))

(define (assq-ref* alist key)
  (let ((entry (assq key alist)))
    (and entry (pair? (cdr entry)) (cadr entry))))

(define chats (make-hash-table))        ; chat file -> chat

(define (chat-for model folder)
  (let* ((file (string-append (notebook-folder folder) "/current.scm"))
         (chat (or (hash-ref chats file)
                   (open-chat model #:file file))))
    (hash-set! chats file chat)
    chat))

(define (add-message! chat text editor)
  (add-user-message! chat text
                     #:context (editor-context->text editor
                                                     #:folder (editor-folder editor))))

(define (run-turns! chat)
  ;; Runs turns until no message is waiting.
  (let loop ()
    (catch #t
      (lambda ()
        (run-turn chat
                  #:on-text (lambda (s) (emit 'text s))
                  #:on-tool (lambda (call)
                              (emit 'tool (assq-ref call 'name) (assq-ref call 'args)))
                  #:on-retry (lambda (attempt delay reason)
                               (emit 'retry attempt delay reason))
                  #:confirm ask-user
                  #:waiting-messages
                  (lambda ()
                    (map (match-lambda ((text . editor)
                                        (add-message! chat text editor)
                                        text))
                         (take-queue!))
                    '()))
        (emit 'done))
      (lambda (key . args)
        (emit 'error (if (and (pair? args) (model-error? (car args)))
                         (model-error-message (car args))
                         (format #f "~a ~s" key args)))))
    (let ((more (with-mutex queue-lock
                  (if (null? queue)
                      (begin (set! running? #f) #f)
                      #t))))
      (when more
        (for-each (match-lambda ((text . editor) (add-message! chat text editor)))
                  (take-queue!))
        (loop)))))

(define (handle-ask! model fields)
  (let ((text (or (assq-ref fields 'text) ""))
        (editor (or (assq-ref fields 'editor) '()))
        (tools (assq-ref fields 'tools)))
    (when (and tools (not (equal? tools current-tools)))
      (set! current-tools tools)
      (use-remote-tools! tools call-hubert))
    (let ((start? (with-mutex queue-lock
                    (if running?
                        (begin (set! queue (cons (cons text editor) queue)) #f)
                        (begin (set! running? #t) #t)))))
      (if start?
          (let ((chat (chat-for model (editor-folder editor))))
            (add-message! chat text editor)
            (call-with-new-thread (lambda () (run-turns! chat))))
          (emit 'queued)))))

(define (serve model)
  "Read requests from stdin until it closes."
  (let loop ()
    (let ((line (read-line)))
      (unless (eof-object? line)
        (match (false-if-exception (call-with-input-string line read))
          (('ask . fields) (handle-ask! model fields))
          (('answer id value) (deliver-answer! id value))
          (('result id status text) (deliver-answer! id (cons status text)))
          (_ (emit 'error (format #f "unknown request: ~a" line))))
        (loop)))))
