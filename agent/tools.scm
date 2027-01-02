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
  #:use-module (ice-9 binary-ports)
  #:use-module (ice-9 textual-ports)
  #:use-module (ice-9 iconv)
  #:use-module (ice-9 exceptions)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (define-tool tool? tool-name tool-description tool-parameters
            tool-schemas find-tool all-tools
            call-tool use-remote-tools! current-tools
            tool-error expand
            large-result-tokens page-text page-file page-cancelled? page-offset integer-argument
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

;;; Long texts, a page at a time

;; A tool result over this many tokens (about four characters each) does
;; not go to the model whole: a file is read a page at a time, any other
;; result is saved as a file (shorten-result in (agent context)).
(define large-result-tokens (make-parameter 2000))

(define (integer-argument args name)
  "Argument NAME of ARGS as an integer, #f when it is not given. A model
may write it as a string."
  (let* ((v (assoc-ref args name))
         (n (if (string? v) (string->number (string-trim-both v)) v)))
    (cond ((or (not v) (eq? v 'null) (equal? v "")) #f)
          ((and (real? n) (integer? n)) (inexact->exact n))
          (else (tool-error "~a must be a whole number." name)))))

(define* (page-text text offset limit #:optional (base 1) (more? #f))
  "TEXT from line OFFSET (from 1) on, at most LIMIT lines and never more
than a large result; #f for either: from the start, as far as it goes. When
that is not the whole text a last line says which lines these are and how
to read on."
  (let ((most (* 4 (large-result-tokens))))
    (if (and (not more?) (= base 1) (not offset) (not limit) (<= (string-length text) most))
        text
        (let* ((lines (string-split (if (string-suffix? "\n" text) (string-drop-right text 1) text)
                                    #\newline))
               (total (length lines))
               (first (if (and offset (negative? offset))
                          (max 1 (+ total offset 1)) (max 1 (or offset 1))))
               (rest (if (> first total)
                         (tool-error "offset ~a is after the end: the text has ~a lines." first total)
                         (list-tail lines (1- first))))
               (rest (if limit (list-head rest (min (max 1 limit) (length rest))) rest))
               ;; Room for the last line.
               (room (max 1 (- most 200))))
          ;; Whole lines, as many as fit.
          (let loop ((n 0) (size 0) (ls rest))
            (if (and (pair? ls) (<= (+ size (string-length (car ls)) 1) room))
                (loop (1+ n) (+ size (string-length (car ls)) 1) (cdr ls))
                (let* ((cut? (and (zero? n) (pair? ls))) ; one line longer than a page
                       (n (if cut? 1 n))
                       (start (+ base first -1))
                       (end (+ start n -1))
                       (total (+ base total -1)))
                  (string-append
                   (if cut?
                       (string-append (substring (car rest) 0 room)
                                      (if (and more? (null? (cdr rest)))
                                          (format #f "\n[line ~a is cut off]" start)
                                          (format #f "\n[line ~a is cut off; it has ~a characters]"
                                                  start (string-length (car rest)))))
                       (string-join (list-head rest n) "\n"))
                   (cond ((and (negative? base) (= end -1)) "")
                         ((or more? (negative? base))
                          (format #f "\n[lines ~a-~a; read on with offset ~a]" start end (1+ end)))
                         ((< end total)
                          (format #f "\n[lines ~a-~a of ~a; read on with offset ~a]" start end total (1+ end)))
                         ((> start 1) (format #f "\n[lines ~a-~a of ~a]" start end total))
                         (else ""))))))))))

;;; Tools from Hubert

(define (string-params params)
  `((type . "object")
    (properties . ,(map (lambda (p) (cons p '((type . "string")))) params))
    (required . ,(list->vector params))))

(define (argument->string v)
  (cond ((string? v) v)
        ((eq? v 'null) "")
        (else (scm->json-string v))))

;; Hubert checks every call and answers with buffer text or an authorized
;; disk path. Only the harness needs the paging arguments.
(define page-offset (make-parameter 1))

(define (paged? name params)
  (and (string=? name "read-file") (equal? params '("path"))))

(define page-params
  '((offset . ((type . "integer") (description . "first line from 1, or -N for the last N lines")))
    (limit . ((type . "integer") (description . "number of lines")))))

(define page-doc
  " A long file comes a page at a time; its last line then says how to read on: call again with OFFSET (first line from 1, or -N for the last N lines), and LIMIT (number of lines) for fewer.")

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
                  (let* ((run (lambda (args)
                                (match (call name (map (lambda (a) (cons (car a) (argument->string (cdr a))))
                                                       args))
                                  (('ok . text) text)
                                  (('disk . path) (cons 'disk path))
                                  (('buffer . data) (cons 'buffer data))
                                  (('error . text) (cons 'error text)))))
                         (schema (string-params params)))
                    (if (paged? name params)
                        (make-tool name (string-append doc page-doc)
                                   `((type . "object")
                                     (properties . ,(append (assq-ref schema 'properties) page-params))
                                     (required . ,(assq-ref schema 'required)))
                                   (lambda (args)
                                     (let* ((offset (integer-argument args "offset"))
                                            (limit (integer-argument args "limit"))
                                            (r (parameterize ((page-offset (or offset 1)))
                                                 (run (filter (lambda (a) (equal? (car a) "path")) args)))))
                                       (match r
                                         (('buffer base text)
                                          (page-text text (and offset 1) limit base (> (string-length text) 8000)))
                                         (('disk . file)
                                          (when (blocked-path? file) (tool-error "Path not available."))
                                          (page-file file offset limit))
                                         ((? string?) (page-text r offset limit))
                                         (_ r))))
                                   #f)
                        (make-tool name doc schema run #f)))))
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
  "Passwords do not exist for the agent: ~/pass and ~/.schemer are blocked in every tool,
and private folders in a chat that is not private."
  (let* ((pass (string-append (home-folder) "/pass"))
         (credentials (string-append (home-folder) "/.schemer"))
         (real (or (false-if-exception (canonicalize-path path)) path)))
    (any (lambda (p) (or (string=? p pass)
                         (string=? p credentials)
                         (string-prefix? (string-append credentials "/") p)
                         (string-prefix? (string-append pass "/") p)
                         (extra-blocked? p)))
         (list path real))))

;;; read_file

(define page-cancelled? (make-parameter (const #f)))

(define (page-file file offset limit)
  ;; Scan fixed-size byte blocks. Latin-1 keeps byte positions identical to
  ;; string indices, including when a UTF-8 character crosses a boundary.
  (define block 65536)
  (define tail? (and offset (negative? offset)))
  (define (position port size)
    (let scan ((pos (if tail? size 0))
               (left (if tail? (- offset) (max 0 (1- (or offset 1))))))
      (when ((page-cancelled?)) (tool-error "Read cancelled."))
      (cond
       ((zero? left) pos)
       ((and tail? (zero? pos)) 0)
       ((and (not tail?) (>= pos size)) (tool-error "offset ~a is after the end." offset))
       (else
        (let ((start (if tail? (max 0 (- pos block)) pos)))
          (seek port start SEEK_SET)
          (let* ((bytes (get-bytevector-n port (if tail? (- pos start) (min block (- size pos)))))
                 (s (if (eof-object? bytes) (tool-error "file changed while reading")
                        (bytevector->string bytes "ISO-8859-1")))
                 (len (string-length s)))
            (let* ((end (if tail? (min len (- size start 1)) len))
                   (count (string-count s #\newline 0 end)))
              (if (< count left)
                  (scan (if tail? start (+ start len)) (- left count))
                  (let find ((i (if tail? end 0)) (left left))
                    (let ((j (if tail? (string-rindex s #\newline 0 i) (string-index s #\newline i))))
                      (if (= left 1) (+ start j 1)
                          (find (if tail? j (1+ j)) (1- left)))))))))))))
  (unless (eq? 'regular (stat:type (stat file))) (tool-error "Not a regular file."))
  (let ((port (open file (logior O_RDONLY O_NONBLOCK))))
    (dynamic-wind
      (const #t)
      (lambda ()
        (let* ((info (stat port))
               (_ (unless (eq? 'regular (stat:type info)) (tool-error "Not a regular file.")))
               (size (stat:size info))
               (start (position port size))
               ;; Preserve the exact line count when the remainder fits in
               ;; one block. Never scan a large file just to count its lines.
               (cap (if (and (not limit) (<= (- size start) block))
                        block (* 4 (large-result-tokens)))))
          (when (and (> start 0) (>= start size)) (tool-error "offset ~a is after the end." offset))
          (seek port start SEEK_SET)
          (set-port-encoding! port "UTF-8")
          (let* ((chunk (get-string-n port (1+ cap)))
                 (text (if (eof-object? chunk) "" chunk))
                 (more? (> (string-length text) cap)))
            (page-text text (and offset 1) limit (if (and tail? (> start 0)) offset (max 1 (or offset 1))) more?))))
      (lambda () (close-port port)))))

(define (arg args name default)
  (let ((v (assoc-ref args name)))
    (if (or (not v) (eq? v 'null)) default v)))

(define-tool "read_file"
  "Read a text file. PATH is absolute, relative to the current folder, or starts with ~/. OFFSET (first line from 1, or -N for the last N lines) and LIMIT (number of lines) read part of a long file; a page that is not the whole file ends with a line that says how to read on."
  '((type . "object")
    (properties . ((path . ((type . "string")))
                   (offset . ((type . "integer")))
                   (limit . ((type . "integer")))))
    (required . #("path")))
  (lambda (args)
    (let* ((path (arg args "path" #f))
           (_ (unless (string? path) (tool-error "path is missing")))
           (file (expand path))
           (offset (integer-argument args "offset"))
           (limit (integer-argument args "limit")))
      (when (blocked-path? file)
        (tool-error "~a is not available." path))
      (unless (file-exists? file)
        (tool-error "~a does not exist." path))
      (when (file-is-directory? file)
        (tool-error "~a is a folder." path))
      (let ((page (page-file file offset limit)))
        (if (and (not offset) (not limit) (string-suffix? "\n" page))
            (string-drop-right page 1) page)))))
