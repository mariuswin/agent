;;; One local job supervisor per chats root. The durable queue contains
;;; references to jobs, never executable requests. Only an interactive
;;; client can start a worker with that client's approved environment.
(define-module (agent job-service)
  #:use-module (agent jobs)
  #:use-module (agent store)
  #:use-module (agent loop)
  #:use-module (agent notebook)
  #:use-module (agent session)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 match)
  #:use-module (ice-9 rdelim)
  #:use-module (srfi srfi-1)
  #:export (register-session-job! pending-session-jobs job-service! ensure-job-service! stop-job-service!
            session-job-events session-transcript))

(define (queue-dir) (string-append (chats-folder) "/.schemer-queue"))
(define (lock-file) (string-append (queue-dir) "/service.lock"))
(define (records)
  (let ((q (queue-dir)))
    (map (lambda (f) (string-append q "/" f))
         (or (scandir q (lambda (f) (string-prefix? "job-" f))) '()))))

(define (register-session-job! name dir)
  (let* ((nb (dirname (dirname dir)))
         (id (basename dir))
         (q (queue-dir))
         (file (string-append q "/job-" id)))
    (session-file nb name)
    (mkdir-p q)
    ;; Concurrent starts must not share a .tmp file.
    (let ((port (mkstemp! (string-append q "/.pending-XXXXXX"))))
      (dynamic-wind
        (const #t)
        (lambda ()
          (set-port-encoding! port "UTF-8")
          (write (list nb name id (job-title dir)) port)
          (newline port)
          (force-output port)
          (fsync port)
          (rename-file (port-filename port) file))
        (lambda ()
          (let ((tmp (port-filename port)))
            (close-port port)
            (when (file-exists? tmp) (delete-file tmp))))))))

(define (record file)
  (match (call-with-input-file file read #:encoding "UTF-8")
    (((? string? nb) (? string? name) (? string? id) (? string? title))
     (unless (and (equal? (basename file) (string-append "job-" id))
                  (not (member id '("" "." "..")))
                  (equal? id (basename id))
                  (under? (canonicalize-path nb) (canonicalize-path (chats-folder))))
       (error "Invalid Schemer job reference"))
     (list nb name id title))))

(define (pending-session-jobs nb name)
  (filter-map
   (lambda (file)
     (false-if-exception
      (match (record file)
        ((folder owner id title)
         (and (equal? folder nb) (equal? name owner) (list id title))))))
   (records)))

(define (outcome dir)
  (cond ((not (file-exists? (string-append dir "/job.org"))) "cancelled (job removed)")
        ((job-running? dir) #f)
        ((job-dead? dir) "failed (worker exited, copy retained)")
        (else
         (let* ((exit (job-ref* dir "CHECK_EXIT"))
                (base (job-outcome dir))
                (state (if (and (string->number exit) (not (string-contains base "exit status")))
                           (string-append base ", exit status " exit) base)))
           (cond ((equal? exit "124") (string-append "timeout, " state))
                 ((and (string-prefix? "stopped" state)
                       (file-exists? (string-append dir "/stop")))
                  (string-append "cancelled, " state))
                 (else state))))))

(define (deliver! file)
  (match (record file)
    ((nb owner id title)
     (let* ((dir (string-append nb "/jobs/" id))
            (state (outcome dir)))
       (when state
         ;; Same nonblocking lock as a model turn. If busy, retry next
         ;; pass. A crash between append and unlink cannot duplicate it.
         (with-session nb owner #f
           (lambda (chat)
             (unless (any (lambda (m) (equal? id (message-ref m 'job-id)))
                          (chat-messages chat))
               (append-message! (chat-file chat)
                 `(user (job-id . ,id)
                        (text . ,(string-append
                                   (format #f "[Background job ~a] ~a — ~a\nLog: ~a/log"
                                           id title state dir)
                                   (if (file-exists? (string-append dir "/report.org"))
                                       (string-append "\nReport: " dir "/report.org") ""))))))))
         (delete-file file))))))

(define* (with-service-lock run #:optional (mode LOCK_SH))
  ;; Probes share the lock. Only the supervisor needs exclusive access.
  (mkdir-p (queue-dir))
  (let ((port (open (lock-file) (logior O_CREAT O_RDWR O_CLOEXEC O_NOFOLLOW) #o600)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (and (try-file-lock port mode (if (= mode LOCK_EX) 50 0))
             (run)))
      (lambda () (close-port port)))))

(define (stop-file) (string-append (queue-dir) "/stop"))
(define (stop-job-service!)
  (unless (with-service-lock (const #t))
    (write-text! (stop-file) "stop\n")))

(define (job-service!)
  (umask #o077)
  (with-service-lock
   (lambda ()
     (unless (file-exists? (string-append (queue-dir) "/.gitignore"))
       (write-text! (string-append (queue-dir) "/.gitignore") "*\n"))
     (let loop ()
       (for-each
        (lambda (file)
          (catch #t (lambda () (deliver! file))
            (lambda (key . args)
              (unless (and (eq? key 'system-error)
                           (= EAGAIN (system-error-errno (cons key args))))
                (format (current-error-port) "Schemer job ~a: ~a~%" (basename file) key)))))
        (records))
       (if (file-exists? (stop-file))
           (delete-file (stop-file))
           (begin (sleep 1) (loop)))))
   LOCK_EX))

(define (ensure-job-service!)
  ;; No inherited editor pipes. The child creates a new session before
  ;; taking its lock, so closing Hubert cannot kill the supervisor.
  (when (and (agent-script) (pair? (records)) (with-service-lock (const #t)))
    (let ((status
           (system* "sh" "-c"
                    "umask 077; SCHEMER_DETACH=1 \"$0\" --no-auto-compile -e main -s \"$1\" --job-service </dev/null >>\"$2\" 2>&1 &"
                    (readlink "/proc/self/exe") (agent-script)
                    (string-append (queue-dir) "/service.log"))))
      (unless (zero? status) (error "Could not start Schemer job supervisor"))
      (let wait ((tries 100))
        (when (with-service-lock (const #t))
          (when (zero? tries) (error "Schemer supervisor did not start. Check .schemer-queue/service.log"))
          (usleep 50000)
          (wait (1- tries)))))))

;; Limit UI replay independently of the model projection. Drop a partial
;; first line after seeking. Ignore briefs, raw tool results, usage and
;; editor context, and never run a saved tool call.
(define (session-transcript nb name)
  (let ((file (session-file nb name)))
    (if (not (file-exists? file)) '()
        (call-with-input-file file
          (lambda (port)
            (let ((start (- (stat:size (stat port)) 524288)))
              (when (> start 0)
                (set-port-conversion-strategy! port 'substitute)
                (seek port start SEEK_SET)
                (read-line port)))
            (let loop ((rows '()) (n 0))
              (let ((line (read-line port)))
                (if (eof-object? line)
                    (reverse (take rows (min 80 n)))
                    (let* ((m (false-if-exception (call-with-input-string line read)))
                           (text (and (pair? m) (memq (car m) '(user assistant))
                                      (message-ref m 'text))))
                      (if (and (string? text) (not (string-null? text)))
                          (loop (cons (list (or (message-ref m 'job-id) (car m))
                                            (if (> (string-length text) 4000)
                                                (string-append (substring text 0 4000) "…") text))
                                      rows) (1+ n))
                          (loop rows n)))))))
          #:encoding "UTF-8"))))

(define (session-job-events rows)
  (filter (lambda (row) (string? (car row))) rows))
