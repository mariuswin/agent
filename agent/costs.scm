;;; (agent costs): what the requests cost, and a monthly limit.
;;;
;;; Every request is a line in ~/chats/costs/YYYY-MM.scm:
;;;
;;;   (1767024000 "~/chats/Sync/Code/hubert" "zai/glm-5.1" 12034 11000 410 0.0042)
;;;
;;; time, notebook, model, input, cached and output tokens, dollars (#f when
;;; the model's price is unknown). The month's total is the sum of its file;
;;; AGENT_MONTHLY_LIMIT (dollars) stops new requests once it is reached.

(define-module (agent costs)
  #:use-module (agent store)
  #:use-module (agent providers)
  #:use-module (agent model)
  #:use-module (ice-9 match)
  #:use-module (srfi srfi-1)
  #:export (record-usage!
            month-file month-total
            monthly-limit check-monthly-limit!
            messages-cost messages-cost-known?))

(define (month-file)
  (string-append (chats-folder) "/costs/"
                 (strftime "%Y-%m" (localtime (current-time))) ".scm"))

(define (record-usage! notebook model-name usage)
  "Write the request's line in the month's file; return its cost or #f."
  (let ((cost (chat-cost model-name usage))
        (file (month-file)))
    (mkdir-p (dirname file))
    (let ((port (open-file file "a" #:encoding "UTF-8")))
      (write (list (current-time) notebook model-name
                   (or (assq-ref usage 'input) 0) (or (assq-ref usage 'cached) 0)
                   (or (assq-ref usage 'output) 0) cost)
             port)
      (newline port)
      (close-port port))
    cost))

;; The total, read again only when the file grew (jobs write to it too).
(define cached-total #f)                ; (file size . (dollars . unknown-count))

(define (month-total)
  "(dollars . requests-without-price) this month."
  (let* ((file (month-file))
         (size (let ((st (false-if-exception (stat file)))) (if st (stat:size st) 0))))
    (if (and cached-total (equal? (car cached-total) file) (= (cadr cached-total) size))
        (cddr cached-total)
        (let ((total
               (if (file-exists? file)
                   (call-with-input-file file
                     (lambda (port)
                       (let loop ((dollars 0) (unknown 0))
                         (let ((d (false-if-exception (read port))))
                           (match d
                             ((? eof-object?) (cons dollars unknown))
                             ((_ _ _ _ _ _ (? number? c)) (loop (+ dollars c) unknown))
                             ((_ _ _ _ _ _ #f) (loop dollars (1+ unknown)))
                             (#f (cons dollars unknown))
                             (_ (loop dollars unknown))))))
                     #:encoding "UTF-8")
                   (cons 0 0))))
          (set! cached-total (cons* file size total))
          total))))

(define monthly-limit
  (make-parameter
   (let ((v (getenv "AGENT_MONTHLY_LIMIT")))
     (and v (string->number v)))))

(define (check-monthly-limit!)
  "Raise &model-error when this month's requests reached the limit."
  (let ((limit (monthly-limit)))
    (when limit
      (let ((spent (car (month-total))))
        (when (>= spent limit)
          (raise-exception
           (make-model-error
            (format #f "the monthly limit is reached: $~,2f of $~,2f; raise agent-monthly-limit to go on"
                    spent limit))))))))

(define (messages-cost messages)
  "The dollars the assistant MESSAGES cost, as far as the price is known."
  (fold (lambda (m sum)
          (let ((c (and (memq (car m) '(assistant compaction)) (assq-ref (cdr m) 'cost))))
            (if (number? c) (+ sum c) sum)))
        0 messages))

(define (messages-cost-known? messages)
  "Whether every reply in MESSAGES has a known cost."
  (every (lambda (m) (or (not (memq (car m) '(assistant compaction)))
                         (not (assq-ref (cdr m) 'usage))
                         (number? (assq-ref (cdr m) 'cost))))
         messages))
