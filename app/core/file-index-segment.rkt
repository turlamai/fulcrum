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

;; A cursor owns only its current ID and byte offset. Each varint is
;; decoded at most once as the cursor advances; no expanded list is needed.
(struct cursor (data offset id started?) #:mutable)

(define (cursor-next! c)
  (define data (cursor-data c))
  (define length (bytes-length data))
  (define offset (cursor-offset c))
  (cond
    [(= offset length) #f]
    [else
     (let read ([i offset] [shift 0] [delta 0])
       (when (or (= i length) (> shift 63))
         (raise-user-error 'decode-postings "invalid or truncated posting"))
       (define b (bytes-ref data i))
       (define next (bitwise-ior delta
                        (arithmetic-shift (bitwise-and b 127) shift)))
       (cond
         [(bitwise-bit-set? b 7) (read (add1 i) (+ shift 7) next)]
         [else
          (when (and (cursor-started? c) (zero? next))
            (raise-user-error 'decode-postings "non-increasing posting"))
          (define id (+ (cursor-id c) next))
          (set-cursor-offset! c (add1 i))
          (set-cursor-id! c id)
          (set-cursor-started?! c #t)
          id]))]))

(define (decode-postings data)
  (define c (cursor data 0 0 #f))
  (let loop ([out '()])
    (define id (cursor-next! c))
    (if id (loop (cons id out)) (reverse out))))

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

;; Advance each secondary cursor monotonically to the rarest candidate.
;; An exhausted cursor proves no later candidate can match.
(define (cursor-seek! c target)
  (let loop ()
    (cond [(not (cursor-started? c))
           (and (cursor-next! c) (loop))]
          [(>= (cursor-id c) target) (cursor-id c)]
          [(cursor-next! c) (loop)]
          [else #f])))

(define (search-postings postings names q limit)
  (define ordered (sort postings < #:key posting-count))
  (define primary (cursor (posting-data (car ordered)) 0 0 #f))
  (define secondary
    (for/list ([p (in-list (cdr ordered))])
      (cursor (posting-data p) 0 0 #f)))
  (let loop ([hits '()] [count 0])
    (cond
      [(= count limit) (reverse hits)]
      [else
       (define id (cursor-next! primary))
       (cond
         [(not id) (reverse hits)]
         [else
          (define exhausted? #f)
          (define matches?
            (for/and ([c (in-list secondary)])
              (define found (cursor-seek! c id))
              (unless found (set! exhausted? #t))
              (and found (= found id))))
          (cond
            [exhausted? (reverse hits)]
            [(and matches? (string-contains? (vector-ref names id) q))
             (loop (cons id hits) (add1 count))]
            [else (loop hits count)])])])))

;; Exact literal infix semantics, including short queries and repeated grams.
;; Results ordered by ordinal; production ranking remains a separate layer.
(define (segment-infix-search index query #:limit [limit 256])
  (unless (exact-nonnegative-integer? limit)
    (raise-argument-error 'segment-infix-search "exact-nonnegative-integer?" limit))
  (define q (string-foldcase query))
  (define names (segment-names index))
  (define grams (trigrams q))
  (cond
    [(or (zero? limit) (string=? q "")) '()]
    [(null? grams)
     (reverse
      (for/fold ([hits '()] [count 0] #:result hits)
                ([id (in-range (vector-length names))] #:break (= count limit))
        (if (string-contains? (vector-ref names id) q)
            (values (cons id hits) (add1 count))
            (values hits count))))]
    [else
     (define postings
       (for/list ([g (in-list grams)]) (hash-ref (segment-grams index) g #f)))
     (if (memq #f postings) '() (search-postings postings names q limit))]))
