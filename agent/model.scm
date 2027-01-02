;;; (agent model): one adapter per API, and the retries around them.
;;;
;;; A request is the context from (agent context): instructions, tools and
;;; messages. A reply is an assistant message (see (agent store) for the
;;; message format). One adapter is OpenAI's Responses API (GPT);
;;; the other is the Chat Completions API that most providers speak (the TEE
;;; provider RedPill, also Z.ai).

(define-module (agent model)
  #:use-module (agent http)
  #:use-module (agent store)
  #:use-module (json)
  #:use-module (ice-9 match)
  #:use-module (ice-9 exceptions)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (make-openai-model
            make-chat-completions-model
            model? model-name model-full-name
            &model-error model-error? model-error-message make-model-error
            retry-delays reasoning-effort prompt-cache-key
            ask-model))

;; Bound per turn, never stored on a model shared between notebooks.
(define reasoning-effort (make-parameter #f))
(define prompt-cache-key (make-parameter #f))

(define-record-type <model>
  (%make-model name full-name complete)
  model?
  (name model-name)                     ; the provider's name for it
  (full-name model-full-name)           ; "provider/model"
  (complete model-complete))            ; (request on-text) -> reply

(define-exception-type &model-error &error
  make-model-error model-error?
  (message model-error-message))

;; Seconds to wait before each retry: three tries after the first.
(define retry-delays (make-parameter '(2 8 30)))

(define (retryable? e)
  (or (network-error? e)
      (and (http-error? e)
           (memv (http-error-status e) '(408 409 429 500 502 503 504)))))

(define (describe e)
  (cond ((network-error? e) (network-error-message e))
        ((http-error? e)
         (format #f "HTTP ~a: ~a" (http-error-status e)
                 (let ((b (http-error-body e)))
                   (if (> (string-length b) 500) (substring b 0 500) b))))
        ((model-error? e) (model-error-message e))
        (else (format #f "~s" e))))

(define* (ask-model model request #:key
                    (on-text (const #t))
                    (on-retry (const #t)))
  "Send REQUEST to MODEL and return its reply. Text is passed to ON-TEXT as
it arrives. Network errors and rate limits are tried again after each of
(retry-delays); (ON-RETRY attempt delay reason) is called before waiting.
Other errors raise &model-error."
  (let loop ((delays (retry-delays)) (attempt 1))
    (let ((result
           (with-exception-handler
               (lambda (e)
                 (cond ((cancelled? e) (raise-exception e))
                       ((and (retryable? e) (pair? delays))
                        (cons 'retry (describe e)))
                       (else
                        (raise-exception
                         (if (model-error? e) e (make-model-error (describe e)))))))
             (lambda () ((model-complete model) request on-text))
             #:unwind? #t)))
      (match result
        (('retry . reason)
         (on-retry attempt (car delays) reason)
         (wait-unless-cancelled (car delays))
         (loop (cdr delays) (1+ attempt)))
        (reply reply)))))

(define (wait-unless-cancelled seconds)
  ;; Sleeps SECONDS; a stop meanwhile raises &cancelled.
  (let ((cancel? (current-cancel)))
    (let loop ((left seconds))
      (when (cancel?) (raise-exception (make-cancelled)))
      (when (> left 0)
        (sleep* (min left 0.1))
        (loop (- left 0.1))))))

(define (sleep* seconds)
  (when (> seconds 0)
    (usleep (inexact->exact (round (* seconds 1000000))))))

;;; OpenAI Responses API (GPT)

(define* (make-openai-model #:key name key
                            (base-url "https://api.openai.com/v1")
                            (idle-timeout 60)
                            (full-name (string-append "openai/" name)))
  (%make-model
   name full-name
   (lambda (request on-text)
     (openai-complete name (if (procedure? key) (key) key)
                      base-url idle-timeout request on-text))))

(define (tool->openai tool)
  (match tool
    ((name description parameters)
     `((type . "function") (name . ,name) (description . ,description)
       (parameters . ,parameters)))))

(define (message->openai-items message)
  "The Responses API input items for one stored message."
  (match (car message)
    ('user
     (list `((role . "user")
             (content . ,(list->vector
                          (filter-map
                           (lambda (s)
                             (and s `((type . "input_text") (text . ,s))))
                           (list (message-ref message 'text)
                                 (message-ref message 'context))))))))
    ('assistant
     (let ((raw (message-ref message 'openai)))
       (if raw
           (vector->list (json-string->scm raw))
           (append
            (let ((text (message-ref message 'text)))
              (if (and text (not (string-null? text)))
                  (list `((role . "assistant") (content . ,text)))
                  '()))
            (map (lambda (call)
                   `((type . "function_call")
                     (call_id . ,(assq-ref call 'id))
                     (name . ,(assq-ref call 'name))
                     (arguments . ,(assq-ref call 'args))))
                 (or (message-ref message 'calls) '()))))))
    ('tool
     (list `((type . "function_call_output")
             (call_id . ,(message-ref message 'id))
             (output . ,(message-ref message 'output)))))))

(define (request->openai name request)
  (match request
    ((instructions tools messages)
     `((model . ,name)
       ,@(if (prompt-cache-key)
             `((prompt_cache_key . ,(prompt-cache-key)))
             '())
       (instructions . ,instructions)
       (input . ,(list->vector (append-map message->openai-items messages)))
       (tools . ,(list->vector (map tool->openai tools)))
       (stream . #t)
       (store . #f)
       ,@(if (reasoning-effort)
             `((reasoning . ((effort . ,(reasoning-effort)))))
             '())
       (include . #("reasoning.encrypted_content"))))))

(define (json-ref obj . keys)
  (fold (lambda (k o) (and (pair? o) (let ((v (assoc-ref o k))) (and (not (eq? v 'null)) v))))
        obj keys))

(define (response->reply response)
  (let* ((output (vector->list (or (json-ref response "output") #())))
         (text (string-concatenate
                (append-map
                 (lambda (item)
                   (if (equal? (json-ref item "type") "message")
                       (filter-map
                        (lambda (part)
                          (and (equal? (json-ref part "type") "output_text")
                               (json-ref part "text")))
                        (vector->list (or (json-ref item "content") #())))
                       '()))
                 output)))
         (calls (filter-map
                 (lambda (item)
                   (and (equal? (json-ref item "type") "function_call")
                        `((id . ,(json-ref item "call_id"))
                          (name . ,(json-ref item "name"))
                          (args . ,(or (json-ref item "arguments") "{}")))))
                 output))
         (usage (json-ref response "usage")))
    (make-message 'assistant
                  `((text . ,text)
                    (calls . ,calls)
                    (usage . ((input . ,(or (json-ref usage "input_tokens") 0))
                              (cached . ,(or (json-ref usage "input_tokens_details"
                                                       "cached_tokens")
                                             0))
                              (output . ,(or (json-ref usage "output_tokens") 0))))
                    (openai . ,(scm->json-string (list->vector output)))))))

;; guile-json 4.7.3 leaves some C0 characters (notably ESC in Guix
;; progress output) literal. Escape only those left after serialization.
(define (request-json value)
  (let ((s (scm->json-string value)))
    (define (control? c) (char<? c #\space))
    (let ((first (string-index s control?)))
      (if (not first) s
          (call-with-output-string
            (lambda (port)
              (let loop ((start 0) (i first))
                (if i
                    (begin
                      (display (substring s start i) port)
                      (display "\\u00" port)
                      (let ((n (char->integer (string-ref s i))))
                        (when (< n 16) (display "0" port))
                        (display (number->string n 16) port))
                      (loop (+ i 1) (string-index s control? (+ i 1))))
                    (display (substring s start) port)))))))))

(define (openai-complete name key base-url idle-timeout request on-text)
  (let ((final #f))
    (post-sse (string-append base-url "/responses")
              `(("Authorization" . ,(string-append "Bearer " key))
                ("Content-Type" . "application/json")
                ("Accept" . "text/event-stream"))
              (request-json (request->openai name request))
              (lambda (event data)
                (let* ((obj (json-string->scm data))
                       (type (or (json-ref obj "type") event)))
                  (cond
                   ((equal? type "response.output_text.delta")
                    (on-text (json-ref obj "delta")))
                   ((member type '("response.completed" "response.incomplete"))
                    (set! final (json-ref obj "response")))
                   ((equal? type "response.failed")
                    (raise-error obj (json-ref obj "response" "error")))
                   ((equal? type "error")
                    (raise-error obj (or (json-ref obj "error") obj))))))
              #:idle-timeout idle-timeout)
    (unless final
      (raise-exception (make-network-error "the stream ended before the reply was complete")))
    (response->reply final)))

(define (raise-error obj err)
  (let ((code (and err (json-ref err "code")))
        (message (or (and err (json-ref err "message")) "unknown error")))
    (raise-exception
     (if (member code '("rate_limit_exceeded" "server_error" "server_is_overloaded"))
         (make-network-error (format #f "~a: ~a" code message))
         (make-model-error (format #f "~a: ~a" (or code "error") message))))))

;;; Chat Completions API (RedPill, Z.ai and most others)

(define* (make-chat-completions-model #:key name key base-url
                                      (extra '())
                                      (idle-timeout 60)
                                      (full-name name))
  "A model behind an OpenAI-compatible Chat Completions API. EXTRA is an
alist of further request fields for this provider."
  (%make-model
   name full-name
   (lambda (request on-text)
     (chat-complete name key base-url extra idle-timeout request on-text))))

(define (message->chat-messages message)
  (match (car message)
    ('user
     (list `((role . "user")
             (content . ,(string-join
                          (filter identity (list (message-ref message 'text)
                                                 (message-ref message 'context)))
                          "\n\n")))))
    ('assistant
     (let ((calls (or (message-ref message 'calls) '())))
       (list `((role . "assistant")
               (content . ,(or (message-ref message 'text) ""))
               ,@(if (null? calls)
                     '()
                     `((tool_calls
                        . ,(list->vector
                            (map (lambda (call)
                                   `((id . ,(assq-ref call 'id))
                                     (type . "function")
                                     (function . ((name . ,(assq-ref call 'name))
                                                  (arguments . ,(assq-ref call 'args))))))
                                 calls)))))))))
    ('tool
     (list `((role . "tool")
             (tool_call_id . ,(message-ref message 'id))
             (content . ,(message-ref message 'output)))))))

(define (request->chat name extra request)
  (match request
    ((instructions tools messages)
     `((model . ,name)
       (messages . ,(list->vector
                     (cons `((role . "system") (content . ,instructions))
                           (append-map message->chat-messages messages))))
       (tools . ,(list->vector
                  (map (match-lambda
                         ((name description parameters)
                          `((type . "function")
                            (function . ((name . ,name)
                                         (description . ,description)
                                         (parameters . ,parameters))))))
                       tools)))
       (stream . #t)
       ,@extra))))

(define (chat-complete name key base-url extra idle-timeout request on-text)
  (let ((text '())                      ; pieces, newest first
        (calls '())                     ; index -> ((id . s) (name . s) (args . pieces))
        (usage #f)
        (finished #f))
    (define (call-slot index)
      (or (assv-ref calls index)
          (let ((slot (list (cons 'id #f) (cons 'name "") (cons 'args '()))))
            (set! calls (cons (cons index slot) calls))
            slot)))
    (define (add-call-delta! delta)
      (let* ((slot (call-slot (or (json-ref delta "index") 0)))
             (fn (json-ref delta "function")))
        (let ((id (json-ref delta "id")))
          (when id (assq-set! slot 'id id)))
        (when fn
          (let ((n (json-ref fn "name")) (a (json-ref fn "arguments")))
            (when n (assq-set! slot 'name (string-append (assq-ref slot 'name) n)))
            (when a (assq-set! slot 'args (cons a (assq-ref slot 'args))))))))
    (post-sse (string-append base-url "/chat/completions")
              `(("Authorization" . ,(string-append "Bearer " key))
                ("Content-Type" . "application/json")
                ("Accept" . "text/event-stream"))
              (request-json (request->chat name extra request))
              (lambda (event data)
                (if (string=? (string-trim-both data) "[DONE]")
                    (set! finished #t)
                    (let ((obj (json-string->scm data)))
                      (let ((err (json-ref obj "error")))
                        (when err (raise-error obj err)))
                      (let ((u (json-ref obj "usage"))) (when u (set! usage u)))
                      (for-each
                       (lambda (choice)
                         (let ((delta (json-ref choice "delta")))
                           (when delta
                             (let ((content (json-ref delta "content")))
                               (when (and (string? content) (not (string-null? content)))
                                 (set! text (cons content text))
                                 (on-text content)))
                             (for-each add-call-delta!
                                       (vector->list (or (json-ref delta "tool_calls") #())))))
                         (when (json-ref choice "finish_reason")
                           (set! finished #t)))
                       (vector->list (or (json-ref obj "choices") #()))))))
              #:idle-timeout idle-timeout)
    (unless finished
      (raise-exception (make-network-error "the stream ended before the reply was complete")))
    (make-message
     'assistant
     `((text . ,(string-concatenate-reverse text))
       (calls . ,(map (match-lambda
                        ((index . slot)
                         `((id . ,(or (assq-ref slot 'id) (format #f "call_~a" index)))
                           (name . ,(assq-ref slot 'name))
                           (args . ,(let ((a (string-concatenate-reverse (assq-ref slot 'args))))
                                      (if (string-null? a) "{}" a))))))
                      (sort calls (lambda (a b) (< (car a) (car b))))))
       (usage . ((input . ,(or (json-ref usage "prompt_tokens") 0))
                 (cached . ,(or (json-ref usage "prompt_tokens_details" "cached_tokens") 0))
                 (output . ,(or (json-ref usage "completion_tokens") 0))
                 ;; OpenRouter says what the request cost.
                 ,@(let ((cost (json-ref usage "cost")))
                     (if (number? cost) `((cost . ,cost)) '()))))))))
