#lang racket/base
;; Lossless path dictionary for experimental immutable filename segments.
;; The caller chooses path syntax explicitly, independent of the host OS.
(require racket/list racket/vector)
(provide build-path-table path-table-count path-table-ref path-table-name
         path-table-string-bytes path-table-directory-count)

;; Directory nodes share parent prefixes. String references are byte offsets
;; and lengths in a single UTF-8 pool. No filesystem access or normalization.
(struct span (offset length) #:transparent)
(struct directory (parent component) #:transparent)
(struct record (parent name) #:transparent)
(struct path-table (pool directories records) #:transparent)

(define (build-path-table paths #:windows? [windows? #f])
  (define out (open-output-bytes))
  (define strings (make-hash))
  (define (intern text)
    (hash-ref! strings text
               (lambda ()
                 (define data (string->bytes/utf-8 text))
                 (define offset (file-position out))
                 (write-bytes data out)
                 (span offset (bytes-length data)))))
  (define nodes (make-hash))
  (define directories '())
  (define next-id 0)
  (define (intern-dir parent component)
    (define key (cons parent component))
    (hash-ref! nodes key
               (lambda ()
                 (define id next-id)
                 (set! next-id (add1 next-id))
                 (set! directories
                       (cons (directory parent (intern component)) directories))
                 id)))
  (define (separator? c)
    (or (char=? c #\/) (and windows? (char=? c #\\))))
  (define records
    (for/vector ([path paths])
      (unless (string? path)
        (raise-argument-error 'build-path-table "string?" path))
      ;; Include separators in directory components: repeated separators,
      ;; UNC, drive roots and display spelling round-trip exactly.
      (define-values (parent start)
        (for/fold ([parent #f] [start 0])
                  ([c (in-string path)] [i (in-naturals)]
                   #:when (separator? c))
          (values (intern-dir parent (substring path start (add1 i)))
                  (add1 i))))
      (record parent (intern (substring path start)))))
  (path-table (bytes->immutable-bytes (get-output-bytes out))
              (vector->immutable-vector (list->vector (reverse directories)))
              (vector->immutable-vector records)))

(define (path-table-count table)
  (vector-length (path-table-records table)))
(define (path-table-directory-count table)
  (vector-length (path-table-directories table)))
(define (path-table-string-bytes table)
  (bytes-length (path-table-pool table)))
(define (span-text table ref)
  (bytes->string/utf-8 (path-table-pool table) #f
                      (span-offset ref) (+ (span-offset ref) (span-length ref))))
(define (path-table-name table id)
  (span-text table (record-name (vector-ref (path-table-records table) id))))
(define (path-table-ref table id)
  (define entry (vector-ref (path-table-records table) id))
  (let loop ([parent (record-parent entry)]
             [parts (list (span-text table (record-name entry)))])
    (if parent
        (let ([node (vector-ref (path-table-directories table) parent)])
          (loop (directory-parent node)
                (cons (span-text table (directory-component node)) parts)))
        (apply string-append parts))))
