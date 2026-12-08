#lang racket/base

;; Experimental immutable filename segment. IDs are zero-based input ordinals.
;; This module is deliberately independent of SQLite and platform APIs.
(require racket/list racket/string racket/vector)
(provide build-filename-segment segment-infix-search segment-posting-bytes
         encode-postings decode-postings
         segment-export-postings segment-import-postings segment-export-short-postings
         build-filename-segment/accessor segment-import-postings/accessor)

(struct posting (count data checkpoints) #:transparent)
;; Packed checkpoints: two unsigned 32-bit LE values per entry.
;; V1 storage already uses these widths. No per-checkpoint heap objects.
(define checkpoint-width 8)
(define (checkpoint-count points)
  (quotient (bytes-length points) checkpoint-width))
(define (checkpoint-id points i)
  (define start (* i checkpoint-width))
  (integer-bytes->integer points #f #f start (+ start 4)))
(define (checkpoint-offset points i)
  (define start (+ (* i checkpoint-width) 4))
  (integer-bytes->integer points #f #f start (+ start 4)))
(define (write-checkpoint! out id offset)
  (write-bytes (integer->integer-bytes id 4 #f #f) out)
  (write-bytes (integer->integer-bytes offset 4 #f #f) out))
(define checkpoint-interval 128)
(struct segment (count name-ref grams short-blocks) #:transparent)
(define short-block-size 256)

;; Unsigned delta varints. Strictly increasing IDs; first ID may be zero.
(define (write-delta! out delta)
  (let loop ([delta delta])
    (define rest (arithmetic-shift delta -7))
    (write-byte (bitwise-ior (bitwise-and delta 127)
                            (if (zero? rest) 0 128)) out)
    (unless (zero? rest) (loop rest))))

(define (encode-postings ids)
  (define out (open-output-bytes))
  (for/fold ([previous #f]) ([id (in-list ids)])
    (unless (and (exact-nonnegative-integer? id)
                 (or (not previous) (> id previous)))
      (raise-argument-error 'encode-postings "strictly increasing nonnegative IDs" ids))
    (write-delta! out (- id (or previous 0)))
    id)
  (bytes->immutable-bytes (get-output-bytes out)))

;; A cursor owns only its current ID and byte offset. Each varint is
;; decoded at most once as the cursor advances; no expanded list is needed.
(struct cursor (data offset id started? checkpoints) #:mutable)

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
  (define c (cursor data 0 0 #f #""))
  (let loop ([out '()])
    (define id (cursor-next! c))
    (if id (loop (cons id out)) (reverse out))))

;; Build compressed postings directly as input ordinals increase.
;; Retain one output buffer per gram, not a cons cell per occurrence.
;; Checkpoints are emitted in the same pass, without decoding the buffer.
(struct posting-builder (out count last-id points) #:mutable)
(define (new-posting-builder)
  (posting-builder (open-output-bytes) 0 0 (open-output-bytes)))
(define (posting-builder-add! builder id)
  (define out (posting-builder-out builder))
  (define count (add1 (posting-builder-count builder)))
  (write-delta! out (- id (posting-builder-last-id builder)))
  (set-posting-builder-count! builder count)
  (set-posting-builder-last-id! builder id)
  (when (zero? (modulo count checkpoint-interval))
    (write-checkpoint! (posting-builder-points builder) id (file-position out))))
(define (finish-posting builder)
  (define out (posting-builder-out builder))
  (define data (bytes->immutable-bytes (get-output-bytes out #t)))
  (close-output-port out)
  (define point-out (posting-builder-points builder))
  (define points (bytes->immutable-bytes (get-output-bytes point-out #t)))
  (close-output-port point-out)
  (posting (posting-builder-count builder) data points))

(define (posting-cursor p)
  (cursor (posting-data p) 0 0 #f (posting-checkpoints p)))

(define (trigrams folded)
  (remove-duplicates
   (for/list ([i (in-range (max 0 (- (string-length folded) 2)))])
     (substring folded i (+ i 3)))))

;; A short-term directory stores block ordinals rather than file ordinals.
;; This bounds dense-term storage and avoids scanning unrelated blocks.
(define (short-terms name)
  (remove-duplicates
   (for*/list ([width (in-list '(1 2))]
               [i (in-range (max 0 (add1 (- (string-length name) width))))])
     (substring name i (+ i width)))))
(define (build-short-blocks count name-ref)
  (define table (make-hash))
  (for ([start (in-range 0 count short-block-size)] [block (in-naturals)])
    (define terms (make-hash))
    (for ([id (in-range start (min count (+ start short-block-size)))])
      (for ([term (in-list (short-terms (string-foldcase (name-ref id))))])
        (hash-set! terms term #t)))
    (for ([term (in-hash-keys terms)])
      (posting-builder-add! (hash-ref! table term new-posting-builder) block)))
  (for/hash ([(term builder) (in-hash table)])
    (values term (finish-posting builder))))
(define (search-short index q limit)
  (define p (hash-ref (segment-short-blocks index) q #f))
  (if (not p)
      '()
      (let ([c (posting-cursor p)] [name-ref (segment-name-ref index)])
        (let loop ([hits '()] [n 0])
          (define block (and (< n limit) (cursor-next! c)))
          (if (not block)
              (reverse hits)
              (let-values ([(next-hits next-n)
                            (for/fold ([out hits] [found n])
                                      ([id (in-range (* block short-block-size)
                                                     (min (segment-count index)
                                                          (* (add1 block) short-block-size)))]
                                       #:break (= found limit))
                              (if (string-contains? (string-foldcase (name-ref id)) q)
                                  (values (cons id out) (add1 found))
                                  (values out found)))])
                (loop next-hits next-n)))))))

(define (build-filename-segment names)
  (define folded (vector->immutable-vector
                  (for/vector ([name names]) (string->immutable-string (string-foldcase name)))))
  (build-filename-segment/accessor
   (vector-length folded) (lambda (id) (vector-ref folded id))))

;; The accessor must refer to an immutable source for the segment lifetime.
;; The full path table owns the only persistent filename bytes.
(define (build-filename-segment/accessor count name-ref)
  (define table (make-hash))
  (for ([id (in-range count)])
    (for ([gram (in-list (trigrams (string-foldcase (name-ref id))))])
      (posting-builder-add!
       (hash-ref! table gram new-posting-builder) id)))
  (segment count name-ref
           (for/hash ([(gram builder) (in-hash table)])
             (values gram (finish-posting builder)))
           (build-short-blocks count name-ref)))

(define (segment-posting-bytes index)
  (for/sum ([p (in-hash-values (segment-grams index))])
    (bytes-length (posting-data p))))

;; Advance each secondary cursor monotonically to the rarest candidate.
;; An exhausted cursor proves no later candidate can match.
;; Find the last checkpoint whose ID is <= target by binary search.
(define (checkpoint-at-or-before points target)
  (let loop ([lo 0] [hi (checkpoint-count points)])
    (if (= lo hi)
        (and (> lo 0) (sub1 lo))
        (let ([mid (quotient (+ lo hi) 2)])
          (if (<= (checkpoint-id points mid) target)
              (loop (add1 mid) hi)
              (loop lo mid))))))

(define (cursor-seek! c target)
  (define point
    (and (or (not (cursor-started? c)) (> target (cursor-id c)))
         (checkpoint-at-or-before (cursor-checkpoints c) target)))
  (define points (cursor-checkpoints c))
  (when (and point (> (checkpoint-offset points point) (cursor-offset c)))
    (set-cursor-id! c (checkpoint-id points point))
    (set-cursor-offset! c (checkpoint-offset points point))
    (set-cursor-started?! c #t))
  (let loop ()
    (cond [(not (cursor-started? c))
           (and (cursor-next! c) (loop))]
          [(>= (cursor-id c) target) (cursor-id c)]
          [(cursor-next! c) (loop)]
          [else #f])))

(define (search-postings postings name-ref q limit)
  (define ordered (sort postings < #:key posting-count))
  (define primary (posting-cursor (car ordered)))
  (define secondary
    (for/list ([p (in-list (cdr ordered))])
      (posting-cursor p)))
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
            [(and matches? (string-contains? (string-foldcase (name-ref id)) q))
             (loop (cons id hits) (add1 count))]
            [else (loop hits count)])])])))

;; Exact literal infix semantics, including short queries and repeated grams.
;; Results ordered by ordinal; production ranking remains a separate layer.
(define (segment-infix-search index query #:limit [limit 256])
  (unless (exact-nonnegative-integer? limit)
    (raise-argument-error 'segment-infix-search "exact-nonnegative-integer?" limit))
  (define q (string-foldcase query))
  (define name-ref (segment-name-ref index))
  (define grams (trigrams q))
  (cond
    [(or (zero? limit) (string=? q "")) '()]
    [(null? grams) (search-short index q limit)]
    [else
     (define postings
       (for/list ([g (in-list grams)]) (hash-ref (segment-grams index) g #f)))
     (if (memq #f postings) '() (search-postings postings name-ref q limit))]))

;; Deterministic term order and immutable compressed bytes. Checkpoints
;; are represented as pairs of absolute ordinal and next byte offset.
(define (segment-export-postings index)
  (export-dictionary (segment-grams index)))
(define (segment-export-short-postings index)
  (export-dictionary (segment-short-blocks index)))
(define (export-dictionary dictionary)
  (for/list ([gram (in-list (sort (hash-keys dictionary) string<?))])
    (define p (hash-ref dictionary gram))
    (list gram (posting-count p) (posting-data p)
          (let ([points (posting-checkpoints p)])
            (for/list ([i (in-range (checkpoint-count points))])
              (cons (checkpoint-id points i) (checkpoint-offset points i)))))))

;; Validate compressed ordinals and exact checkpoint positions without
;; constructing an expanded list or rebuilding the trigram dictionary.
(define (segment-import-postings names entries)
  (define folded
    (vector->immutable-vector
     (for/vector ([name names])
       (string->immutable-string (string-foldcase name)))))
  (segment-import-postings/accessor
   (vector-length folded) (lambda (id) (vector-ref folded id)) entries))

(define (segment-import-postings/accessor name-count name-ref entries
                                           #:short-postings [short #f])
  (segment name-count name-ref
           (import-dictionary name-count entries (lambda (n) (= n 3)))
           (if short
               (import-dictionary
                (quotient (+ name-count (sub1 short-block-size)) short-block-size)
                short (lambda (n) (<= 1 n 2)))
               (build-short-blocks name-count name-ref))))

(define (import-dictionary ordinal-count entries valid-width?)
  (define table (make-hash))
  (define (invalid)
    (raise-user-error 'segment-import-postings "invalid compressed posting or checkpoint"))
  (for ([entry (in-list entries)])
    (unless (and (list? entry) (= (length entry) 4)) (invalid))
    (define gram (car entry))
    (define count (cadr entry))
    (define data (caddr entry))
    (define points (cadddr entry))
    (unless (and (string? gram) (valid-width? (string-length gram))
                 (not (hash-has-key? table gram))
                 (exact-positive-integer? count)
                 (<= count ordinal-count)
                 (bytes? data) (list? points)
                 (= (length points) (quotient count checkpoint-interval)))
      (invalid))
    (define frozen (bytes->immutable-bytes data))
    (define c (cursor frozen 0 0 #f #""))
    (define remaining points)
    (define verified (open-output-bytes))
    (for ([i (in-range 1 (add1 count))])
      (define id (cursor-next! c))
      (unless (and id (< id ordinal-count)) (invalid))
      (when (zero? (modulo i checkpoint-interval))
        (define expected (cons id (cursor-offset c)))
        (unless (equal? (car remaining) expected) (invalid))
        (set! remaining (cdr remaining))
        (write-checkpoint! verified id (cursor-offset c))))
    (unless (= (cursor-offset c) (bytes-length frozen)) (invalid))
    (define packed (bytes->immutable-bytes (get-output-bytes verified #t)))
    (close-output-port verified)
    (hash-set! table (string->immutable-string gram)
               (posting count frozen packed)))
  (make-immutable-hash (hash->list table)))
