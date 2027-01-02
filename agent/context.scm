;;; (agent context): what is sent to the model, in a fixed order so the
;;; provider's prompt cache can reuse the beginning of every request:
;;;
;;;   1. instructions, the general ones and those of AGENT_INSTRUCTIONS
;;;   2. tools, always in the same order
;;;   3. the brief as it was when the chat started   (step 5)
;;;   4. the chat, only ever added to
;;;   5. cursor, selection and time, with the newest message
;;;
;;; Item 5 is stored in the user message itself (its context field), so
;;; an earlier request stays a prefix of the next one.

(define-module (agent context)
  #:use-module (agent store)
  #:use-module (agent tools)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:export (instructions
            build-context
            message-context
            editor-context->text
            shorten-result))

(define instructions
  (make-parameter
   "You are an assistant working with the user in their editor. Answer briefly and plainly. Inspect only what you need. Reuse earlier results, including the notebook and line ranges already in context. Read additional ranges for missing evidence or to check a change. Once the cause is clear, carry out the requested change and verify it. Report any specific blocker. When a tool returns an error, correct the call or say what went wrong. Report an edit as saved only if the tool confirms it. Manual proposals wait for the user. When Hubert advertises Auto tools, work through the task including verification. Follow the tool descriptions for the current turn.

Group independent reads or edits in one reply when possible. Plan verification before editing. Once the requested work is verified, report the result and any remaining gaps promptly. Avoid another inspection or test cycle unless a specific risk remains.

Each folder has a notebook. Use brief.org for durable project decisions and tasks.org for explicit tasks. Do not write routine turn summaries. Respect the user's scope, including any instruction to leave the notebook alone, even when project guidance normally calls for updates. leave-note tells another project's chat something it should know. For a detail the brief does not have, search the old chats in the notebook's old/ folder."))

;; The file named by AGENT_INSTRUCTIONS (Hubert's agent-instructions):
;; what every chat should know about this machine or its user.
(define (more-instructions)
  (let ((file (getenv "AGENT_INSTRUCTIONS")))
    (if (and file (not (string-null? file)) (file-exists? file))
        (string-append "\n\n" (string-trim-right (call-with-input-file file get-string-all #:encoding "UTF-8")))
        "")))

(define (build-context messages)
  "The request for MESSAGES: (instructions tools messages). The brief a
chat started with (its first message) follows the instructions."
  (let ((briefs (filter (lambda (m) (eq? (message-role m) 'brief)) messages))
        (instructions (string-append (instructions) (more-instructions))))
    (list (if (null? briefs)
              instructions
              (string-append instructions "\n\n"
                             (string-join (map (lambda (m) (message-ref m 'text)) briefs)
                                          "\n\n")))
          (tool-schemas)
          (remove (lambda (m) (eq? (message-role m) 'brief)) messages))))

(define (entry editor key)
  (let ((e (assq key editor)))
    (and e (pair? (cdr e)) (cdr e))))

;; The selection is cut off after this many characters.
(define max-selection 20000)

(define* (editor-context->text editor #:key (folder (getcwd)))
  "The context that goes with a new user message: the time, the folder,
and from EDITOR (Hubert's editor-context, or '()) the file, the cursor,
the selection, the open buffers, and notes on what happened meanwhile
(answers to proposed edits)."
  (let* ((notes (entry editor 'notes))
         (file (let ((f (entry editor 'file))) (and f (string? (car f)) (car f))))
         (name (let ((n (entry editor 'name))) (and n (car n))))
         (cursor (entry editor 'cursor))
         (selection (let ((s (entry editor 'selection))) (and s (car s))))
         (lines (entry editor 'lines))
         (modified (let ((m (entry editor 'modified))) (and m (car m))))
         (buffers (entry editor 'buffers)))
    (string-join
     (filter
      identity
      (list
       (string-append "Time: " (strftime "%Y-%m-%d %H:%M %Z" (localtime (current-time))))
       (string-append "Folder: " folder)
       (cond (file (string-append "File: " file (if modified " (unsaved changes)" "")))
             (name (string-append "Buffer: " name))
             (else #f))
       (and cursor
            (format #f "Cursor: line ~a, column ~a" (1+ (car cursor)) (1+ (cadr cursor))))
       (and selection
            (string-append
             (if lines
                 (format #f "Selection (lines ~a-~a):\n" (1+ (car lines)) (1+ (cadr lines)))
                 "Selection:\n")
             (if (> (string-length selection) max-selection)
                 (string-append (substring selection 0 max-selection)
                                (format #f "\n[cut off; ~a characters in all]"
                                        (string-length selection)))
                 selection)))
       (and buffers (pair? buffers)
            (string-append "Open buffers: " (string-join buffers ", ")))
       (and notes (pair? notes)
            (string-append "Since your last answer:\n"
                           (string-join (map (lambda (n) (string-append "- " n)) notes)
                                        "\n")))))
     "\n")))

(define* (message-context #:key (folder (getcwd)))
  "The context that goes with a new user message outside the editor."
  (editor-context->text '() #:folder folder))

;; A tool result over (large-result-tokens) is saved as a file; the model
;; gets its first lines, the path, and the line to read on from. (A file
;; that is read comes a page at a time and is never over it: page-text.)
(define (shorten-result text notebook id)
  (if (<= (string-length text) (* 4 (large-result-tokens)))
      text
      (let* ((file (save-result notebook id text))
             (lines (string-split text #\newline))
             (head (list-head lines (min 40 (length lines))))
             (head-text (string-join head "\n"))
             (head-text (if (> (string-length head-text) 4000)
                            (substring head-text 0 4000)
                            head-text)))
        (string-append head-text
                       (format #f "\n[~a characters in all; the whole result is in ~a: read on there with offset ~a]"
                               (string-length text) file
                               ;; A last line cut in the middle is read again.
                               (+ (string-count head-text #\newline)
                                  (if (= (string-length head-text) (string-length (string-join head "\n"))) 2 1)))))))
