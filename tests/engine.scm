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

;; Hubert used to spend reply twelve reporting failure even when calls
;; remained. Check the real tool availability, not just the request count.
(let* ((n 0)
       (chat (fixture (lambda (req stream)
                        (set! n (1+ n))
                        (when (= n 12)
                          (test-assert "tools on reply twelve" (pair? (cadr req))))
                        (if (<= n 13) (reply (call (number->string n))) (reply))))))
  (test-equal "no default response cutoff" 'settled (run-agent! chat #:editor? #t))
  (test-equal "all thirteen calls executed" 13 (length (results (chat-messages chat)))))

(let* ((n 0) (reason #f)
       (chat (fixture (lambda (req stream)
                        (set! n (1+ n))
                        (if (pair? (cadr req)) (reply (call (number->string n))) (reply))))))
  (test-equal "unbounded replies still have a finite tool budget" 'limited
    (run-agent! chat #:editor? #t
                #:emit (lambda (kind . rest) (when (eq? kind 'limit) (set! reason (car rest))))))
  (test-equal "forty tools then one report" 41 n)
  (test-assert "accurate stop reason" (string-prefix? "Tool budget" reason)))

(let* ((n 0) (reason #f)
       (chat (fixture (lambda _
                        (set! n (1+ n))
                        (reply (call (number->string n) "missing"))))))
  (run-agent! chat #:editor? #t
              #:emit (lambda (kind . rest) (when (eq? kind 'limit) (set! reason (car rest)))))
  (test-equal "repeated failure guard remains" 3 n)
  (test-equal "failure identifies the tool" "missing failed 3 times." reason))

;; No cached results. Different overlapping ranges need to be recognized,
;; and a changed buffer at the same offset must still reach the model.
(define read-count 0)
(define-tool "read-file" "test only" '()
  (lambda (args)
    (set! read-count (1+ read-count))
    (case read-count
      ((1) "one\ntwo\nthree\nfour\nfive\n[lines 1-5 of 6; read on with offset 6]")
      ((2) "two\nthree\nfour\nfive\n[lines 2-5 of 6; read on with offset 6]")
      (else "changed\ncontent"))))
(define (read-call id offset)
  `((id . ,id) (name . "read-file")
    (args . ,(format #f "{\"path\":\"a\",\"offset\":~a}" offset))))
(let* ((stage 0)
       (chat (fixture
              (lambda (req stream)
                (set! stage (1+ stage))
                (case stage
                  ((1) (reply (read-call "a" 1)))
                  ((2) (reply (read-call "b" 2)))
                  ((3)
                   (test-assert "overlap across offsets prompts progress"
                     (string-contains (car req) "repeated unchanged"))
                   (reply (read-call "c" 2)))
                  ((4)
                   (test-assert "changed content clears warning"
                     (not (string-contains (car req) "repeated unchanged")))
                   (test-equal "latest draft" "changed\ncontent" (output (last (caddr req))))
                   (reply)))))))
  (run-agent! chat #:editor? #t #:tools '("read-file"))
  (test-equal "no stale cache" 3 read-count))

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

(let* ((n 0)
       (chat (fixture
              (lambda (req stream)
                (set! n (1+ n))
                (case n
                  ((1) (apply reply (map (lambda (i) (call (number->string i) "probe")) (iota 7))))
                  ((2)
                   (test-equal "all seven fresh results survive a small output budget"
                     (make-list 7 4000)
                     (map (lambda (m) (string-length (output m))) (results (caddr req))))
                   (reply)))))))
  (run-agent! chat #:editor? #t #:output-budget 16000 #:tools '("probe")
              #:steer (lambda () (if (= n 1) '("also verify") '()))))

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

;; Keep the previous turn stable, including while a steer is queued.
(let* ((n 0) (first #f) (keys '())
       (chat (fixture
              (lambda (req stream)
                (set! n (1+ n))
                (let* ((body ((@@ (agent model) request->openai) "test" req))
                       (key (assq-ref body 'prompt_cache_key)))
                  (set! keys (cons key keys)))
                (case n
                  ((1)
                   (set! first (caddr req))
                   (test-assert "earlier tool results have a separate allowance"
                     (< (apply + (map (lambda (r) (string-length (output r))) (results first))) 8100))
                   (test-assert "no forced notebook write"
                     (not (string-contains (car req) "update the brief with edit-notebook")))
                   (reply (call "new" "probe")))
                  ((2)
                   (test-equal "prior prefix stable after new tool and steer"
                     first (take (caddr req) (length first)))
                   (test-equal "new output intact" 4000
                     (string-length (output (last (results (caddr req))))))
                   (reply))
                  (else (reply)))))))
  (let ((model (chat-model chat)))
    (set-chat-model! chat
      ((@@ (agent model) %make-model) "test" "chatgpt/test"
       ((@@ (agent model) model-complete) model))))
  (for-each
   (lambda (id)
     ((@@ (agent loop) append-to-chat!) chat (reply (call id "probe")))
     ((@@ (agent loop) append-to-chat!) chat
      `(tool (id . ,id) (name . "probe") (output . ,(make-string 6000 #\x)))))
   '("old1" "old2" "old3"))
  (add-user-message! chat "new task" #:context "")
  (run-agent! chat #:editor? #t #:tools '("probe") #:output-budget 96000
              #:steer (lambda () (if (= n 1) '("also verify") '())))
  (test-assert "one cache key within a run"
    (and (string? (car keys)) (string=? (car keys) (cadr keys))))
  (add-user-message! chat "next" #:context "")
  (run-agent! chat #:editor? #t)
  (test-assert "separate runs have separate keys" (not (equal? (car keys) (cadr keys))))
  (test-assert "no ambient key" (not (prompt-cache-key)))
  (test-equal "prior output intact on disk" 6000
    (string-length (output (car (results (load-messages (chat-file chat))))))))

(for-each (lambda (name) (delete-file (string-append home "/" name)))
          (scandir home (lambda (s) (not (member s '("." ".."))))))
(rmdir home)

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "engine")
(exit (zero? failures))
