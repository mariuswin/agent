;;; (agent model): one adapter per API, and the retries around them.
;;;
;;; A request is the context from (agent context): instructions, tools and
;;; messages. A reply is an assistant message (see (agent store) for the
;;; message format). So far there is one adapter, OpenAI's Responses API;
;;; the TEE provider's chat completions adapter comes with step 8.

(define-module (agent model)
  #:use-module (agent http)
  #:use-module (agent store)
  #:use-module (json)
  #:use-module (ice-9 match)
  #:use-module (ice-9 exceptions)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (make-openai-model
            model? model-name
            &model-error model-error? model-error-message
            retry-delays
            ask-model))

(define-record-type <model>
  (%make-model name complete)
  model?
  (name model-name)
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
                 (if (and (retryable? e) (pair? delays))
                     (cons 'retry (describe e))
                     (raise-exception
                      (if (model-error? e) e (make-model-error (describe e))))))
             (lambda () ((model-complete model) request on-text))
             #:unwind? #t)))
      (match result
        (('retry . reason)
         (on-retry attempt (car delays) reason)
         (sleep* (car delays))
         (loop (cdr delays) (1+ attempt)))
        (reply reply)))))

(define (sleep* seconds)
  (when (> seconds 0)
    (usleep (inexact->exact (round (* seconds 1000000))))))

;;; OpenAI Responses API

(define* (make-openai-model #:key name key
                            (base-url "https://api.openai.com/v1")
                            (idle-timeout 60))
  (%make-model
   name
   (lambda (request on-text)
     (openai-complete name key base-url idle-timeout request on-text))))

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
       (instructions . ,instructions)
       (input . ,(list->vector (append-map message->openai-items messages)))
       (tools . ,(list->vector (map tool->openai tools)))
       (stream . #t)
       (store . #f)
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

(define (openai-complete name key base-url idle-timeout request on-text)
  (let ((final #f))
    (post-sse (string-append base-url "/responses")
              `(("Authorization" . ,(string-append "Bearer " key))
                ("Content-Type" . "application/json")
                ("Accept" . "text/event-stream"))
              (scm->json-string (request->openai name request))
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
