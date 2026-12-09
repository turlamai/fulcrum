#lang racket/base
;; Experimental store recovery. One exclusive owner of a private directory
;; is required; generation files are immutable while referenced.
(require racket/file file/sha1
         "file-index-wal.rkt"
         "file-index-manifest.rkt"
         "file-index-manifest-storage.rkt"
         "file-segment.rkt" "file-segment-storage.rkt"
         "file-segment-catalog.rkt"
         "file-index-snapshot.rkt" "file-index-journal.rkt")
(provide create-index-generation! open-index-store index-store? index-store-manifest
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

;; Caller owns the directory exclusively and has quiesced any previous
;; store. Publish last; failures may leave unreferenced generation files
;; but never remove the previously published manifest or its WAL.
(define (create-index-generation! directory paths
                                  #:windows? [windows? #f]
                                  #:batch-size [batch-size 65536])
  (define dir (path->complete-path directory))
  (define catalog (build-segment-catalog paths #:windows? windows?
                                        #:batch-size batch-size))
  (make-directory* dir)
  (define staging (make-temporary-file "index-stage-~a" 'directory dir))
  (dynamic-wind
    void
    (lambda ()
      (unless (eq? (system-type 'os) 'windows)
        (file-or-directory-permissions staging #o700))
      (define entries
        (for/list ([seg (in-list (segment-catalog-segments catalog))]
                   [i (in-naturals)])
          (define target (build-path staging (format "~a.bin" i)))
          (file-segment-save! seg target)
          (segment-metadata (file-segment-count seg) (file-size target)
                            (call-with-input-file* target sha1-bytes))))
      (define m (make-index-manifest windows? entries))
      (for ([e (in-list entries)] [i (in-naturals)])
        ;; No overwrite: generation collisions must fail closed.
        (rename-file-or-directory (build-path staging (format "~a.bin" i))
                                  (build-path dir (manifest-segment-name m i))))
      (define wal (build-path dir (manifest-wal-name m)))
      (index-wal-create! wal (index-manifest-generation m))
      (publish-index-manifest! dir m)
      m)
    (lambda () (delete-directory/files staging))))
