#lang racket/base
;; Experimental store recovery. One exclusive owner of a private directory
;; is required; generation files are immutable while referenced.
(require "file-index-manifest.rkt"
         "file-index-manifest-storage.rkt"
         "file-segment.rkt" "file-segment-storage.rkt"
         "file-segment-catalog.rkt"
         "file-index-snapshot.rkt" "file-index-journal.rkt")
(provide open-index-store index-store? index-store-manifest
         index-store-current index-store-apply! index-store-recover!)
(struct index-store (manifest journal))

(define (open-index-store directory)
  (define dir (path->complete-path directory))
  (define m (read-index-manifest dir))
  ;; Validate all referenced files before opening or modifying the WAL.
  (verify-manifest-segments! dir m)
  (define segments
    (for/list ([e (in-list (index-manifest-segments m))]
               [i (in-naturals)])
      (define seg (file-segment-load (build-path dir (manifest-segment-name m i))))
      (unless (= (file-segment-count seg) (segment-metadata-count e))
        (raise-user-error 'open-index-store "segment record count mismatch at ordinal ~a" i))
      seg))
  (define catalog (restore-segment-catalog segments))
  (define base (make-index-snapshot catalog #:windows? (index-manifest-windows? m)))
  (define wal (build-path dir (manifest-wal-name m)))
  ;; A published generation must already have a WAL. Silently creating
  ;; one here would erase evidence of lost committed incremental updates.
  (unless (and (not (link-exists? wal)) (file-exists? wal))
    (raise-user-error 'open-index-store "missing or linked generation WAL"))
  (index-store m (open-index-journal wal (index-manifest-generation m) base)))
(define (index-store-current store)
  (journal-current (index-store-journal store)))
(define (index-store-apply! store change)
  (journal-apply! (index-store-journal store) change))
(define (index-store-recover! store)
  (journal-recover! (index-store-journal store)))
