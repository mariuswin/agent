;;; (agent providers): models by name, their keys and their prices.
;;;
;;; A model is named "PROVIDER/MODEL" ("zai/glm-5.1", "openrouter/qwen/qwen3-coder",
;;; "ollama/qwen3") or by the provider alone ("zai", its default model).
;;; A name whose first part is no provider belongs to the default provider
;;; (AGENT_PROVIDER, else openai): "gpt-5.2" is "openai/gpt-5.2".
;;;
;;; Keys are looked up the first time a provider is used, and kept in memory
;;; only: from passage (~/pass/api/PROVIDER.age), else the provider's
;;; environment variable, else the Secret Service (KeePassXC, the entries
;;; with service=pi provider=PROVIDER). A local server needs no key.

(define-module (agent providers)
  #:use-module (agent model)
  #:use-module (agent chatgpt)
  #:use-module (agent store)
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 textual-ports)
  #:use-module (ice-9 rdelim)
  #:use-module (srfi srfi-1)
  #:export (providers provider-names
            default-provider
            parse-model-name normalize-model-name responses-model?
            default-model-name trusted-model-name
            provider-key
            model-for-name
            model-price set-prices! chat-cost))

;; name: (key-variable default-model base-url adapter extra-request-fields)
;; key-variable #f: no key (a local server).
(define providers
  `((openai "OPENAI_API_KEY" "gpt-5.2" "https://api.openai.com/v1" responses ())
    (chatgpt #f "auto" "https://api.openai.com/v1" responses ())
    (openrouter "OPENROUTER_API_KEY" "openai/gpt-5.2" "https://openrouter.ai/api/v1" chat
                ((usage . ((include . #t)))))
    (redpill "REDPILL_API_KEY" "phala/deepseek-flash-uncensored-latest"
             "https://api.redpill.ai/v1" chat
             ((stream_options . ((include_usage . #t)))))
    (zai "ZAI_API_KEY" "glm-5.1" "https://api.z.ai/api/paas/v4" chat ())
    ;; Local servers. Ollama serves the model you name; llama.cpp's
    ;; llama-server serves the one it was started with, whatever the name.
    (ollama #f "qwen3" "http://localhost:11434/v1" chat
            ((stream_options . ((include_usage . #t)))))
    (llamacpp #f "local" "http://localhost:8080/v1" chat
              ((stream_options . ((include_usage . #t)))))))

(define (provider-names) (map car providers))

(define (default-provider)
  (let ((p (getenv "AGENT_PROVIDER")))
    (if (and p (not (string-null? p))) (string->symbol p) 'openai)))

(define (parse-model-name name)
  "(provider . model) for NAME, or #f when the provider is unknown."
  (let* ((name (string-trim-both (or name "")))
         (slash (string-index name #\/))
         (head (string->symbol (if slash (substring name 0 slash) name))))
    (cond ((string-null? name)
           (let ((p (assq (default-provider) providers)))
             (and p (cons (car p) (caddr p)))))
          ((assq head providers)
           => (lambda (p)
                (cons head (if slash (substring name (1+ slash)) (caddr p)))))
          ;; "qwen/qwen3-coder" is a name only where models have slashes
          ;; in their names; elsewhere it is a provider written wrong.
          ((and slash (not (memq (default-provider) '(openrouter redpill ollama llamacpp))))
           #f)
          ((assq (default-provider) providers)
           (cons (default-provider) name))
          (else #f))))

(define (responses-model? name)
  (match (parse-model-name name)
    ((provider . _)
     (match (assq provider providers)
       ((_ _ _ _ 'responses _) #t)
       (_ #f)))
    (#f #f)))

(define (normalize-model-name name)
  "NAME written in full, \"provider/model\", or #f."
  (match (parse-model-name name)
    ((provider . model) (string-append (symbol->string provider) "/" model))
    (#f #f)))

;; The model of a chat whose brief names none: AGENT_MODEL, else the
;; default provider's default. The trusted model (a TEE provider) is the
;; only one a private folder's chats use.
(define (default-model-name)
  (normalize-model-name (or (getenv "AGENT_MODEL") "")))

(define (trusted-model-name)
  (normalize-model-name (or (getenv "AGENT_TRUSTED_MODEL") "redpill")))

;;; Keys

(define (run-quiet program . args)
  ;; The first line PROGRAM prints, or #f when it fails or prints nothing.
  (false-if-exception
   (let* ((port (with-error-to-port (%make-void-port "w")
                  (lambda () (apply open-pipe* OPEN_READ program args))))
          (out (get-string-all port))
          (status (close-pipe port)))
     (and (zero? (status:exit-val status))
          (let ((line (string-trim-both (car (string-split out #\newline)))))
            (and (not (string-null? line)) line))))))

(define (passage-dir)
  (or (getenv "PASSAGE_DIR") (string-append (home-folder) "/pass")))

(define (passage-key name)
  "The key in ~/pass/api/NAME.age, through passage, or #f."
  (and (file-exists? (string-append (passage-dir) "/api/" name ".age"))
       (run-quiet "env" (string-append "PASSAGE_DIR=" (passage-dir))
                  "passage" "show" (string-append "api/" name))))

(define (secret-service-key name)
  (run-quiet "secret-tool" "lookup" "service" "pi" "provider" name))

(define keys (make-hash-table))

(define (provider-key provider)
  "PROVIDER's key: passage, its environment variable, the Secret Service.
#f when there is none; 'none for a provider that needs no key."
  (match (assq provider providers)
    ((_ #f . _) 'none)
    ((_ var . _)
     (or (hash-ref keys provider)
         (let* ((name (symbol->string provider))
                (key (or (passage-key name)
                         (let ((env (getenv var)))
                           (and env (not (string-null? env)) env))
                         (secret-service-key name))))
           (when key (hash-set! keys provider key))
           key)))
    (#f #f)))

;;; Models

(define (base-url provider default)
  ;; AGENT_BASE_URL for every provider (tests, another endpoint), or
  ;; e.g. OLLAMA_BASE_URL for one.
  (or (let ((v (getenv (string-append (string-upcase (symbol->string provider)) "_BASE_URL"))))
        (and v (not (string-null? v)) v))
      (let ((v (getenv "AGENT_BASE_URL"))) (and v (not (string-null? v)) v))
      default))

(define (model-for-name name)
  "The model NAME stands for, or raises &model-error (unknown provider, no
key)."
  (match (parse-model-name name)
    (#f (raise-exception
         (make-model-error
          (format #f "unknown model ~a: write PROVIDER/MODEL, PROVIDER one of ~{~a~^, ~}"
                  name (provider-names)))))
    ((provider . model)
     (match (assq provider providers)
       (('chatgpt _ _ url _ _)
        (let ((slug (if (string=? model "auto") (chatgpt-default-model) model)))
          (make-openai-model #:name slug #:key chatgpt-token #:base-url url
                             #:full-name (string-append "chatgpt/" slug))))
       ((_ var _ url adapter extra)
        (let ((key (provider-key provider))
              (url (base-url provider url))
              (full (string-append (symbol->string provider) "/" model)))
          (unless key
            (raise-exception
             (make-model-error
              (format #f "no key for ~a: put it in ~~/pass/api/~a.age (passage), set ~a, or keep it in KeePassXC with service=pi provider=~a"
                      provider provider var provider))))
          (let ((key (if (eq? key 'none) "none" key)))
            (if (eq? adapter 'responses)
                (make-openai-model #:name model #:key key #:base-url url #:full-name full)
                (make-chat-completions-model #:name model #:key key #:base-url url
                                             #:extra extra #:full-name full)))))))))

;;; Prices, in dollars per million tokens: (input cached-input output).
;;; Local servers cost nothing. Others come from AGENT_PRICES (a file of
;;; ("provider/model" input cached output) lines) or set-prices!; OpenRouter
;;; reports each request's cost itself. A model without a price counts
;;; its tokens only.

(define prices '())

(define (set-prices! alist)
  (set! prices alist))

(define (load-price-file!)
  (let ((file (getenv "AGENT_PRICES")))
    (when (and file (file-exists? file))
      (set! prices
            (append
             (filter-map
              (lambda (d) (and (pair? d) (string? (car d)) (= (length d) 4) d))
              (call-with-input-file file
                (lambda (port)
                  (let loop ((acc '()))
                    (let ((d (false-if-exception (read port))))
                      (if (or (not d) (eof-object? d)) (reverse acc) (loop (cons d acc))))))))
             prices)))))

(load-price-file!)

(define (model-price full-name)
  "(input cached output) dollars per million tokens for FULL-NAME, 0 for a
local server, or #f."
  (let ((p (parse-model-name full-name)))
    (cond ((not p) #f)
          ((memq (car p) '(ollama llamacpp)) '(0 0 0))
          ((assoc full-name prices) => cdr)
          (else #f))))

(define (chat-cost full-name usage)
  "The dollars USAGE ((input . n) (cached . n) (output . n) [(cost . d)])
cost on FULL-NAME, or #f when the price is unknown."
  (let ((reported (assq-ref usage 'cost)))
    (if (number? reported)
        reported
        (match (model-price full-name)
          ((in cached out)
           (let* ((input (or (assq-ref usage 'input) 0))
                  (hit (min input (or (assq-ref usage 'cached) 0))))
             (/ (+ (* (- input hit) in) (* hit cached)
                   (* (or (assq-ref usage 'output) 0) out))
                1000000.0)))
          (#f #f)))))
