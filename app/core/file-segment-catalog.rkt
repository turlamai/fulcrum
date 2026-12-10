#lang racket/base
(require racket/list racket/vector "file-segment.rkt")
(provide build-segment-catalog restore-segment-catalog segment-catalog-segments
         segment-catalog-count
         segment-catalog-segment-count segment-catalog-ref
         segment-catalog-search-ids segment-catalog-search)

;; Experimental immutable snapshot. Global ordinals are stable within this
;; snapshot only; persistent filesystem identities belong to a later layer.
(struct part (base segment) #:transparent)
(struct catalog (parts count) #:transparent)

;; Consume the source once, retaining at most batch-size input paths for
;; construction of each segment. Completed segments remain resident.
(define (build-segment-catalog paths
                               #:batch-size [batch-size 65536]
                               #:windows? [windows? #f])
  (unless (exact-positive-integer? batch-size)
    (raise-argument-error 'build-segment-catalog "exact-positive-integer?" batch-size))
  (define parts '())
  (define pending '())
  (define pending-count 0)
  (define total 0)
  (define (flush!)
    (unless (zero? pending-count)
      (define seg (build-file-segment (reverse pending) #:windows? windows?))
      (set! parts (cons (part total seg) parts))
      (set! total (+ total pending-count))
      (set! pending '())
      (set! pending-count 0)))
  (for ([path paths])
    (set! pending (cons path pending))
    (set! pending-count (add1 pending-count))
    (when (= pending-count batch-size) (flush!)))
  (flush!)
  (catalog (vector->immutable-vector (list->vector (reverse parts))) total))

;; Restore from already validated immutable segments, without decoding and
;; rebuilding paths or postings. Empty segments have no global ordinal range.
(define (restore-segment-catalog segments)
  (define-values (parts total)
    (for/fold ([parts '()] [total 0]) ([seg segments])
      (define n (file-segment-count seg))
      (unless (positive? n)
        (raise-argument-error 'restore-segment-catalog "non-empty file segment" seg))
      (values (cons (part total seg) parts) (+ total n))))
  (catalog (vector->immutable-vector (list->vector (reverse parts))) total))

(define (segment-catalog-segments idx)
  (for/list ([p (in-vector (catalog-parts idx))]) (part-segment p)))

(define (segment-catalog-count idx) (catalog-count idx))
(define (segment-catalog-segment-count idx) (vector-length (catalog-parts idx)))

;; Binary search by base ordinal, preserving duplicates and input order.
(define (segment-catalog-ref idx id)
  (unless (and (exact-nonnegative-integer? id) (< id (catalog-count idx)))
    (raise-argument-error 'segment-catalog-ref "valid catalog ordinal" id))
  (define parts (catalog-parts idx))
  (define selected
    (let loop ([lo 0] [hi (vector-length parts)])
      (if (= (add1 lo) hi)
          (vector-ref parts lo)
          (let ([mid (quotient (+ lo hi) 2)])
            (if (<= (part-base (vector-ref parts mid)) id)
                (loop mid hi)
                (loop lo mid))))))
  (file-segment-ref (part-segment selected) (- id (part-base selected))))

;; Limit applies to the entire snapshot rather than independently to parts.
;; Ordinal order deliberately matches a single-segment literal query.
(define (segment-catalog-search-ids idx query #:limit [limit 256])
  (unless (exact-nonnegative-integer? limit)
    (raise-argument-error 'segment-catalog-search-ids "exact-nonnegative-integer?" limit))
  (define-values (reversed remaining)
    (for/fold ([hits '()] [remaining limit])
              ([p (in-vector (catalog-parts idx))] #:break (zero? remaining))
      (define local
        (file-segment-search-ids (part-segment p) query #:limit remaining))
      (values (for/fold ([out hits]) ([id (in-list local)])
                (cons (+ (part-base p) id) out))
              (- remaining (length local)))))
  (reverse reversed))

(define (segment-catalog-search idx query #:limit [limit 256])
  (for/list ([id (in-list (segment-catalog-search-ids idx query #:limit limit))])
    (segment-catalog-ref idx id)))
