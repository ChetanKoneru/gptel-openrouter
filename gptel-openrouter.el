;;; gptel-openrouter.el --- OpenRouter model catalog for gptel -*- lexical-binding: t; -*-

;;; Commentary:

;; Populate gptel OpenRouter backends from OpenRouter's model API.  The
;; catalog is cached locally and refreshed asynchronously, so model
;; selection never waits for the network.  Model capabilities, context
;; windows, pricing, and knowledge cutoffs are exposed to gptel.
;;
;;   (require 'gptel-openrouter)
;;   (setq gptel-backend
;;         (gptel-openrouter-make-backend "OpenRouter"
;;           :key (getenv "OPENROUTER_API_KEY")
;;           :stream t))
;;   (gptel-openrouter-auto-refresh-mode 1)
;;
;; An existing OpenRouter backend made with `gptel-make-openai' can be
;; reused instead of creating one with `gptel-openrouter-make-backend':
;;
;;   (gptel-openrouter-register-backend gptel-backend)

;;; Code:

(require 'cl-lib)
(require 'gptel)
(require 'gptel-openai)
(require 'json)
(require 'seq)
(require 'url)

(defgroup gptel-openrouter nil
  "OpenRouter model catalog support for gptel."
  :group 'gptel)

(defcustom gptel-openrouter-models-url
  "https://openrouter.ai/api/v1/models?output_modalities=text"
  "URL from which to retrieve OpenRouter's text-output models."
  :type 'string)

(defcustom gptel-openrouter-cache-file
  (expand-file-name "gptel-openrouter/models.json" user-emacs-directory)
  "File in which to cache OpenRouter's model catalog."
  :type 'file)

(defcustom gptel-openrouter-refresh-interval (* 24 60 60)
  "Seconds between OpenRouter model catalog refreshes."
  :type 'integer)

(defcustom gptel-openrouter-fallback-models '(openrouter/auto)
  "Models available before the first catalog download succeeds."
  :type '(repeat sexp))

(defcustom gptel-openrouter-claude-request-params nil
  "Extra request parameters for OpenRouter Anthropic Claude models.

When non-nil, these parameters are added to every model whose ID starts
with \"anthropic/claude-\".  This is useful for enforcing an OpenRouter
provider-routing policy for Claude without affecting other models."
  :type '(choice (const :tag "None" nil) sexp))

(defcustom gptel-openrouter-mime-types
  '((image . ("image/png" "image/jpeg" "image/webp" "image/gif"))
    (file . ("application/pdf"))
    (audio . ("audio/wav" "audio/mpeg" "audio/mp3" "audio/aiff"
              "audio/aac" "audio/ogg" "audio/flac" "audio/mp4"))
    (video . ("video/mp4" "video/mpeg" "video/mov" "video/webm")))
  "MIME types accepted by OpenRouter's multimodal API."
  :type 'sexp)

(defvar gptel-openrouter-model-specs nil
  "Current OpenRouter model specifications in gptel format.")
(defvar gptel-openrouter--backends nil)
(defvar gptel-openrouter--refresh-timer nil)
(defvar gptel-openrouter--refreshing nil)

(defun gptel-openrouter--price-per-million (pricing key)
  "Return PRICING's KEY price in US dollars per million tokens.
Return nil when the price is missing or negative.  OpenRouter uses
negative prices for routers, such as `openrouter/auto', that have no
fixed price of their own."
  (let ((value (plist-get pricing key)))
    (when value
      (let ((price (if (numberp value)
                       value
                     (string-to-number (format "%s" value)))))
        (when (>= price 0)
          (* 1000000 price))))))

(defun gptel-openrouter--variant-id-p (id)
  "Return non-nil if ID has an OpenRouter variant suffix, like \":free\"."
  (and (stringp id)
       (string-match-p ":[^/]+\\'" id)))

(defun gptel-openrouter--base-id (id)
  "Return ID without an OpenRouter variant suffix."
  (if (and (stringp id) (string-match "\\`\\(.*\\):[^/]+\\'" id))
      (match-string 1 id)
    id))

(defun gptel-openrouter--base-pricing (models)
  "Return a hash table of base pricing from MODELS.
Entries are keyed by both canonical slug and model ID, so variant
models like `anthropic/claude-sonnet-5.5:batch' can be compared with
their undiscounted base model."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (model models)
      (let ((pricing (plist-get model :pricing)))
        (unless (gptel-openrouter--variant-id-p (plist-get model :id))
          (when-let* ((slug (plist-get model :canonical_slug)))
            (puthash slug pricing table))
          (when-let* ((id (plist-get model :id)))
            (puthash id pricing table)))))
    table))

(defun gptel-openrouter--free-p (model)
  "Return non-nil if MODEL costs nothing for input, output, and requests."
  (let* ((pricing (plist-get model :pricing))
         (prompt (gptel-openrouter--price-per-million pricing :prompt))
         (completion (gptel-openrouter--price-per-million pricing :completion))
         (request (gptel-openrouter--price-per-million pricing :request)))
    (and prompt completion (zerop prompt) (zerop completion)
         (or (null request) (zerop request)))))

(defun gptel-openrouter--discount (model base-pricing)
  "Return the fraction off the base price for MODEL, or nil.
BASE-PRICING is the hash table from `gptel-openrouter--base-pricing'."
  (when (hash-table-p base-pricing)
    (let* ((pricing (plist-get model :pricing))
           (base (or (gethash (plist-get model :canonical_slug) base-pricing)
                     (gethash (gptel-openrouter--base-id (plist-get model :id))
                              base-pricing)))
           (ratios
            (delq nil
                  (mapcar
                   (lambda (key)
                     (let ((price (gptel-openrouter--price-per-million
                                   pricing key))
                           (base-price (gptel-openrouter--price-per-million
                                        base key)))
                       (and price base-price (> base-price 0)
                            (/ price (float base-price)))))
                   '(:prompt :completion)))))
      (when ratios
        (let ((ratio (/ (apply #'+ ratios) (length ratios))))
          (when (< ratio 0.999)
            (- 1 ratio)))))))

(defun gptel-openrouter--price-label (free discount)
  "Return a short price label for FREE or DISCOUNT, or nil."
  (cond (free "[free]")
        ((and discount (> (round (* 100 discount)) 0))
         (format "[%d%% off]" (round (* 100 discount))))
        (discount "[discounted]")))

(defun gptel-openrouter--search-tokens (model)
  "Return hidden completion search tokens for MODEL's price, or nil."
  (cond
   ((get model :free) " free")
   ((get model :discount)
    (let ((percent (round (* 100 (get model :discount)))))
      (if (> percent 0)
          (format " discount discounted %d%% off" percent)
        " discount discounted off")))))

(defun gptel-openrouter--model-selection-p (collection)
  "Return non-nil if COLLECTION is a gptel model selection table."
  (and (consp collection)
       (consp (car collection))
       (stringp (car (car collection)))
       (gptel-backend-p (car-safe (cdr-safe (car collection))))))

(defun gptel-openrouter--augment-collection (collection)
  "Return (AUGMENTED . MAP) for a gptel model COLLECTION.
AUGMENTED adds hidden searchable price words to candidate strings.
MAP maps stripped augmented candidates back to original candidates."
  (let (augmented map)
    (dolist (entry collection)
      (let* ((candidate (nth 0 entry))
             (tokens (and (stringp candidate)
                          (gptel-openrouter--search-tokens (nth 2 entry)))))
        (if tokens
            (let ((key (concat candidate
                               (propertize tokens 'display ""))))
              (push (cons key (cdr entry)) augmented)
              (push (cons (substring-no-properties key) candidate) map))
          (push entry augmented))))
    (cons (nreverse augmented) map)))

(defun gptel-openrouter--original-candidate (candidate map)
  "Return original candidate for CANDIDATE using MAP."
  (if (stringp candidate)
      (or (cdr (assoc (substring-no-properties candidate) map))
          candidate)
    candidate))

(defun gptel-openrouter--transformed-candidate (candidate map)
  "Return CANDIDATE without hidden search tokens, preserving text properties.
MAP is from `gptel-openrouter--augment-collection'."
  (if (not (stringp candidate))
      candidate
    (let ((original (gptel-openrouter--original-candidate candidate map)))
      (if (and (stringp original)
               (< (length original) (length candidate)))
          (substring candidate 0 (length original))
        candidate))))

(defun gptel-openrouter--augmented-candidate (candidate augmented map)
  "Return the augmented candidate in AUGMENTED matching CANDIDATE.
MAP is from `gptel-openrouter--augment-collection'.  Return CANDIDATE
unchanged when it does not match any augmented candidate."
  (if (not (stringp candidate))
      candidate
    (let ((needle (substring-no-properties candidate)))
      (or (cl-some (lambda (entry)
                     (let ((cand (car entry)))
                       (and (stringp cand)
                            (equal (substring-no-properties
                                    (gptel-openrouter--original-candidate
                                     cand map))
                                   needle)
                            cand)))
                   augmented)
          candidate))))

(defun gptel-openrouter--remap-default (def augmented map)
  "Return DEF with each candidate remapped to its augmented form.
AUGMENTED and MAP are from `gptel-openrouter--augment-collection'."
  (cond ((stringp def)
         (gptel-openrouter--augmented-candidate def augmented map))
        ((consp def)
         (mapcar (lambda (value)
                   (gptel-openrouter--remap-default value augmented map))
                 def))
        (t def)))

(defun gptel-openrouter--wrap-completion-properties (map)
  "Return `completion-extra-properties' using MAP for candidate lookups."
  (let* ((props completion-extra-properties)
         (group (plist-get props :group-function))
         (annotate (plist-get props :annotation-function))
         (wrapped (copy-sequence props)))
    (when group
      (setq wrapped
            (plist-put wrapped :group-function
                       (lambda (candidate transform)
                         (funcall group
                                  (if transform
                                      (gptel-openrouter--transformed-candidate
                                       candidate map)
                                    (gptel-openrouter--original-candidate
                                     candidate map))
                                  transform)))))
    (when annotate
      (setq wrapped
            (plist-put wrapped :annotation-function
                       (lambda (candidate)
                         (funcall annotate
                                  (gptel-openrouter--original-candidate
                                   candidate map))))))
    wrapped))

(defun gptel-openrouter--completing-read (orig prompt collection &rest args)
  "Advise ORIG `completing-read' so price words match model candidates.
PROMPT and COLLECTION are as in `completing-read'; ARGS are its
remaining arguments."
  (if (not (gptel-openrouter--model-selection-p collection))
      (apply orig prompt collection args)
    (let* ((augmented-map (gptel-openrouter--augment-collection collection))
           (augmented (car augmented-map))
           (map (cdr augmented-map))
           (args (copy-sequence args))
           (completion-extra-properties
            (gptel-openrouter--wrap-completion-properties map)))
      (when (nth 4 args)
        (setf (nth 4 args)
              (gptel-openrouter--remap-default (nth 4 args) augmented map)))
      (gptel-openrouter--original-candidate
       (apply orig prompt augmented args)
       map))))

(defun gptel-openrouter--model-spec (model &optional base-pricing)
  "Convert an OpenRouter API MODEL plist to a gptel model spec.
BASE-PRICING is the hash table from `gptel-openrouter--base-pricing'."
  (let* ((id (plist-get model :id))
         (architecture (plist-get model :architecture))
         (inputs (plist-get architecture :input_modalities))
         (outputs (plist-get architecture :output_modalities))
         (parameters (plist-get model :supported_parameters))
         (pricing (plist-get model :pricing))
         (description (plist-get model :description))
         (free (gptel-openrouter--free-p model))
         (discount (unless free
                     (and (gptel-openrouter--variant-id-p id)
                          (gptel-openrouter--discount model base-pricing))))
         (label (gptel-openrouter--price-label free discount))
         (modalities '(image file audio video))
         (request-params
          (and (string-prefix-p "anthropic/claude-" id)
               gptel-openrouter-claude-request-params))
         capabilities mime-types)
    (dolist (modality modalities)
      (when (member (symbol-name modality) inputs)
        (push modality capabilities)
        (setq mime-types
              (append mime-types
                      (alist-get modality gptel-openrouter-mime-types)))))
    (when capabilities (push 'media capabilities))
    (when (member "tools" parameters) (push 'tool-use capabilities))
    (when (or (member "response_format" parameters)
              (member "structured_outputs" parameters))
      (push 'json capabilities))
    (when (or (plist-member model :reasoning)
              (seq-some (lambda (parameter)
                          (member parameter '("reasoning" "reasoning_effort"
                                              "include_reasoning")))
                        parameters))
      (push 'reasoning capabilities))
    (when (or (plist-member pricing :input_cache_read)
              (plist-member pricing :input_cache_write))
      (push 'cache capabilities))
    (when (member "image" inputs) (push 'url capabilities))
    `(,(intern id)
      :description ,(if label
                        (concat label (if description (concat " " description) ""))
                      description)
      :capabilities ,(nreverse capabilities)
      :input-modalities ,inputs
      :output-modalities ,outputs
      :mime-types ,mime-types
      :context-window ,(when-let* ((context (plist-get model :context_length)))
                         (/ context 1000.0))
      :input-cost ,(gptel-openrouter--price-per-million pricing :prompt)
      :output-cost ,(gptel-openrouter--price-per-million pricing :completion)
      :free ,free
      :discount ,discount
      :cutoff-date ,(plist-get model :knowledge_cutoff)
      :request-params ,request-params)))

(defun gptel-openrouter--read-response-buffer ()
  "Read an OpenRouter models response from the current buffer."
  (let* ((response (json-parse-buffer :object-type 'plist
                                      :array-type 'list
                                      :null-object nil :false-object nil))
         (models (plist-get response :data)))
    (unless (and (listp models)
                 (seq-every-p (lambda (model)
                                (stringp (plist-get model :id)))
                              models))
      (error "Invalid OpenRouter models response"))
    (let ((base-pricing (gptel-openrouter--base-pricing models)))
      (mapcar (lambda (model)
                (gptel-openrouter--model-spec model base-pricing))
              models))))

(defun gptel-openrouter--read-cache ()
  "Read and convert the cached OpenRouter model catalog."
  (when (file-readable-p gptel-openrouter-cache-file)
    (condition-case err
        (with-temp-buffer
          (insert-file-contents gptel-openrouter-cache-file)
          (gptel-openrouter--read-response-buffer))
      (error
       (message "Could not read OpenRouter model cache: %s"
                (error-message-string err))
       nil))))

(defun gptel-openrouter--catalog-specs ()
  "Return loaded or cached OpenRouter model specs, or nil."
  (or gptel-openrouter-model-specs
      (setq gptel-openrouter-model-specs
            (gptel-openrouter--read-cache))))

(defun gptel-openrouter--models ()
  "Return cached OpenRouter model specs or fallback models."
  (or (gptel-openrouter--catalog-specs)
      gptel-openrouter-fallback-models))

(defun gptel-openrouter--install-models (model-specs)
  "Install MODEL-SPECS into every OpenRouter backend known to gptel.
This includes backends registered with this package as well as any
OpenRouter backend currently in `gptel--known-backends' or bound to
`gptel-backend', so replacing a backend under the same name does not
leave it with a stale model list."
  (setq gptel-openrouter-model-specs model-specs)
  (let ((models (gptel--process-models model-specs))
        (seen (make-hash-table :test #'eq)))
    (dolist (backend (append gptel-openrouter--backends
                             (mapcar #'cdr gptel--known-backends)
                             (and (boundp 'gptel-backend) (list gptel-backend))))
      (when (and (gptel-openrouter--openrouter-backend-p backend)
                 (not (gethash backend seen)))
        (puthash backend t seen)
        (setf (gptel-backend-models backend) models)))))

(defun gptel-openrouter--openrouter-backend-p (backend)
  "Return non-nil if BACKEND sends requests to OpenRouter."
  (and (gptel-backend-p backend)
       (stringp (gptel-backend-host backend))
       (string-match-p "openrouter\\.ai\\'" (gptel-backend-host backend))))

;;;###autoload
(defun gptel-openrouter-register-backend (&optional backend)
  "Manage the model list of BACKEND, defaulting to `gptel-backend'.
BACKEND must be an OpenRouter backend, so other gptel backends are
never modified.  It keeps its own host, endpoint, key, stream, and
request settings; only its models are updated from the OpenRouter
catalog.  If the catalog is missing or stale, start an asynchronous
refresh.  Use this to reuse a backend created with `gptel-make-openai'
instead of `gptel-openrouter-make-backend'."
  (interactive)
  (let ((backend (or backend gptel-backend)))
    (unless (gptel-backend-p backend)
      (user-error "Not a gptel backend: %S" backend))
    (unless (gptel-openrouter--openrouter-backend-p backend)
      (user-error "Backend %s does not use OpenRouter (host: %s)"
                  (gptel-backend-name backend)
                  (gptel-backend-host backend)))
    (cl-pushnew backend gptel-openrouter--backends :test #'eq)
    (when-let* ((model-specs (gptel-openrouter--catalog-specs)))
      (gptel-openrouter--install-models model-specs))
    (when (gptel-openrouter--cache-stale-p)
      (gptel-openrouter-refresh-models 'quiet))
    backend))

(defun gptel-openrouter--register-known-backends ()
  "Register existing OpenRouter backends for catalog updates."
  (dolist (entry gptel--known-backends)
    (let ((backend (cdr entry)))
      (when (gptel-openrouter--openrouter-backend-p backend)
        (gptel-openrouter-register-backend backend)))))

(defun gptel-openrouter--refresh-callback (status quiet)
  "Handle an OpenRouter response with URL STATUS.
Do not report success when QUIET is non-nil."
  (unwind-protect
      (condition-case err
          (progn
            (when-let* ((failure (plist-get status :error)))
              (error "Network error: %s" failure))
            (goto-char (point-min))
            (unless (re-search-forward "\r?\n\r?\n" nil t)
              (error "Malformed HTTP response"))
            (let* ((body-start (point))
                   (model-specs (gptel-openrouter--read-response-buffer))
                   (cache-dir (file-name-directory
                               gptel-openrouter-cache-file)))
              (make-directory cache-dir t)
              (let ((temp-file
                     (make-temp-file (expand-file-name ".models-" cache-dir))))
                (unwind-protect
                    (progn
                      (write-region body-start (point-max) temp-file nil 'silent)
                      (rename-file temp-file gptel-openrouter-cache-file t))
                  (when (file-exists-p temp-file) (delete-file temp-file))))
              (gptel-openrouter--install-models model-specs)
              (unless quiet
                (message "Updated %d OpenRouter models"
                         (length model-specs)))))
        (error
         (message "Could not update OpenRouter models: %s"
                  (error-message-string err))))
    (setq gptel-openrouter--refreshing nil)
    (kill-buffer (current-buffer))))

;;;###autoload
(defun gptel-openrouter-refresh-models (&optional quiet)
  "Asynchronously refresh OpenRouter models and their metadata.
With optional QUIET, suppress the success message."
  (interactive)
  (unless gptel-openrouter--refreshing
    (setq gptel-openrouter--refreshing t)
    (condition-case err
        (url-retrieve gptel-openrouter-models-url
                      #'gptel-openrouter--refresh-callback
                      (list quiet) 'silent 'inhibit-cookies)
      (error
       (setq gptel-openrouter--refreshing nil)
       (message "Could not start OpenRouter model update: %s"
                (error-message-string err))))))

(defun gptel-openrouter--cache-stale-p ()
  "Return non-nil if the OpenRouter model cache needs refreshing."
  (or (not (file-exists-p gptel-openrouter-cache-file))
      (> (- (float-time)
            (float-time (file-attribute-modification-time
                         (file-attributes gptel-openrouter-cache-file))))
         gptel-openrouter-refresh-interval)))

;;;###autoload
(define-minor-mode gptel-openrouter-auto-refresh-mode
  "Refresh the OpenRouter model catalog periodically."
  :global t
  :group 'gptel-openrouter
  (when (timerp gptel-openrouter--refresh-timer)
    (cancel-timer gptel-openrouter--refresh-timer))
  (setq gptel-openrouter--refresh-timer nil)
  (when gptel-openrouter-auto-refresh-mode
    (gptel-openrouter--register-known-backends)
    (setq gptel-openrouter--refresh-timer
          (run-at-time (if (gptel-openrouter--cache-stale-p)
                           2 gptel-openrouter-refresh-interval)
                       gptel-openrouter-refresh-interval
                       #'gptel-openrouter-refresh-models 'quiet))))

;;;###autoload
(defun gptel-openrouter-make-backend (name &rest args)
  "Register an OpenRouter gptel backend named NAME.
ARGS are keyword arguments accepted by `gptel-make-openai', such as
`:key', `:stream', and `:request-params'.  The host, endpoint, and
models are supplied by this package."
  (declare (indent 1))
  (gptel-openrouter-register-backend
   (apply #'gptel-make-openai name
          :host "openrouter.ai"
          :endpoint "/api/v1/chat/completions"
          :models (gptel-openrouter--models)
          args)))

;; Make gptel's model selector searchable with "free" and "discount".
(unless (advice-member-p #'gptel-openrouter--completing-read 'completing-read)
  (advice-add 'completing-read :around #'gptel-openrouter--completing-read))

(defun gptel-openrouter-unload-function ()
  "Remove advice installed by `gptel-openrouter'."
  (advice-remove 'completing-read #'gptel-openrouter--completing-read)
  nil)

(provide 'gptel-openrouter)
;;; gptel-openrouter.el ends here
