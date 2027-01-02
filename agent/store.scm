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
            home-folder chats-folder expand-home under? resolve-path
            private-folders private-folder?
            project-kind project-folder notebook-folder notebook-project mirror
            load-messages append-message!
            mkdir-p save-result try-file-lock))

(define (make-message role fields) (cons role fields))
(define (message-role message) (car message))
(define (message-ref message key) (assq-ref (cdr message) key))

(define (home-folder) (or (getenv "HOME") "/"))

(define (chats-folder)
  (or (getenv "AGENT_CHATS") (string-append (home-folder) "/chats")))

(define (expand-home path)
  (cond ((string=? path "~") (home-folder))
        ((string-prefix? "~/" path) (string-append (home-folder) (substring path 1)))
        (else path)))

;; Folders whose chats are private: they use only the trusted model, and
;; what comes from them stays out of other chats. AGENT_PRIVATE holds them,
;; separated by colons; each is a notebook of its own.
(define private-folders
  (make-parameter
   (let ((v (getenv "AGENT_PRIVATE")))
     (if (and v (not (string-null? v)))
         (map expand-home (filter (lambda (s) (not (string-null? s)))
                                  (string-split v #\:)))
         '()))))

(define (under? path dir)
  (or (string=? path dir)
      (string-prefix? (if (string-suffix? "/" dir) dir (string-append dir "/")) path)))

(define (resolve-path path)
  "The absolute PATH with its links followed, also when its last parts do
not exist yet; #f when they cannot be made safely: one is .. (which would
climb out of a folder that is not there), or a link that leads nowhere."
  (let loop ((there path) (new '()))
    (let ((real (false-if-exception (canonicalize-path there))))
      (cond ((and real (null? new)) real)
            (real
             (and (not (member ".." new))
                  (string-join (cons (if (string=? real "/") "" real)
                                     (remove (lambda (n) (member n '("." ""))) new))
                               "/")))
            ((false-if-exception (readlink there)) #f)
            ((member (dirname there) (list there ".")) #f)
            (else (loop (dirname there) (cons (basename there) new)))))))

(define (private-folder? folder)
  "Whether FOLDER is in a private folder."
  (let ((real (or (false-if-exception (canonicalize-path folder)) folder)))
    (any (lambda (p)
           (let ((p* (or (false-if-exception (canonicalize-path p)) p)))
             (or (under? folder p) (under? real p*))))
         (private-folders))))

(define (private-root? dir)
  (any (lambda (p) (or (string=? dir p)
                       (equal? dir (false-if-exception (canonicalize-path p)))))
       (private-folders)))

(define (mirror folder)
  "FOLDER's place under ~/chats."
  (let ((home (home-folder)))
    (cond ((string=? folder home) (chats-folder))
          ((string-prefix? (string-append home "/") folder)
           (string-append (chats-folder) (substring folder (string-length home))))
          (else (string-append (chats-folder) "/root" folder)))))

(define (notebook-file? dir name) (file-exists? (string-append dir "/" name)))

(define (project-kind dir)
  "Project markers at DIR, not a choice of job backend. Never run jj
for discovery: even a query can snapshot the working copy."
  (let ((git? (file-exists? (string-append dir "/.git"))) ; includes worktree files
        (jj? (false-if-exception (file-is-directory? (string-append dir "/.jj")))))
    (cond ((and jj? git?) 'colocated)
          (jj? 'jj)
          (git? 'git)
          (else #f))))

(define (project-folder folder)
  "The folder whose notebook FOLDER uses: the nearest folder above it (or
itself) that has a notebook with a brief, is a private folder, or is a
project root (Git or jj); otherwise the home folder."
  (let ((home (home-folder))
        (start (or (false-if-exception (canonicalize-path folder)) folder)))
    (let loop ((dir start))
      (cond ((string=? dir home) home)
            ((string=? dir "/") home)
            ((notebook-file? (mirror dir) "brief.org") dir)
            ((private-root? dir) dir)
            ((project-kind dir) dir)
            (else (loop (dirname dir)))))))

(define (notebook-folder folder)
  "The notebook for FOLDER: its project folder mirrored under ~/chats. A
folder inside ~/chats belongs to the notebook it is in."
  (let ((chats (chats-folder))
        (dir (or (false-if-exception (canonicalize-path folder)) folder)))
    (if (under? dir chats)
        (let loop ((d dir))
          (cond ((string=? d chats) chats)
                ((or (notebook-file? d "brief.org") (notebook-file? d "current.scm")) d)
                ((string=? d "/") chats)
                (else (loop (dirname d)))))
        (mirror (project-folder folder)))))

(define (notebook-project notebook)
  "The folder NOTEBOOK (a folder under ~/chats) is the notebook of."
  (let ((chats (chats-folder)))
    (cond ((string=? notebook chats) (home-folder))
          ((string-prefix? (string-append chats "/root/") notebook)
           (substring notebook (+ (string-length chats) 5)))
          ((string-prefix? (string-append chats "/") notebook)
           (string-append (home-folder) (substring notebook (string-length chats))))
          (else notebook))))

(define (mkdir-p dir)
  (unless (or (string-null? dir) (file-exists? dir))
    (mkdir-p (dirname dir))
    (catch 'system-error
      (lambda () (mkdir dir))
      (lambda (key . args)
        ;; Two clients can initialize the same notebook together.
        (unless (and (= EEXIST (system-error-errno (cons key args)))
                     (file-is-directory? dir))
          (apply throw key args))))))

(define* (try-file-lock port mode #:optional (retries 0))
  "Try MODE on PORT, waiting at most RETRIES intervals of 10 ms."
  (let loop ((left retries))
    (or (catch 'system-error
          (lambda () (flock port (logior mode LOCK_NB)) #t)
          (lambda (key . args)
            (if (= EAGAIN (system-error-errno (cons key args))) #f (apply throw key args))))
        (and (positive? left) (begin (usleep 10000) (loop (1- left)))))))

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
  (let ((port (open file (logior O_WRONLY O_CREAT O_APPEND O_CLOEXEC) #o600)))
    (dynamic-wind
      (const #t)
      (lambda ()
        (set-port-encoding! port "UTF-8")
        (write message port)
        (newline port)
        (force-output port)
        (fsync port))
      (lambda () (close-port port)))))

(define (save-result folder name text)
  "Save TEXT as FOLDER/results/NAME.txt and return its path."
  (unless (and (string? name) (positive? (string-length name))
               (equal? name (basename name)) (not (member name '("." ".." "/"))))
    (error "Invalid result name"))
  (let ((file (string-append folder "/results/" name ".txt")))
    (mkdir-p (dirname file))
    (call-with-output-file file (lambda (port) (display text port))
      #:encoding "UTF-8")
    file))
