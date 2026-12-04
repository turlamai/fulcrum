#lang racket/base

;; Experimental immutable filename segment. IDs are zero-based input ordinals.
;; This module is deliberately independent of SQLite and platform APIs.
(require racket/list racket/string racket/vector)
(provide build-filename-segment segment-infix-search segment-posting-bytes
         encode-postings decode-postings)

(struct posting (count data) #:transparent)
(struct segment (names grams) #:transparent)

;; Unsigned delta varints. Strictly increasing IDs; first ID may be zero.
(define (encode-postings ids)
  (define out (open-output-bytes))
  (for/fold ([previous #f]) ([id (in-list ids)])
    (unless (and (exact-nonnegative-integer? id)
                 (or (not previous) (> id previous)))
      (raise-argument-error 'encode-postings "strictly increasing nonnegative IDs" ids))
    (let loop ([delta (- id (or previous 0))])
      (define rest (arithmetic-shift delta -7))
      (write-byte (bitwise-ior (bitwise-and delta 127)
                              (if (zero? rest) 0 128)) out)
      (unless (zero? rest) (loop rest)))
    id)
  (bytes->immutable-bytes (get-output-bytes out)))

(define (decode-postings data)
  (define length (bytes-length data))
  (let loop ([offset 0] [previous 0] [result '()])
    (if (= offset length)
        (reverse result)
        (let read ([i offset] [shift 0] [delta 0])
          (when (or (= i length) (> shift 63))
            (raise-user-error 'decode-postings "invalid or truncated posting"))
          (define b (bytes-ref data i))
          (define next (bitwise-ior delta
                           (arithmetic-shift (bitwise-and b 127) shift)))
          (if (bitwise-bit-set? b 7)
              (read (add1 i) (+ shift 7) next)
              (let ([id (+ previous next)])
                (when (and (pair? result) (zero? next))
                  (raise-user-error 'decode-postings "non-increasing posting"))
                (loop (add1 i) id (cons id result))))))))

(define (trigrams folded)
  (remove-duplicates
   (for/list ([i (in-range (max 0 (- (string-length folded) 2)))])
     (substring folded i (+ i 3)))))

(define (build-filename-segment names)
  (define folded (vector->immutable-vector
                  (for/vector ([name names]) (string->immutable-string (string-foldcase name)))))
  (define table (make-hash))
  (for ([name (in-vector folded)] [id (in-naturals)])
    (for ([gram (in-list (trigrams name))])
      (hash-update! table gram (lambda (ids) (cons id ids)) '())))
  (segment folded
           (for/hash ([(gram ids) (in-hash table)])
             (values gram (posting (length ids) (encode-postings (reverse ids)))))))

(define (segment-posting-bytes index)
  (for/sum ([p (in-hash-values (segment-grams index))])
    (bytes-length (posting-data p))))

;; Merge sorted IDs without hash-set allocation. Query candidates are
;; intersected rarest-first; literal verification rejects false positives.
(define (intersect a b)
  (let loop ([a a] [b b] [out '()])
    (cond [(or (null? a) (null? b)) (reverse out)]
          [(= (car a) (car b)) (loop (cdr a) (cdr b) (cons (car a) out))]
          [(< (car a) (car b)) (loop (cdr a) b out)]
          [else (loop a (cdr b) out)])))

;; Exact literal infix semantics, including short queries and repeated grams.
;; Results ordered by ordinal; production ranking remains a separate layer.
(define (segment-infix-search index query #:limit [limit 256])
  (unless (exact-nonnegative-integer? limit)
    (raise-argument-error 'segment-infix-search "exact-nonnegative-integer?" limit))
  (define q (string-foldcase query))
  (define names (segment-names index))
  (define grams (trigrams q))
  (define candidates
    (cond [(or (zero? limit) (string=? q "")) '()]
          [(null? grams) (in-range (vector-length names))]
          [else
           (define postings
             (for/list ([g (in-list grams)]) (hash-ref (segment-grams index) g #f)))
           (if (memq #f postings)
               '()
               (let ([ordered (sort postings < #:key posting-count)])
                 (for/fold ([ids (decode-postings (posting-data (car ordered)))])
                           ([p (in-list (cdr ordered))] #:break (null? ids))
                   (intersect ids (decode-postings (posting-data p))))))]))
  (reverse
   (for/fold ([hits '()] [count 0] #:result hits)
             ([id candidates] #:break (= count limit))
     (if (string-contains? (vector-ref names id) q)
         (values (cons id hits) (add1 count))
         (values hits count)))))
