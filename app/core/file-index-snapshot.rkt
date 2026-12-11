#lang racket/base
;; Immutable in-memory overlay for snapshot-local catalog ordinals.
(require racket/list racket/string racket/generator "file-segment-catalog.rkt" "file-segment.rkt")
(provide make-index-snapshot snapshot-count snapshot-ref
         snapshot-add snapshot-delete snapshot-rename
         snapshot-search-ids snapshot-search snapshot-next-ordinal
         snapshot-overlay-count in-snapshot-live-paths)

(struct snapshot (base changes next-id live windows?) #:transparent)

(define (make-index-snapshot base #:windows? [windows? #f])
  (snapshot base (hash) (segment-catalog-count base)
            (segment-catalog-count base) windows?))
(define (snapshot-count s) (snapshot-live s))
(define (snapshot-overlay-count s) (hash-count (snapshot-changes s)))
(define (snapshot-ref s id)
  (unless (and (exact-nonnegative-integer? id) (< id (snapshot-next-id s)))
    (raise-argument-error 'snapshot-ref "valid snapshot ordinal" id))
  (hash-ref (snapshot-changes s) id
            (lambda () (segment-catalog-ref (snapshot-base s) id))))

(define (snapshot-add s path)
  (unless (string? path) (raise-argument-error 'snapshot-add "string?" path))
  (struct-copy snapshot s
    [changes (hash-set (snapshot-changes s) (snapshot-next-id s)
                       (string->immutable-string path))]
    [next-id (add1 (snapshot-next-id s))]
    [live (add1 (snapshot-live s))]))

(define (snapshot-delete s id)
  (if (snapshot-ref s id)
      (struct-copy snapshot s
        [changes (hash-set (snapshot-changes s) id #f)]
        [live (sub1 (snapshot-live s))])
      s))

;; A rename retains the ordinal. Never resurrect a deleted record implicitly.
(define (snapshot-rename s id path)
  (unless (string? path) (raise-argument-error 'snapshot-rename "string?" path))
  (unless (snapshot-ref s id)
    (raise-user-error 'snapshot-rename "cannot rename a deleted ordinal"))
  (struct-copy snapshot s
    [changes (hash-set (snapshot-changes s) id (string->immutable-string path))]))

(define (basename path windows?)
  (define start
    (for/fold ([start 0]) ([c (in-string path)] [i (in-naturals)])
      (if (or (char=? c #\/) (and windows? (char=? c #\\)))
          (add1 i) start)))
  (substring path start))

;; Base results must be overfetched by the number of overridden base IDs:
;; otherwise tombstones/renames could hide valid later matches at the limit.
;; Overlay matching is deliberately linear until a bounded journal exists.
(define (snapshot-search-ids s query #:limit [limit 256])
  (unless (exact-nonnegative-integer? limit)
    (raise-argument-error 'snapshot-search-ids "exact-nonnegative-integer?" limit))
  (cond
    [(or (zero? limit) (string=? query "")) '()]
    [else
     (define changes (snapshot-changes s))
     (define base (snapshot-base s))
     (define base-count (segment-catalog-count base))
     (define overridden
       (for/sum ([id (in-hash-keys changes)] #:when (< id base-count)) 1))
     (define base-hits
       (filter (lambda (id) (not (hash-has-key? changes id)))
               (segment-catalog-search-ids base query #:limit (+ limit overridden))))
     (define folded (string-foldcase query))
     (define overlay-hits
       (for/list ([(id path) (in-hash changes)]
                  #:when (and path
                              (string-contains?
                               (string-foldcase (basename path (snapshot-windows? s)))
                               folded)))
         id))
     (define ordered (sort (append base-hits overlay-hits) <))
     (take ordered (min limit (length ordered)))]))

(define (snapshot-search s query #:limit [limit 256])
  (for/list ([id (in-list (snapshot-search-ids s query #:limit limit))])
    (snapshot-ref s id)))

(define (snapshot-next-ordinal s) (snapshot-next-id s))

;; Stream the live view in ordinal order, without retaining a second list
;; of paths. Compaction assigns fresh ordinals in the next generation;
;; old snapshots remain valid but their IDs must not cross generations.
(define (in-snapshot-live-paths s)
  (in-generator
    (for ([id (in-range (snapshot-next-ordinal s))])
      (define path (snapshot-ref s id))
      (when path (yield path)))))
