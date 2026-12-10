#lang racket/base

;; Fulcrum search engine.
;;
;; One entry point for the UI (engine-search), one for actions
;; (engine-run). Providers register result rows; the engine scores them with
;; the fuzzy matcher, adds a recents boost for previously chosen actions, and
;; returns the top K rows. All ranking lives here so the native UIs render a
;; single, consistent list.
;;
;; Wire rows are positional string lists of 8 columns plus an OPTIONAL 9th:
;;   (id title subtitle kind arg icon hint badge [meta])
;; `id` is a global action id, `arg` the provider-specific payload. The
;; engine-run contract routes (id arg) pairs back to the owning provider.
;; `meta` (design v2) carries hit-highlight ranges and the sensitive flag:
;;   t:<start>-<len>,…  matched runs in the title
;;   s:<start>-<len>,…  matched runs in the subtitle
;;   x:sensitive        masked credential row (reveal via clipboard-reveal)
;; separated by `;`. Ranges are Unicode code-point (start . length) pairs
;; over the field's text. Rows without highlights or flags carry no meta —
;; hosts must accept both 8- and 9-column rows.

(require racket/bool
         racket/contract
         racket/list
         racket/math
         racket/match
         racket/set
         racket/string
         "apps.rkt"
         "bindings.rkt"
         "calc.rkt"
         "clipboard.rkt"
         "convert.rkt"
         "emoji.rkt"
         "file-catalog.rkt"
         "files.rkt"
         "fs-watch.rkt"
         "fuzzy.rkt"
         "gallery.rkt"
         "paths.rkt"
         "plugins.rkt"
         "quicklinks.rkt"
         "search-normalize.rkt"
         "store.rkt"
         "snippets.rkt"
         "syscmd.rkt"
         "websearch.rkt"
         "workflows.rkt")

(provide (struct-out engine)
         (struct-out result)
         make-engine
         engine-search
         engine-run
         engine-start-file-catalog!
         engine-stop!
         engine-file-catalog-status
         engine-reconcile-directory!
         engine-rebuild-index!
         engine-pref
         engine-clear-history!
         engine-app-count
         engine-record-use!
         engine-row-actions
         result->row
         link-save-separator
         window-commands)

(struct result
  (id title subtitle kind arg icon hint badge keywords priority)
  #:transparent)

(struct engine
  (apps-index apps-prepared clipboard snippets quicklinks bindings plugins syscmds recents-path recents recents-lock max-results file-index-path file-catalog-roots file-catalog-worker file-catalog-lock file-catalog-nudge file-catalog-live catalog-arm-thread catalog-arm-stop workflows
   file-search-os file-platform-search file-platform prefs hidden-apps)
  #:mutable)

;; Preferences (#241). The engine holds no settings manager — the backend
;; owns preferences — so it reads them through a thunk on every search:
;; a change in the settings window takes effect on the next keystroke, no
;; engine rebuild. An unknown or absent key reads as `unset` (never #f, which
;; is a legitimate stored value); providers substitute their own default.
(define (engine-pref engine key)
  ((engine-prefs engine) key))

;; `key` as a boolean with the provider's default for an unset value.
(define (engine-pref-boolean engine key default)
  (define value (engine-pref engine key))
  (if (boolean? value) value default))

;; Applications the user hid on the Applications settings page, matched by
;; display name (case-insensitive).
(define (engine-hidden-app-names engine)
  (define names ((engine-hidden-apps engine)))
  (if (list? names) names '()))

;; Windows' platform stage for `find` — one PowerShell process walking known
;; folders, the OS index, mapped drives and the profile — costs 7–9 s per
;; query on a real machine (12 TB mapped share, 282 MB catalog), and it ran
;; on the answer's critical path: every `find` paint waited for it, and
;; while the per-process catalog scan was still running the same crawl was
;; repeated per keystroke. Users saw 20 s responses.
;;
;; On Windows the engine therefore answers `find` from the catalog alone
;; (the persistent index is useful from the first batch of a scan) and runs
;; the platform stage as ONE background pass: debounced, single-flight and
;; latest-wins. Its hits land in the persistent index through the normal
;; upsert, then the revision nudge repaints the open query. macOS and Linux
;; keep the synchronous stage: mdfind/locate answer in milliseconds and
;; their hosts do not repaint on a revision nudge.
(define file-platform-debounce-seconds 0.6)

(struct file-platform-worker (pending thread custodian) #:mutable)

(define (engine-schedule-file-platform! engine text)
  (call-with-semaphore
   (engine-file-catalog-lock engine)
   (lambda ()
     (define worker (unbox (engine-file-platform engine)))
     (cond
       [worker (set-box! (file-platform-worker-pending worker) text)]
       [else
        (define custodian (make-custodian))
        (define worker (file-platform-worker (box text) #f custodian))
        (set-box! (engine-file-platform engine) worker)
        (set-file-platform-worker-thread!
         worker
         (parameterize ([current-custodian custodian])
           (thread (lambda () (file-platform-loop! engine worker)))))]))))

(define (engine-stop-file-platform! engine)
  (define worker (unbox (engine-file-platform engine)))
  (when worker
    (set-box! (engine-file-platform engine) #f)
    (custodian-shutdown-all (file-platform-worker-custodian worker))))

(define (file-platform-loop! engine worker)
  (define slot (engine-file-platform engine))
  (define pending (file-platform-worker-pending worker))
  (let loop! ()
    (sleep file-platform-debounce-seconds)
    (define text (unbox pending))
    (cond
      [text
       (set-box! pending #f)
       (with-handlers ([exn:fail? void])
         (define search
           ((engine-file-platform-search engine)
            text
            8
            #:os (engine-file-search-os engine)
            #:index-path (engine-file-index-path engine)
            #:catalog-ready? (engine-catalog-ready? engine)))
         ;; Hits were upserted into the persistent index by the search; a
         ;; nudge makes the host re-run the open query, which now answers
         ;; from the catalog in milliseconds.
         (when (pair? (file-search-result-hits search))
           ((engine-file-catalog-nudge engine))))
       (loop!)]
      [else
       ;; Retire unless a newer request re-armed this worker between the
       ;; read and the lock; the lock makes schedule and retire atomic.
       (define again?
         (call-with-semaphore
          (engine-file-catalog-lock engine)
          (lambda ()
            (if (unbox pending)
                #t
                (begin (when (eq? (unbox slot) worker)
                         (set-box! slot #f))
                       #f)))))
       (when again? (loop!))])))

;; Prepared application rows: the fuzzy fields are immutable per rebuild,
;; so pre-join the keywords once instead of on every keystroke for every
;; application. Each entry is a vector
;; (id name path keywords-joined icon weighted-search-fields).
;; The icon token stays part of the 8-column result-row contract: Linux
;; consumes a freedesktop Icon name or path; macOS/Windows use native file APIs.
(define (prepare-app-rows index)
  (for/list ([app (in-list (hash-values index))])
    (define name (application-name app))
    (define path (application-path app))
    (define keywords (string-join (application-keywords app) " "))
    (vector (application-id app)
            name
            path
            keywords
            (application-icon app)
            (search-fields-with-pinyin
             (list (cons 1.0 name)
                   (cons 0.7 keywords)
                   (cons 0.4 path))))))

;; Cheap first-character prefilter: a subsequence match must start
;; somewhere, so the query's first character has to appear (case-folded) in
;; one of the fields. Rejecting here avoids the per-field cons allocation in
;; fuzzy-score-fields for the vast majority of candidates on big indexes.
(define (row-matches-first-char? row ch)
  (define (contains? s)
    (let loop ([i (sub1 (string-length s))])
      (and (>= i 0)
           (or (char=? (char-downcase (string-ref s i)) ch)
               (loop (sub1 i))))))
  (for/or ([field (in-list (vector-ref row 5))])
    (contains? (cdr field))))


(define (result->row r)
  (list (result-id r) (result-title r) (result-subtitle r) (result-kind r)
        (result-arg r) (result-icon r) (result-hint r) (result-badge r)))

;; ---- hit highlighting + sensitive rows (design v2 invariants 6, 9) -------
;;
;; Providers decide inclusion with their own weighted fields (keywords,
;; paths, pinyin), so a re-run of the same greedy matcher over the row's
;; own title/subtitle marks the field the query visibly matched. Rows that
;; matched only via keywords/path appear unhighlighted — a hit that is not
;; visible beats a wrong highlight.

(define (indices->ranges idxs)
  ;; Merge consecutive indices into (start . length) runs.
  (let loop ([xs (sort idxs <)] [acc '()])
    (if (null? xs)
        (reverse acc)
        (let ([start (car xs)])
          (let run ([rest (cdr xs)] [last start])
            (cond
              [(and (pair? rest) (= (car rest) (add1 last)))
               (run (cdr rest) (car rest))]
              [else (loop rest (cons (cons start (add1 (- last start))) acc))]))))))

(define (ranges->meta ranges)
  (string-join (for/list ([r (in-list ranges)])
                 (format "~a-~a" (car r) (cdr r)))
               ","))

(define (field-offsets query text)
  (define trimmed (string-trim query))
  (if (zero? (string-length trimmed))
      '()
      (let loop ([terms (string-split trimmed)] [acc '()])
        (if (null? terms)
            acc
            (let ([m (fuzzy-match-offsets (car terms) text)])
              (loop (cdr terms) (if m (append acc m) acc)))))))

(define (row-meta engine query r)
  (define parts '())
  (define title-ranges (indices->ranges (field-offsets query (result-title r))))
  (define subtitle-ranges
    (indices->ranges (field-offsets query (result-subtitle r))))
  (when (pair? title-ranges)
    (set! parts (cons (string-append "t:" (ranges->meta title-ranges)) parts)))
  (when (pair? subtitle-ranges)
    (set! parts (cons (string-append "s:" (ranges->meta subtitle-ranges)) parts)))
  (when (and (string=? (result-kind r) "Clipboard")
             (engine-pref-boolean engine 'clipboard-mask-sensitive #t)
             (engine-clipboard engine)
             (let ([item (clipboard-item-ref (engine-clipboard engine)
                                             (result-arg r))])
               (and item (clipboard-item-sensitive? item))))
    (set! parts (cons "x:sensitive" parts)))
  (if (null? parts)
      ""
      (string-join (reverse parts) ";")))

;; ---- recents ------------------------------------------------------------

(define recents-max-entries 500)

;; Historical recents stored action arguments verbatim. URLs, clipboard text,
;; snippet bodies and plugin arguments can contain tokens or passwords, and
;; per-command sensitivity metadata is not yet available (#96). Only record
;; stable launcher identities until a privacy-aware history schema ships.
(define (recordable-recent-action? id)
  (or (member id '("app.launch" "sys.run"))
      (string-prefix? id "win.")))

(define (safe-recents-key? key)
  (and (string? key)
       (let ([parts (string-split key "\u0000" #:trim? #f)])
         (and (= (length parts) 2)
              (recordable-recent-action? (car parts))))))

(define (valid-recent-entry? entry)
  (and (hash? entry)
       (safe-recents-key? (hash-ref entry 'key #f))
       (exact-nonnegative-integer? (hash-ref entry 'count #f))
       (real? (hash-ref entry 'ts #f))))

(define (load-recents path)
  (define raw (read-json-file path '()))
  (if (list? raw)
      (let ([clean (filter valid-recent-entry? raw)])
        ;; Clean up legacy raw payloads on startup. In read-only environments
        ;; keep the sanitized in-memory view even when cleanup cannot persist.
        (when (< (length clean) (length raw))
          (with-handlers ([exn:fail? (lambda (_) (void))])
            (write-json-atomic! path clean)))
        (for/hash ([entry (in-list clean)])
          (values (hash-ref entry 'key)
                  (cons (hash-ref entry 'count) (hash-ref entry 'ts)))))
      (hash)))

(define (recents-key id arg)
  (and (recordable-recent-action? id)
       (string-append id "\u0000" arg)))

(define (recents-boost engine id arg)
  (define key (recents-key id arg))
  (define entry
    (and key
         (engine-pref-boolean engine 'keep-history #t)
         (hash-ref (engine-recents engine) key #f)))
  (if entry
      (let* ([count (car entry)]
             [age-ms (- (current-inexact-milliseconds) (cdr entry))]
             [recency (cond [(< age-ms (* 24 3600 1000)) 1.0]
                            [(< age-ms (* 7 24 3600 1000)) 0.7]
                            [else 0.4])])
        (exact-floor (* (min 150 (* 25 (min 6 count))) recency)))
      0))

;; The Privacy settings page can switch launch history off or clear it:
;; ranking then runs without the recents boost, and the file goes away.
(define (engine-clear-history! engine)
  (set-engine-recents! engine (hash))
  (with-handlers ([exn:fail? void])
    (when (file-exists? (engine-recents-path engine))
      (delete-file (engine-recents-path engine)))))

(define (engine-record-use! engine id arg)
  (define key
    (and (engine-pref-boolean engine 'keep-history #t) (recents-key id arg)))
  (when (and (not (engine-pref-boolean engine 'keep-history #t))
             (> (hash-count (engine-recents engine)) 0))
    (engine-clear-history! engine))
  (when key
    (call-with-semaphore
     (engine-recents-lock engine)
     (lambda ()
       (define table (engine-recents engine))
     (define previous (hash-ref table key (cons 0 0)))
     (define next (cons (add1 (car previous)) (current-inexact-milliseconds)))
     (define updated (hash-set table key next))
     ;; Bound the table: drop the least recently used entries beyond the cap.
     (set-engine-recents!
      engine
      (if (<= (hash-count updated) recents-max-entries)
          updated
          (for/hash ([entry (in-list (take (sort (hash->list updated)
                                                 >
                                                 #:key (lambda (e) (cdr (cdr e))))
                                           recents-max-entries))])
            (values (car entry) (cdr entry)))))
     (write-json-atomic!
      (engine-recents-path engine)
      (for/list ([entry (in-list (hash->list (engine-recents engine)))])
        (hasheq 'key (car entry)
                'count (car (cdr entry))
                'ts (cdr (cdr entry)))))))))

;; ---- providers ----------------------------------------------------------

(define (apps-provider engine)
  ;; Prepared rows are generated by engine-rebuild-index!; tests that inject
  ;; an index directly get the same lazily built cache on first search.
  (define rows
    (or (engine-apps-prepared engine)
        (let ([prepared (prepare-app-rows (engine-apps-index engine))])
          (set-engine-apps-prepared! engine prepared)
          prepared)))
  (define hidden
    (list->set (map string-downcase (engine-hidden-app-names engine))))
  (define visible
    (filter (lambda (r) (not (set-member? hidden (string-downcase (vector-ref r 1)))))
            rows))
  (define sorted-rows
    (sort visible string<? #:key (lambda (r) (vector-ref r 1))))
  (lambda (query)
    (define q0
      (and (> (string-length query) 0)
           (char-downcase (string-ref query 0))))
    (if (zero? (string-length query))
        (let ([top (take sorted-rows (min 9 (length sorted-rows)))])
          (for/list ([row (in-list top)])
            (result "app.launch" (vector-ref row 1)
                    (vector-ref row 2) "Application"
                    (vector-ref row 0) (vector-ref row 4) "" ""
                    (vector-ref row 3)
                    100)))
        (for/list ([row (in-list visible)]
                   #:when (row-matches-first-char? row q0))
          (define score
            (fuzzy-score-fields query (vector-ref row 5)))
          (and score
               (result "app.launch" (vector-ref row 1)
                       (vector-ref row 2) "Application"
                       (vector-ref row 0) (vector-ref row 4) "" ""
                       (vector-ref row 3)
                       (+ score 100)))))))

(define (calc-looks-like-expression? query)
  (and (regexp-match? #px"[-+(0-9.]" query)
       (regexp-match? #px"[0-9]" query)))

(define (calc-provider engine)
  (lambda (query)
    (if (or (zero? (string-length query))
            (not (calc-looks-like-expression? query))
            ;; The Calculator settings page can switch inline arithmetic off.
            (not (engine-pref-boolean engine 'calc-enabled #t)))
        '()
        (with-handlers ([exn:calc? (lambda (_) '())])
          (define answer (calculate-display query))
          ;; "expression" copies `12*12 = 144`; the default copies 144.
          (define copy
            (if (eq? (engine-pref engine 'calc-copy-format) 'expression)
                (format "~a = ~a" query answer)
                answer))
          (list (result "calc.copy" answer query "Calculator" copy
                        "calculator" "" "Copy" "" 140))))))

;; Inline date/unit/currency answers share the Calculator kind and the
;; calc.copy action so every host renders and copies them like arithmetic
;; (convert.rkt returns plain title/subtitle pairs; the result struct and
;; the wire stay here). They follow the same on/off switch.
(define (convert-provider engine)
  (if (not (engine-pref-boolean engine 'calc-enabled #t))
      (lambda (_query) '())
      (lambda (query)
        (for/list ([pair (in-list (convert-row-data query))])
          (result "calc.copy" (car pair) (cdr pair) "Calculator" (car pair)
                  "calculator" "" "Copy" "" 130)))))

(define clipboard-history-queries
  '("clip" "clipboard" "clipboard history" "剪贴板" "剪贴板历史"))

(define (clipboard-message-row title subtitle badge)
  (result "noop" title subtitle "Clipboard" "" "clipboard" "" badge
          "clipboard clip history 剪贴板" 650))

(define (clipboard-provider engine)
  (define store (engine-clipboard engine))
  (lambda (query)
    (define history-query?
      (member (string-downcase (string-trim query)) clipboard-history-queries))
    (cond
      [(not store)
       (if history-query?
           (list (clipboard-message-row
                  "Clipboard history is disabled"
                  "enable clipboard-enabled in Settings to start recording"
                  "Disabled"))
           '())]
      [else
       (define items
         (cond
           [(zero? (string-length query)) (clipboard-list store 6)]
           [history-query? (clipboard-list store 25)]
           [else (clipboard-search store query)]))
       (if (and history-query? (null? items))
           (list (clipboard-message-row
                  "Clipboard history is empty"
                  "copy some text, then type clip again"
                  "Empty"))
           (for/list ([item (in-list items)])
             ;; Sensitive rows travel masked unless the user turned masking
             ;; off on the Clipboard settings page: the raw text stays in
             ;; the store, reaches the UI only through clipboard-reveal,
             ;; and is never logged or synced (design v2 invariant 9).
             (define masked?
               (and (clipboard-item-sensitive? item)
                    (engine-pref-boolean engine 'clipboard-mask-sensitive #t)))
             (define preview
               (let ([text (string-replace (clipboard-item-text item) "\n" " ")])
                 (cond
                   [masked? (mask-sensitive-preview text)]
                   [(> (string-length text) 120)
                    (string-append (substring text 0 120) "…")]
                   [else text])))
             (result "clip.paste" preview
                     (format "~a · pinned: ~a"
                             (clipboard-item-id item)
                             (if (clipboard-item-pinned? item) "yes" "no"))
                     "Clipboard"
                     (clipboard-item-id item) "clipboard" "" ""
                     (clipboard-item-text item)
                     (if history-query? 650
                         (if (zero? (string-length query)) 60 80)))))])))

(define (snippets-provider engine)
  (define store (engine-snippets engine))
  (if store
      (lambda (query)
        (cond
          ;; The store's own name lists everything — the discoverable
          ;; entry when no snippet name matches the query yet.
          [(member (string-downcase query) '("snippets" "snippet" "snip"))
           (for/list ([s (in-list (snippet-list store))])
             (snippet-row s 110))]
          [else
           (for/list ([s (in-list (snippet-search store query))])
             (snippet-row s (if (zero? (string-length query)) 60 85)))]))
      (lambda (query) '())))

(define (snippet-row s priority)
  (result "snip.copy" (snippet-name s)
          (snippet-keyword s) "Snippet"
          (snippet-id s) "snippet" "" ""
          (string-append (snippet-name s) " " (snippet-keyword s) " " (snippet-text s))
          priority))

(define (web-provider engine)
  (lambda (query)
    (if (zero? (string-length query))
        '()
        (let ([target (web-search-row-target query)])
          (if target
              (let* ([prefix (car target)]
                     [url (cdr target)]
                     [label
                      (cond
                        [(string=? prefix "web") (format "Search the web for “~a”" query)]
                        [else (format "Search: ~a" url)])])
                (list (result "web.open" label url "Web Search" url "globe" "" ""
                              "" (if (string=? prefix "web") 15 90))))
              '())))))

(define (system-provider engine)
  (if (not (engine-pref-boolean engine 'system-enabled #t))
      (lambda (_query) '())
      (lambda (query)
        (for/list ([cmd (in-list (engine-syscmds engine))])
          (define id (string-append "sys.run:" (system-command-name cmd)))
          (define score
            (if (zero? (string-length query))
                50
                (fuzzy-score-fields query (list (cons 1.0 (system-command-name cmd))))))
          (and score
               (result "sys.run" (system-command-name cmd)
                       "System command" "System"
                       (system-command-name cmd) "system" "" ""
                       (with-alias engine id "")
                       (+ score 50 (alias-boost engine id query))))))))

;; Per-command aliases (#48) join the row's ranking fields: the alias is
;; the user's own shorthand for the command, so it ranks with the title.
(define (with-alias engine action-id keywords)
  (define alias (binding-alias-for (engine-bindings engine) action-id))
  (if alias (string-append keywords " " alias) keywords))

;; A query that prefixes the alias is deliberate intent ("lh" for Left
;; Half): the row outranks even exact app-name matches, which is the #48
;; acceptance. Long accidental prefixes never trigger — the alias must
;; still start with what the user typed.
(define (alias-boost engine action-id query)
  (define alias (binding-alias-for (engine-bindings engine) action-id))
  (if (and alias
           (>= (string-length alias) (string-length query))
           (string-prefix? alias (string-downcase query)))
      200
      0))

(define (plugins-provider engine)
  (define manager (engine-plugins engine))
  (if manager
      (lambda (query)
        (for/list ([row (in-list (plugin-manager-query manager query))])
          ;; FPP2 results may ask for the detail view: Enter on those rows
          ;; routes to plugin-detail (the host then fetches the detail
          ;; payload); everything else keeps FPP1 run semantics.
          (result (if (list-ref row 5)
                      (string-append "plugin-detail:" (list-ref row 4))
                      (string-append "plugin:" (list-ref row 4)))
                  (list-ref row 0)
                  (list-ref row 1)
                  "Plugin"
                  (list-ref row 2)
                  (list-ref row 3)
                  "" ""
                  (list-ref row 0)
                  70)))
      (lambda (query) '())))

;; ---- quicklinks ----------------------------------------------------------

;; A keyword claim (`yt nature`) outranks everything but apps; a fuzzy
;; match participates quietly like snippets do.
(define (quicklinks-provider engine)
  (define store (engine-quicklinks engine))
  (if store
      (lambda (query)
        (define claimed (link-by-keyword store query))
        (if claimed
            (let* ([link (car claimed)]
                   [text (cdr claimed)]
                   [template? (string-contains? (quicklink-url link) "{query}")])
              (list
               (result "link.open"
                       (if template?
                           (format "Search ~a: ~a" (quicklink-name link) text)
                           (format "Open ~a" (quicklink-name link)))
                       (quicklink-url link)
                       "Quicklink"
                       (expand-link-url link text)
                       "link" "" ""
                       (string-append (quicklink-name link) " " (quicklink-keyword link))
                       95)))
            (if (member (string-downcase query) '("quicklinks" "links"))
                (for/list ([l (in-list (link-list store))])
                  (result "link.delete" (format "Delete ~a" (quicklink-name l))
                          (quicklink-url l)
                          "Quicklink"
                          (quicklink-id l) "link" "" "Delete"
                          (string-append (quicklink-name l) " delete quicklink")
                          120))
                (for/list ([l (in-list (link-search store query))]
                           #:unless (zero? (string-length query)))
                  (define template? (string-contains? (quicklink-url l) "{query}"))
                  (result "link.open"
                          (if template?
                              (format "Search ~a: ~a" (quicklink-name l) query)
                              (format "Open ~a" (quicklink-name l)))
                          (quicklink-url l)
                          "Quicklink"
                          (expand-link-url l query)
                          "link" "" ""
                          (string-append (quicklink-name l) " " (quicklink-keyword l))
                          45)))))
      (lambda (query) '())))

;; `add link <keyword> <url> <name…>` offers a one-line create row; the
;; packed payload (keyword, url, name) travels in the arg.
(define add-link-prefix "add link ")

(define (add-link-provider engine)
  (define store (engine-quicklinks engine))
  (if store
      (lambda (query)
        (if (string-prefix? (string-downcase query) add-link-prefix)
            (let ([parts (string-split (substring query (string-length add-link-prefix)) " "
                                       #:trim? #f)])
              (if (or (< (length parts) 2)
                      (let ([kw (car parts)] [url (cadr parts)])
                        (or (string=? (string-trim kw) "")
                            (not (string-contains? url ".")))))
                  (list (result "noop"
                                "Add a quicklink"
                                "add link <keyword> <url> [name] · {query} in the URL is the search text"
                                "Quicklink" "" "link" "" "" "" 120))
                  (let* ([kw (string-trim (car parts))]
                         [url (string-trim (cadr parts))]
                         [name (string-trim (string-join (cddr parts) " "))]
                         [display (if (non-empty-string? name) name kw)])
                    (list
                     (result "link.save"
                             (format "Create quicklink: ~a → ~a" display url)
                             (if (non-empty-string? name)
                                 (format "↵ saves; keyword ~a" kw)
                                 "↵ saves")
                             "Quicklink"
                             (string-append kw "\u001F" url "\u001F" display)
                             "link" "" "Create"
                             (string-append "add quicklink " kw)
                             120)))))
            '()))
      (lambda (query) '())))

;; `add snippet <keyword> <text…>` mirrors the quicklink one-liner: the
;; keyword becomes the snippet's name and its claim, the text is the rest
;; of the line (spaces allowed). The packed payload travels in the arg.
;; The prefix match keeps no trailing space so the syntax hint appears as
;; soon as the user types "add snippet".
(define add-snippet-prefix "add snippet")

(define (add-snippet-provider engine)
  (define store (engine-snippets engine))
  (if store
      (lambda (query)
        (if (string-prefix? (string-downcase query) add-snippet-prefix)
            (let* ([rest (regexp-replace #px"^\\s+" (substring query (string-length add-snippet-prefix)) "")]
                   [parts (string-split rest " " #:trim? #f)])
              (if (or (< (length parts) 2)
                      (string=? (string-trim (car parts)) ""))
                  (list (result "noop"
                                "Add a snippet"
                                "add snippet <keyword> <text…> · the keyword claims it, ↵ saves"
                                "Snippet" "" "snippet" "" "" "" 120))
                  (let* ([kw (string-trim (car parts))]
                         [text (string-trim (string-join (cdr parts) " "))]
                         [preview
                          (let ([one-line (string-replace text "\n" " ")])
                            (if (> (string-length one-line) 80)
                                (string-append (substring one-line 0 80) "…")
                                one-line))])
                    (list
                     (result "snippet.save"
                             (format "Create snippet: ~a" kw)
                             (format "↵ saves · ~a" preview)
                             "Snippet"
                             (string-append kw "\u001F" text)
                             "snippet" "" "Create"
                             (string-append "add snippet " kw)
                             120)))))
            '()))
      (lambda (query) '())))


;; A deliberately explicit file path: neither operation silently reads from
;; or overwrites a default location. Rows only appear for the exact grammar.
(define (snippet-transfer-provider engine)
  (if (engine-snippets engine)
      (lambda (query)
        (define lowered (string-downcase query))
        (for/list ([entry (in-list
                           '(("export snippets" "snip.export" "Export snippets")
                             ("import snippets" "snip.import" "Import snippets")))]
                   #:when (or (string=? lowered (car entry))
                              (string-prefix? lowered
                                              (string-append (car entry) " "))))
          (define path (string-trim (substring query (string-length (car entry)))))
          (result (if (string=? path "") "noop" (cadr entry))
                  (caddr entry)
                  (if (string=? path "")
                      (format "~a <file.json> · enter a local path" (car entry))
                      (format "↵ ~a" path))
                  "Snippet" path "snippet" "" (if (string=? path "") "" "File")
                  (car entry) 150)))
      (lambda (query) '())))

;; ---- window management ---------------------------------------------------
;;
;; Rows only rank; execution is the host's (it can see other apps'
;; windows, the backend cannot). engine-run returns the "delegated" status
;; and the host maps the action id to a native window command.

(define window-commands
  '(("win.left" "Left Half" "window left half tile")
    ("win.right" "Right Half" "window right half tile")
    ("win.maximize" "Maximize" "window maximize full")
    ("win.almost-max" "Almost Maximize" "window almost maximize large")
    ("win.center" "Center" "window center move")
    ("win.restore" "Restore" "window restore undo")))

(define find-file-prefix "find ")
(define file-index-status-queries '("file index" "file search status"))

;; ---- live filesystem watching (issue #99 slice 1) --------------------
;;
;; After the catalog's first scan completes, one OS watcher per root feeds
;; changed paths into a coalescer: directories accumulate for up to 400 ms,
;; then each is re-listed and reconciled into the persistent index, and the
;; search-revision nudge makes open queries repaint. Events may be
;; duplicated or lost (overflow); the reconcile is idempotent and the next
;; full scan heals whatever slipped through. On platforms without a
;; watcher implementation the coalescer never starts and behavior is
;; exactly the pre-#99 once-per-process scan.

(define (parent-directory-of path-string)
  (define-values (base _name _dir?)
    (split-path (if (string? path-string)
                    (string->path path-string)
                    path-string)))
  (and (path? base) (path->string base)))

(define (engine-start-live-watcher! engine worker)
  (define pending (make-hash)) ; dir-string -> #t
  ;; Dirs to re-reconcile after delays (see the flusher): a Windows
  ;; delete notification fires while the file may still sit in
  ;; delete-pending state (another process — antivirus, an indexer —
  ;; holds a handle), so the immediate reconcile sees it still listed
  ;; and cannot prune; when the handle finally releases the file
  ;; vanishes WITHOUT a second notification, and only these deferred
  ;; re-checks catch the vanish. Several deadlines per dir (2/4/6/8 s)
  ;; span the pending window; each fires one reconcile.
  (define recheck (make-hash)) ; dir-string -> (listof due-ms)
  (define flush-sem (make-semaphore 0))
  (define stop-box (box #f))
  (define watchers
    (for/list ([root (in-list (engine-file-catalog-roots engine))])
      (start-fs-watch! root
                       (lambda (changed-paths)
                         (for ([p (in-list changed-paths)])
                           (define dir (parent-directory-of p))
                           (when dir (hash-set! pending dir #t)))
                         (semaphore-post flush-sem))
                       (lambda (_root)
                         ;; Kernel buffer overflow: slice 1 notes the miss
                         ;; honestly; the next full scan (next app start)
                         ;; heals it. #99 tracks the rescan fast-path.
                         (void)))))
  (cond
    [(null? watchers) (void)]
    [else
     ;; Arm-reconcile: changes made between the scan's completion and
     ;; the watcher's first pending read are invisible to the watcher —
     ;; reconcile every root once so the armed watcher starts from the
     ;; current disk state (closes the ready→armed race). Roots here
     ;; are the long-name-normalized forms (see the worker startup).
     (for ([root (in-list (engine-file-catalog-roots engine))])
       (with-handlers ([exn:fail? (lambda (_) (void))])
         (reconcile-directory-in-catalog! worker root)))
     (define flusher
       (thread
        (lambda ()
          (define (reconcile! d)
            (with-handlers ([exn:fail? (lambda (_) (void))])
              (reconcile-directory-in-catalog! worker d)))
          (let loop ()
            (sync/timeout 0.4 flush-sem)
            (cond
              [(unbox stop-box) (void)]
              [else
               ;; Due deferred re-checks first (delete-pending window,
               ;; see `recheck` above). Future deadlines stay scheduled.
               (define now (current-inexact-milliseconds))
               (define due-rows
                 (for/list ([(d deadlines) (in-hash recheck)])
                   (let-values (((due future)
                                 (partition (lambda (ms) (<= ms now))
                                            deadlines)))
                     (and (pair? due) (cons d due)))))
               (define due
                 (filter values due-rows))
               (for ([row (in-list due)])
                 (define d (car row))
                 (if (null? (cdr row))
                     (hash-remove! recheck d)
                     (hash-set! recheck d (cdr row)))
                 (reconcile! d))
               (when (and (pair? due)
                          (engine-file-catalog-nudge engine))
                 ((engine-file-catalog-nudge engine)))
               ;; Then the fresh batch.
               (define dirs
                 (for/list ([(d _) (in-hash pending)]) d))
               (hash-clear! pending)
               (for ([d (in-list dirs)])
                 (reconcile! d)
                 ;; Schedule the delete-pending re-checks: one reconcile
                 ;; at 2/4/6/8 s, spanning a typical pending window.
                 (define now (current-inexact-milliseconds))
                 (hash-set! recheck d
                            (for/list ((delay-ms (in-list '(2000 4000 6000 8000))))
                              (+ now delay-ms))))
               (when (and (pair? dirs)
                          (engine-file-catalog-nudge engine))
                 ((engine-file-catalog-nudge engine)))
               (loop)])))))
     (set-engine-file-catalog-live!
      engine
      (list watchers pending recheck flush-sem stop-box flusher))]))

(define (engine-stop-live-watcher! engine)
  (define live (engine-file-catalog-live engine))
  (when live
    (match-let ([(list watchers pending recheck flush-sem stop-box flusher)
                 live])
      (set-box! stop-box #t)
      (for ([w (in-list watchers)])
        (stop-fs-watch! w))
      (semaphore-post flush-sem)
      ;; The flusher exits within one 400 ms tick; joining here keeps
      ;; engine-stop! deterministic without watching for races.
      (sync/timeout 1 flusher)
      (set-engine-file-catalog-live! engine #f))))

(define (engine-start-file-catalog! engine)
  (when (and (engine-file-index-path engine)
             (pair? (engine-file-catalog-roots engine)))
    (call-with-semaphore
     (engine-file-catalog-lock engine)
     (lambda ()
       (unless (engine-file-catalog-worker engine)
         (define worker
           (start-file-catalog! (engine-file-index-path engine)
                                (engine-file-catalog-roots engine)
                                #:on-progress (engine-file-catalog-nudge engine)))
         (set-engine-file-catalog-worker! engine worker)
         ;; Watcher arming is deferred (issue #99): on the packaged
         ;; embedded runtime the armed watchers publish but never
         ;; reconcile — filesystem events stop flowing into the catalog
         ;; (verified on a clean Windows VM: catalog ready, new files in
         ;; watched roots never land). The same code reconciles fine
         ;; under plain racket.exe CI, so the delta is the embedded
         ;; runtime, and it stays under investigation; the fs-watch
         ;; suite and this machinery stay in the tree for it. Scanning
         ;; behavior is the proven 0.16.x model: once per process, on
         ;; the first find query.
         (void))))))

(define (engine-file-catalog-status engine)
  (define worker (engine-file-catalog-worker engine))
  (if worker
      (file-catalog-current-status worker)
      (file-catalog-status 'idle 0 0
                           (length (engine-file-catalog-roots engine)) #f)))

;; The Windows host runs the filesystem watchers natively (its own threads,
;; outside the embedded runtime — see the packaged-runtime investigation,
;; issue #211) and forwards changed directories here over RVT1. Reconciles
;; the directory into the persistent catalog and nudges open queries.
;; Returns "reconciled", "outside" (not under any scanned root), or
;; "no-catalog" (the catalog has not been started yet). Errors degrade to
;; "error"; the catalog write itself is idempotent.
(define (engine-reconcile-directory! engine directory)
  (define worker (engine-file-catalog-worker engine))
  (cond
    [(not worker) "no-catalog"]
    [else
     (define outcome
       (with-handlers ([exn:fail? (lambda (_) "error")])
         (if (reconcile-directory-in-catalog! worker directory)
             "reconciled"
             "outside")))
     (when (string=? outcome "reconciled")
       (engine-file-catalog-nudge engine))
     outcome]))

;; True once the catalog's scan has finished (the watcher keeps it live
;; from there): find queries may answer from the catalog alone instead
;; of spawning the platform search tool per keystroke.
(define (engine-catalog-ready? engine)
  (memq (file-catalog-status-state (engine-file-catalog-status engine))
        '(ready partial)))

(define (engine-stop! engine)
  ;; Stop the background platform pass first: its custodian owns the
  ;; PowerShell child, and a pass that completes after the engine stopped
  ;; would upsert into an index the shutdown is about to delete.
  (engine-stop-file-platform! engine)
  ;; Stop the worker first: its cancel semaphore doubles as the
  ;; arming thread's stop signal — the arm thread then skips the
  ;; armed reconcile (which would open the index DB after everything
  ;; else stopped, and on Windows after the caller deleted the temp
  ;; tree, recreating then leaking the file). Join it briefly, kill
  ;; as a last resort, then stop the watcher and the worker finishes
  ;; disconnecting.
  (define worker (engine-file-catalog-worker engine))
  (when worker (stop-file-catalog! worker))
  (define arm (engine-catalog-arm-thread engine))
  (when (and arm (not (thread-dead? arm)))
    ;; Signal first: the arm thread skips arming after a stop, so it
    ;; cannot open the index DB past this point.
    (when (engine-catalog-arm-stop engine)
      (set-box! (engine-catalog-arm-stop engine) #t))
    (sync/timeout 2 (thread-dead-evt arm))
    (when (not (thread-dead? arm)) (kill-thread arm)))
  (engine-stop-live-watcher! engine)
  (void))

(define (file-index-status-row engine)
  (define status (engine-file-catalog-status engine))
  (define state (file-catalog-status-state status))
  (define indexed (file-catalog-status-indexed status))
  (define completed (file-catalog-status-roots-completed status))
  (define total (file-catalog-status-roots-total status))
  (result
   "noop"
   (case state
     [(idle) "File index is ready to start"]
     [(starting) "Starting the local file index…"]
     [(scanning) (format "Indexing files… ~a found" indexed)]
     [(ready) (format "File index ready · ~a files scanned" indexed)]
     [(partial) (format "File index partially ready · ~a files scanned" indexed)]
     [(cancelled) "File indexing stopped"]
     [else "File index needs attention"])
   (case state
     [(idle) "run find <query> to index your folders and fixed drives in the background"]
     [(starting scanning) (format "~a of ~a search roots complete" completed total)]
     [(ready) (format "~a search roots complete · the live catalog answers instantly; OS-managed trees stay on the OS index" completed)]
     [(partial) "some folders could not be read; existing entries were preserved and platform search fills the gaps"]
     [(cancelled) "the next app session can rebuild the local catalog"]
     [else "the platform search remains available; restart Fulcrum to retry the local catalog"])
   "File" "" "doc" "" (symbol->string state)
   "file index search status catalog"
   120))

;; A platform search with zero hits cannot prove nonexistence. The local
;; catalog may still be building on first use, and the system index only
;; covers selected locations. Surface honest progress/coverage information.
(define (file-search-empty-row engine)
  (define state (file-catalog-status-state (engine-file-catalog-status engine)))
  (if (member state '(starting scanning))
      (file-index-status-row engine)
      (result
       "noop"
       "No matching files in searched locations"
       "Coverage: your folders, fixed drives, the OS index and ready mapped drives; type file index for status"
       "File" "" "doc" "" "Partial scope"
       "find file search empty index scope"
       85)))

;; Windows paints a catalog miss at once and keeps searching in the
;; background (see file-platform-debounce-seconds): the row names that
;; honestly instead of claiming the search is over.
(define (file-search-pending-row)
  (result
   "noop"
   "No matching files yet"
   "Still searching the OS index and mapped drives — matching files appear here when found"
   "File" "" "doc" "" "Searching"
   "find file search pending"
   85))

;; `find <query>` claims file search. All three platforms have a real
;; provider (files.rkt); the honest row below appears only when the
;; platform's search tool is missing entirely, naming what would restore it.
(define (files-provider engine)
  ;; The settings page can switch this surface off; an off provider
  ;; answers nothing instead of building rows that are dropped.
  (if (engine-pref-boolean engine 'files-in-launcher #t)
      (files-provider* engine)
      (lambda (_query) '())))
(define (files-provider* engine)
  (lambda (query)
    (define lowered (string-downcase query))
    (cond
      [(member lowered file-index-status-queries)
       (list (file-index-status-row engine))]
      [(not (string-prefix? lowered find-file-prefix)) '()]
      [else
       (let ([text (string-trim (substring query (string-length find-file-prefix)))])
         (if (zero? (string-length text))
             '()
             (let ()
               (engine-start-file-catalog! engine)
               ;; Windows answers from the catalog alone; the platform
               ;; stage is the engine's background pass (never the critical
               ;; path). mdfind/locate stay synchronous: milliseconds.
               (define background? (eq? (engine-file-search-os engine) 'windows))
               (define search
                 ((engine-file-platform-search engine)
                  text
                  8
                  #:os (engine-file-search-os engine)
                  #:index-path (engine-file-index-path engine)
                  #:catalog-ready? (engine-catalog-ready? engine)
                  #:platform-stage? (not background?)))
               ;; A full catalog page needs nothing else. A miss or a thin
               ;; page gets the background pass — for text of two
               ;; characters or more; a one-character wildcard crawl over
               ;; mapped drives finds noise and costs seconds of disk.
               (when (and background?
                          (>= (string-length text) 2)
                          (memq (file-search-result-status search) '(ok deferred))
                          (< (length (file-search-result-hits search)) 8))
                 (engine-schedule-file-platform! engine text))
               (case (file-search-result-status search)
                 [(ok)
                  (let ([hits (file-search-result-hits search)])
                    (if (null? hits)
                        (list (file-search-empty-row engine))
                        (for/list ([hit (in-list hits)])
                          (result "file.open" (car hit)
                                  (cdr hit) "File"
                                  (cdr hit) "doc" "" ""
                                  (car hit)
                                  85))))]
                 [(deferred)
                  ;; A catalog miss on Windows while the background pass
                  ;; runs; once the scan is under way the progress row is
                  ;; the more useful message.
                  (if (member (file-catalog-status-state
                               (engine-file-catalog-status engine))
                              '(starting scanning))
                      (list (file-index-status-row engine))
                      (list (file-search-pending-row)))]
                 [(index-error)
                    (list
                     (result "noop"
                             "Local file index cannot be read"
                             "The filename cache is inaccessible or could not be recovered; check file index, storage permissions and disk health"
                             "File" "" "doc" "" "Index error"
                             "find file search index error"
                             85))]
                   [(timeout)
                    (list
                     (result "noop"
                             "File search timed out"
                           (if (and (eq? (engine-file-search-os engine) 'unix)
                                    (eq? (file-search-result-backend search) 'find))
                               "the unindexed find fallback exceeded 3 seconds — install plocate for fast indexed search"
                               "the platform search tool did not respond within 9 seconds — try again")
                             "File" "" "doc" "" "Timed out"
                             "find file search timeout plocate"
                             85))]
                   ;; A same-query re-claim (the revision nudge) cancelled
                   ;; this search and its cache held nothing. Hosts
                   ;; generation-guard painting, so a superseded response
                   ;; never paints regardless; when this response IS the
                   ;; newest visible one, the honest coverage/progress row
                   ;; beats leaving the previous query's rows stuck.
                   [(cancelled) (list (file-search-empty-row engine))]
                   [else
                    (list
                     (result "noop"
                           (case (engine-file-search-os engine)
                             [(macosx) "File search needs mdfind (Spotlight CLI)"]
                             [(windows) "File search needs PowerShell"]
                             [else "File search needs locate or find — install plocate for indexed results"])
                           "no search tool on PATH — install one and this turns into real results"
                           "File" "" "doc" "" "Unavailable"
                           "find file search"
                           85))]))))])))

(define (window-provider engine)
  (if (not (engine-pref-boolean engine 'window-enabled #t))
      (lambda (_query) '())
      (lambda (query)
        (if (zero? (string-length query))
            '()
            (for/list ([entry (in-list window-commands)]
                       #:when (fuzzy-score-fields
                               query
                               (list (cons 1.0 (cadr entry))
                                     (cons 0.6 (caddr entry)))))
              (result (car entry) (cadr entry)
                      "Tile the frontmost window" "Window"
                      "" "window" "" ""
                      (with-alias engine (car entry) (caddr entry))
                      (+ 65 (alias-boost engine (car entry) query))))))))

;; Emoji search: inline results while typing (Raycast-style), Enter
;; pastes the character straight into the frontmost app through the same
;; host event a clipboard paste uses — or copies it when the Emoji &
;; Symbols settings page says so (the row id stays `emoji.paste`; the
;; action follows the preference). Keyword-free and cheap: the dataset
;; is a few hundred entries scanned per keystroke.
(define (emoji-provider engine)
  ;; The settings page can switch this surface off; an off provider
  ;; answers nothing instead of building rows that are dropped.
  (if (engine-pref-boolean engine 'emoji-enabled #t)
      (emoji-provider* engine)
      (lambda (_query) '())))
(define (emoji-provider* engine)
  (lambda (query)
    (define trimmed (string-trim query))
    (if (< (string-length trimmed) 2)
        '()
        (for/list ([hit (in-list (emoji-search trimmed 4))])
          (result "emoji.paste"
                  (format "~a ~a" (car hit) (cadr hit))
                  "Emoji · ↵ pastes into the frontmost app"
                  "Emoji"
                  (car hit) "emoji" "" ""
                  (string-append (cadr hit) " " (car hit))
                  45)))))

;; The plugin gallery rides the same row contract as everything else:
;; query "gallery"/"plugins" lists every first-party plugin (installed
;; rows uninstall, the rest install); any other query fuzzy-suggests
;; installs for the not-installed entries. Kind stays "Plugin" so hosts
;; render the plugin icon without per-host gallery work.
(define gallery-listing-words '("gallery" "plugins" "plugin"))

(define (gallery-row-for entry installed?)
  (cond
    [(and installed?
          (equal? (gallery-update-state (plugins-dir) entry) "update"))
     ;; The app ships newer plugin code than the installed copy.
     (result "gallery.update" (format "Update ~a" (gallery-entry-name entry))
             (format "v~a → v~a · select to overwrite the installed copy"
                     (or (gallery-installed-version (plugins-dir)
                                                    (gallery-entry-id entry))
                         "?")
                     (gallery-entry-version entry))
             "Plugin"
             (gallery-entry-id entry) "plugin" "" "Update"
             (string-append (gallery-entry-name entry) " update plugin gallery")
             125)]
    [installed?
     (result "gallery.uninstall" (gallery-entry-name entry)
             (format "v~a · installed — select to uninstall"
                     (gallery-entry-version entry))
             "Plugin"
             (gallery-entry-id entry) "plugin" "" "Installed"
             (string-append (gallery-entry-name entry) " uninstall remove plugin gallery")
             120)]
    [else
     (result "gallery.install" (format "Install ~a" (gallery-entry-name entry))
             (format "v~a · ~a" (gallery-entry-version entry)
                     (gallery-entry-description entry))
             "Plugin"
             (gallery-entry-id entry) "plugin" "" "Install"
             (string-append (gallery-entry-name entry) " install plugin gallery "
                            (gallery-entry-description entry))
             120)]))

(define (gallery-provider engine)
  (lambda (query)
    (if (or (not (engine-plugins engine))
            (zero? (string-length query)))
        '()
        (let ([catalog (gallery-catalog)])
          (if (member (string-downcase query) gallery-listing-words)
              (for/list ([entry (in-list catalog)])
                (gallery-row-for
                 entry
                 (gallery-entry-installed? (plugins-dir) entry)))
              (for/list ([entry (in-list catalog)]
                         #:when (let ([installed?
                                       (gallery-entry-installed?
                                        (plugins-dir) entry)])
                                  (and (not installed?)
                                       (fuzzy-score-fields
                                        query
                                        (list (cons 1.0 (gallery-entry-name entry))
                                              (cons 0.5 (gallery-entry-description entry)))))))
                (define row (gallery-row-for entry #f))
                (result (result-id row) (result-title row) (result-subtitle row)
                        (result-kind row) (result-arg row) (result-icon row)
                        (result-hint row) (result-badge row)
                        (result-keywords row)
                        (+ 20 (fuzzy-score-fields
                               query
                               (list (cons 1.0 (gallery-entry-name entry))
                                     (cons 0.5 (gallery-entry-description entry))))))))))))

;; --- secondary actions (the ⌘K panel) ---------------------------------------
;;
;; Providers declare per-row secondary actions as ordinary rows: the host
;; asks once (row-actions RPC), renders the list it gets back, and runs
;; selections through the same run-action path. No host hardcodes
;; behavior; an empty list means the panel offers nothing for that row.

(define (action-row id title badge arg)
  (result id title "" "Action" arg "" "" badge "" 200))

(define (clipboard-pin-label engine id)
  (define item (clipboard-item-ref (engine-clipboard engine) id))
  (if (and item (clipboard-item-pinned? item)) "Unpin" "Pin"))

(define/contract (engine-row-actions engine id arg)
  (-> engine? string? string? (listof (listof string?)))
  (define actions
    (cond
      [(string=? id "app.launch")
       (define app (hash-ref (engine-apps-index engine) arg #f))
       (if app
           (list (action-row "file.open" "Reveal in Finder" "Finder"
                             (application-path app))
                 (action-row "copy" "Copy path" "Copy"
                             (application-path app)))
           '())]
      ;; ↵ on a clipboard row does what the Clipboard settings page says
      ;; (paste by default); the panel keeps the other action for the times
      ;; the frontmost app is not where the text belongs.
      [(string=? id "clip.paste")
       (list (action-row (if (eq? (engine-pref engine 'clipboard-default-action) 'copy)
                            "clip.paste" "clip.copy")
                         (if (eq? (engine-pref engine 'clipboard-default-action) 'copy)
                            "Paste to frontmost" "Copy")
                         (if (eq? (engine-pref engine 'clipboard-default-action) 'copy)
                            "Paste" "Copy")
                         arg)
             (action-row "clip.pin"
                         (clipboard-pin-label engine arg) "Pin" arg)
             (action-row "clip.delete" "Delete entry" "Delete" arg))]
      [(string=? id "snip.copy")
       (list (action-row "snip.paste" "Paste to frontmost" "Paste" arg)
             (action-row "snip.delete" "Delete snippet" "Delete" arg))]
      [(string=? id "link.open")
       (list (action-row "copy" "Copy URL" "Copy" arg))]
      [(string=? id "file.open")
       (list (action-row "file.reveal" "Open containing folder" "Folder"
                         arg)
             (action-row "copy" "Copy path" "Copy" arg))]
      [(string=? id "web.open")
       (list (action-row "copy" "Copy URL" "Copy" arg))]
      [(string=? id "emoji.paste")
       (list (action-row "copy" "Copy emoji" "Copy" arg))]
      ;; FPP2 plugin results: the manager remembers each result's declared
      ;; actions (per-result wins over the command defaults) and whether
      ;; the row offered a detail view.
      [(or (string-prefix? id "plugin:") (string-prefix? id "plugin-detail:"))
       (define command-id
         (substring id (string-length (if (string-prefix? id "plugin-detail:")
                                          "plugin-detail:"
                                          "plugin:"))))
       (for/list ([action (in-list (plugin-manager-row-actions
                                    (engine-plugins engine) command-id arg))])
         (action-row (string-append "plugin-action:" command-id ":"
                                    (car action))
                     (cdr action)
                     "Run"
                     arg))]
      [else '()]))
  (map result->row actions))

;; ---- engine -------------------------------------------------------------

(define/contract (make-engine
                  #:clipboard-store [clipboard-store #f]
                  #:snippet-store [snippet-store #f]
                  #:quicklink-store [quicklink-store #f]
                  #:bindings-store [bindings-store #f]
                  #:workflow-store [workflow-store #f]
                  #:plugin-manager [plugin-manager #f]
                  #:max-results [max-results 12]
                  #:file-index-path [file-index-path #f]
                  #:file-catalog-roots [file-catalog-roots '()]
                  #:file-catalog-nudge [file-catalog-nudge void]
                  #:file-search-os [file-search-os (system-type 'os)]
                  #:file-platform-search [file-platform-search file-search/status]
                  #:pref-thunk [pref-thunk (lambda (_key) 'unset)]
                  #:hidden-apps-thunk [hidden-apps-thunk (lambda () '())])
  (->* (#:clipboard-store (or/c clipboard-store? #f)
        #:snippet-store (or/c snippet-store? #f)
        #:plugin-manager (or/c plugin-manager? #f))
       (#:quicklink-store (or/c quicklink-store? #f)
        #:bindings-store (or/c bindings-store? #f)
        #:workflow-store (or/c workflow-store? #f)
        #:max-results (and/c exact-integer? (>=/c 1) (<=/c 50))
        #:file-index-path (or/c path-string? #f)
        #:file-catalog-roots (listof path-string?)
        #:file-catalog-nudge (-> any)
        #:file-search-os (or/c 'windows 'macosx 'unix)
        #:file-platform-search
        (->* (string? exact-nonnegative-integer?)
             (#:os symbol?
              #:index-path (or/c path-string? #f)
              #:catalog-ready? boolean?
              #:platform-stage? boolean?)
             file-search-result?)
        #:pref-thunk (-> symbol? any/c)
        #:hidden-apps-thunk (-> list?))
       engine?)
  (engine (make-hash) #f
          clipboard-store
          snippet-store
          quicklink-store
          bindings-store
          plugin-manager
          (system-commands)
          (recents-path)
          (load-recents (recents-path))
          (make-semaphore 1)
          max-results
          file-index-path
          file-catalog-roots
          #f
          (make-semaphore 1)
          file-catalog-nudge
          #f
          #f
          (box #f)
          workflow-store
          file-search-os
          file-platform-search
          (box #f)
          pref-thunk
          hidden-apps-thunk))

(define (engine-rebuild-index! engine)
  (define apps (discover-applications))
  (define index (make-hash))
  (for ([app (in-list apps)])
    (hash-set! index (application-id app) app))
  (set-engine-apps-index! engine index)
  (set-engine-apps-prepared! engine (prepare-app-rows index))
  (length apps))

(define/contract (engine-app-count engine)
  (-> engine? exact-nonnegative-integer?)
  (hash-count (engine-apps-index engine)))

;; ---- Workflow Pro developer preview -------------------------------------
;;
;; All hosts already render action rows and honor native copy/paste events,
;; so this first executable slice shares one backend-owned DSL. No new RVT1
;; schema, host-specific executor or paid gate is introduced.
(define workflow-field-separator "\u001F")
;; A native workflow editor pages through existing search rows. Five is the
;; minimum configurable result cap, so all 50 names and 20 steps remain
;; reachable without changing generated RVT1 clients.
(define workflow-page-size 5)

(define (workflow-page items page)
  (define requested (string->number page))
  (define index (if (and (exact-positive-integer? requested)
                         (<= requested 1000))
                    (sub1 requested) 0))
  (drop (take items (min (length items)
                         (* workflow-page-size (add1 index))))
        (min (length items) (* workflow-page-size index))))

(define (workflow-row id title subtitle [arg ""] [badge ""] [priority 350])
  (result id title subtitle "Workflow" arg "workflow" "" badge
          "wf workflow automation" priority))

(define (workflow-split-command text)
  (define fields (string-split (string-trim text)))
  (if (null? fields)
      (values "" "")
      (values (car fields)
              (string-trim
               (substring (string-trim text) (string-length (car fields)))))))

(define (workflow-provider engine)
  (lambda (query)
    (define store (engine-workflows engine))
    (define q (string-trim query))
    (define lower (string-downcase q))
    (define prefix-length
      (cond
        [(or (string=? lower "wf")
             (string-prefix? lower "wf ")) 2]
        [(or (string=? lower "workflow")
             (string-prefix? lower "workflow ")) 8]
        [else #f]))
    (if (or (not store) (not prefix-length))
        '()
        (let* ([rest (string-trim (substring q prefix-length))]
               [commands
                (call-with-values
                 (lambda () (workflow-split-command rest)) list)]
               [verb (string-downcase (car commands))]
               [args (cadr commands)])
          (define (one id title subtitle [arg ""] [badge ""])
            (list (workflow-row id title subtitle arg badge)))
          (define-values (name tail) (workflow-split-command args))
          (define slug (string-downcase name))
          (cond
            [(workflow-store-load-error? store)
             (one "noop" "Workflow definitions need repair"
                  (workflow-store-load-error? store) "" "Read-only")]
            [(member verb '("" "list"))
             (define entries (workflow-page (workflow-list store) args))
             (if (null? entries)
                 (one "noop" "No workflows yet"
                      "Type wf create <name> to start · wf help for commands"
                      "" "Empty")
                 (for/list ([w (in-list entries)])
                   (workflow-row "noop"
                                 (format "Workflow · ~a" (workflow-name w))
                                 (format "~a steps · run with wf run ~a <input>"
                                         (length (workflow-steps w))
                                         (workflow-name w))
                                 "" "Saved")))]
            [(string=? verb "help")
             (list
              (workflow-row "noop" "wf create <name> · wf list"
                            "Create or list saved local workflows")
              (workflow-row "noop" "wf add <name> <step>"
                            "trim, upper, lower, prefix TEXT, suffix TEXT, replace OLD => NEW")
              (workflow-row "noop" "wf add <name> ifcontains TEXT ? upper : lower"
                            "Conditional transform; require TEXT stops if absent")
              (workflow-row "noop" "wf add <name> require TEXT else FALLBACK"
                            "Recover from missing text and continue; trace marks recovered")
              (workflow-row "noop" "wf add <name> lines trim/unique/sort/nonempty"
                            "Batch transforms; also lines keep/drop TEXT, lines take N")
              (workflow-row "noop" "wf add <name> copy"
                            "Finish by copying; paste is an opt-in alternative")
              (workflow-row "noop" "wf dry/run <name> <input> or @clipboard"
                            "Explicit recent clipboard text; credentials refused")
              (workflow-row "noop" "wf edit <name> <index> <step>"
                            "Replace an existing step using the safe step grammar")
              (workflow-row "noop" "wf move <name> <from> <to>"
                            "Reorder steps; copy/paste must remain at the end")
              (workflow-row "noop" "wf show/trace/delete <name> · wf remove <name> <index>"
                            "Inspect, debug, delete or change the ordered steps"))]
            [(string=? verb "create")
             (one "workflow.create"
                  (format "Create workflow · ~a" slug)
                  "Save a new empty workflow (add steps before running)"
                  slug "Create")]
            [(string=? verb "add")
             (one "workflow.add"
                  (format "Append step to ~a" slug)
                  (if (string=? tail "") "Type a supported step after the name"
                      tail)
                  (string-append slug workflow-field-separator tail)
                  "Append")]
            [(string=? verb "remove")
             (one "workflow.remove"
                  (format "Remove step ~a from ~a" tail slug)
                  "1-based index · subsequent steps keep their order"
                  (string-append slug workflow-field-separator tail)
                  "Remove")]
            [(string=? verb "edit")
             (one "workflow.edit"
                  (format "Edit step in ~a" slug)
                  (if (string=? tail "") "Usage: wf edit NAME INDEX STEP" tail)
                  (string-append slug workflow-field-separator tail)
                  "Edit")]
            [(string=? verb "move")
             (one "workflow.move"
                  (format "Move step in ~a" slug)
                  (if (string=? tail "") "Usage: wf move NAME FROM TO" tail)
                  (string-append slug workflow-field-separator tail)
                  "Move")]
            [(string=? verb "delete")
             (one "workflow.delete"
                  (format "Delete workflow · ~a" slug)
                  "This deletes its definition, not your text files"
                  slug "Delete")]
            [(member verb '("run" "dry"))
             (one (if (string=? verb "dry") "workflow.dry" "workflow.run")
                  (format "~a workflow · ~a"
                          (if (string=? verb "dry") "Dry-run" "Run") slug)
                  "Input is used only for this invocation; no payload is logged"
                  (string-append slug workflow-field-separator tail)
                  (if (string=? verb "dry") "Preview" "Run"))]
            [(string=? verb "show")
             (define w (workflow-ref store slug))
             (if (not w)
                 (one "noop" (format "No workflow named ~a" slug)
                      "Create it with wf create <name>" "" "Missing")
                 (if (null? (workflow-steps w))
                     (one "noop" (format "~a has no steps" slug)
                          "Add steps using wf add <name> <step>")
                     (for/list ([step (in-list (workflow-page
                                               (workflow-steps w) tail))]
                                [index (in-naturals
                                        (let ([page (string->number tail)])
                                          (if (and (exact-positive-integer? page)
                                                   (<= page 1000))
                                              (add1 (* workflow-page-size (sub1 page)))
                                              1)))])
                       (workflow-row "noop"
                                     (format "~a · Step ~a" slug index)
                                     (workflow-step-label step)
                                     "" "Step"))))]
            [(string=? verb "trace")
             (define trace (workflow-last-trace store slug))
             (if (null? trace)
                 (one "noop" (format "No recent trace for ~a" slug)
                      "Run or dry-run the workflow first" "" "No trace")
                 (for/list ([entry (in-list (workflow-page trace tail))])
                   (workflow-row "noop"
                                 (format "~a · Step ~a · ~a" slug
                                         (first entry) (second entry))
                                 (format "Status: ~a (input/output hidden)"
                                         (third entry)) "" "Trace")))]
            [else
             (one "noop" "Workflow commands"
                  "Type wf help · workflow definitions run locally")])))))

;; Typed multi-line input cannot reliably enter the single-line native
;; launchers. @clipboard is an explicit source token only for run/dry; it
;; reads the last recorded clipboard entry (not the pinned-first UI order).
;; Never read credentials or implicitly trigger network/shell execution.
(define (workflow-input engine input)
  (cond
    [(string=? input "@@clipboard") "@clipboard"]
    [(string=? input "@clipboard")
     (define clip (engine-clipboard engine))
     (unless clip
       (raise-user-error 'workflow
                         "clipboard history is disabled; enable it in Settings"))
     (define latest (clipboard-latest clip))
     (unless latest
       (raise-user-error 'workflow
                         "clipboard history is empty; copy text first"))
     (when (or (clipboard-item-sensitive? latest)
               (sensitive-text? (clipboard-item-text latest)))
       (raise-user-error 'workflow
                         "latest clipboard text looks like a credential; source refused"))
     (clipboard-item-text latest)]
    [else input]))

(define (workflow-action engine id arg)
  (define store (engine-workflows engine))
  (define (status message)
    ;; "stay" keeps the launcher visible long enough for feedback/errors.
    (cons "stay" (list (cons 'notify message))))
  (if (not store)
      (status "Workflow store unavailable")
      (with-handlers ([exn:fail? (lambda (e)
                                   (status (format "Workflow: ~a"
                                                   (exn-message e))))])
        (define fields
          (string-split arg workflow-field-separator #:trim? #f))
        (cond
          [(string=? id "workflow.create")
           (define w (workflow-create! store arg))
           (status (format "Created ~a · now use wf add ~a <step>"
                           (workflow-name w) (workflow-name w)))]
          [(string=? id "workflow.delete")
           (status (if (workflow-delete! store arg)
                       (format "Deleted workflow ~a" arg)
                       (format "No workflow named ~a" arg)))]
          [(member id '("workflow.add" "workflow.remove"
                        "workflow.edit" "workflow.move"
                        "workflow.run" "workflow.dry"))
           (unless (= (length fields) 2)
             (raise-user-error 'workflow "invalid action payload"))
           (define name (first fields))
           (define tail (second fields))
           (cond
             [(string=? id "workflow.add")
              (define w (workflow-add-step! store name tail))
              (status (format "Added step ~a to ~a"
                              (length (workflow-steps w))
                              (workflow-name w)))]
             [(string=? id "workflow.remove")
              (define index (string->number tail))
              (unless (exact-positive-integer? index)
                (raise-user-error 'workflow "step index must be a positive integer"))
              (define w (workflow-remove-step! store name index))
              (status (format "Removed step ~a from ~a; ~a remain"
                              index (workflow-name w)
                              (length (workflow-steps w))))]
             [(string=? id "workflow.edit")
              (define-values (index-text step-description)
                (workflow-split-command tail))
              (define index (string->number index-text))
              (unless (exact-positive-integer? index)
                (raise-user-error 'workflow "step index must be a positive integer"))
              (workflow-edit-step! store name index step-description)
              (status (format "Updated step ~a in ~a" index name))]
             [(string=? id "workflow.move")
              (define indices (string-split tail))
              (unless (= (length indices) 2)
                (raise-user-error 'workflow "expected FROM and TO indices"))
              (define from (string->number (first indices)))
              (define to (string->number (second indices)))
              (unless (and (exact-positive-integer? from)
                           (exact-positive-integer? to))
                (raise-user-error 'workflow "indices must be positive integers"))
              (workflow-move-step! store name from to)
              (status (format "Moved step ~a to ~a in ~a" from to name))]
             [else
              (define dry? (string=? id "workflow.dry"))
              (define outcome
                (workflow-execute! store name
                                   (workflow-input engine tail)
                                   #:dry-run? dry?))
              (cond
                [(string=? (workflow-outcome-status outcome) "failed")
                 (status (workflow-outcome-message outcome))]
                [dry?
                 (status (workflow-outcome-message outcome))]
                [(eq? (workflow-outcome-action outcome) 'copy)
                 (cons "copied"
                       (list (cons 'copy-to-clipboard
                                   (workflow-outcome-text outcome))))]
                [(eq? (workflow-outcome-action outcome) 'paste)
                 (cons "copied"
                       (list (cons 'paste-to-frontmost
                                   (workflow-outcome-text outcome))))]
                [else (status (workflow-outcome-message outcome))])])]
          [else (status "Unknown workflow action")]))))

(define (all-provider-results engine query)
  (append
   ((calc-provider engine) query)
   ((convert-provider engine) query)
   ((apps-provider engine) query)
   ((clipboard-provider engine) query)
   ((snippets-provider engine) query)
   ((quicklinks-provider engine) query)
   ((add-link-provider engine) query)
   ((add-snippet-provider engine) query)
   ((snippet-transfer-provider engine) query)
   ((web-provider engine) query)
   ((system-provider engine) query)
   ((plugins-provider engine) query)
   ((gallery-provider engine) query)
   ((window-provider engine) query)
   ((files-provider engine) query)
   ((workflow-provider engine) query)
   ((emoji-provider engine) query)))

(define/contract (engine-search engine query)
  (-> engine? string? (listof (listof string?)))
  (define q (string-trim (or query "")))
  (define candidates (all-provider-results engine q))
  (define scored
    (for/list ([r (in-list candidates)]
               #:when (result? r))
      (cons (+ (or (result-priority r) 0)
               (recents-boost engine (result-id r) (result-arg r)))
            r)))
  (define sorted (sort scored > #:key car))
  ;; An explicit `find <text>` query names the file surface outright.
  ;; Fuzzy app rows score 100+ and bury every file hit (fixed priority
  ;; 85) below the fold, so the surface's rows lead and the remaining
  ;; providers follow in score order — the same principle the backend
  ;; applies to its own surface words ("settings", "update").
  (define ordered
    (if (and (> (string-length q) (string-length find-file-prefix))
             (string-prefix? (string-downcase q) find-file-prefix))
        (append (filter (lambda (pr) (string=? (result-kind (cdr pr)) "File"))
                        sorted)
                (filter (lambda (pr)
                          (not (string=? (result-kind (cdr pr)) "File")))
                        sorted))
        sorted))
  (define top
    (take ordered
          (min (engine-max-results engine) (length ordered))))
  (for/list ([r (in-list (map cdr top))])
    (define meta (row-meta engine q r))
    (if (string=? meta "")
        (result->row r)
        (append (result->row r) (list meta)))))

;; ---- actions ------------------------------------------------------------

(define (clip-copy-event! engine id)
  (define item (clipboard-item-ref (engine-clipboard engine) id))
  (if item
      (cons "copied" (list (cons 'copy-to-clipboard (clipboard-item-text item))))
      (cons (format "clipboard item not found: ~a" id) '())))

;; Paste-to-frontmost: the host receives the text, writes the pasteboard,
;; hides the panel, and synthesizes the platform paste keystroke into the
;; app the user came from.
(define (clip-paste-event! engine id)
  (define item (clipboard-item-ref (engine-clipboard engine) id))
  (if item
      (cons "copied" (list (cons 'paste-to-frontmost (clipboard-item-text item))))
      (cons (format "clipboard item not found: ~a" id) '())))

(define (snip-copy-event! engine id)
  (define s (snippet-ref (engine-snippets engine) id))
  (if s
      (cons "copied" (list (cons 'copy-to-clipboard (snippet-text s))))
      (cons (format "snippet not found: ~a" id) '())))

(define (snip-paste-event! engine id)
  (define s (snippet-ref (engine-snippets engine) id))
  (if s
      (cons "copied" (list (cons 'paste-to-frontmost (snippet-text s))))
      (cons (format "snippet not found: ~a" id) '())))

(define (app-launch! engine id)
  (define app (hash-ref (engine-apps-index engine) id #f))
  (if app
      (if (application-launch app)
          (cons "launched" '())
          (cons (format "failed to launch: ~a" (application-name app)) '()))
      (cons (format "application not indexed: ~a" id) '())))

(define (allowed-url? url)
  (or (string-prefix? url "http://")
      (string-prefix? url "https://")))

(define (web-open! url)
  (if (allowed-url? url)
      (cons "opened" (list (cons 'open-url url)))
      (cons (format "refused to open non-http(s) URL: ~a" url) '())))

(define (sys-run! engine name)
  (define cmd (findf (lambda (c) (string=? (system-command-name c) name))
                     (engine-syscmds engine)))
  (if cmd
      (if (run-system-command! cmd)
          (cons "ok" '())
          (cons (format "failed to run system command: ~a" name) '()))
      (cons (format "unknown system command: ~a" name) '())))

;; Shared body of the gallery install/uninstall actions: run the operation,
;; reload the plugin manager so new commands are queryable immediately, and
;; tell the host what happened.
(define (gallery-act! engine op verb arg)
  (define outcome (op (plugins-dir) arg))
  (if outcome
      (cons outcome '())
      (let ([entry (findf (lambda (e)
                            (string=? (gallery-entry-id e) arg))
                          (gallery-catalog))])
        (when (engine-plugins engine)
          (plugin-manager-reload! (engine-plugins engine)))
        (define label (if entry (gallery-entry-name entry) arg))
        (cons "ok" (list (cons 'notify (format "~a ~a" verb label)))))))

(define (link-open! engine url)
  (define outcome (web-open! url))
  outcome)

(define link-save-separator "\u001F")

(define (link-save!-from-payload engine payload)
  (define parts (string-split payload link-save-separator))
  (if (and (engine-quicklinks engine) (<= 2 (length parts) 3))
      (let ([link (link-save! (engine-quicklinks engine)
                              (list-ref parts 2)   ; name
                              (list-ref parts 1)   ; url
                              (list-ref parts 0))]) ; keyword
        (cons "ok" (list (cons 'notify (format "Quicklink saved: ~a" (quicklink-name link))))))
      (cons "invalid quicklink payload" '())))

(define (link-delete!-action engine id)
  (if (and (engine-quicklinks engine)
           (link-delete! (engine-quicklinks engine) id))
      (cons "ok" (list (cons 'notify "Quicklink deleted")))
      (cons (format "quicklink not found: ~a" id) '())))

(define/contract (engine-run engine id arg)
  (-> engine? string? string? (cons/c string? (listof (cons/c symbol? string?))))
  (define (finish outcome)
    (when (member (car outcome) (list "ok" "launched" "copied" "opened" "delegated"))
      (engine-record-use! engine id arg))
    outcome)
  (cond
    [(string=? id "app.launch") (finish (app-launch! engine arg))]
    [(string=? id "calc.copy")
     (finish (cons "copied" (list (cons 'copy-to-clipboard arg))))]
    [(string=? id "copy")
     (finish (cons "copied" (list (cons 'copy-to-clipboard arg))))]
    [(string=? id "clip.paste")
     ;; The row id stays `clip.paste`; Enter follows the Clipboard settings
     ;; page's default action.
     (finish (if (eq? (engine-pref engine 'clipboard-default-action) 'copy)
                 (clip-copy-event! engine arg)
                 (clip-paste-event! engine arg)))]
    [(string=? id "clip.copy") (finish (clip-copy-event! engine arg))]
    [(string=? id "clip.pin")
     (finish
      (if (and (engine-clipboard engine)
               (clipboard-toggle-pin! (engine-clipboard engine) arg))
          (cons "ok" (list (cons 'notify "Pin toggled")))
          (cons (format "clipboard entry not found: ~a" arg) '())))]
    [(string=? id "clip.delete")
     (finish
      (if (and (engine-clipboard engine)
               (clipboard-remove! (engine-clipboard engine) arg))
          (cons "ok" (list (cons 'notify "Entry deleted")))
          (cons (format "clipboard entry not found: ~a" arg) '())))]
    [(string=? id "snip.delete")
     (finish
      (if (and (engine-snippets engine)
               (snippet-delete! (engine-snippets engine) arg))
          (cons "ok" (list (cons 'notify "Snippet deleted")))
          (cons (format "snippet not found: ~a" arg) '())))]
    [(string=? id "snip.copy") (finish (snip-copy-event! engine arg))]
    [(string=? id "snip.paste") (finish (snip-paste-event! engine arg))]
    [(string=? id "snippet.save")
     (finish
      (let ([parts (string-split arg link-save-separator)])
        (if (and (engine-snippets engine) (= (length parts) 2))
            (let ([s (snippet-save! (engine-snippets engine)
                                    (car parts)        ; name = keyword
                                    (cadr parts)       ; text
                                    (car parts))])     ; keyword claim
              (cons "ok" (list (cons 'notify
                                     (format "Snippet saved: ~a" (snippet-name s))))))
            (cons "invalid snippet payload" '()))))]
    [(or (string=? id "snip.export") (string=? id "snip.import"))
     (finish
      (with-handlers ([exn:fail?
                       (lambda (e)
                         (cons (format "snippet transfer failed: ~a" (exn-message e)) '()))])
        (if (not (engine-snippets engine))
            (cons "snippet store unavailable" '())
            (let ([count (if (string=? id "snip.export")
                             (snippet-export! (engine-snippets engine) arg)
                             (snippet-import! (engine-snippets engine) arg))])
              (cons "ok" (list (cons 'notify
                                     (format "~a ~a snippets"
                                             (if (string=? id "snip.export")
                                                 "Exported" "Imported")
                                             count))))))))]
    [(string=? id "link.open") (finish (link-open! engine arg))]
    [(string=? id "link.save") (finish (link-save!-from-payload engine arg))]
    [(string=? id "link.delete") (finish (link-delete!-action engine arg))]
    [(string=? id "web.open") (finish (web-open! arg))]
    [(string-prefix? id "workflow.")
     (finish (workflow-action engine id arg))]
    [(string=? id "noop")
     (finish (cons "not available on this platform" '()))]
    [(string=? id "file.open")
     (finish
      (cond
        [(not (non-empty-string? arg))
         (cons "failed to open: empty path" '())]
        [(eq? (engine-file-search-os engine) 'windows)
         ;; The foreground WinUI host owns shell activation.
         (cons "delegated" '())]
        [(file-open! arg) (cons "opened" '())]
        [else (cons (format "failed to open: ~a" arg) '())]))]
    [(string=? id "file.reveal")
     (finish
      (cond
        [(not (non-empty-string? arg))
         (cons "failed to reveal: empty path" '())]
        [(eq? (engine-file-search-os engine) 'windows)
         (cons "delegated" '())]
        [(file-reveal! arg) (cons "opened" '())]
        [else (cons (format "failed to reveal: ~a" arg) '())]))]
    [(string-prefix? id "win.") (finish (cons "delegated" '()))]
    [(string=? id "sys.run") (finish (sys-run! engine arg))]
    [(string=? id "gallery.install")
     (finish (gallery-act! engine gallery-install! "Installed" arg))]
    [(string=? id "gallery.uninstall")
     (finish (gallery-act! engine gallery-uninstall! "Uninstalled" arg))]
    [(string=? id "gallery.update")
     (finish (gallery-act! engine gallery-update! "Updated" arg))]
    [(string=? id "emoji.paste")
     (finish (if (eq? (engine-pref engine 'emoji-action) 'copy)
                 (cons "copied" (list (cons 'copy-to-clipboard arg)))
                 (cons "copied" (list (cons 'paste-to-frontmost arg)))))]
    [(string-prefix? id "plugin:")
     (finish
      (let ([status (plugin-manager-run! (engine-plugins engine)
                                         (substring id (string-length "plugin:"))
                                         arg)])
        (if (string=? status "ok")
            (cons "ok" '())
            (cons (format "plugin action failed: ~a" status) '()))))]
    ;; FPP2: a declared result action routes through run-action; a detail
    ;; row returns the "detail" status — the host then fetches the payload
    ;; through the plugin-detail RPC. Existence is checked so a stale row
    ;; refuses loudly instead of pretending.
    [(string-prefix? id "plugin-action:")
     (define rest (substring id (string-length "plugin-action:")))
     (define cuts
       (for/list ([i (in-range (string-length rest))]
                  #:when (char=? (string-ref rest i) #\:))
         i))
     (if (< (length cuts) 2)
         (finish (cons (format "malformed plugin action: ~a" id) '()))
         (let* ([command-id (substring rest 0 (cadr cuts))]
                [action-id (substring rest (add1 (cadr cuts)))])
           (finish
            (let ([status (plugin-manager-run-action! (engine-plugins engine)
                                                      command-id arg action-id)])
              (if (string=? status "ok")
                  (cons "ok" '())
                  (cons (format "plugin action failed: ~a" status) '()))))))]
    [(string-prefix? id "plugin-detail:")
     (define command-id (substring id (string-length "plugin-detail:")))
     (finish
      (if (plugin-manager-command-exists? (engine-plugins engine) command-id)
          (cons "detail" '())
          (cons (format "unknown plugin command: ~a" command-id) '())))]
    [else (cons (format "unknown action: ~a" id) '())]))
