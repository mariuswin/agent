;;; (agent serve): the harness as Hubert's child process.
;;;
;;; Hubert writes one request per line to stdin, and the harness writes one
;;; event per line to stdout, all as Scheme data:
;;;
;;;   requests                              events
;;;   (ask (text . "...") (editor . CTX)    (text "...")       streamed answer
;;;        (tools . TOOLS))                 (tool NAME ARGS)   a tool runs
;;;   (answer ID #t)                        (call ID NAME ARGS) run it, Hubert
;;;   (result ID STATUS DATA)               (retry N SECONDS REASON)
;;;   (stop)                                (confirm ID QUESTION)
;;;   (model NAME (editor . CTX))           (queued)  (done)  (stopped)
;;;   (status (editor . CTX))               (error MESSAGE)  (note MESSAGE)
;;;   (notebook (editor . CTX))             (status (model . NAME) (tokens . N)
;;;   (job (task . T) (done-when . D)         (cost . $) (month . $) ...)
;;;        (check . COMMAND)                (notebook PATH)
;;;        (environment . VARS)
;;;        (editor . CTX))
;;;   (accept-job (editor . CTX))           (job-done DIR STATE TITLE)
;;;   (job-accepted DIR FAILURES)           (proposals DIR ((PATH OLD NEW) ...) SKIPPED)
;;;                                         (chat NOTEBOOK PRIVATE?)  at a turn's start
;;;
;;; CTX is Hubert's (editor-context). VARS ("NAME=VALUE" ...) is the
;;; environment of the project in CTX, for its jobs; an ask may have one
;;; too, for the jobs the agent starts. TOOLS is Hubert's (ai-tools), a list
;;; of (name doc (param ...)): with it the tools are Hubert's commands, and
;;; every call goes back to Hubert as (call ...), which checks it and
;;; answers (result ID ok|error TEXT). A read-file call with trailing
;;; disk-page OFFSET may return (result ID disk ABSOLUTE-PATH) or
;;; (result ID buffer (FIRST TEXT)) after checking permissions and open
;;; buffers. Older editors return the text as usual.
;;; A message sent while a turn runs is added after
;;; the current tool calls. (stop) ends the running turn at once: the
;;; answer streaming in is cut off, a call waiting for Hubert gets an error,
;;; and messages sent meanwhile go into the chat without a new turn. The
;;; harness ends when stdin closes.
;;;
;;; (new-chat (editor . CTX)) archives that chat now and starts a new one from
;;; the brief, with none of its messages; (new-chat NOTEBOOK) says it is done.
;;;
;;; The chat is the current chat of the notebook of the folder in CTX,
;;; on the model its brief names. (model ...) writes a model on the brief,
;;; (status ...) asks for the status line's numbers, (notebook ...) for
;;; the notebook's folder. After each turn ~/chats is committed. (job ...)
;;; starts a background job; (accept-job ...) answers with its diff as
;;; proposals for Hubert to make, and Hubert says which did not fit.

(define-module (agent serve)
  #:use-module (agent loop)
  #:use-module (agent pi)
  #:use-module (agent pi-session)
  #:use-module (agent pi-service)
  #:use-module (agent model)
  #:use-module (agent context)
  #:use-module (agent store)
  #:use-module (agent tools)
  #:use-module (agent notebook)
  #:use-module (agent providers)
  #:use-module (agent costs)
  #:use-module (agent jobs)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 threads)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-11)
  #:export (serve emit))

(define out-lock (make-mutex))

(define (emit . datum)
  (with-mutex out-lock
    (write datum)
    (newline)
    (force-output)))

;; Answers to (confirm ID QUESTION), delivered by the reading thread.
(define answers (make-hash-table))
(define answer-lock (make-mutex))
(define answer-ready (make-condition-variable))
(define next-question 0)

(define (next-id!)
  (with-mutex answer-lock
    (set! next-question (1+ next-question))
    (hash-set! answers next-question 'pending)
    next-question))

;; Set by (stop) until the next turn starts.
(define stop-requested? #f)

(define* (wait-answer id #:optional deadline)
  ;; The answer for ID, or the symbol stopped after (stop).
  (with-mutex answer-lock
    (let wait ()
      (let ((a (hash-ref answers id 'pending)))
        (cond ((not (eq? a 'pending)) (hash-remove! answers id) a)
              (stop-requested? (hash-remove! answers id) 'stopped)
              ((and deadline (>= (current-time) deadline))
               (hash-remove! answers id)
               (cons 'error "Timed out waiting for Hubert."))
              (else
               (if deadline (wait-condition-variable answer-ready answer-lock deadline)
                   (wait-condition-variable answer-ready answer-lock))
               (wait)))))))

(define (stopped?) stop-requested?)

(define (request-stop!)
  (with-mutex answer-lock
    (set! stop-requested? #t)
    (broadcast-condition-variable answer-ready)))

(define (request-answer send deadline)
  (let ((id (next-id!)))
    (dynamic-wind
      (const #t)
      (lambda () (send id) (wait-answer id deadline))
      ;; Emitting on a lost connection can fail before wait-answer runs.
      (lambda () (with-mutex answer-lock (hash-remove! answers id))))))

(define (ask-user question)
  (eq? #t (request-answer (lambda (id) (emit 'confirm id question)) #f)))

(define (call-hubert name args)
  ;; Only automatic reads have a deadline. Consent prompts stay human-paced.
  (let ((read? (equal? name "read-file")))
    (match (request-answer
            (lambda (id)
              (if read?
                  (emit 'call id name args 'disk-page (page-offset))
                  (emit 'call id name args)))
            (and read? (+ (current-time) 30)))
      (('buffer (? integer? base) (? string? text))
       (if (and (equal? name "read-file") (positive? base))
           (list 'buffer base text)
           '(error . "Unexpected buffer result.")))
      (('disk . (? string? path))
       (if (and (equal? name "read-file") (absolute-file-name? path))
           (cons 'disk path)
           '(error . "Unexpected disk result.")))
      (((and status (or 'ok 'error)) . text) (cons status text))
      ('stopped (cons 'error "Stopped by the user."))
      (other (cons 'error (format #f "bad result from Hubert: ~s" other))))))

(define current-tools #f)

(define (deliver-answer! id value)
  (with-mutex answer-lock
    ;; A cancelled request can still receive a late reply from the editor.
    (when (eq? 'pending (hash-ref answers id))
      (hash-set! answers id value)
      (broadcast-condition-variable answer-ready))))

;; Messages that arrive while a turn runs.
(define queue-lock (make-mutex))
(define queue '())                      ; newest first: (text . editor)
(define running? #f)

(define (take-queue!)
  (with-mutex queue-lock
    (let ((q (reverse queue))) (set! queue '()) q)))

(define (editor-folder editor)
  (let ((file (assq-ref* editor 'file))
        (folder (assq-ref* editor 'folder)))
    (cond ((string? folder) folder)
          ((string? file) (dirname file))
          (else (getcwd)))))

(define (assq-ref* alist key)
  (let ((entry (assq key alist)))
    (and entry (pair? (cdr entry)) (cadr entry))))

(define models (make-hash-table))       ; full name -> model

(define (model-named name)
  (or (hash-ref models name)
      (let ((m (model-for-name name)))
        (hash-set! models name m)
        m)))

(define (chat-for folder)
  ;; Read again on every question: you may have edited or moved the file.
  (let* ((notebook (notebook-folder folder))
         (model (model-named (notebook-model-name notebook))))
    (open-notebook-chat model #:folder folder
                        #:on-retry (lambda (attempt delay reason)
                                     (emit 'retry attempt delay reason)))))

(define (add-message! chat text editor)
  (let ((context (editor-context->text editor #:folder (editor-folder editor)))
        (inbox (take-inbox! (chat-notebook chat))))
    (add-user-message! chat text
                       #:context (if inbox (string-append context "\n" inbox) context))))

(define* (status-of notebook messages #:optional owner)
  `(status (model . ,(notebook-model-name notebook))
           (notebook . ,notebook)
           (private . ,(notebook-private? notebook))
           (tokens . ,(chat-tokens* messages))
           (cost . ,(messages-cost messages))
           (cost-known . ,(messages-cost-known? messages))
           (month . ,(car (month-total)))
           (limit . ,(monthly-limit))
           (jobs . ,(length (if owner (pending-pi-jobs notebook owner) (running-jobs))))))

(define (chat-tokens* messages)
  (let ((last (find (lambda (m) (and (eq? (car m) 'assistant) (assq-ref (cdr m) 'usage)))
                    (reverse messages))))
    (if last
        (let ((u (assq-ref (cdr last) 'usage)))
          (+ (or (assq-ref u 'input) 0) (or (assq-ref u 'output) 0)))
        0)))

(define (emit-status! notebook)
  (apply emit (status-of notebook (load-messages (string-append notebook "/current.scm")))))

;;; Jobs

(define watched (make-hash-table))      ; job folder -> #t while watched

(define (watch-job! dir)
  ;; Tell Hubert when the job ends, or has died.
  (unless (hash-ref watched dir)
    (hash-set! watched dir #t)
    (call-with-new-thread
     (lambda ()
       (let loop ()
         (when (job-running? dir)
           (sleep 2)
           (loop)))
       (catch #t
         (lambda () (settle-dead-job! dir))
         (lambda (key . args)
           (format (current-error-port) "agent: a job that died: ~a ~s~%" key args)))
       (hash-remove! watched dir)
       (emit 'job-done dir (job-outcome dir) (job-title dir))
       (emit-status! (dirname (dirname dir)))))))

(set-job-started-hook! watch-job!)

(define (editor-path editor)
  (let ((file (assq-ref* editor 'file)))
    (if (string? file) file (editor-folder editor))))

(define (note-environment! fields)
  (let ((vars (assq-ref fields 'environment)))
    (when (list? vars)
      (set-project-environment! (notebook-folder (editor-folder (or (assq-ref fields 'editor) '()))) vars))))

(define (handle-job! fields)
  (note-environment! fields)
  (let* ((editor (or (assq-ref fields 'editor) '()))
         (notebook (notebook-folder (editor-folder editor)))
         (dir (start-job! notebook (or (assq-ref fields 'task) "")
                          #:done-when (or (assq-ref fields 'done-when) "")
                          #:check (or (assq-ref fields 'check) ""))))
    (emit 'note (format #f "job started: ~a" (job-title dir)))
    (emit-status! notebook)))

(define (handle-accept-job! fields)
  ;; The job folder you are in, else the newest finished job of the folder.
  (let* ((editor (or (assq-ref fields 'editor) '()))
         (dir (or (job-dir-of (editor-path editor))
                  (newest-done-job (notebook-folder (editor-folder editor))))))
    (if (not dir)
        (emit 'error "no finished job here: open its folder (agent-notebook, then jobs/)")
        (let-values (((proposals skipped) (job-proposals dir)))
          (emit 'proposals dir proposals skipped)))))

;;; Briefs when you leave a folder

(define last-chat #f)                   ; the chat of the last question
(define brief-threads (make-hash-table)) ; chat file -> thread updating its brief

(define (wait-for-brief! chat)
  ;; Reap finished updates even for notebooks we never revisit. Only the
  ;; turn thread mutates this table, never the brief workers.
  (for-each (lambda (file)
              (join-thread (hash-ref brief-threads file))
              (hash-remove! brief-threads file))
            (hash-fold (lambda (file thread done)
                         (if (thread-exited? thread) (cons file done) done))
                       '() brief-threads))
  (let ((t (hash-ref brief-threads (chat-file chat))))
    (when t
      (join-thread t)
      (hash-remove! brief-threads (chat-file chat)))))

(define (left-folder! chat)
  ;; You asked in another notebook: bring the last one's brief up to date
  ;; on the side, if work was done there since it last changed.
  (let ((old last-chat))
    (set! last-chat chat)
    (when (and old (not (string=? (chat-file old) (chat-file chat))))
      (hash-set! brief-threads (chat-file old)
                 (call-with-new-thread
                  (lambda ()
                    (catch #t
                      (lambda ()
                        (let ((old (open-chat (chat-model old) #:file (chat-file old))))
                          (when (update-brief! old "The user left this folder")
                            (commit-chats! (string-append (notebook-name (chat-notebook old))
                                                          ": brief")))))
                      (lambda (key . args)
                        (format (current-error-port) "agent: updating the brief: ~a ~s~%" key args)))))))))

(define (summary text)
  (let ((line (car (string-split (string-trim-both text) #\newline))))
    (if (> (string-length line) 60) (string-append (substring line 0 57) "...") line)))

(define (run-turns! chat first-text)
  ;; Runs turns until no message is waiting.
  (let loop ()
    (let* ((event
            (catch #t
              (lambda ()
                (if (eq? 'stopped
                         (run-turn chat
                                   #:on-text (lambda (s) (emit 'text s))
                                   #:on-tool (lambda (call)
                                               (emit 'tool (assq-ref call 'name) (assq-ref call 'args)))
                                   #:on-retry (lambda (attempt delay reason)
                                                (emit 'retry attempt delay reason))
                                   #:confirm ask-user
                                   #:stopped? stopped?
                                   #:waiting-messages
                                   (lambda ()
                                     (for-each (match-lambda ((text . editor)
                                                              (add-message! chat text editor)))
                                               (take-queue!))
                                     '())))
                    (begin
                      ;; What was sent meanwhile stays in the chat for the
                      ;; next turn.
                      (for-each (match-lambda ((text . editor) (add-message! chat text editor)))
                                (take-queue!))
                      '(stopped))
                    '(done)))
              (lambda (key . args)
                (list 'error (if (and (pair? args) (model-error? (car args)))
                                 (model-error-message (car args))
                                 (format #f "~a ~s" key args))))))
           ;; Free before the turn's end is told, so the next question
           ;; starts a turn instead of waiting in the queue.
           (more (with-mutex queue-lock
                   (if (null? queue)
                       (begin (set! running? #f) #f)
                       #t))))
      (emit-status! (chat-notebook chat))
      (apply emit event)
      (commit-chats! (string-append (notebook-name (chat-notebook chat)) ": " (summary first-text)))
      (when more
        (for-each (match-lambda ((text . editor) (add-message! chat text editor)))
                  (take-queue!))
        (loop)))))

(define (start-turn! text editor)
  ;; On its own thread: opening the chat may archive it and update its
  ;; brief first, and stdin must stay free for (stop) meanwhile.
  (with-mutex answer-lock (set! stop-requested? #f))
  (call-with-new-thread
   (lambda ()
     (let ((chat (catch #t
                   (lambda ()
                     (let ((chat (chat-for (editor-folder editor))))
                       (wait-for-brief! chat)
                       (left-folder! chat)
                       ;; Hubert keeps private folders from a chat that is not private.
                       (emit 'chat (chat-notebook chat) (notebook-private? (chat-notebook chat)))
                       (add-message! chat text editor)
                       chat))
                   (lambda (key . args)
                     (with-mutex queue-lock (set! running? #f))
                     (emit 'error (if (and (pair? args) (model-error? (car args)))
                                      (model-error-message (car args))
                                      (format #f "~a ~s" key args)))
                     #f))))
       (when chat (parameterize ((page-cancelled? stopped?)) (run-turns! chat text)))))))

(define (handle-ask! fields)
  (let ((text (or (assq-ref fields 'text) ""))
        (editor (or (assq-ref fields 'editor) '()))
        (tools (assq-ref fields 'tools)))
    (note-environment! fields)
    (when (and tools (not (equal? tools current-tools)))
      (set! current-tools tools)
      (use-remote-tools! tools call-hubert))
    (let ((start? (with-mutex queue-lock
                    (if running?
                        (begin (set! queue (cons (cons text editor) queue)) #f)
                        (begin (set! running? #t) #t)))))
      (if start?
          (start-turn! text editor)
          (emit 'queued)))))

(define (handle-new-chat! fields)
  ;; The brief is brought up to date first, which asks the model: on a
  ;; thread of its own, as a turn. A message sent meanwhile starts the new
  ;; chat.
  (let ((folder (editor-folder (or (assq-ref fields 'editor) '()))))
    (if (with-mutex queue-lock
          (or running? (begin (set! running? #t) #f)))
        (emit 'note "a turn is running; stop it first")
        (begin
          (with-mutex answer-lock (set! stop-requested? #f))
          (call-with-new-thread
           (lambda ()
             (catch #t
               (lambda ()
                 (let* ((notebook (notebook-folder folder))
                        (old (open-chat (model-named (notebook-model-name notebook)) #:folder folder)))
                   (wait-for-brief! old)
                   (let ((new (archive-chat! (open-chat (chat-model old) #:file (chat-file old))
                                             #:reason "The user starts a new chat")))
                     (commit-chats! (string-append (notebook-name notebook) ": new chat"))
                     (emit 'new-chat notebook)
                     (emit-status! notebook)
                     (let ((waiting (with-mutex queue-lock
                                      (when (null? queue) (set! running? #f))
                                      (pair? queue))))
                       (when waiting
                         (let ((messages (take-queue!)))
                           (for-each (match-lambda ((text . editor) (add-message! new text editor))) messages)
                           (run-turns! new (car (first messages)))))))))
               (lambda (key . args)
                 (with-mutex queue-lock (set! running? #f))
                 (emit 'error (if (and (pair? args) (model-error? (car args)))
                                  (model-error-message (car args))
                                  (format #f "~a ~s" key args)))))))))))

(define (handle-model! name fields)
  ;; (model NAME (editor . CTX)): the model of the folder's notebook.
  (let* ((editor (or (assq-ref fields 'editor) '()))
         (notebook (notebook-folder (editor-folder editor)))
         (full (normalize-model-name name)))
    (cond
     ((not full)
      (emit 'error (format #f "unknown model ~a: write PROVIDER/MODEL, PROVIDER one of ~{~a~^, ~}"
                           name (provider-names))))
     ((and (notebook-private? notebook) (not (equal? full (trusted-model-name))))
      (emit 'error (format #f "~a is private: its chats use only ~a" (notebook-project notebook)
                           (trusted-model-name))))
     (else
      (set-brief-model! notebook full)
      (commit-chats! (string-append (notebook-name notebook) ": model " full))
      (emit 'note (format #f "~a uses ~a" (notebook-name notebook) full))
      (emit-status! notebook)))))

(define (handle-request! datum)
  (match datum
    (('ask . fields) (handle-ask! fields))
    (('answer id value) (deliver-answer! id value))
    (('result id status text) (deliver-answer! id (cons status text)))
    (('stop) (request-stop!))
    (('model name . fields) (handle-model! name fields))
    (('effort (? string? raw) . fields)
     (let* ((editor (or (assq-ref fields 'editor) '()))
            (nb (notebook-folder (editor-folder editor)))
            (level (string-downcase (string-trim-both raw)))
            (choices (cons* "inherit" "default" effort-levels)))
       (if (member level choices)
           (begin
             (set-brief-effort! nb level)
             (commit-chats! (string-append (notebook-name nb) ": effort " level))
             (emit 'note (format #f "~a: Responses effort ~a (next turn)"
                                 (notebook-name nb) (or (notebook-effort nb) "provider default"))))
           (emit 'error (string-append "Choose effort: " (string-join choices ", "))))))
    (('new-chat . fields) (handle-new-chat! fields))
    (('job . fields) (handle-job! fields))
    (('accept-job . fields) (handle-accept-job! fields))
    (('job-accepted dir failures)
     (accept-job! dir failures)
     (emit 'note (format #f "took job ~a~a" (job-title dir)
                         (if (null? failures) "" (format #f "; ~a changes did not fit" (length failures)))))
     (emit-status! (dirname (dirname dir))))
    (('status . fields)
     (emit-status! (notebook-folder (editor-folder (or (assq-ref fields 'editor) '())))))
    (('notebook . fields)
     (let ((nb (notebook-folder (editor-folder (or (assq-ref fields 'editor) '())))))
       (mkdir-p nb)
       (emit 'notebook nb)))
    (_ (emit 'error (format #f "unknown request: ~s" datum)))))

;; One named Pi session per server and notebook. Keep the existing wire
;; format and Hubert's permission checks. Never forward a queued editor
;; context into another notebook or change tool definitions mid-run.
(define pi-active-notebook #f)
(define pi-accepting? #f)
(define pi-commands '("read-file" "propose-edit" "look-up-scheme" "run-scheme"))

(define (pi-event kind . rest)
  (case kind
    ((text tool) (apply emit kind rest))
    ((compacting) (emit 'note "Summarizing earlier work"))))

(define (pi-turn! name chat text editor specs)
  (define (append-input item) (add-message! chat (car item) (cdr item)))
  (let ((nb (chat-notebook chat)))
    (emit 'chat nb (notebook-private? nb))
    (append-input (cons text editor))
    (dynamic-wind
      (lambda () (with-mutex queue-lock (set! pi-accepting? #t)))
      (lambda ()
        (let ((result (pi-run! chat #:compact-at 120000
                        #:tools (cons "guile_describe"
                                      (filter (lambda (n) (member n pi-commands)) (map car specs)))
                        #:stopped? stopped? #:emit pi-event
                        #:steer take-queue! #:append-input append-input)))
          (case result
            ((settled) '(done))
            ((limited) '(error "Run limit reached. Work may be incomplete."))
            (else '(stopped)))))
      (lambda ()
        ;; Close admission before draining. A stop or limit must never
        ;; start a new run merely because another message arrived.
        (with-mutex queue-lock (set! pi-accepting? #f))
        (let ((remaining (take-queue!)))
          (when (pair? remaining)
            (for-each append-input remaining)
            (emit 'note "Queued input saved for your next turn.")))
        (apply emit (status-of nb (chat-messages chat) name))))))

(define (pi-ask! name fields)
  (let* ((editor (or (assq-ref fields 'editor) '()))
         (text (assq-ref fields 'text))
         (specs (or (assq-ref fields 'tools) '()))
         (nb (notebook-folder (editor-folder editor))))
    (unless (string? text) (error "Expected a question"))
    (case (with-mutex queue-lock
            (cond ((not running?) 'start)
                  ((and pi-accepting? (not (stopped?))
                        (equal? nb pi-active-notebook) (equal? specs current-tools))
                   (set! queue (cons (cons text editor) queue)) 'queued)
                  (else 'busy)))
      ((queued) (emit 'queued))
      ((busy) (emit 'note "Session busy or scope changed. Resend after this run."))
      (else
       (use-remote-tools! specs call-hubert)
       (set! current-tools specs)
       (set! pi-active-notebook nb)
       (with-mutex answer-lock (set! stop-requested? #f))
       (with-mutex queue-lock (set! running? #t))
       (call-with-new-thread
        (lambda ()
          (let ((event
                 (catch #t
                   (lambda ()
                     (with-pi-session nb name (model-named (notebook-model-name nb))
                       (lambda (chat) (pi-turn! name chat text editor specs))))
                   (lambda (key . args)
                     (list 'error (format #f "~a ~s" key args))))))
            (with-mutex queue-lock
              (set! running? #f)
              (apply emit event)))))))))

;; One subscription per stdio client. A generation prevents a late update
;; for one project from being displayed on another project's page.
(define subscription #f)
(define (pi-stamp nb name)
  (false-if-exception (stat:size (stat (pi-session-file nb name)))))

(define (pi-subscribe! name fields)
  (let* ((nb (notebook-folder (editor-folder (or (assq-ref fields 'editor) '()))))
         (generation (assq-ref fields 'generation))
         (stamp (pi-stamp nb name))
         (rows (pi-transcript nb name))
         (pending (pending-pi-jobs nb name)))
    (emit 'history generation nb name rows
          (remove (lambda (item) (assoc (car item) rows)) pending))
    (set! subscription (vector nb generation (map car (pi-job-events rows)) pending stamp))))

(define (pi-poll! name view)
  (let* ((nb (vector-ref view 0))
         (generation (vector-ref view 1))
         (seen (vector-ref view 2))
         (pending (pending-pi-jobs nb name))
         (stamp (pi-stamp nb name))
         (events (and (or (not (equal? stamp (vector-ref view 4)))
                          (not (equal? pending (vector-ref view 3))))
                      (pi-job-events (pi-transcript nb name)))))
    (when (and events (eq? view subscription))
      (for-each (lambda (item)
                  (unless (member (car item) seen)
                    (emit 'job-update generation (car item) 'finished (cadr item))))
                events)
      (for-each (lambda (item)
                  (unless (or (assoc (car item) (vector-ref view 3))
                              (assoc (car item) events))
                    (emit 'job-update generation (car item) 'running (cadr item))))
                pending)
      (vector-set! view 2 (map car events))
      (vector-set! view 3 pending)
      (vector-set! view 4 stamp))))

(define starting-job? #f)
(define (pi-start-job! name fields)
  (let* ((editor (or (assq-ref fields 'editor) '()))
         (nb (notebook-folder (editor-folder editor)))
         (task (or (assq-ref fields 'task) ""))
         (view subscription)
         (generation (and view (equal? nb (vector-ref view 0)) (vector-ref view 1))))
    (cond
     (starting-job? (emit 'note "A job copy is already being prepared."))
     ((string-null? (string-trim-both task)) (emit 'note "A job needs a task."))
     (else
      (note-environment! fields)
      (set! starting-job? #t)
      (when generation (emit 'job-update generation #f 'preparing task))
      (call-with-new-thread
       (lambda ()
         (catch #t
           (lambda ()
             (let ((dir (start-job! nb task #:owner name
                          #:register! (lambda (dir)
                                        (register-pi-job! name dir)
                                        (ensure-pi-service!))
                          #:done-when (or (assq-ref fields 'done-when) "")
                          #:check (or (assq-ref fields 'check) ""))))
               (emit 'note (format #f "Job started: ~a" (job-title dir)))))
           (lambda (key . args)
             (let ((reason (format #f "Job setup failed: ~a ~s" key args)))
               (if generation (emit 'job-update generation #f 'failed reason)
                   (emit 'note reason)))))
         (set! starting-job? #f)))))))

(define (pi-request! name datum)
  (match datum
    (('ask . fields) (pi-ask! name fields))
    (('history . fields) (pi-subscribe! name fields))
    (('job . fields) (pi-start-job! name fields))
    (('status . fields)
     (let ((nb (notebook-folder (editor-folder (or (assq-ref fields 'editor) '())))))
       (apply emit (status-of nb (load-messages (pi-session-file nb name)) name))))
    (((or 'stop 'result 'answer 'notebook) . _) (handle-request! datum))
    (_ (emit 'error "Unavailable in the experimental Pi session"))))

(define (serve-requests pi)
  (let loop ()
    (let ((line (read-line)))
      (unless (eof-object? line)
        (let ((datum (false-if-exception (call-with-input-string line read))))
          (if (pair? datum)
              (catch #t
                (lambda () (if pi (pi-request! pi datum) (handle-request! datum)))
                (lambda (key . args)
                  (emit 'error (if (and (pair? args) (model-error? (car args)))
                                   (model-error-message (car args))
                                   (format #f "~a ~s" key args)))))
              (emit 'error (format #f "unknown request: ~a" line))))
        (loop)))))

(define* (serve #:key pi)
  "Read requests from stdin until it closes."
  (if (not pi)
      (begin
        (for-each (lambda (dir)
                    (when (equal? "/" (job-ref* dir "PI_SESSION")) (watch-job! dir)))
                  (or (false-if-exception (open-jobs)) '()))
        (serve-requests #f))
      (let ((lock (make-mutex)) (wake (make-condition-variable)) (closed? #f))
        (define (watch)
          (let loop ()
            (when (with-mutex lock
                    (unless closed?
                      (wait-condition-variable wake lock (+ 1 (current-time))))
                    (not closed?))
              (when subscription (false-if-exception (pi-poll! pi subscription)))
              (loop))))
        (pi-session-file (chats-folder) pi)
        (ensure-pi-service!)
        (set! subscription #f)
        (let ((worker (call-with-new-thread watch)))
          (dynamic-wind
            (const #t)
            (lambda () (serve-requests pi))
            (lambda ()
              (when running? (request-stop!))
              (with-mutex lock
                (set! closed? #t)
                (signal-condition-variable wake))
              (join-thread worker)
              (set! subscription #f)))))))
