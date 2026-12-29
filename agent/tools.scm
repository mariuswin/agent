;;; (agent tools): the tools the model may call.
;;;
;;; In Hubert every tool is a Hubert command with #:ai, and Hubert checks
;;; each call: use-remote-tools! replaces the tools with Hubert's, whose
;;; calls go back to Hubert. On its own, in a terminal, the harness has the
;;; tools defined here: read_file.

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
            call-tool use-remote-tools! current-tools
            tool-error expand
            blocked-path? set-extra-blocked!))

(define-record-type <tool>
  (make-tool name description parameters procedure keep?)
  tool?
  (name tool-name)
  (description tool-description)
  (parameters tool-parameters)          ; JSON schema, as guile-json data
  (procedure tool-procedure)            ; (args-alist) -> string
  (keep? tool-keep?))                   ; stays beside Hubert's tools

;; Newest first; sent in the order they were defined.
(define tools '())

;; The tools of the running turn: #f for all, or a list of names (a job,
;; a turn that only updates the brief).
(define current-tools (make-parameter #f))

(define (all-tools)
  (let ((all (reverse tools)))
    (if (current-tools)
        (filter (lambda (t) (member (tool-name t) (current-tools))) all)
        all)))

(define* (define-tool name description parameters procedure #:key keep?)
  "Define tool NAME. A tool with KEEP? (the notebook's own tools) stays
when Hubert's commands become the tools."
  (set! tools (cons (make-tool name description parameters procedure keep?)
                    (remove (lambda (t) (string=? (tool-name t) name)) tools))))

(define (find-tool name)
  (find (lambda (t) (string=? (tool-name t) name)) (all-tools)))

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
              (let ((r ((tool-procedure tool) args)))
                ;; A tool may answer (error . text) instead of raising.
                (if (and (pair? r) (eq? (car r) 'error))
                    (cons 'error (string-append "Error: " (cdr r)))
                    (cons 'ok r)))))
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

;;; Tools from Hubert

(define (string-params params)
  `((type . "object")
    (properties . ,(map (lambda (p) (cons p '((type . "string")))) params))
    (required . ,(list->vector params))))

(define (argument->string v)
  (cond ((string? v) v)
        ((eq? v 'null) "")
        (else (scm->json-string v))))

(define (use-remote-tools! specs call)
  "Replace the tools with SPECS, a list of (name doc (param ...)) from
Hubert, in their order, followed by the tools defined with #:keep?.
(CALL name args) runs one, ARGS an alist of (param . string), and returns
(ok . text) or (error . text)."
  (set! tools
        (append
         (filter tool-keep? tools)
         (reverse
          (map (match-lambda
                 ((name doc params)
                  (make-tool name doc (string-params params)
                             (lambda (args)
                               (match (call name (map (lambda (a) (cons (car a) (argument->string (cdr a))))
                                                      args))
                                 (('ok . text) text)
                                 (('error . text) (cons 'error text))))
                             #f)))
               specs)))))

;;; Paths

(define (expand path)
  (cond ((string=? path "~") (home-folder))
        ((string-prefix? "~/" path)
         (string-append (home-folder) (substring path 1)))
        ((absolute-file-name? path) path)
        (else (string-append (getcwd) "/" path))))

;; Set by (agent notebook): whether PATH is private material the running
;; chat may not see.
(define extra-blocked? (const #f))
(define (set-extra-blocked! proc) (set! extra-blocked? proc))

(define (blocked-path? path)
  "Passwords do not exist for the agent: ~/pass is blocked in every tool,
and private folders in a chat that is not private."
  (let* ((pass (string-append (home-folder) "/pass"))
         (real (or (false-if-exception (canonicalize-path path)) path)))
    (any (lambda (p) (or (string=? p pass)
                         (string-prefix? (string-append pass "/") p)
                         (extra-blocked? p)))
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
