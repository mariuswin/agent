;;; (agent loop): the loop, stopping and steering.
;;;
;;; Send the chat, run the tools the model asks for, send the results,
;;; until the model has no more requests. Every message is on disk before
;;; the next step, and the next step is read off the chat itself, so a turn
;;; that stopped (a crash, a lost connection) continues where it stopped.

(define-module (agent loop)
  #:use-module (agent store)
  #:use-module (agent model)
  #:use-module (agent context)
  #:use-module (agent tools)
  #:use-module (agent http)
  #:use-module (ice-9 match)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (open-chat chat? chat-file chat-notebook chat-model chat-messages
            add-user-message!
            pending-calls
            run-turn
            max-tool-calls max-same-failures))

(define-record-type <chat>
  (make-chat file notebook model messages)
  chat?
  (file chat-file)
  (notebook chat-notebook)
  (model chat-model)
  (messages chat-messages set-chat-messages!))   ; oldest first

(define* (open-chat model #:key (folder (getcwd)) file)
  "The current chat of FOLDER's notebook, or the chat in FILE."
  (let* ((notebook (if file (dirname file) (notebook-folder folder)))
         (file (or file (string-append notebook "/current.scm"))))
    (make-chat file notebook model (load-messages file))))

(define (append-to-chat! chat message)
  (append-message! (chat-file chat) message)
  (set-chat-messages! chat (append (chat-messages chat) (list message))))

(define* (add-user-message! chat text #:key (context (message-context)))
  (append-to-chat! chat (make-message 'user `((text . ,text)
                                              (context . ,context)))))

;; Stop and ask after this many tool calls in one turn, or when the same
;; call has failed this many times.
(define max-tool-calls (make-parameter 40))
(define max-same-failures (make-parameter 3))

(define (pending-calls messages)
  "The calls of the last assistant message that have no result yet."
  (let* ((rev (reverse messages))
         (tail (take-while (lambda (m) (eq? (message-role m) 'tool)) rev))
         (before (drop rev (length tail))))
    (if (and (pair? before) (eq? (message-role (car before)) 'assistant))
        (let ((done (map (lambda (m) (message-ref m 'id)) tail)))
          (remove (lambda (call) (member (assq-ref call 'id) done))
                  (or (message-ref (car before) 'calls) '())))
        '())))

(define (tool-message call status text)
  (make-message 'tool `((id . ,(assq-ref call 'id))
                        (name . ,(assq-ref call 'name))
                        ,@(if (eq? status 'error) '((error . #t)) '())
                        (output . ,text))))

(define* (run-turn chat #:key
                   (on-text (const #t))
                   (on-retry (const #t))
                   (on-tool (const #t))
                   (confirm (const #f))
                   (waiting-messages (const '()))
                   (stopped? (const #f)))
  "Run the chat until the model has no more requests; return its last text.
ON-TEXT gets the model's text as it arrives, (ON-TOOL call) is called
before each tool runs, (CONFIRM question) asks the user and returns true to
go on, and WAITING-MESSAGES returns what the user typed meanwhile. When
(STOPPED?) turns true the turn ends at once: an answer being streamed is
cut off (kept as far as it came), calls not run get an error result, and
the symbol stopped is returned."
  (let ((calls 0)
        (failures (make-hash-table))
        (streamed '()))                 ; text of the answer coming in, newest first
    (define (stop! remaining)
      (for-each (lambda (call)
                  (append-to-chat! chat (tool-message call 'error
                                                      "Not run: the user stopped the turn.")))
                remaining)
      #f)
    (define (run-calls! pending)
      ;; Returns #t to go on, #f when the user stopped the turn.
      (let next ((pending pending))
        (match pending
          (() #t)
          ((call . rest)
           (cond
            ((stopped?) (stop! pending))
            ((and (>= calls (max-tool-calls))
                  (not (confirm (format #f "~a tool calls in this turn. Go on?" calls))))
             (stop! pending))
            (else
             (when (>= calls (max-tool-calls)) (set! calls 0))
             (set! calls (1+ calls))
             (on-tool call)
             (let* ((key (cons (assq-ref call 'name) (assq-ref call 'args)))
                    (result (call-tool (assq-ref call 'name) (assq-ref call 'args)))
                    (text (shorten-result (cdr result) (chat-notebook chat)
                                          (assq-ref call 'id))))
               (append-to-chat! chat (tool-message call (car result) text))
               (if (and (eq? (car result) 'error)
                        (begin (hash-set! failures key (1+ (hash-ref failures key 0)))
                               (>= (hash-ref failures key) (max-same-failures))))
                   (if (confirm (format #f "~a failed ~a times with the same arguments. Go on?"
                                        (car key) (hash-ref failures key)))
                       (begin (hash-set! failures key 0) (next rest))
                       (stop! rest))
                   (next rest)))))))))
    (define (ask messages)
      ;; The model's reply, or #f when the user stopped it.
      (set! streamed '())
      (parameterize ((current-cancel stopped?))
        (with-exception-handler
            (lambda (e)
              (if (cancelled? e)
                  (let ((text (string-concatenate-reverse streamed)))
                    (unless (string-null? text)
                      (append-to-chat! chat (make-message 'assistant `((text . ,text)))))
                    #f)
                  (raise-exception e)))
          (lambda ()
            (ask-model (chat-model chat) (build-context messages)
                       #:on-text (lambda (s) (set! streamed (cons s streamed)) (on-text s))
                       #:on-retry on-retry))
          #:unwind? #t)))
    (let loop ()
      (let* ((messages (chat-messages chat))
             (pending (pending-calls messages)))
        (cond
         ((pair? pending)
          (if (run-calls! pending)
              (begin
                (for-each (lambda (text) (add-user-message! chat text))
                          (waiting-messages))
                (loop))
              (and (stopped?) 'stopped)))
         ((or (null? messages)
              (eq? (message-role (last messages)) 'assistant))
          (and (pair? messages) (message-ref (last messages) 'text)))
         ((stopped?) 'stopped)
         (else
          (let ((reply (ask messages)))
            (if reply
                (begin (append-to-chat! chat reply) (loop))
                'stopped))))))))
