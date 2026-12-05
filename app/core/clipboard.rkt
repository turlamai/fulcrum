#lang racket/base

;; Clipboard history store.
;;
;; Native hosts watch the OS clipboard and push every change through the
;; clipboard-record RPC; the backend owns history, deduplication, pinning,
;; search, and persistence. Content never leaves the device and is never
;; logged. The in-memory list is authoritative; the JSON file is a snapshot
;; rewritten atomically after each mutation.

(require racket/contract
         racket/list
         racket/string
         "paths.rkt"
         "store.rkt")

(provide (struct-out clipboard-item)
         (struct-out clipboard-store)
         make-clipboard-store
         clipboard-record!
         clipboard-remove!
         clipboard-toggle-pin!
         clipboard-clear!
         clipboard-item-ref
         clipboard-latest
         clipboard-list
         clipboard-search
         clipboard-count
         clipboard-link?
         sensitive-text?
         mask-sensitive-preview)

(struct clipboard-item (id text ts pinned? sensitive?) #:transparent)

(struct clipboard-store (path limit items lock) #:mutable)

(define max-item-chars 100000)

;; Sensitive-content detection (design v2 invariant 9): clipboard rows whose
;; content looks like a credential are masked on the wire and revealed only
;; through the local-only clipboard-reveal RPC. The patterns are deliberately
;; conservative — structured provider tokens, PEM headers, and long secret
;; assignments — so ordinary text is never hidden behind a mask.
(define sensitive-patterns
  (list
   #px"sk-[A-Za-z0-9_-]{16,}"
   #px"ghp_[A-Za-z0-9]{20,}"
   #px"gho_[A-Za-z0-9]{20,}"
   #px"github_pat_[A-Za-z0-9_]{20,}"
   #px"AKIA[0-9A-Z]{16}"
   #px"xox[baprs]-[A-Za-z0-9-]{10,}"
   #px"AIza[0-9A-Za-z_-]{30,}"
   #px"Bearer [A-Za-z0-9._~+/-]{20,}={0,2}"
   #rx"-----BEGIN [A-Z ]*PRIVATE KEY-----"
   #px"(?i:api[_-]?key|secret|password|passwd|access[_-]?token)[\"']?\\s*[:=]\\s*[\"']?[A-Za-z0-9+/_.=-]{16,}"))

(define/contract (sensitive-text? text)
  (-> string? boolean?)
  (for/or ([rx (in-list sensitive-patterns)]) (regexp-match? rx text)))

;; Masked preview: keep a short head so the user can still tell entries
;; apart; the bullets carry the meaning, not a colour.
(define mask-chars "••••••••••••")

(define/contract (mask-sensitive-preview text)
  (-> string? string?)
  (string-append (substring text 0 (min 4 (string-length text))) mask-chars))

(define (load-items path)
  (define raw (read-json-file path #f))
  ;; Reserve every valid original ID before assigning replacement IDs.
  ;; Preserve distinct content even when a damaged snapshot reused an ID.
  (define entries
    (filter (lambda (entry)
              (and (hash? entry)
                   (string? (hash-ref entry 'id #f))
                   (non-empty-string? (hash-ref entry 'id))
                   (string? (hash-ref entry 'text #f))))
            (if (list? raw) raw '())))
  (define reserved (make-hash))
  (for ([entry (in-list entries)])
    (hash-set! reserved (hash-ref entry 'id) #t))
  (define seen (make-hash))
  (define repaired? (and (list? raw) (not (= (length raw) (length entries)))))
  (define items
    (for/list ([entry (in-list entries)])
      (define original-id (hash-ref entry 'id))
      (define id
        (if (hash-has-key? seen original-id)
            (let loop ([suffix 1])
              (define candidate (format "~a-recovered-~a" original-id suffix))
              (if (hash-has-key? reserved candidate)
                  (loop (add1 suffix))
                  (begin
                    (hash-set! reserved candidate #t)
                    (set! repaired? #t)
                    candidate)))
            original-id))
      (define ts (hash-ref entry 'ts 0))
      (define normalized-ts
        (if (and (real? ts) (<= 0 ts +inf.0) (< ts +inf.0)) ts 0))
      (define pinned (hash-ref entry 'pinned #f))
      (define text (hash-ref entry 'text))
      (define sensitive? (sensitive-text? text))
      (hash-set! seen id #t)
      (unless (and (equal? ts normalized-ts)
                   (boolean? pinned)
                   (equal? (hash-ref entry 'sensitive #f) sensitive?))
        (set! repaired? #t))
      (clipboard-item id text normalized-ts (eq? pinned #t) sensitive?)))
  ;; A wholly unreadable snapshot remains untouched.
  (values items repaired?))

(define (persist! store)
  (write-json-atomic!
   (clipboard-store-path store)
   (for/list ([item (in-list (clipboard-store-items store))])
     (hasheq 'id (clipboard-item-id item)
             'text (clipboard-item-text item)
             'ts (clipboard-item-ts item)
             'pinned (clipboard-item-pinned? item)
             'sensitive (clipboard-item-sensitive? item)))
   #:private? #t))

(define (next-id!)
  (format "c~a-~a" (current-inexact-milliseconds) (random 4294967087)))

(define (enforce-limit! store)
  (define limit (clipboard-store-limit store))
  (define items (clipboard-store-items store))
  (when (> (length items) limit)
    (set-clipboard-store-items!
     store
     (append
      (filter clipboard-item-pinned? items)
      (take (sort (filter (lambda (i) (not (clipboard-item-pinned? i))) items)
                  > #:key clipboard-item-ts)
            (max 0 (- limit (count clipboard-item-pinned? items))))))))

;; Content classes the Clipboard settings page can limit recording to.
;; History is text-only, so "text" means text that is not a link.
(define/contract (clipboard-link? text)
  (-> string? boolean?)
  (define trimmed (string-trim text))
  (and (non-empty-string? trimmed)
       (not (string-contains? trimmed "\n"))
       (or (regexp-match? #px"^(?i:https?|ftp|file|smb)://" trimmed)
           (regexp-match? #px"^(?i:www\\.)" trimmed))))

(define/contract (clipboard-type-allowed? types text)
  (-> (one-of/c 'all 'text 'links) string? boolean?)
  (case types
    [(all) #t]
    [(links) (clipboard-link? text)]
    [(text) (not (clipboard-link? text))]))

;; Retention (#241): unpinned entries older than `retention-days` days
;; drop out; 0 keeps them until the entry limit does. Runs at load and
;; before every persist, so an idle machine still expires on its next copy.
(define (expire-stale! store retention-days)
  (when (> retention-days 0)
    (define cutoff (- (current-inexact-milliseconds)
                      (* retention-days 24 3600 1000)))
    (define items (clipboard-store-items store))
    (define kept
      (filter (lambda (i)
                (or (clipboard-item-pinned? i)
                    (>= (clipboard-item-ts i) cutoff)))
              items))
    (unless (= (length kept) (length items))
      (set-clipboard-store-items! store kept))))

(define/contract (make-clipboard-store [path (clipboard-path)]
                                       #:limit [limit 1000]
                                       #:retention-days [retention-days 0])
  (() (path? #:limit (and/c exact-integer? (>=/c 1) (<=/c 100000))
              #:retention-days (and/c exact-nonnegative-integer? (<=/c 3650)))
   . ->* . clipboard-store?)
  ;; Preserve read-only recovery; future writes still require a private inode.
  (when (and (not (eq? (system-type 'os) 'windows)) (file-exists? path))
    (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
      (file-or-directory-permissions path #o600)))
  (define-values (items repaired?) (load-items path))
  (define store (clipboard-store path limit items (make-semaphore 1)))
  (expire-stale! store retention-days)
  (enforce-limit! store)
  ;; Retention and capacity changes must reach the disk even if no new
  ;; clipboard event arrives. Do not overwrite an unreadable snapshot.
  ;; A read-only data directory still permits loading the surviving rows.
  (when (or repaired? (not (equal? items (clipboard-store-items store))))
    (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
      (persist! store)))
  store)

(define/contract (clipboard-record! store text
                                    #:types [types 'all]
                                    #:retention-days [retention-days 0])
  (->* (clipboard-store? string?)
       (#:types (one-of/c 'all 'text 'links)
        #:retention-days (and/c exact-nonnegative-integer? (<=/c 3650)))
       (or/c clipboard-item? #f))
  (if (or (not (non-empty-string? (string-trim text)))
          (not (clipboard-type-allowed? types text)))
      #f
      (let ([capped
             (if (> (string-length text) max-item-chars)
                 (substring text 0 max-item-chars)
                 text)])
        (call-with-semaphore
         (clipboard-store-lock store)
         (lambda ()
           (define items (clipboard-store-items store))
           ;; Identical content moves to the front instead of duplicating.
           (define existing
             (findf (lambda (i) (string=? (clipboard-item-text i) capped)) items))
           (define item
             (if existing
                 (clipboard-item (clipboard-item-id existing)
                                 capped
                                 (current-inexact-milliseconds)
                                 (clipboard-item-pinned? existing)
                                 (sensitive-text? capped))
                 (clipboard-item (next-id!)
                                 capped
                                 (current-inexact-milliseconds)
                                 #f
                                 (sensitive-text? capped))))
           (set-clipboard-store-items!
            store
            (cons item
                  (filter (lambda (i) (not (string=? (clipboard-item-id i)
                                                     (clipboard-item-id item))))
                          items)))
           (expire-stale! store retention-days)
           (enforce-limit! store)
           (persist! store)
           item)))))

(define/contract (clipboard-remove! store id)
  (-> clipboard-store? string? boolean?)
  (call-with-semaphore
   (clipboard-store-lock store)
   (lambda ()
     (define items (clipboard-store-items store))
     (set-clipboard-store-items!
      store
      (filter (lambda (i) (not (string=? (clipboard-item-id i) id))) items))
     (define removed? (< (length (clipboard-store-items store)) (length items)))
     (when removed? (persist! store))
     removed?)))

(define/contract (clipboard-toggle-pin! store id)
  (-> clipboard-store? string? (or/c clipboard-item? #f))
  (call-with-semaphore
   (clipboard-store-lock store)
   (lambda ()
     (define items (clipboard-store-items store))
     (define toggled
       (for/list ([item (in-list items)])
         (if (string=? (clipboard-item-id item) id)
             (struct-copy clipboard-item item
                          [pinned? (not (clipboard-item-pinned? item))])
             item)))
     (set-clipboard-store-items! store toggled)
     (define found
       (findf (lambda (i) (string=? (clipboard-item-id i) id)) toggled))
     ;; Pinned entries are exempt from eviction. Unpinning one must
     ;; immediately restore the capacity invariant, even if no new copy
     ;; arrives. Return the toggled item as the action result as before.
     (when found
       (enforce-limit! store)
       (persist! store))
     found)))

(define/contract (clipboard-clear! store)
  (-> clipboard-store? exact-integer?)
  (call-with-semaphore
   (clipboard-store-lock store)
   (lambda ()
     (define kept (filter clipboard-item-pinned? (clipboard-store-items store)))
     (define removed (- (length (clipboard-store-items store)) (length kept)))
     (set-clipboard-store-items! store kept)
     (persist! store)
     removed)))

(define/contract (clipboard-item-ref store id)
  (-> clipboard-store? string? (or/c clipboard-item? #f))
  (findf (lambda (i) (string=? (clipboard-item-id i) id))
         (clipboard-store-items store)))

;; Unlike clipboard-list (which deliberately promotes pinned items for the
;; history UI), an explicit workflow source needs the most recently copied
;; item, even when an old pinned item is displayed above it.
(define/contract (clipboard-latest store)
  (-> clipboard-store? (or/c clipboard-item? #f))
  (call-with-semaphore
   (clipboard-store-lock store)
   (lambda ()
     (define entries (clipboard-store-items store))
     (and (pair? entries) (argmax clipboard-item-ts entries)))))

(define/contract (clipboard-list store [n 50])
  (->* (clipboard-store?) (exact-nonnegative-integer?) (listof clipboard-item?))
  (define sorted
    (sort (clipboard-store-items store)
          (lambda (a b)
            (cond
              [(eq? (clipboard-item-pinned? a) (clipboard-item-pinned? b))
               (> (clipboard-item-ts a) (clipboard-item-ts b))]
              [else (clipboard-item-pinned? a)]))))
  (take sorted (min n (length sorted))))

(define/contract (clipboard-search store query)
  (-> clipboard-store? string? (listof clipboard-item?))
  (define needle (string-downcase (string-trim query)))
  (if (zero? (string-length needle))
      (clipboard-list store)
      (for/list ([item (in-list (clipboard-list store 100000))]
                 #:when (string-contains? (string-downcase (clipboard-item-text item)) needle))
        item)))

(define/contract (clipboard-count store)
  (-> clipboard-store? exact-nonnegative-integer?)
  (length (clipboard-store-items store)))
