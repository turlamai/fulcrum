#lang racket/base
;; Experimental single-writer journal. The caller owns serialization and
;; supplies the matching base snapshot and generation on every recovery.
(require file/sha1 racket/file "file-index-snapshot.rkt")
(provide index-wal-create! index-wal-append! index-wal-replay
         (struct-out wal-change))
(struct wal-change (operation id path) #:transparent)
(define magic #"FULWAL01")
(define max-record (* 1024 1024))
(define (invalid) (raise-user-error 'index-wal "invalid journal record or generation"))
(define (uint n width) (integer->integer-bytes n width #f #f))
(define (number b start end) (integer-bytes->integer b #f #f start end))
(define (digest b) (sha1-bytes (open-input-bytes b)))
(define (header generation)
  (unless (and (bytes? generation) (= (bytes-length generation) 20))
    (raise-argument-error 'index-wal "20-byte generation identifier" generation))
  (bytes-append magic generation))
(define (index-wal-create! path generation)
  (define h (header generation))
  (call-with-output-file path #:exists 'error
    (lambda (out)
      (unless (eq? (system-type 'os) 'windows)
        (file-or-directory-permissions path #o600))
      (write-bytes h out)
      (flush-output out)))
  (void))
(define (encode seq change)
  (define op (wal-change-operation change))
  (define id (wal-change-id change))
  (define path (wal-change-path change))
  (define tag (case op [(add) 1] [(delete) 2] [(rename) 3] [else (invalid)]))
  (unless (and (exact-nonnegative-integer? id)
               (if (= tag 2) (not path) (string? path)))
    (invalid))
  (define payload
    (bytes-append (uint seq 8) (bytes tag) (uint id 8)
                  (if path (string->bytes/utf-8 path) #"")))
  (unless (<= (bytes-length payload) max-record) (invalid))
  (bytes-append (uint (bytes-length payload) 4) (digest payload) payload))
(define (decode b expected)
  (unless (and (>= (bytes-length b) 17) (= (number b 0 8) expected)) (invalid))
  (define id (number b 9 17))
  (case (bytes-ref b 8)
    [(1) (wal-change 'add id (bytes->string/utf-8 b #f 17))]
    [(2) (unless (= (bytes-length b) 17) (invalid)) (wal-change 'delete id #f)]
    [(3) (wal-change 'rename id (bytes->string/utf-8 b #f 17))]
    [else (invalid)]))
(define (apply-change s c)
  (define id (wal-change-id c))
  (case (wal-change-operation c)
    [(add)
     (unless (= id (snapshot-next-ordinal s)) (invalid))
     (snapshot-add s (wal-change-path c))]
    [(delete) (snapshot-delete s id)]
    [(rename) (snapshot-rename s id (wal-change-path c))]
    [else (invalid)]))
;; Returns recovered snapshot, next sequence, and valid byte boundary.
;; Only incomplete final frames are recoverable. A complete bad frame fails.
(define (index-wal-replay path generation base)
  (call-with-input-file path
    (lambda (in)
      (unless (equal? (read-bytes 28 in) (header generation)) (invalid))
      (let loop ([s base] [seq 0] [boundary 28])
        (define prefix (read-bytes 4 in))
        (cond
          [(or (eof-object? prefix) (< (bytes-length prefix) 4))
           (values s seq boundary)]
          [else
           (define n (number prefix 0 4))
           (unless (<= 17 n max-record) (invalid))
           (define checksum (read-bytes 20 in))
           (cond
             [(or (eof-object? checksum) (< (bytes-length checksum) 20))
              (values s seq boundary)]
             [else
              (define payload (read-bytes n in))
              (cond
                [(or (eof-object? payload) (< (bytes-length payload) n))
                 (values s seq boundary)]
                [else
                 (unless (bytes=? checksum (digest payload)) (invalid))
                 (loop (apply-change s (decode payload seq))
                       (add1 seq) (file-position in))])])])))))
;; Caller must hold the single-writer lock across replay and append.
;; Validate and compute the new snapshot before touching disk. Refuse stale
;; or incomplete tails: recovery/truncation is an explicit caller decision.
(define (index-wal-append! path generation s seq boundary change)
  (define next (apply-change s change))
  (define frame (encode seq change))
  (unless (= (file-size path) boundary) (invalid))
  (call-with-input-file path
    (lambda (in)
      (unless (equal? (read-bytes 28 in) (header generation)) (invalid))))
  (call-with-output-file path #:exists 'append
    (lambda (out)
      (write-bytes frame out)
      (flush-output out)))
  (values next (add1 seq) (+ boundary (bytes-length frame))))
