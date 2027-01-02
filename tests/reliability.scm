;;; Deterministic failure paths. Run in its own Guile process.
(use-modules (agent loop) (agent model) (agent jobs) (agent serve) (agent store)
             (agent engine) (agent session) (agent job-service) (agent tools)
             (ice-9 threads) (ice-9 ftw) (srfi srfi-64) (srfi srfi-1))
(test-begin "reliability")
(define home (mkdtemp "/tmp/schemer-reliability-XXXXXX"))
(setenv "HOME" home)
(setenv "AGENT_CHATS" (string-append home "/chats"))
(setenv "XDG_CACHE_HOME" (string-append home "/cache"))
(unsetenv "AGENT_INSTRUCTIONS")
(define ran 0)
(define-tool "probe" "count" '() (lambda (_) (set! ran (+ 1 ran)) "ok"))
(define model
  ((@@ (agent model) %make-model) "test" "test/offline"
   (lambda _ '(assistant (text . "") (calls ((id . "1") (name . "probe") (args . "{}")))))))
(with-session (chats-folder) "audit" model
  (lambda (chat)
    (add-user-message! chat "start" #:context "")
    (let ((stop #f))
      (test-equal "stop during queue handoff" 'stopped
        (run-agent! chat #:stopped? (lambda () stop)
                 #:steer (lambda () (set! stop #t) '("keep me"))))
      (test-equal "acknowledged input survives stop" "keep me"
        (message-ref (last (load-messages (chat-file chat))) 'text)))
    (let ((stop #f))
      (test-equal "stop at tool announcement" 'stopped
        (run-agent! chat #:tools '("probe") #:stopped? (lambda () stop)
                 #:emit (lambda (kind . rest) (when (eq? kind 'tool) (set! stop #t)))))
      (test-equal "no side effects after stop" 0 ran)
      (test-equal "call closed" '() (pending-calls (chat-messages chat))))))

(define (count-entries dir) (length (scandir dir)))
(define (threads) (count-entries "/proc/self/task"))
(define (fds) (count-entries "/proc/self/fd"))
(define (client) (with-input-from-string "" (lambda () (serve #:session "work"))))
(client)
(let ((before (threads)))
  (do ((i 0 (1+ i))) ((= i 8)) (client))
  (usleep 50000)
  (test-assert "poller exits with the connection" (<= (threads) before)))

(let ((out (open-output-string)))
  (close-port out)
  (parameterize ((current-output-port out))
    (false-if-exception ((@@ (agent serve) call-hubert) "read-file" '()))
    (false-if-exception ((@@ (agent serve) ask-user) "confirm")))
  (test-equal "broken connection leaves no pending replies" 0
    (hash-count (const #t) (@@ (agent serve) answers))))

(when (file-exists? "/dev/full")
  (let ((before (fds)))
    (test-error "write error propagates" #t (append-message! "/dev/full" '(user)))
    (do ((i 0 (1+ i))) ((= i 40))
      (false-if-exception (append-message! "/dev/full" '(user))))
    (test-assert "failed writes release ports" (<= (fds) before))))

(let ((file (session-file (chats-folder) "double")))
  (call-with-output-file file (lambda (p) (display "(user) (assistant)\n" p)))
  (test-error "two entries on one line cannot shift checkpoints" #t
    (with-session (chats-folder) "double" model (const #f))))

;; Hold a probe briefly as a supervisor takes its exclusive lock.
(let* ((lock (@@ (agent job-service) with-service-lock))
       (worker (lock (lambda ()
                       (let ((t (call-with-new-thread (lambda () (lock (const #t) LOCK_EX)))))
                         (usleep 50000)
                         t)))))
  (test-assert "supervisor retries through an overlapping startup probe" (join-thread worker)))

;; Force both callers past preflight before either can publish.
(define gate (make-mutex))
(define ready (make-condition-variable))
(define copies 0)
(max-jobs 1)
(set! (@@ (agent jobs) make-copy!)
      (lambda _
        (with-mutex gate
          (set! copies (1+ copies))
          (if (= copies 2) (broadcast-condition-variable ready)
              (wait-condition-variable ready gate (+ (current-time) 3))))
        "base"))
(set! (@@ (agent jobs) spawn-job!) (const #t))
(define workers
  (map (lambda (name)
         (call-with-new-thread
          (lambda () (false-if-exception (start-job! (chats-folder) name #:owner name)))))
       '("one" "two")))
(test-equal "one admission" 1 (count identity (map join-thread workers)))
(test-equal "both raced" 2 copies)
(test-equal "job cap holds across sessions" 1 (length (running-jobs)))
(define failures (test-runner-fail-count (test-runner-current)))
(test-end "reliability")
(system* "rm" "-rf" "--" home)
(exit (zero? failures))
