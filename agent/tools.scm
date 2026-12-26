;;; (agent tools): the tools the model may call.
;;;
;;; In Hubert every tool is a Hubert command with #:ai, and Hubert checks
;;; each call. Until the harness talks to Hubert (step 2), it has the
;;; tools defined here; step 1 has one, read_file.

(define-module (agent tools)
  #:use-module (agent store)
  #:use-module (json)
  #:use-module (ice-9 match)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 exceptions)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (define-tool tool? tool-name tool-description tool-parameters
            tool-schemas find-tool all-tools
            call-tool
            blocked-path?))

(define-record-type <tool>
  (make-tool name description parameters procedure)
  tool?
  (name tool-name)
  (description tool-description)
  (parameters tool-parameters)          ; JSON schema, as guile-json data
  (procedure tool-procedure))           ; (args-alist) -> string

;; In the order they are defined, which is the order they are sent in.
(define tools '())

(define (all-tools) (reverse tools))

(define (define-tool name description parameters procedure)
  (set! tools (cons (make-tool name description parameters procedure)
                    (remove (lambda (t) (string=? (tool-name t) name)) tools))))

(define (find-tool name)
  (find (lambda (t) (string=? (tool-name t) name)) tools))

(define (tool-schemas)
  "The tools as (name description parameters), in a fixed order."
  (map (lambda (t) (list (tool-name t) (tool-description t) (tool-parameters t)))
       (all-tools)))

(define (call-tool name args-json)
  "Run tool NAME with ARGS-JSON. Returns (ok . text) or (error . text):
errors go back to the model as text, so it can correct itself."
  (let ((tool (find-tool name)))
    (if (not tool)
        (cons 'error (format #f "Error: there is no tool named ~s." name))
        (with-exception-handler
            (lambda (e)
              (cons 'error (string-append "Error: " (exception->string e))))
          (lambda ()
            (let ((args (json-string->scm
                         (if (string-null? args-json) "{}" args-json))))
              (cons 'ok ((tool-procedure tool) args))))
          #:unwind? #t))))

(define (exception->string e)
  (cond ((not (eq? (exception-kind e) (quote %exception)))
         (string-trim-right
          (call-with-output-string
            (lambda (port)
              (print-exception port #f (exception-kind e) (exception-args e))))))
        ((exception-with-message? e) (exception-message e))
        (else (format #f "~s" e))))

(define (tool-error fmt . args)
  (raise-exception
   (make-exception (make-error) (make-exception-with-message
                                 (apply format #f fmt args)))))

;;; Paths

(define (expand path)
  (cond ((string=? path "~") (home-folder))
        ((string-prefix? "~/" path)
         (string-append (home-folder) (substring path 1)))
        ((absolute-file-name? path) path)
        (else (string-append (getcwd) "/" path))))

(define (blocked-path? path)
  "Passwords do not exist for the agent: ~/pass is blocked in every tool."
  (let* ((pass (string-append (home-folder) "/pass"))
         (real (or (false-if-exception (canonicalize-path path)) path)))
    (any (lambda (p) (or (string=? p pass)
                         (string-prefix? (string-append pass "/") p)))
         (list path real))))

;;; read_file

(define (read-lines file)
  (call-with-input-file file
    (lambda (port)
      (let loop ((acc '()))
        (let ((line (read-line port)))
          (if (eof-object? line) (reverse acc) (loop (cons line acc))))))
    #:encoding "UTF-8"))

(define (arg args name default)
  (let ((v (assoc-ref args name)))
    (if (or (not v) (eq? v 'null)) default v)))

(define-tool "read_file"
  "Read a text file. PATH is absolute, relative to the current folder, or starts with ~/. OFFSET (first line, from 1) and LIMIT (number of lines) read part of a long file."
  '((type . "object")
    (properties . ((path . ((type . "string")))
                   (offset . ((type . "integer")))
                   (limit . ((type . "integer")))))
    (required . #("path")))
  (lambda (args)
    (let* ((path (arg args "path" #f))
           (_ (unless (string? path) (tool-error "path is missing")))
           (file (expand path))
           (offset (max 1 (arg args "offset" 1)))
           (limit (arg args "limit" #f)))
      (when (blocked-path? file)
        (tool-error "~a is not available." path))
      (unless (file-exists? file)
        (tool-error "~a does not exist." path))
      (when (file-is-directory? file)
        (tool-error "~a is a folder." path))
      (let* ((lines (read-lines file))
             (total (length lines))
             (from (min (1- offset) total))
             (part (list-head (list-tail lines from)
                              (if limit (min limit (- total from)) (- total from)))))
        (string-append
         (string-join part "\n")
         (if (or (> from 0) (< (+ from (length part)) total))
             (format #f "\n[lines ~a-~a of ~a]" (1+ from) (+ from (length part)) total)
             ""))))))
