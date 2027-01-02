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
  #:use-module (agent notebook)
  #:use-module (agent costs)
  #:use-module (ice-9 match)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (open-chat chat? chat-file chat-notebook chat-model chat-messages
            set-chat-model!
            add-user-message!
            start-chat! chat-tokens chat-age archive-chat! open-notebook-chat
            update-brief! chat-max-tokens chat-max-days
            pending-calls
            run-turn
            max-tool-calls max-same-failures))

(define-record-type <chat>
  (make-chat file notebook model messages)
  chat?
  (file chat-file)
  (notebook chat-notebook)
  (model chat-model set-chat-model!)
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

(define (start-chat! chat)
  "Begin an empty chat with its notebook's brief, as it is now."
  (when (null? (chat-messages chat))
    (append-to-chat! chat (brief-message (chat-notebook chat)))))

;;; Keeping chats small

;; A chat over this many tokens, or untouched for this many days, is
;; archived when you come back, and a new one starts from the brief.
(define chat-max-tokens (make-parameter 60000))
(define chat-max-days (make-parameter 3))

(define (chat-tokens chat)
  "The size of the chat at its last request: input and output tokens."
  (let ((last (find (lambda (m) (and (eq? (message-role m) 'assistant) (message-ref m 'usage)))
                    (reverse (chat-messages chat)))))
    (if last
        (let ((u (message-ref last 'usage)))
          (+ (or (assq-ref u 'input) 0) (or (assq-ref u 'output) 0)))
        0)))

(define (chat-age chat)
  "Seconds since the chat was last written."
  (let ((st (false-if-exception (stat (chat-file chat)))))
    (if st (- (current-time) (stat:mtime st)) 0)))

(define* (update-brief! chat reason #:key (on-retry (const #t)))
  "If work was done since the brief last changed, ask the model to bring
the brief up to date (REASON says why now), with edit-notebook as its
only tool. Returns #t when it ran."
  (and (brief-stale? (chat-messages chat))
       (begin
         (add-user-message! chat
                            (string-append "[" reason "] Bring brief.org up to date with edit-notebook: what this chat finished, decided or left open. Keep the user's text, one page at most. If nothing changed, answer: nothing to update.")
                            #:context (message-context #:folder (notebook-project (chat-notebook chat))))
         (parameterize ((current-tools '("edit-notebook")))
           (run-turn chat #:on-retry on-retry))
         #t)))

(define (carry-over messages n)
  ;; Count at most one answer per question, not every progress report.
  ;; Copy text only: no editor context, calls, provider state or old usage.
  (define (excerpt role text)
    (make-message role `((text . ,(if (> (string-length text) 4000)
                                     (string-append (substring text 0 3999) "…")
                                     text)))))
  (let loop ((ms (reverse messages)) (left n) (answer #f) (tail '()))
    (if (or (zero? left) (null? ms)) tail
        (let* ((m (car ms)) (text (message-ref m 'text)))
          (case (message-role m)
            ((user)
             (loop (cdr ms) (- left (if answer 2 1)) #f
                   (cons (excerpt 'user text) (if answer (cons answer tail) tail))))
            ((assistant)
             (loop (cdr ms) left
                   (or answer (and (> left 1) text (not (string-null? text))
                                   (not (pair? (message-ref m 'calls)))
                                   (excerpt 'assistant text)))
                   tail))
            (else (loop (cdr ms) left answer tail)))))))

;; Two rapid new-chat commands can land in the same second.
(define (archive-path stem)
  (let loop ((n 0))
    (let ((file (string-append stem (if (zero? n) "" (format #f "-~a" n)) ".scm")))
      (if (file-exists? file) (loop (1+ n)) file))))

(define* (archive-chat! chat #:key (keep 0) (reason "This chat is archived now")
                        (on-retry (const #t)))
  "Update the brief if needed, move the chat to the notebook's old/ folder
and return a new chat that starts from the brief and the last KEEP
messages."
  (let* ((messages (chat-messages chat))
         (_ (false-if-exception (update-brief! chat reason #:on-retry on-retry)))
         (old (archive-path (string-append (chat-notebook chat) "/old/"
                                           (strftime "%Y-%m-%d-%H%M%S" (localtime (current-time)))))))
    (mkdir-p (dirname old))
    (when (file-exists? (chat-file chat))
      (rename-file (chat-file chat) old))
    (let ((new (make-chat (chat-file chat) (chat-notebook chat) (chat-model chat) '())))
      (start-chat! new)
      (for-each (lambda (m) (append-to-chat! new m)) (carry-over messages keep))
      new)))

(define* (open-notebook-chat model #:key (folder (getcwd)) (on-retry (const #t)))
  "The current chat of FOLDER's notebook, started from the brief. A chat
over (chat-max-tokens) is archived and continued in a new one with its
last messages; one older than (chat-max-days) is archived and a new one
starts."
  (let ((chat (open-chat model #:folder folder)))
    (cond
     ((null? (chat-messages chat)) (start-chat! chat) chat)
     ((> (chat-tokens chat) (chat-max-tokens))
      (archive-chat! chat #:keep 4 #:reason "This chat is long and is archived now"
                     #:on-retry on-retry))
     ((> (chat-age chat) (* 86400 (chat-max-days)))
      (archive-chat! chat #:reason "This chat is old and is archived now" #:on-retry on-retry))
     (else chat))))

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

(define (with-cost chat reply)
  ;; REPLY with what it cost, written to the month's file too.
  (let ((usage (message-ref reply 'usage)))
    (if usage
        (let ((cost (record-usage! (chat-notebook chat) (model-full-name (chat-model chat)) usage)))
          (make-message 'assistant (append (cdr reply) `((cost . ,cost)))))
        reply)))

(define* (run-turn chat #:key
                   (effort (notebook-effort (chat-notebook chat)))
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
  (parameterize ((current-notebook (chat-notebook chat))
                 (reasoning-effort effort))
    (run-turn* chat on-text on-retry on-tool confirm waiting-messages stopped?)))

(define (run-turn* chat on-text on-retry on-tool confirm waiting-messages stopped?)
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
            (check-monthly-limit!)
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
                (begin (append-to-chat! chat (with-cost chat reply)) (loop))
                'stopped))))))))
