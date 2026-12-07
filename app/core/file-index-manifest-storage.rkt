#lang racket/base
;; Single writer, private index directory. Publication is an atomic rename
;; on the same filesystem; this is not an fsync/power-loss guarantee.
(require racket/file racket/path file/sha1 "file-index-manifest.rkt")
(provide read-index-manifest publish-index-manifest! verify-manifest-segments!)
(define max-manifest-bytes (+ 49 (* 36 65536)))
(define (read-index-manifest directory)
  (call-with-input-file* (build-path directory "manifest.bin")
    (lambda (in)
      (define data (read-bytes (add1 max-manifest-bytes) in))
      (unless (and (bytes? data) (<= (bytes-length data) max-manifest-bytes))
        (raise-user-error 'read-index-manifest "invalid manifest size"))
      (bytes->manifest data))))
(define (verify-manifest-segments! directory m)
  (for ([entry (in-list (index-manifest-segments m))]
        [ordinal (in-naturals)])
    (define path (build-path directory (manifest-segment-name m ordinal)))
    (when (link-exists? path)
      (raise-user-error 'verify-manifest-segments! "unexpected segment link: ~a" path))
    (unless (and (file-exists? path)
                 (= (file-size path) (segment-metadata-size entry))
                 (bytes=? (call-with-input-file* path sha1-bytes)
                          (segment-metadata-digest entry)))
      (raise-user-error 'verify-manifest-segments! "missing or corrupt segment: ~a" path)))
  (void))
(define (publish-index-manifest! directory m)
  (define dir (path->complete-path directory))
  ;; Never publish metadata pointing at missing or corrupt segment bytes.
  ;; The single writer must not mutate generation files after verification.
  (verify-manifest-segments! dir m)
  (define target (build-path dir "manifest.bin"))
  (define tmp (make-temporary-file "manifest-~a.tmp" #f dir))
  (dynamic-wind
    void
    (lambda ()
      (unless (eq? (system-type 'os) 'windows)
        (file-or-directory-permissions tmp #o600))
      (call-with-output-file* tmp #:exists 'truncate
        (lambda (out)
          (write-bytes (manifest->bytes m) out)
          (flush-output out)))
      ;; Never delete the active manifest to work around replacement errors.
      (rename-file-or-directory tmp target #t))
    (lambda () (when (file-exists? tmp) (delete-file tmp))))
  (void))
