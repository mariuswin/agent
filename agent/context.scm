;;; (agent context): what is sent to the model, in a fixed order so the
;;; provider's prompt cache can reuse the beginning of every request:
;;;
;;;   1. instructions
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
  #:export (instructions
            build-context
            message-context
            large-result-tokens
            shorten-result))

(define instructions
  (make-parameter
   "You are an assistant working with the user in their editor. Answer briefly and plainly. Use the tools to look at files instead of guessing. When a tool returns an error, correct the call or say what went wrong."))

(define (build-context messages)
  "The request for MESSAGES: (instructions tools messages)."
  (list (instructions) (tool-schemas) messages))

(define* (message-context #:key (folder (getcwd)))
  "The context that goes with a new user message."
  (string-append "Time: " (strftime "%Y-%m-%d %H:%M %Z" (localtime (current-time)))
                 "\nFolder: " folder))

;; A tool result over this many tokens (about four characters each) is
;; saved as a file; the model gets its first lines and the path.
(define large-result-tokens (make-parameter 2000))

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
                       (format #f "\n[~a characters in all; the whole result is in ~a]"
                               (string-length text) file)))))
