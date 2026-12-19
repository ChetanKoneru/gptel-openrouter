# gptel-openrouter

`gptel-openrouter` populates [gptel](https://github.com/karthink/gptel)
backends from OpenRouter's [complete text-output model catalog](https://openrouter.ai/api/v1/models?output_modalities=text).

It caches the catalog locally and refreshes it asynchronously, so starting
Emacs and opening the model selector never wait for the network. It maps API
metadata to gptel model properties, including:

- Input and output price per million tokens (shown by gptel's model selector)
- `[free]` and `[N% off]` labels for free and discounted model variants
- Context window and knowledge cutoff
- Reasoning, tool-use, JSON, and prompt-cache capabilities
- Image, PDF, audio, and video capability metadata
- Input and output modalities and accepted MIME types

This metadata automatically tells gptel which models can accept media, use tools, 
or return structured JSON, and improves the completion UI via Vertico/Marginalia.

## Installation

Clone this repository and add it to your load path:

```elisp
(add-to-list 'load-path "/path/to/gptel-openrouter")
(require 'gptel-openrouter)
```

With Straight:

```elisp
(use-package gptel-openrouter
  :straight (:type git :host github :repo "bharadswami/gptel-openrouter")
  :after gptel)
```

## Configuration

```elisp
(setq gptel-backend
      (gptel-openrouter-make-backend "OpenRouter"
        :key (getenv "OPENROUTER_API_KEY")
        :stream t))

(gptel-openrouter-auto-refresh-mode 1)
```

The first run uses `openrouter/auto` until the asynchronous download finishes.
Later runs load the cached catalog immediately. Refresh manually at any time
with `M-x gptel-openrouter-refresh-models`.

Multiple OpenRouter backends share the catalog and update together:

```elisp
(gptel-openrouter-make-backend "OpenRouter: xhigh effort"
  :key (getenv "OPENROUTER_API_KEY")
  :stream t
  :request-params '(:reasoning (:effort "xhigh")))
```

Only one backend is active at a time. `gptel-backend` selects the
backend used for requests, and `gptel-model` must name one of its
models. With several backends defined, switch explicitly:

```elisp
;; Pick the OpenRouter backend explicitly
(setq gptel-backend (gptel-get-backend "OpenRouter"))

;; And choose a model belonging to it
(setq gptel-model 'openrouter/free)
```

Backends created with `gptel-openrouter-make-backend` are already
registered, so catalog updates reach them automatically. If instead
you created OpenRouter backends with `gptel-make-openai` (see
[Reusing an existing backend](#reusing-an-existing-backend)), call
`gptel-openrouter-register-backend` on each one:

```elisp
(gptel-openrouter-register-backend (gptel-get-backend "OpenRouter"))
(gptel-openrouter-register-backend (gptel-get-backend "OpenRouter: xhigh effort"))
```

You can also pick the active backend and model from `M-x gptel-menu`
(the `-m` key).

### Reusing an existing backend

You do not have to create the backend with
`gptel-openrouter-make-backend`. Any OpenRouter backend made with
`gptel-make-openai` can be registered instead. Its host, endpoint, key,
stream, and request settings are left alone; only its model list is
managed by this package:

```elisp
(setq gptel-backend
      (gptel-make-openai "OpenRouter"
        :host "openrouter.ai"
        :endpoint "/api/v1/chat/completions"
        :stream t
        :key (auth-source-pick-first-password :host "openrouter.ai")))

(gptel-openrouter-register-backend gptel-backend)
(gptel-openrouter-auto-refresh-mode 1)
```

Register the backend after creating it. Calling
`gptel-openrouter-register-backend` also starts an asynchronous catalog
refresh when the cache is missing or stale, and updated models are
installed into every OpenRouter backend known to gptel.

If `use-package-always-defer` is non-nil, a plain `use-package` form with
`:config (gptel-openrouter-register-backend ...)` never loads the package,
so its configuration never runs. Add `:demand t` to the form or call
`gptel-openrouter-register-backend` outside the deferred `:config` block.

`gptel-openrouter-register-backend` only accepts backends whose host
is `openrouter.ai`; it signals an error for any other backend, so it
cannot overwrite a non-OpenRouter backend's model list. It registers
exactly the backend you pass (by default `gptel-backend`) and does not
change which backend is active.

Enabling `gptel-openrouter-auto-refresh-mode` also registers every
existing backend whose host is `openrouter.ai`, so the explicit
`gptel-openrouter-register-backend` call is optional when the mode is
on. Other backends are left alone. Registration replaces the backend's
`:models` list with the catalog. Until a catalog is cached or
downloaded, its existing model list is kept.

Prices come from OpenRouter's per-token pricing and are converted to
dollars per million tokens. A model whose input, output, and
per-request prices are all zero is labelled `[free]`. Variants priced
below their base model (for example `:batch`) are labelled with the
percentage off, such as `[50% off]`. The same information is available
as the `:free` and `:discount` properties of the model symbol. Routers
without a fixed price of their own, such as `openrouter/auto`, have no
price displayed.

The model selector also matches hidden price words, so searching the
completion candidates for `free` finds free models and searching for
`discount` (or `off`) finds discounted models.

## Customization

Run `M-x customize-group RET gptel-openrouter` to change the cache location,
refresh interval, fallback models, catalog URL, or MIME types.

|Variable                           |Default                                                     |Description                                                                              |
|-----------------------------------|------------------------------------------------------------|-----------------------------------------------------------------------------------------|
|`gptel-openrouter-cache-file`      |`~/.emacs.d/gptel-openrouter/models.json`                   |Location of the cached API response.                                                     |
|`gptel-openrouter-refresh-interval`|`86400` (24 hours)                                          |Number of seconds between catalog refreshes.                                             |
|`gptel-openrouter-fallback-models` |`(openrouter/auto)`                                         |Models available before the first catalog download succeeds.                             |
|`gptel-openrouter-models-url`      |`https://openrouter.ai/api/v1/models?output_modalities=text`|OpenRouter catalog endpoint. Default limits the catalog to models capable of text output.|

For example, to store the cache under Emacs' cache directory and refresh it
every six hours:

```elisp
(setq gptel-openrouter-cache-file
      (expand-file-name "cache/openrouter-models.json" user-emacs-directory)
      gptel-openrouter-refresh-interval (* 6 60 60))
```

The package does not change how gptel makes requests or how it encodes or sends media. 

Model metadata processing uses gptel's internal `gptel--process-models`
function when installing a refreshed catalog into existing backends. This
function converts model specifications into gptel's model symbols and attaches
properties such as capabilities, prices, and context windows. gptel does not
currently expose an equivalent public API, so changes to that internal function
may require corresponding changes here.
