#lang racket/base

;; Wire-level backend regression: drive the production backend module over
;; RVT1 the way a native host does and check the responses. This layer
;; catches failures the unit tests cannot — RPC-name shadowing, handler
;; arity, event emission across the wire (settings-list/snippet-list both
;; shipped broken once because their handlers recursed into the RPC's own
;; definition instead of the core function).

(require json
         racket/file
         racket/list
         racket/match
         racket/path
         racket/string
         rivet/backend
         rivet/protocol)

(define test-dir (or (current-load-relative-directory) (current-directory)))
(define fulcrum-root
  ;; raco test runs from the project root or from tests/; find the root by
  ;; looking for the app collection.
  (if (directory-exists? (build-path test-dir "app"))
      (simplify-path test-dir)
      (simplify-path (build-path test-dir ".."))))
(define plugins-mod
  (build-path fulcrum-root "app" "core" "plugins.rkt"))
(define plugin-manager-path*
  (dynamic-require plugins-mod 'plugin-manager-path))
(define plugin-id* (dynamic-require plugins-mod 'plugin-id))
(define engine-plugins*
  (dynamic-require (build-path fulcrum-root "app" "core" "engine.rkt")
                   'engine-plugins))
(define make-plugin-manager*
  (dynamic-require plugins-mod 'make-plugin-manager))
(define (get rel sym)
  (dynamic-require (build-path fulcrum-root rel) sym))

(define root (make-temporary-file "fulcrum-wire-~a" 'directory))
(environment-variables-set! (current-environment-variables)
                            #"FULCRUM_DATA_DIR"
                            (string->bytes/utf-8 (path->string root)))

;; Load the production backend module: registering every RPC/State/Event
;; happens at require time, exactly as in the embedded runtime.
(define backend-path (build-path fulcrum-root "app" "backend.rkt"))
(void (dynamic-require backend-path #f))
(define current-engine (dynamic-require backend-path 'current-engine))
(define current-settings (dynamic-require backend-path 'current-settings))
(define current-lists (dynamic-require backend-path 'current-lists))
(define current-bindings (dynamic-require backend-path 'current-bindings))

(define make-settings-manager (get "app/core/settings.rkt" 'make-settings-manager))
(define settings-path (get "app/core/paths.rkt" 'settings-path))
(define clipboard-path (get "app/core/paths.rkt" 'clipboard-path))
(define snippets-path (get "app/core/paths.rkt" 'snippets-path))
(define make-clipboard (get "app/core/clipboard.rkt" 'make-clipboard-store))
(define make-snippets (get "app/core/snippets.rkt" 'make-snippet-store))
(define make-workflows (get "app/core/workflows.rkt" 'make-workflow-store))
(define workflows-path* (get "app/core/paths.rkt" 'workflows-path))
(define make-lists (get "app/core/lists.rkt" 'make-list-store))
(define lists-path* (get "app/core/paths.rkt" 'lists-path))
(define make-engine (get "app/core/engine.rkt" 'make-engine))
(define rebuild (get "app/core/engine.rkt" 'engine-rebuild-index!))
(define app-count* (get "app/core/engine.rkt" 'engine-app-count))

(define manager (make-settings-manager (settings-path)))
(define make-bindings (get "app/core/bindings.rkt" 'make-bindings-store))
(define bindings-path (get "app/core/paths.rkt" 'bindings-path))
(define eng (make-engine
             #:clipboard-store (make-clipboard (clipboard-path))
             #:snippet-store (make-snippets (snippets-path))
             #:workflow-store (make-workflows (workflows-path*))
             #:bindings-store (make-bindings (bindings-path))
             #:plugin-manager (make-plugin-manager*
                               (build-path root "plugins"))))
(void (rebuild eng))
(current-settings manager)
(current-engine eng)
(current-bindings (make-bindings (bindings-path)))
;; The named lists (#241) are boot!-built in production; the wire fixture
;; sets them the same way on every platform, so the settings-v2 checks
;; below run on Windows and macOS too (they were Unix-only once).
(current-lists (make-lists (lists-path*)))

(define-values (server-in client-out) (make-pipe))
(define-values (client-in server-out) (make-pipe))
(define srv (thread (lambda () (serve server-in server-out))))

(define last-raw (box #""))
;; update-check against the unreachable feed exercises rivet's manifest
;; transport retry (3 attempts with backoff); on Windows an unlisted
;; localhost port can DROP instead of refusing, so a single connect can
;; park for the OS TCP timeout. Those calls pass a wider timeout; the
;; suite asserts the honest error, not latency.
(define (call-rpc id payload [timeout-seconds 5])
  (write-frame (frame message:request id (encode-value payload)) client-out)
  (let loop ([events '()])
    (define f
      (if (sync/timeout timeout-seconds client-in)
          (let ([f (read-frame client-in)])
            (set-box! last-raw (frame-payload f))
            f)
          (begin
            (printf "TIMEOUT waiting for frame (rpc ~a), server alive: ~s~n"
                    id (thread-dead? srv))
            (exit 1))))
    (match (frame-type f)
      [(== message:hello) (loop events)]
      [(== message:event)
       (loop (cons (decode-value (frame-payload f)) events))]
      [(== message:response)
       (values (decode-value (frame-payload f)) #f events)]
      [(== message:error)
       (values #f
               (let ([v (decode-value (frame-payload f))])
                 (if (string? v) v (format "~s" v)))
               events)]
      [_ (loop events)])))

(define failures 0)
(define (check! name actual expected)
  (cond
    [(equal? actual expected) (printf "ok   ~a\n" name)]
    [else
     (set! failures (add1 failures))
     (printf "FAIL ~a\n  expected: ~s\n  actual:   ~s\n" name expected actual)]))

(define hello (read-frame client-in))
(check! "hello identifies rivet"
        (car (decode-value (frame-payload hello)))
        "rivet")

(define-values (h-val h-err _h) (call-rpc 1 (list "health")))
(check! "health no error" h-err #f)
(check! "health mentions version" (string-prefix? h-val "fulcrum 0.") #t)

(call-rpc 2 (list "clipboard-record" "deploy command: make fulcrum-release"))
(call-rpc 3 (list "snippet-save" "" "Verify snippet" "rel" "body-for-verify"))

(define-values (rows-val rows-err _r) (call-rpc 4 (list "search" "verify snippet")))
(check! "search no error" rows-err #f)
(define titles (for/list ([row (in-list rows-val)]) (list-ref row 1)))
(check! "search finds snippet" (and (member "Verify snippet" titles) #t) #t)

;; Every host consumes the same eight cells, including the current badge.
(define-values (quick-rows quick-error _quick-events)
  (call-rpc 40 (list "search" "")))
(check! "home search no error" quick-error #f)
(define quick-theme
  (for/first ([row (in-list quick-rows)]
              #:when (and (equal? (car row) "settings.set")
                          (equal? (list-ref row 4) "theme")))
    row))
(check! "home theme row has eight cells" (and quick-theme (length quick-theme)) 8)
(check! "home theme badge is current value"
        (and quick-theme (list-ref quick-theme 7)) "system")
(define-values (setting-rows setting-error _setting-events)
  (call-rpc 41 (list "search" "settings")))
(check! "settings search no error" setting-error #f)
(define setting-theme
  (for/first ([row (in-list setting-rows)]
              #:when (and (equal? (car row) "settings.set")
                          (equal? (list-ref row 4) "theme")))
    row))
(check! "settings theme badge is current value"
        (and setting-theme (list-ref setting-theme 7)) "system")
(define-values (setting-result setting-run-error _setting-run-events)
  (call-rpc 42 (list "run-action" "settings.set" "theme")))
(check! "settings action succeeds" (list setting-result setting-run-error)
        '("ok" #f))
(define-values (updated-rows _updated-error _updated-events)
  (call-rpc 43 (list "search" "settings")))
(define updated-theme
  (for/first ([row (in-list updated-rows)]
              #:when (and (equal? (car row) "settings.set")
                          (equal? (list-ref row 4) "theme")))
    row))
(check! "settings badge updates after cycling"
        (and updated-theme (list-ref updated-theme 7)) "light")

;; The two RPCs that shipped broken: their handlers must reach the core
;; stores, not recurse into the RPC's own (zero-argument) definition.
(define-values (sl _sle _sleve) (call-rpc 5 (list "settings-list")))
(check! "settings-list no error" _sle #f)
(define theme-row
  (for/first ([row (in-list sl)] #:when (string=? (list-ref row 0) "theme"))
    row))
(check! "settings-list lists theme" (and theme-row #t) #t)

(define-values (snl _snle _snleve) (call-rpc 6 (list "snippet-list")))
(check! "snippet-list no error" _snle #f)
(check! "snippet-list has the snippet"
        (and (member "Verify snippet" (for/list ([row (in-list snl)])
                                        (list-ref row 1)))
             #t)
        #t)

(define-values (plv _ple _pleve) (call-rpc 7 (list "plugins-list")))
(check! "plugins-list no error" _ple #f)

;; action + event over the wire
(define-values (calc-val _ce _cev) (call-rpc 8 (list "search" "12*12")))
(define calc-row
  (for/first ([row (in-list calc-val)]
              #:when (string=? (list-ref row 3) "Calculator"))
    row))
(check! "calculator answer" (list-ref calc-row 1) "144")
(define-values (run-val run-err run-events)
  (call-rpc 9 (list "run-action" (list-ref calc-row 0) (list-ref calc-row 4))))
(check! "run-action copied" run-val "copied")
(check! "copy-to-clipboard event emitted"
        (and (for/or ([e (in-list run-events)])
               (and (pair? e) (string=? (car e) "copy-to-clipboard")
                    (string=? (cadr e) "144")))
             #t)
        #t)

;; Workflow authoring/execution uses the SAME search and run-action RPC
;; on macOS, Windows and Linux. No generated host client change is needed.
(define-values (wf-create-val wf-create-error _wf-create-events)
  (call-rpc 600 (list "run-action" "workflow.create" "wiretest")))
(check! "workflow create over RVT1" (list wf-create-val wf-create-error)
        '("stay" #f))
(for ([step (in-list '("trim" "ifcontains secret ? lower : upper" "copy"))]
      [request-id (in-naturals 601)])
  (define-values (wf-step-val wf-step-error _wf-step-events)
    (call-rpc request-id (list "run-action" "workflow.add"
                               (string-append "wiretest" "\u001F" step))))
  (check! (format "workflow step ~a added" step)
          (list wf-step-val wf-step-error) '("stay" #f)))
(define-values (wf-rows wf-search-error _wf-search-events)
  (call-rpc 610 (list "search" "wf run wiretest PRIVATE")))
(check! "workflow search over RVT1" wf-search-error #f)
(define wf-run-row
  (for/first ([row (in-list wf-rows)]
              #:when (equal? (first row) "workflow.run"))
    row))
(check! "workflow produces a runnable row" (and wf-run-row #t) #t)
(define-values (wf-run-value wf-run-error wf-run-events)
  (call-rpc 611 (list "run-action" (first wf-run-row)
                      (list-ref wf-run-row 4))))
(check! "workflow run sends copy event" (list wf-run-value wf-run-error)
        '("copied" #f))
(check! "workflow copied the transformed payload"
        (and (for/or ([evt (in-list wf-run-events)])
               (and (pair? evt) (equal? (first evt) "copy-to-clipboard")
                    (equal? (second evt) "PRIVATE")))
             #t) #t)
(define-values (wf-trace-rows wf-trace-error _wf-trace-events)
  (call-rpc 612 (list "search" "wf trace wiretest")))
(check! "workflow trace search no error" wf-trace-error #f)
(check! "workflow trace redacts payload"
        (not (string-contains? (format "~s" wf-trace-rows) "PRIVATE"))
        #t)

;; The same RVT1 endpoint supports safe atomic edit/reorder. Mutation
;; invalidates the previous trace; a failed terminal copy move must not
;; change the persisted order or emit any clipboard side effect.
(define-values (wf-edit-val wf-edit-error _wf-edit-events)
  (call-rpc 619 (list "run-action" "workflow.edit"
                      (string-append "wiretest" "\u001F" "1 lower"))))
(check! "workflow edit over RVT1" (list wf-edit-val wf-edit-error)
        '("stay" #f))
(define-values (wf-move-val wf-move-error _wf-move-events)
  (call-rpc 620 (list "run-action" "workflow.move"
                      (string-append "wiretest" "\u001F" "2 1"))))
(check! "workflow reorder over RVT1" (list wf-move-val wf-move-error)
        '("stay" #f))
(define-values (wf-step-rows wf-steps-error _wf-steps-events)
  (call-rpc 621 (list "search" "wf show wiretest")))
(check! "workflow step readback error" wf-steps-error #f)
(define wf-step-titles
  (for/list ([row (in-list wf-step-rows)]
             #:when (equal? (list-ref row 7) "Step"))
    (list-ref row 2)))
(check! "step reorder persists with terminal copy last"
        wf-step-titles '("ifcontains secret ? lower : upper" "lower" "copy"))
(define-values (wf-denied wf-denied-error wf-denied-events)
  (call-rpc 622 (list "run-action" "workflow.move"
                      (string-append "wiretest" "\u001F" "3 1"))))
(check! "terminal copy reorder refused" (list wf-denied wf-denied-error)
        '("stay" #f))
(check! "terminal copy refusal has no copy event"
        (not (for/or ([evt (in-list wf-denied-events)])
               (and (pair? evt) (equal? (first evt) "copy-to-clipboard"))))
        #t)
(define-values (wf-after-denial _wf-after-denial-error _wf-after-denial-events)
  (call-rpc 623 (list "search" "wf show wiretest")))
(check! "failed move leaves persisted steps unchanged"
        (for/list ([row (in-list wf-after-denial)]
                   #:when (equal? (list-ref row 7) "Step"))
          (list-ref row 2))
        wf-step-titles)
(define-values (wf-trace-after _wf-trace-after-error _wf-trace-after-events)
  (call-rpc 624 (list "search" "wf trace wiretest")))
(check! "workflow edit/reorder invalidates old trace"
        (for/or ([row (in-list wf-trace-after)])
          (equal? (list-ref row 7) "No trace"))
        #t)

;; URL safety enforced over the wire
(define-values (evil _ee _eev)
  (call-rpc 10 (list "run-action" "web.open" "file:///etc/passwd")))
(check! "file:// refused" (string-prefix? evil "refused") #t)

;; ---- the remaining RPC surface, end to end -------------------------------

;; clipboard-history returns the seeded row with preview columns
(define-values (chv _che _chev) (call-rpc 11 (list "clipboard-history" "fulcrum-release")))
(check! "clipboard-history no error" _che #f)
(check! "clipboard-history has the row"
        (and (pair? chv) (string-contains? (list-ref (car chv) 1) "fulcrum-release"))
        #t)
(define-values (clip-search clip-search-error _clip-search-events)
  (call-rpc 111 (list "search" "clip")))
(check! "clip launcher query no error" clip-search-error #f)
(check! "clip launcher query lists clipboard history"
        (and (for/or ([row (in-list clip-search)])
               (and (string=? (list-ref row 3) "Clipboard")
                    (string-contains? (list-ref row 1) "fulcrum-release")))
             #t)
        #t)

;; clipboard-clear removes it and reports the count
(define-values (_ccv cce _ccev) (call-rpc 12 (list "clipboard-clear")))
(check! "clipboard-clear no error" cce #f)
(define-values (chv2 _che2 _che2v) (call-rpc 13 (list "clipboard-history" "fulcrum-release")))
(check! "clipboard cleared" (null? chv2) #t)

;; Design v2: a credential-like clipboard row travels masked and reveals
;; only through the local-only clipboard-reveal RPC (issue #220).
(call-rpc 131 (list "clipboard-record" "token: sk-abcdef1234567890abcdef"))
(define-values (chv3 _che3 _che3v) (call-rpc 132 (list "clipboard-history" "token")))
(check! "sensitive row is masked on the wire"
        (and (pair? chv3)
             (let ([row (car chv3)])
               (and (not (string-contains? (list-ref row 1) "abcdef1234"))
                    (string-contains? (list-ref row 1) "••••"))))
        #t)
(define sensitive-id (and (pair? chv3) (list-ref (car chv3) 4)))
(check! "masked row does not leak the raw text in the subtitle"
        (and (string? sensitive-id)
             (not (string-contains? (list-ref (car chv3) 2) "abcdef1234")))
        #t)
(define-values (rev _reve _revev) (call-rpc 133 (list "clipboard-reveal" sensitive-id)))
(check! "clipboard-reveal returns the raw text locally"
        (string-contains? rev "sk-abcdef1234567890abcdef") #t)
(define-values (rev2 _reve2 _reve2v) (call-rpc 134 (list "clipboard-reveal" "c-missing")))
(check! "clipboard-reveal on an unknown id is empty" (equal? rev2 "") #t)
(call-rpc 135 (list "clipboard-clear"))

;; snippet-delete removes the seeded snippet
(define-values (sidv _side _sidev) (call-rpc 14 (list "snippet-list")))
(define seeded-id (for/first ([row (in-list sidv)]
                              #:when (string=? (list-ref row 1) "Verify snippet"))
                    (list-ref row 0)))
(check! "snippet-list row id present" (and seeded-id #t) #t)
(define-values (sdel _sdle _sdlev) (call-rpc 15 (list "snippet-delete" seeded-id)))
(check! "snippet-delete true" sdel #t)
(define-values (snl2 _snl2 _snl2v) (call-rpc 16 (list "snippet-list")))
(check! "snippet gone from list"
        (and (not (member "Verify snippet" (for/list ([row (in-list snl2)])
                                             (list-ref row 1))))
             #t)
        #t)

;; settings round trip already covered; exercise index-rebuild
;; (This call used to hang inside the serve worker on an older rivet and
;; lived commented out as a KNOWN ISSUE; with current rivet the worker
;; answers over the same pipe transport in ~200 ms, so it is wired back in.
;; The handler's exn? guard keeps a discovery failure a -1 result either way.)
(define-values (irv ire _irev) (call-rpc 17 (list "index-rebuild")))
(check! "index-rebuild no error" ire #f)
(check! "index-rebuild returns the index size"
        irv (app-count* (current-engine)))

;; app index freshness: the search path rebuilds when the discovery roots
;; changed since the cached fingerprint (installs during a session used to
;; stay invisible until relaunch). Drive the refresh directly and watch the
;; cache stamp; the search RPCs above already ran it once with cache #f.
(define refresh* (get "app/backend.rkt" 'refresh-app-index-if-stale!))
(define fingerprint* (get "app/core/apps.rkt" 'application-roots-fingerprint))
(define cache* (get "app/backend.rkt" 'app-roots-fingerprint-cache))
(cache* #f)
(refresh*)
(check! "refresh with no cache rebuilds and stamps the fingerprint"
        (equal? (cache*) (fingerprint*)) #t)
(define count-after-refresh (app-count* (current-engine)))
(refresh*)
(check! "refresh with unchanged roots is a no-op" (cache*) (fingerprint*))
(check! "no-op refresh keeps the engine index"
        (app-count* (current-engine)) count-after-refresh)
(cache* (list (list "/definitely/not/a/root" #f)))
(refresh*)
(check! "stale cache triggers a rebuild"
        (equal? (cache*) (fingerprint*)) #t)

;; plugins-reload is void and harmless with an empty gallery
(define-values (prv pre _prev) (call-rpc 18 (list "plugins-reload")))
(check! "plugins-reload no error" pre #f)

;; update-check over the wire: pin the feed at an unreachable local URL so
;; the section never touches the network, then check the record shape and
;; the honest error. The record travels as a field-ordered list.
(define settings-set!*
  (dynamic-require (build-path fulcrum-root "app" "core" "settings.rkt")
                   'settings-set!))
(void (settings-set!* manager 'update-base-url "https://127.0.0.1:9/fulcrum"))
(define-values (ucv uce _ucev)
  (call-rpc 40 (list "update-check" #t) 120))
(check! "update-check no error" uce #f)
(check! "update-check record shape"
        (and (list? ucv) (= (length ucv) 8) (string? (list-ref ucv 0))
             (string? (list-ref ucv 2))
             (string=? (list-ref ucv 0) "error")
             (string-contains? (list-ref ucv 1) "127.0.0.1")
             #t)
        #t)

;; the silent variant answers "throttled" right after the manual check
;; above stamped update-last-check (the 4-hour throttle is backend-owned)
(define-values (uc2v uc2e _uc2ev) (call-rpc 41 (list "update-check" #f)))
(check! "update-check silent no error" uc2e #f)
(check! "silent check right after a manual one is throttled"
        (and (list? uc2v) (string=? (list-ref uc2v 0) "throttled")) #t)

;; update-state after the failed check above: phase "error" with the
;; reason, the single failure channel hosts poll
(define-values (usv use _usev) (call-rpc 42 (list "update-state")))
(check! "update-state no error" use #f)
(check! "update-state error shape"
        (and (list? usv) (= (length usv) 8)
             (string=? (list-ref usv 0) "error")
             (string-contains? (or (list-ref usv 2) "") "127.0.0.1")
             ;; No trusted install ticket must survive a failed check.
             (void? (list-ref usv 5))
             (eq? (list-ref usv 6) #f)
             (void? (list-ref usv 7)))
        #t)

;; update rows: the idle surface offers exactly the check row — no
;; download row before a candidate exists
(define-values (urv ure _urev) (call-rpc 43 (list "search" "update")))
(check! "update rows no error" ure #f)
(define update-ids (for/list ([row (in-list urv)] #:when (string=? (list-ref row 3) "Update"))
                     (list-ref row 0)))
(check! "update rows offer a check" (member "update.check" update-ids) '("update.check"))
(check! "no download row before a candidate"
        (member "update.download" update-ids) #f)

;; ---- settings surface behind the native settings windows -----------------
;; settings-list speaks on/off for booleans (hosts compare against "off"),
;; settings-set takes the same words back, the leading settings row opens
;; the host window by delegation, and ai-status reports readiness without
;; ever carrying the key across the wire.
(define (setting-value rows key)
  (for/first ([row (in-list rows)] #:when (string=? (list-ref row 0) key))
    (list-ref row 1)))
(define-values (sl2 sl2e _sl2ev) (call-rpc 50 (list "settings-list")))
(check! "settings-list no error (2)" sl2e #f)
(check! "settings-list booleans read on/off"
        (setting-value sl2 "expansion-enabled") "on")
(check! "settings-list hides updater transport internals"
        (for/or ([key (in-list '("update-base-url"
                                  "update-last-check"
                                  "update-rollout-bucket"))])
          (setting-value sl2 key))
        #f)
(define-values (ssv sse _ssev)
  (call-rpc 51 (list "settings-set" "expansion-enabled" "off")))
(check! "settings-set accepts off" sse #f)
(check! "settings-set returns true" ssv #t)
(define-values (bad-hotkey bad-hotkey-error _bad-hotkey-events)
  (call-rpc 65 (list "settings-set" "hotkey" "Option-Space")))
(check! "invalid hotkey is a normal rejected write"
        (list bad-hotkey bad-hotkey-error) '(#f #f))
(define-values (after-bad-hotkey _after-bad-hotkey-error _after-bad-hotkey-events)
  (call-rpc 66 (list "settings-list")))
(check! "rejected hotkey leaves state unchanged"
        (setting-value after-bad-hotkey "hotkey") "alt+space")
(define-values (sl3 _sl3e _sl3ev) (call-rpc 52 (list "settings-list")))
(check! "settings-set off round-trips through settings-list"
        (setting-value sl3 "expansion-enabled") "off")
(call-rpc 53 (list "settings-set" "expansion-enabled" "on"))
(define-values (_langv _lange lang-events)
  (call-rpc 63 (list "settings-set" "language" "en")))
(check! "language changes push live host state"
        (and (member '("$state" ("language" "en")) lang-events) #t) #t)
(call-rpc 64 (list "settings-set" "language" "zh"))
(define-values (sov _soe _soev) (call-rpc 54 (list "run-action" "settings.open" "")))
(check! "settings.open delegates to the host" sov "delegated")
(define-values (erows _ere _erev) (call-rpc 55 (list "search" "")))
(check! "empty query offers the settings window row"
        (and (for/or ([row (in-list erows)])
               (string=? (list-ref row 0) "settings.open"))
             #t)
        #t)
;; The row contract is positional: a column too many silently drops the
;; row on hosts that check the width (the quick settings rows once had 9).
;; Design v2 adds an OPTIONAL 9th meta column (hit-highlight ranges +
;; sensitive flag) — hosts accept 8 or 9, never more, never fewer.
(check! "every empty-query row has 8 or 9 cells"
        (for/and ([row (in-list erows)]) (<= 8 (length row) 9)) #t)
(define-values (srows _sre _srev) (call-rpc 56 (list "search" "settings")))
(check! "settings query leads with the window row"
        (and (pair? srows) (string=? (list-ref (car srows) 0) "settings.open")) #t)
(check! "every settings-query row has 8 or 9 cells"
        (for/and ([row (in-list srows)]) (<= 8 (length row) 9)) #t)
(define-values (as1 ase _asev) (call-rpc 57 (list "ai-status")))
(check! "ai-status no error" ase #f)
(check! "ai-status without a provider" as1 "no provider configured")
(call-rpc 58 (list "settings-set" "ai-provider" "openai"))
(define-values (as2 _as2e _as2ev) (call-rpc 59 (list "ai-status")))
(check! "ai-status without a key" as2 "no API key for openai")
(define-values (aksv _aksve _aksvev) (call-rpc 60 (list "run-action" "ai.key" "sk-test-key")))
(check! "ai.key saves the key" aksv "ok")
(define-values (as3 _as3e _as3ev) (call-rpc 61 (list "ai-status")))
(check! "ai-status ready once a key exists" as3 "ready")
(call-rpc 62 (list "settings-set" "ai-provider" ""))

;; Unlike the unit-only unhosted event test, this exercises the actual RVT1
;; event frame: the requested AI paste must reach the native host verbatim.
(define ai-set-last-answer!* (dynamic-require backend-path 'ai-set-last-answer!))
(ai-set-last-answer!* "wire paste target")
(define-values (paste-result paste-error paste-events)
  (call-rpc 67 (list "run-action" "ai.paste" "")))
(check! "AI paste action succeeds across RVT1"
        (list paste-result paste-error) '("copied" #f))
(check! "AI paste emits a native paste-to-frontmost event"
        (and (for/or ([e (in-list paste-events)])
               (and (pair? e) (string=? (car e) "paste-to-frontmost")
                    (string=? (cadr e) "wire paste target")))
             #t)
        #t)
(ai-set-last-answer!* "")

;; error paths: unknown RPC, unknown action, bad arity
(define-values (_xv xe _xeve) (call-rpc 20 (list "no-such-rpc" "x")))
(printf "DBG20 xe=~s\n" xe)
(check! "unknown RPC yields error frame" (string-contains? xe "unknown RPC") #t)
(define-values (yv _ye _yev) (call-rpc 21 (list "run-action" "no-such-action" "x")))
(check! "unknown action reported"
        (and (string? yv) (string-prefix? yv "unknown action") #t)
        #t)
(define-values (_zv ze _zev) (call-rpc 22 (list "health" "extra-arg")))
(check! "bad arity yields error frame" (string-contains? ze "expected 0 arguments") #t)

;; backend-owned action routers (settings/AI/plugins), all offline paths
(define-values (ahv _ahe _ahev) (call-rpc 23 (list "run-action" "ai.help" "")))
(check! "ai.help ok" ahv "ok")
(define-values (arv _are _arev) (call-rpc 24 (list "run-action" "ai.reset" "")))
(check! "ai.reset ok" arv "ok")
(define-values (akv _ake _akev) (call-rpc 25 (list "run-action" "ai.key" "   ")))
(check! "ai.key empty rejected" akv "empty key")
(define-values (auv _aue _auev) (call-rpc 26 (list "run-action" "ai.unknown" "")))
(check! "unknown ai action reported"
        (string-prefix? auv "unknown ai action") #t)
(define-values (puv _pue _puev) (call-rpc 27 (list "run-action" "plugins.unknown" "")))
(check! "unknown plugins action reported"
        (or (string-prefix? puv "unknown") (string-prefix? puv "no such")
            (string-contains? puv "unknown"))
        #t)


;; ---- plugin center end-to-end (unix: the fixture spawns /bin/sh) ---------

;; ---- per-command bindings (#48) -------------------------------------------

(let ()
  (define-values (cmds-val cmds-err _) (call-rpc 50 (list "bindings-commands")))
  (check! "bindings-commands no error" cmds-err #f)
  (check! "bindable commands include system and window entries"
          (and (findf (lambda (c) (string=? (car c) "win.left")) cmds-val)
               (findf (lambda (c) (string-prefix? (car c) "sys.run:")) cmds-val)
               #t)
          #t)

  (define-values (set1 s1a s1b) (call-rpc 51 (list "binding-set" "win.left" "lh" "ctrl+alt+left")))
  ;; No cross-host hotkey grammar for arrows — left is not a legal key, so
  ;; the backend refuses.
  (check! "illegal key refused" set1 #f)

  (define-values (set2 s2a s2b) (call-rpc 52 (list "binding-set" "win.left" "lh" "ctrl+alt+l")))
  (check! "binding-set ok" set2 #t)

  (define-values (lst1 l1a l1b) (call-rpc 53 (list "bindings-list")))
  (check! "bindings-list round-trips"
          (and (findf (lambda (b)
                        (and (string=? (car b) "win.left")
                             (string=? (list-ref b 1) "lh")
                             (string=? (list-ref b 2) "ctrl+alt+l")))
                      lst1)
               #t)
          #t)

  ;; Aliases rank: the shorthand alone surfaces the aliased command.
  (define-values (arows arows-events arows-extra) (call-rpc 54 (list "search" "lh")))
  (check! "alias surfaces the command"
          (and (findf (lambda (row) (string=? (list-ref row 0) "win.left")) arows)
               #t)
          #t)

  ;; The summon hotkey belongs to the panel.
  (define-values (set3 s3a s3b) (call-rpc 55 (list "binding-set" "win.right" "rh" "alt+space")))
  (check! "summon hotkey conflict refused" set3 #f)

  ;; Two commands cannot claim one hotkey.
  (define-values (set4 s4a s4b) (call-rpc 56 (list "binding-set" "win.right" "rh" "ctrl+alt+l")))
  (check! "duplicate hotkey refused" set4 #f)

  ;; Unknown commands are not bindable.
  (define-values (set5 s5a s5b) (call-rpc 57 (list "binding-set" "app.launch:Firefox" "ff" "ctrl+alt+f")))
  (check! "unknown command refused" set5 #f)

  ;; Clearing works and a second bindings-list no longer has the entry.
  (define-values (clr clr-events clr-extra) (call-rpc 58 (list "binding-clear" "win.left")))
  (check! "binding-clear ok" clr #t)
  (define-values (lst2 l2a l2b) (call-rpc 59 (list "bindings-list")))
  (check! "cleared binding gone"
          (findf (lambda (b) (string=? (car b) "win.left")) lst2)
          #f))

(when (eq? (system-type 'os) 'unix)
  (define fixture-dir
    (make-temporary-file "fulcrum-wire-plugin-~a" 'directory))
  (define plugin-dir (build-path fixture-dir "echo"))
  (make-directory* plugin-dir)
  (call-with-output-file (build-path plugin-dir "manifest.json")
    (lambda (out)
      (displayln
       (string-append
        "{\"id\":\"echo\",\"name\":\"Echo\",\"version\":\"1.0.0\","
        "\"entry\":{\"exec\":[\"/bin/sh\",\"plugin.sh\"]},"
        "\"commands\":[{\"id\":\"find\",\"name\":\"Find\",\"keyword\":\"echo\"}]}")
       out))
    #:exists 'truncate)
  (call-with-output-file (build-path plugin-dir "plugin.sh")
    (lambda (out)
      (displayln
       "#!/bin/sh\nwhile IFS= read -r line; do\n  case \"$line\" in\n    *'\"op\":\"run\"'*) printf '%s\\n' '{\"request_id\":2,\"status\":\"ok\"}';;\n    *) printf '%s\\n' '{\"request_id\":1,\"results\":[{\"title\":\"Echo result\",\"arg\":\"42\"}]}';;\n  esac\ndone"
       out))
    #:exists 'truncate)

  (define-values (insv _i1 _i2)
    (call-rpc 30 (list "run-action" "plugins.install"
                       (path->string plugin-dir))))
  (check! "plugins.install ok" insv "ok")

  (define mgr (engine-plugins* (current-engine)))
  (define-values (plv2 _p1 _p2) (call-rpc 31 (list "plugins-list")))
  (check! "installed plugin listed"
          (and (member "echo" (for/list ([row (in-list plv2)])
                                (list-ref row 0)))
               #t)
          #t)

  (define-values (ech-rows _e1 _e2) (call-rpc 32 (list "search" "echo 7")))
  (check! "search surfaces the plugin row"
          (and (findf (lambda (row)
                        (string=? (list-ref row 0) "plugin:echo:find"))
                      ech-rows)
               #t)
          #t)

  (define-values (ech-run _e3 _e4)
    (call-rpc 33 (list "run-action" "plugin:echo:find" "42")))
  (check! "plugin action runs" ech-run "ok")

  (define-values (unv _u1 _u2)
    (call-rpc 34 (list "run-action" "plugins.uninstall" "echo")))
  (check! "plugins.uninstall ok" unv "ok")
  (check! "uninstalled plugin gone from disk"
          (not (directory-exists?
                (build-path (plugin-manager-path* mgr) "echo")))
          #t)

  (delete-directory/files fixture-dir))

;; Settings v2 (#241): the settings window rows, named lists, the history
;; reset and JSON export / import, all over RVT1.
(define-values (ui ui-err _ui-ev) (call-rpc 141 (list "settings-ui")))
(check! "settings-ui no error" ui-err #f)
(check! "settings-ui leads with the General page row"
        (and (pair? ui) (equal? (car ui) (list "page" "general" "workspace")) #t) #t)
(define-values (nset _n1 _n2)
  (call-rpc 142 (list "named-list-set" "app-folders" "" "Tools" "/opt/tools" "" "on")))
(check! "named-list-set returns an id"
        (if (string? nset) #t (format "refused: ~a" _n1)) #t)
(define-values (nitems _n3 _n4) (call-rpc 143 (list "named-list-items" "app-folders")))
(check! "named list keeps the folder"
        (and (member "/opt/tools" (map (lambda (r) (list-ref r 2)) nitems)) #t) #t)
(define-values (_nbad nbad-err _n5)
  (call-rpc 144 (list "named-list-set" "ignore-rules" "" "cache" "" "" "on")))
(check! "ignore rule without a pattern is refused"
        (and (string? nbad-err) (regexp-match? #px"^pattern-required" nbad-err) #t) #t)
(define-values (nrem _n6 _n7) (call-rpc 145 (list "named-list-remove" "app-folders" nset)))
(check! "named-list-remove ok" nrem #t)
(define-values (exp _x1 _x2) (call-rpc 146 (list "settings-export" "appearance,features")))
(check! "settings-export is the v2 envelope"
        (and (string? exp) (string-contains? exp "fulcrum-settings") #t) #t)
(define-values (plan plan-err _x3) (call-rpc 147 (list "settings-import" exp "off")))
(check! "settings-import dry run reports a plan"
        (and (not plan-err) (regexp-match? #px"^plan:" plan) #t) #t)
(define-values (imp-bad imp-err _x4) (call-rpc 148 (list "settings-import" "not json" "on")))
(check! "a malformed import is refused"
        (and (not imp-bad) (regexp-match? #px"^format" imp-err) #t) #t)
(define-values (hc _h1 _h2) (call-rpc 149 (list "history-clear")))
(check! "history-clear ok" hc #t)

(kill-thread srv)
(delete-directory/files root)
(if (zero? failures)
    (printf "wire backend checks passed\n")
    (begin
      (printf "~a wire backend check(s) FAILED\n" failures)
      (exit 1)))
