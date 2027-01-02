;;; Offline regression tests for the two halves of a read-file request.
(use-modules (agent jobs) (agent loop) (agent serve) (agent tools) (srfi srfi-64) (srfi srfi-1))

(test-begin "read requests")

(define next-id! (@@ (agent serve) next-id!))
(define deliver! (@@ (agent serve) deliver-answer!))
(define wait! (@@ (agent serve) wait-answer))
(define answers (@@ (agent serve) answers))

(let ((id (next-id!)))
  (deliver! id #f)
  (test-equal "immediate negative answer" #f (wait! id)))
(let ((id (next-id!)))
  (test-equal "deadline" 'error (car (wait! id (current-time))))
  (deliver! id '(ok . "too late"))
  (test-assert "timeout frees request" (not (hash-ref answers id))))
((@@ (agent serve) request-stop!))
(do ((n 0 (1+ n))) ((= n 100))
  (let ((id (next-id!)))
    (unless (eq? 'stopped (wait! id)) (error "stop was lost"))
    (deliver! id '(ok . "cancelled"))))
(test-equal "late replies do not accumulate" 0 (hash-count (const #t) answers))

(define dir (mkdtemp "/tmp/schemer-read-XXXXXX"))
(define file (string-append dir "/log"))
(dynamic-wind
  (lambda ()
    (call-with-output-file file (lambda (p) (display "one\ntwo\nthree\n" p))))
  (lambda ()
    (define (read-with reply)
      (use-remote-tools! '(("read-file" "Read." ("path")))
                         (lambda (name args)
                           (unless (= (page-offset) 2) (error "missing offset"))
                           reply))
      (call-tool "read-file" "{\"path\":\"log\",\"offset\":2,\"limit\":1}"))
    (call-with-output-file (string-append dir "/old.scm") (lambda (p) (display "original" p)))
    (test-equal "a second archive in the same second preserves the first"
      (string-append dir "/old-1.scm") ((@@ (agent loop) archive-path) (string-append dir "/old")))
    (delete-file (string-append dir "/old.scm"))
    (test-equal "authorized disk result" '(ok . "two\n[lines 2-2 of 3; read on with offset 3]")
      (read-with (cons 'disk file)))
    (test-equal "bounded buffer already starts at line two"
      '(ok . "draft\n[lines 2-2 of 3; read on with offset 3]")
      (read-with '(buffer 2 "draft\nthree\n")))
    (test-equal "legacy buffer" '(ok . "two\n[lines 2-2 of 2]")
      (read-with '(ok . "one\ntwo")))
    (test-equal "path guard" 'error
      (car (read-with (cons 'disk (string-append (getenv "HOME") "/pass")))))
    (call-with-output-file file
      (lambda (p) (display (make-string 50000 #\λ) p) (display "\nlast" p)))
    (test-equal "dead job reads the suffix even across a UTF-8 boundary"
      "[...]\nlast" ((@@ (agent jobs) job-log-tail) file))
    (parameterize ((page-cancelled? (const #t)))
      (test-error "cancel before scanning" #t (page-file file 2 1))))
  (lambda () (delete-file file) (rmdir dir)))

(define failures (test-runner-fail-count (test-runner-current)))
(test-end "read requests")
(exit (zero? failures))
