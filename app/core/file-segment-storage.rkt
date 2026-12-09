#lang racket/base
;; Version 2 experimental segment container (V1 remains readable). All integers are unsigned LE.
;; SHA-1 detects accidental corruption, not malicious modification.
(require file/sha1 racket/file racket/path ffi/unsafe ffi/winapi "file-segment.rkt")
(provide file-segment-save! file-segment-load)

(define magic-v1 #"FULIDX01")
(define magic-v2 #"FULIDX02")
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
  (write-dictionary out entries)
  (write-dictionary out (file-segment-export-short-postings index)))
(define (write-dictionary out entries)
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
(define (read-dictionary in total)
  (define terms (read-u32 in))
  (unless (<= terms (quotient (- total (file-position in)) 16)) (invalid))
  (for/list ([i (in-range terms)])
      (define gram (bytes->string/utf-8 (read-block in total) #f))
      (define count (read-u32 in))
      (define data (read-block in total))
      (define points (read-u32 in))
      (unless (<= points (quotient (- total (file-position in)) 8)) (invalid))
      (list gram count data
            (for/list ([j (in-range points)])
              (cons (read-u32 in) (read-u32 in))))))
(define (decode in total v2?)
  (define pool (read-block in total))
  (define dirs (read-block in total))
  (define records (read-block in total))
  (define entries (read-dictionary in total))
  (define short (and v2? (read-dictionary in total)))
  (unless (= (file-position in) total) (invalid))
  (file-segment-import pool dirs records entries #:short-postings short))

;; Resolve the native API only on Windows. Keep the operation on the
;; same volume and never fall back to deleting the destination.
(define windows-move
  (and (eq? (system-type 'os) 'windows)
       (get-ffi-obj "MoveFileExW" (ffi-lib "kernel32")
                    (_fun #:abi winapi #:save-errno 'windows
                          _string/utf-16 _string/utf-16 _uint32 -> _int))))
(define (replace-segment-file! temp target)
  (if windows-move
      (let retry ([remaining 8] [delay 0.025])
        (define result
          (windows-move (path->string temp) (path->string target) #x1))
        (when (zero? result)
          (define code (saved-errno))
          (if (and (memv code '(5 32 33)) (positive? remaining)
                   (file-exists? temp))
              (begin (sleep delay)
                     (retry (sub1 remaining) (min 0.4 (* 2 delay))))
              (raise
               (exn:fail:filesystem
                (format "file-segment-save!: MoveFileExW failed (win32=~a): ~a -> ~a"
                        code temp target)
                (current-continuation-marks))))))
      (rename-file-or-directory temp target #t)))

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
          (write-bytes magic-v2 out)
          ;; Reserve length and checksum fields; stream sections directly.
          (write-bytes (make-bytes 24 0) out)
          (encode index out)
          (flush-output out)))
      (define length (- (file-size temp) 32))
      (when (> length max-payload)
        (raise-user-error 'file-segment-save! "segment exceeds container size limit"))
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
      (replace-segment-file! temp target))
    (lambda () (when (file-exists? temp) (delete-file temp))))
  (void))

(define (file-segment-load path)
  (define in (open-input-file path))
  (dynamic-wind
    void
    (lambda ()
      (define version (exact-read in 8))
      (define v2? (bytes=? version magic-v2))
      (unless (or v2? (bytes=? version magic-v1)) (invalid))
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
      (decode in (+ start length) v2?))
    (lambda () (close-input-port in))))
