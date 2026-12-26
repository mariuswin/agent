;;; (agent store): notebooks, chats and saved results, as plain files.
;;;
;;; A chat is a file with one message per line, each a Scheme datum:
;;;
;;;   (user (text . "What does x do?") (context . "Time: ..."))
;;;   (assistant (text . "...") (calls ((id . "c1") (name . "read_file")
;;;              (args . "{\"path\":\"x\"}"))) (usage ...) (openai . "[...]"))
;;;   (tool (id . "c1") (name . "read_file") (output . "..."))
;;;
;;; Each message is written and synced to disk before the next step, so a
;;; chat continues where it stopped after a crash.

(define-module (agent store)
  #:use-module (ice-9 rdelim)
  #:use-module (srfi srfi-1)
  #:export (make-message message-role message-ref
            home-folder chats-folder
            project-folder notebook-folder
            load-messages append-message!
            mkdir-p save-result))

(define (make-message role fields) (cons role fields))
(define (message-role message) (car message))
(define (message-ref message key) (assq-ref (cdr message) key))

(define (home-folder) (or (getenv "HOME") "/"))

(define (chats-folder)
  (or (getenv "AGENT_CHATS") (string-append (home-folder) "/chats")))

(define (git-top folder)
  "The top folder of the git repository FOLDER is in, or #f."
  (let loop ((dir (canonicalize-path folder)))
    (cond ((file-exists? (string-append dir "/.git")) dir)
          ((string=? dir "/") #f)
          (else (loop (dirname dir))))))

(define (project-folder folder)
  "The folder whose notebook FOLDER uses: the project's top folder inside a
project (a git repository), otherwise the home folder."
  (let ((top (false-if-exception (git-top folder))))
    (or top (home-folder))))

(define (notebook-folder folder)
  "The notebook for FOLDER: its project folder mirrored under ~/chats."
  (let ((project (project-folder folder))
        (home (home-folder)))
    (cond ((string=? project home) (chats-folder))
          ((string-prefix? (string-append home "/") project)
           (string-append (chats-folder)
                          (substring project (string-length home))))
          (else (string-append (chats-folder) "/root" project)))))

(define (mkdir-p dir)
  (unless (or (string-null? dir) (file-exists? dir))
    (mkdir-p (dirname dir))
    (mkdir dir)))

(define (load-messages file)
  "The messages in chat FILE, oldest first. A last line cut off by a crash
is ignored."
  (if (file-exists? file)
      (call-with-input-file file
        (lambda (port)
          (let loop ((acc '()))
            (let ((line (read-line port)))
              (if (eof-object? line)
                  (reverse acc)
                  (let ((datum (false-if-exception
                                (call-with-input-string line read))))
                    (loop (if (pair? datum) (cons datum acc) acc)))))))
        #:encoding "UTF-8")
      '()))

(define (append-message! file message)
  "Append MESSAGE to chat FILE and sync it to disk."
  (mkdir-p (dirname file))
  (let ((port (open-file file "a" #:encoding "UTF-8")))
    (write message port)
    (newline port)
    (force-output port)
    (fsync port)
    (close-port port)))

(define (save-result folder name text)
  "Save TEXT as FOLDER/results/NAME.txt and return its path."
  (let ((file (string-append folder "/results/" name ".txt")))
    (mkdir-p (dirname file))
    (call-with-output-file file (lambda (port) (display text port))
      #:encoding "UTF-8")
    file))
