#lang racket/base
;; Version 1 experimental segment container. All integers are unsigned LE.
;; SHA-1 detects accidental corruption, not malicious modification.
(require file/sha1 racket/file racket/path "file-segment.rkt")
(provide file-segment-save! file-segment-load)

(define magic #"FULIDX01")
(define max-payload (* 512 1024 1024))
(define (invalid)
  (raise-user-error 'file-segment-load "invalid, truncated or unsupported index file"))
(define (u32 out n)
  (write-bytes (integer->integer-bytes n 4 #f #f) out))
(define (exact-read in n)
  (define b (read-bytes n in))
  (unless (and (bytes? b) (= (bytes-length b) n)) (invalid))
  b)
(define (read-u32 in)
  (integer-bytes->integer (exact-read in 4) #f #f))
(define (write-block out b)
  (u32 out (bytes-length b))
  (write-bytes b out))
(define (read-block in total)
  (define n (read-u32 in))
  (unless (<= n (- total (file-position in))) (invalid))
  (exact-read in n))
(define (encode index out)
  (define-values (pool dirs records entries) (file-segment-export index))
  (for ([b (in-list (list pool dirs records))]) (write-block out b))
  (u32 out (length entries))
  (for ([entry (in-list entries)])
    (write-block out (string->bytes/utf-8 (car entry)))
    (u32 out (cadr entry))
    (write-block out (caddr entry))
    (define points (cadddr entry))
    (u32 out (length points))
    (for ([p (in-list points)])
      (u32 out (car p))
      (u32 out (cdr p)))))
(define (decode in total)
  (define pool (read-block in total))
  (define dirs (read-block in total))
  (define records (read-block in total))
  (define terms (read-u32 in))
  (unless (<= terms (quotient (- total (file-position in)) 16)) (invalid))
  (define entries
    (for/list ([i (in-range terms)])
      (define gram (bytes->string/utf-8 (read-block in total) #f))
      (define count (read-u32 in))
      (define data (read-block in total))
      (define points (read-u32 in))
      (unless (<= points (quotient (- total (file-position in)) 8)) (invalid))
      (list gram count data
            (for/list ([j (in-range points)])
              (cons (read-u32 in) (read-u32 in))))))
  (unless (= (file-position in) total) (invalid))
  (file-segment-import pool dirs records entries))

;; Same-directory temporary file, close before rename. This prevents a
;; partially written destination on ordinary process failure; no fsync
;; durability promise is made for power loss.
(define (file-segment-save! index destination)
  (define target (path->complete-path destination))
  (define parent (path-only target))
  (define temp (make-temporary-file "fulcrum-segment-~a.tmp" #f parent))
  (dynamic-wind
    void
    (lambda ()
      (unless (eq? (system-type 'os) 'windows)
        (file-or-directory-permissions temp #o600))
      (call-with-output-file temp #:exists 'truncate
        (lambda (out)
          (write-bytes magic out)
          ;; Reserve length and checksum fields; stream sections directly.
          (write-bytes (make-bytes 24 0) out)
          (encode index out)
          (flush-output out)))
      (define length (- (file-size temp) 32))
      (when (> length max-payload)
        (raise-user-error 'file-segment-save! "segment exceeds v1 size limit"))
      (define checksum
        (call-with-input-file temp
          (lambda (in)
            (file-position in 32)
            (sha1-bytes in))))
      (call-with-output-file temp #:exists 'update
        (lambda (out)
          (file-position out 8)
          (u32 out length)
          (write-bytes checksum out)
          (flush-output out)))
      ;; Windows antivirus/indexers may briefly hold a newly closed file.
      ;; Retry only filesystem failures, without deleting the old target.
      (let retry ([remaining 8] [delay 0.025])
        (with-handlers ([exn:fail:filesystem?
                         (lambda (e)
                           (if (and (eq? (system-type 'os) 'windows)
                                    (positive? remaining)
                                    (file-exists? temp))
                               (begin (sleep delay)
                                      (retry (sub1 remaining) (min 0.4 (* 2 delay))))
                               (raise e)))])
          (rename-file-or-directory temp target #t))))
    (lambda () (when (file-exists? temp) (delete-file temp))))
  (void))

(define (file-segment-load path)
  (call-with-input-file path
    (lambda (in)
      (unless (bytes=? (exact-read in 8) magic) (invalid))
      (define length (read-u32 in))
      (unless (<= length max-payload) (invalid))
      (define checksum (exact-read in 20))
      ;; Validate length against the opened file before allocating.
      (define start (file-position in))
      (file-position in eof)
      (unless (= (- (file-position in) start) length) (invalid))
      (file-position in start)
      ;; Hash the opened file before decoding. Rewind the same handle,
      ;; then read each bounded section instead of copying the payload.
      (unless (bytes=? checksum (sha1-bytes in)) (invalid))
      (unless (= (file-position in) (+ start length)) (invalid))
      (file-position in start)
      (decode in (+ start length)))))
