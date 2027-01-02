;;; Run in a separate Guile process. No network, editor or API key.
(use-modules (agent engine) (agent loop) (agent store) (agent model)
             (agent tools) (srfi srfi-1) (srfi srfi-64) (ice-9 ftw))
(test-begin "engine")
(define home (mkdtemp "/tmp/schemer-engine-XXXXXX"))
(setenv "HOME" home)
(setenv "AGENT_CHATS" home)
(unsetenv "AGENT_INSTRUCTIONS")
(define (fixture complete)
  (let* ((model ((@@ (agent model) %make-model) "test" "test/offline" complete))
         (chat (open-chat model #:file (string-append home "/" (symbol->string (gensym)) ".scm"))))
    (add-user-message! chat "fix the failing test" #:context "")
    chat))
(define (reply . calls) `(assistant (text . "answer") (calls . ,calls)))
(define* (call id #:optional (name "guile_describe"))
  `((id . ,id) (name . ,name) (args . "{\"name\":\"run-turn\"}")))
(define (results messages) (filter (lambda (m) (eq? 'tool (car m))) messages))
(define (output m) (message-ref m 'output))

(test-equal "no arbitrary evaluation" 'error (car (guile-describe "(exit 1)")))
(let* ((requests '())
       (chat (fixture (lambda (req stream)
                        (set! requests (cons req requests))
                        (reply (call (number->string (length requests))))))))
  (test-equal "ignoring final instructions cannot extend the run"
    'limited (run-agent! chat #:steps 3))
  (test-equal "three requests" 3 (length requests))
  (test-equal "no tools in final request" '() (cadar requests))
  (test-assert "Guile docs returned"
    (string-contains (output (car (results (chat-messages chat)))) "Run the chat"))
  (test-assert "last call rejected" (message-ref (last (chat-messages chat)) 'error))
  (test-equal "closed call pairs" '() (pending-calls (chat-messages chat)))
  (test-equal "durable transcript" (chat-messages chat) (load-messages (chat-file chat))))

(define count 0)
(define-tool "probe" "test only" '() (lambda (_) (set! count (1+ count)) (make-string 4000 #\x)))
(let ((chat (fixture (lambda (req stream)
                       (if (null? (cadr req)) (reply)
                           (reply (call "a" "probe") (call "b" "probe") (call "c" "probe")))))))
  (test-equal "budget reached inside batch" 'limited
    (run-agent! chat #:tools '("probe") #:calls 2))
  (test-equal "only two executions" 2 count)
  (let* ((history (chat-messages chat)) (projected (project-context history 4050)))
    (test-assert "old output elided" (< (string-length (output (car (results projected)))) 100))
    (test-equal "new output retained" 4000 (string-length (output (second (results projected)))))
    (test-equal "old output remains on disk" 4000
      (string-length (output (car (results (load-messages (chat-file chat)))))))))

(let ((chat (fixture (lambda (req stream) (reply (call "1" "probe") (call "2" "probe"))))))
  (test-equal "cancel mid-batch" 'stopped
    (run-agent! chat #:tools '("probe") #:stopped? (lambda () (> count 2))))
  (test-equal "second action never executed" 3 count)
  (test-equal "no pending work on restart" '() (pending-calls (chat-messages chat))))

(let* ((seen '()) (sent? #f)
       (chat (fixture (lambda (req stream)
                        (set! seen (cons (message-ref (last (caddr req)) 'text) seen))
                        (reply)))))
  (test-equal "settles after both queues" 'settled
    (run-agent! chat #:steer (lambda () (if (= (length seen) 1) '("steer") '()))
             #:follow-up (lambda () (if sent? '() (begin (set! sent? #t) '("later"))))))
  (test-equal "steering precedes follow-up" '("fix the failing test" "steer" "later") (reverse seen)))

(parameterize ((current-tools '()))
  (let ((chat (fixture (lambda (req stream)
                         (test-equal "outer policy respected" '() (cadr req))
                         (reply (call "1" "probe"))))))
    (run-agent! chat #:tools '("probe") #:steps 2)
    (test-equal "hidden tools cannot run" 3 count)))

(let ((events '()))
  (test-error "provider error reaches caller" #t
    (run-agent! (fixture (lambda _ (error "offline failure")))
             #:emit (lambda args (set! events (cons args events)))))
  (test-equal "failure closes lifecycle" '(agent-end failed) (car events)))

;; Same disposable coding task after zero and forty previous results.
;; Both the edit and the test are fixed fixtures, never model-provided code.
(define source (string-append home "/sum.scm"))
(define (write-sum op)
  (call-with-output-file source
    (lambda (p) (format p "(define (sum x y) (~a x y))~%" op))))
(define (check-sum)
  (let ((m (make-fresh-user-module)))
    (save-module-excursion
     (lambda () (set-current-module m) (primitive-load source)))
    (if (= 5 ((module-ref m 'sum) 2 3)) "pass" "fail")))
(define-tool "check" "Run the fixture test" '() (lambda (_) (check-sum)))
(define-tool "repair" "Replace subtraction with addition" '()
  (lambda (_) (write-sum '+) "patched"))
(define (exercise n)
  (write-sum '-)
  (let* ((stage 0)
         (chat
          (fixture
           (lambda (req stream)
             (let* ((messages (caddr req))
                    (previous (output (last messages))))
               (set! stage (1+ stage))
               (case stage
                 ((1)
                  (test-assert "request retains goal"
                    (any (lambda (m) (equal? "fix the failing test" (message-ref m 'text))) messages))
                  (test-assert "old results bounded" (< (string-length (object->string req)) 40000))
                  (reply (call "before" "check")))
                 ((2)
                  (test-equal "red" "fail" previous)
                  (reply `((id . "read") (name . "read_file")
                           (args . ,(format #f "{\"path\":\"~a\"}" source)))))
                 ((3)
                  (test-assert "real read" (string-contains previous "(- x y)"))
                  (reply (call "change" "repair")))
                 ((4) (reply (call "after" "check")))
                 ((5) (test-equal "green" "pass" previous) (reply))
                 (else (error "unexpected step"))))))))
    (when (positive? n)
      (let ((remaining n))
        (let ((original (chat-model chat)))
          (set-chat-model! chat
            ((@@ (agent model) %make-model) "test" "test/offline"
             (lambda _
               (set! remaining (1- remaining))
               (if (negative? remaining) (reply)
                   (reply (call (number->string remaining) "probe"))))))
          (test-equal "seed history" 'settled
            (run-agent! chat #:tools '("probe") #:steps (+ n 2) #:calls (+ n 1)))
          (set-chat-model! chat original)
          (add-user-message! chat "Continue with the fix." #:context ""))))
    (test-equal "five-step workflow" 'settled
      (run-agent! chat #:tools '("read_file" "repair" "check")))
    (test-equal "independent rerun" "pass" (check-sum))))
(exercise 0)
(exercise 40)
(for-each (lambda (name) (delete-file (string-append home "/" name)))
          (scandir home (lambda (s) (not (member s '("." ".."))))))
(rmdir home)

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "engine")
(exit (zero? failures))
