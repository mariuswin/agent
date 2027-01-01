;;; (agent http): one streaming HTTPS POST, read as server-sent events.
;;;
;;; Guile's (web client) cannot send "Authorization: Bearer" (its header
;;; validator knows only Basic) and has no read timeout, so the request is
;;; written here by hand. Guile still does the TLS (its tls-wrap over
;;; guile-gnutls) and the chunked transfer decoding.
;;;
;;; A watchdog thread shuts the socket down when no byte has arrived for
;;; IDLE-TIMEOUT seconds, or when (current-cancel) says to stop; the
;;; blocked read then sees end of file. A stop raises &cancelled. Every
;;; connection problem comes out as a &network-error, every answer other
;;; than 200 as an &http-error, so the caller can decide what to retry.

(define-module (agent http)
  #:use-module (web uri)
  #:use-module (web response)
  #:use-module (ice-9 binary-ports)
  #:use-module (ice-9 atomic)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 exceptions)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-11)
  #:export (&network-error make-network-error network-error?
            network-error-message
            &http-error make-http-error http-error?
            http-error-status http-error-body
            &cancelled make-cancelled cancelled?
            current-cancel
            post-sse http-text))

(define-exception-type &network-error &error
  make-network-error network-error?
  (message network-error-message))

(define-exception-type &http-error &error
  make-http-error http-error?
  (status http-error-status)
  (body http-error-body))

(define-exception-type &cancelled &error
  make-cancelled cancelled?)

;; A thunk; when it returns true, a request that runs ends at once.
(define current-cancel (make-parameter (const #f)))

;; A server that closes the connection must raise an error, not end the
;; process.
(sigaction SIGPIPE SIG_IGN)

(define (now)
  (/ (get-internal-real-time) internal-time-units-per-second))

(define tls-wrap (@@ (web client) tls-wrap))

(define (connect-socket host port)
  "Open a TCP connection to HOST:PORT, trying each address in turn."
  (let loop ((addresses (delete-duplicates
                         (getaddrinfo host (number->string port)
                                      AI_NUMERICSERV)
                         (lambda (a b)
                           (equal? (addrinfo:addr a) (addrinfo:addr b))))))
    (let* ((ai (car addresses))
           (s (with-fluids ((%default-port-encoding #f))
                (socket (addrinfo:fam ai) SOCK_STREAM IPPROTO_IP))))
      (catch 'system-error
        (lambda ()
          (connect s (addrinfo:addr ai))
          (setvbuf s 'block)
          s)
        (lambda args
          (close s)
          (if (null? (cdr addresses))
              (apply throw args)
              (loop (cdr addresses))))))))

(define* (request-bytes uri headers body #:optional (method "POST"))
  (let ((head (string-append
               method " " (or (uri-path uri) "/")
               (if (uri-query uri) (string-append "?" (uri-query uri)) "")
               " HTTP/1.1\r\n"
               "Host: " (uri-host uri) "\r\n"
               "Content-Length: "
               (number->string (bytevector-length body)) "\r\n"
               "Connection: close\r\n"
               (string-concatenate
                (map (lambda (h) (string-append (car h) ": " (cdr h) "\r\n"))
                     headers))
               "\r\n")))
    (bytevector-append (string->utf8 head) body)))

(define (bytevector-append a b)
  (let ((out (make-bytevector (+ (bytevector-length a) (bytevector-length b)))))
    (bytevector-copy! a 0 out 0 (bytevector-length a))
    (bytevector-copy! b 0 out (bytevector-length a) (bytevector-length b))
    out))

(define (read-line-bytes port touch)
  "Read one line from binary PORT as UTF-8, without the line end, or the
end-of-file object."
  (let-values (((out get) (open-bytevector-output-port)))
    (let loop ((any? #f))
      (let ((b (get-u8 port)))
        (cond ((eof-object? b)
               (if any? (utf8->string (get)) b))
              ((= b 10)
               (touch)
               (let ((s (utf8->string (get))))
                 (if (string-suffix? "\r" s)
                     (substring s 0 (1- (string-length s)))
                     s)))
              (else (put-u8 out b) (loop #t)))))))

(define (read-sse port touch on-event)
  "Call (ON-EVENT name data) for each event on PORT until end of file."
  (let loop ((name #f) (data '()))
    (let ((line (read-line-bytes port touch)))
      (cond ((eof-object? line)
             (unless (null? data)
               (on-event name (string-join (reverse data) "\n"))))
            ((string-null? line)
             (unless (null? data)
               (on-event name (string-join (reverse data) "\n")))
             (loop #f '()))
            ((string-prefix? ":" line) (loop name data))
            (else
             (let* ((colon (string-index line #\:))
                    (field (if colon (substring line 0 colon) line))
                    (value (if colon
                               (let ((v (substring line (1+ colon))))
                                 (if (string-prefix? " " v) (substring v 1) v))
                               "")))
               (cond ((string=? field "event") (loop value data))
                     ((string=? field "data") (loop name (cons value data)))
                     (else (loop name data)))))))))

(define network-kinds
  '(system-error gnutls-error getaddrinfo-error bad-response bad-header
    bad-header-component chunked-input-ended-prematurely))

(define (network-exception? e)
  (and (not (eq? (exception-kind e) (quote %exception)))
       (memq (exception-kind e) network-kinds)))

(define (describe-exception e)
  (if (not (eq? (exception-kind e) (quote %exception)))
      (format #f "~a: ~s" (exception-kind e) (exception-args e))
      (format #f "~s" e)))

(define* (post-sse url headers body on-event #:key (idle-timeout 60) (method "POST"))
  "POST BODY (a string) to URL with HEADERS (an alist of strings) and call
(ON-EVENT name data) for each server-sent event of the answer. Returns when
the server closes the stream."
  (let* ((uri (string->uri url))
         (https? (eq? (uri-scheme uri) 'https))
         (last (make-atomic-box (now)))
         (done (make-atomic-box #f))
         (timed-out (make-atomic-box #f))
         (cancel? (current-cancel))
         (touch (lambda () (atomic-box-set! last (now))))
         (sock #f)
         (port #f)
         (watchdog #f))
    (define (network-error msg)
      (raise-exception
       (make-network-error
        (if (atomic-box-ref timed-out)
            (format #f "no data for ~a seconds" idle-timeout)
            msg))))
    (dynamic-wind
      (const #t)
      (lambda ()
        (with-exception-handler
            (lambda (e)
              (cond ((cancel?) (raise-exception (make-cancelled)))
                    ((network-exception? e) (network-error (describe-exception e)))
                    (else (raise-exception e))))
          (lambda ()
            (when (cancel?) (raise-exception (make-cancelled)))
            (set! sock (connect-socket (uri-host uri)
                                       (or (uri-port uri) (if https? 443 80))))
            (set! watchdog
                  (call-with-new-thread
                   (lambda ()
                     (let loop ()
                       (unless (atomic-box-ref done)
                         (cond ((cancel?)
                                (false-if-exception (shutdown sock 2)))
                               ((> (- (now) (atomic-box-ref last)) idle-timeout)
                                (atomic-box-set! timed-out #t)
                                (false-if-exception (shutdown sock 2)))
                               (else (usleep 100000) (loop))))))))
            (set! port (if https? (tls-wrap sock (uri-host uri)) sock))
            (put-bytevector port (request-bytes uri headers (string->utf8 body) method))
            (force-output port)
            (let* ((response (read-response port))
                   (status (response-code response))
                   (body-port (response-body-port response #:decode? #f
                                                  #:keep-alive? #f)))
              (touch)
              (unless (= status 200)
                (raise-exception
                 (make-http-error
                  status
                  (if body-port
                      (let ((bv (get-bytevector-all body-port)))
                        (if (eof-object? bv) "" (utf8->string bv)))
                      ""))))
              (when on-event
                (unless body-port
                  (network-error "answer without a body"))
                ;; Guile's chunked port fills its whole buffer before it
                ;; returns; unbuffered, each event is read as it arrives.
                (setvbuf body-port 'none)
                (read-sse body-port touch on-event))
              (when (cancel?)
                (raise-exception (make-cancelled)))
              (when (atomic-box-ref timed-out)
                (network-error "timed out"))
              (unless on-event
                (let ((bv (and body-port (get-bytevector-all body-port))))
                  (if (bytevector? bv) (utf8->string bv) "")))))
          #:unwind? #t))
      (lambda ()
        (atomic-box-set! done #t)
        (when watchdog (join-thread watchdog))
        (when port (false-if-exception (close-port port)))
        (when (and sock (not (eq? sock port)))
          (false-if-exception (close-port sock)))))))

(define* (http-text url #:optional (headers '()) body)
  (post-sse url headers (or body "") #f #:method (if body "POST" "GET")))
