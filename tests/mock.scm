;;; (tests mock): a tiny HTTP server that plays scripted Responses API
;;; answers, including broken ones (dropped or stalled connections).

(define-module (tests mock)
  #:use-module (json)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 binary-ports)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 match)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:export (with-mock
            sse-reply drop-reply stall-reply status-reply
            text-reply call-reply
            completed-event delta-event
            chat-reply chat-text-reply chat-call-reply))

(define (read-request port)
  "Read one request from PORT and return its body as a string."
  (let loop ((length 0))
    (let ((line (string-trim-right (read-line port) #\return)))
      (cond ((string-null? line)
             (utf8->string (if (zero? length)
                               (make-bytevector 0)
                               (get-bytevector-n port length))))
            ((string-prefix-ci? "content-length:" line)
             (loop (string->number (string-trim-both (substring line 15)))))
            (else (loop length))))))

(define (put port s) (put-bytevector port (string->utf8 s)))

(define (put-chunk port s)
  (let ((bv (string->utf8 s)))
    (put port (string-append (number->string (bytevector-length bv) 16) "\r\n"))
    (put-bytevector port bv)
    (put port "\r\n")
    (force-output port)))

(define (event->string obj)
  (string-append "event: " (assoc-ref obj "type") "\n"
                 "data: " (scm->json-string obj) "\n\n"))

(define (delta-event text)
  `(("type" . "response.output_text.delta") ("delta" . ,text)))

(define (completed-event output)
  `(("type" . "response.completed")
    ("response" . (("output" . ,(list->vector output))
                   ("usage" . (("input_tokens" . 100)
                               ("input_tokens_details" . (("cached_tokens" . 0)))
                               ("output_tokens" . 10)))))))

(define (head port)
  (put port "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
  (force-output port))

(define (sse-reply events)
  (lambda (port)
    (head port)
    (for-each (lambda (e) (put-chunk port (event->string e))) events)
    (put port "0\r\n\r\n")
    (force-output port)))

(define (drop-reply events)
  "Send EVENTS, then close the connection in the middle of the stream."
  (lambda (port)
    (head port)
    (for-each (lambda (e) (put-chunk port (event->string e))) events)))

(define (stall-reply events seconds)
  "Send EVENTS, then send nothing for SECONDS."
  (lambda (port)
    (head port)
    (for-each (lambda (e) (put-chunk port (event->string e))) events)
    (force-output port)
    (sleep seconds)))

(define (status-reply code body)
  (lambda (port)
    (put port (format #f "HTTP/1.1 ~a Error\r\nContent-Type: application/json\r\nContent-Length: ~a\r\n\r\n~a"
                      code (bytevector-length (string->utf8 body)) body))
    (force-output port)))

(define (text-reply text)
  "A complete answer with TEXT, streamed in two pieces."
  (let ((half (quotient (string-length text) 2)))
    (sse-reply
     (list (delta-event (substring text 0 half))
           (delta-event (substring text half))
           (completed-event
            (list `(("type" . "message") ("role" . "assistant")
                    ("content" . #((("type" . "output_text") ("text" . ,text)))))))))))

(define* (call-reply name args #:key (id "call_1"))
  "An answer that calls tool NAME with ARGS (an alist)."
  (sse-reply
   (list (completed-event
          (list `(("type" . "function_call") ("call_id" . ,id)
                  ("name" . ,name) ("arguments" . ,(scm->json-string args))))))))

(define (with-mock replies proc)
  "Serve REPLIES (procedures taking the connection's port), one per
connection, and call (PROC base-url requests), where (requests) returns the
request bodies received so far, parsed as JSON."
  (let* ((server (socket PF_INET SOCK_STREAM 0))
         (received '())
         (mutex (make-mutex)))
    (setsockopt server SOL_SOCKET SO_REUSEADDR 1)
    (bind server AF_INET INADDR_LOOPBACK 0)
    (listen server 8)
    (let* ((port (sockaddr:port (getsockname server)))
           (thread
            (call-with-new-thread
             (lambda ()
              (false-if-exception
               (for-each
                (lambda (reply)
                  (let ((conn (car (accept server))))
                    (setvbuf conn 'block)
                    (let ((body (read-request conn)))
                      (with-mutex mutex
                        (set! received (cons (json-string->scm body) received))))
                    (false-if-exception (reply conn))
                    (false-if-exception (close-port conn))))
                replies))))))
      (dynamic-wind
        (const #t)
        (lambda ()
          (proc (format #f "http://127.0.0.1:~a/v1" port)
                (lambda () (with-mutex mutex (reverse received)))))
        (lambda ()
          ;; Wakes the server thread if it still waits for a connection.
          (false-if-exception (shutdown server 2))
          (join-thread thread))))))

;;; Chat Completions answers

(define (chat-reply chunks)
  "Stream CHUNKS (alists) as data lines, then [DONE]."
  (lambda (port)
    (head port)
    (for-each (lambda (c) (put-chunk port (string-append "data: " (scm->json-string c) "\n\n")))
              chunks)
    (put-chunk port "data: [DONE]\n\n")
    (put port "0\r\n\r\n")
    (force-output port)))

(define (choice delta finish)
  `(("choices" . #((("index" . 0) ("delta" . ,delta)
                    ("finish_reason" . ,(or finish 'null)))))))

(define (chat-text-reply text)
  (let ((half (quotient (string-length text) 2)))
    (chat-reply
     (list (choice `(("role" . "assistant") ("content" . ,(substring text 0 half))) #f)
           (choice `(("content" . ,(substring text half))) "stop")
           `(("choices" . #()) ("usage" . (("prompt_tokens" . 50) ("completion_tokens" . 5))))))))

(define* (chat-call-reply name args #:key (id "call_1"))
  "A tool call whose arguments arrive in two pieces."
  (let* ((json (scm->json-string args))
         (half (quotient (string-length json) 2)))
    (chat-reply
     (list (choice `(("tool_calls" . #((("index" . 0) ("id" . ,id) ("type" . "function")
                                        ("function" . (("name" . ,name)
                                                       ("arguments" . ,(substring json 0 half))))))))
                   #f)
           (choice `(("tool_calls" . #((("index" . 0)
                                        ("function" . (("arguments" . ,(substring json half))))))))
                   "tool_calls")))))
