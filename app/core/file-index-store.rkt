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
         index-store-current index-store-apply! index-store-recover!
         index-store-compact! index-store-compaction-needed?)
(struct index-store (manifest journal directory lock retired?) #:mutable)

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
  (index-store m (open-index-journal wal (index-manifest-generation m) base)
               dir (make-semaphore 1) #f))
;; Serialize operations on this owner, including the entire compaction.
;; Independent owners/processes still require external exclusion.
(define (with-active-store store who proc)
  (call-with-semaphore (index-store-lock store)
    (lambda ()
      (when (index-store-retired? store)
        (raise-user-error who "store retired; reopen active generation"))
      (proc))))
(define (assert-current-generation! store who)
  (unless (bytes=? (index-manifest-generation
                    (read-index-manifest (index-store-directory store)))
                   (index-manifest-generation (index-store-manifest store)))
    (set-index-store-retired?! store #t)
    (raise-user-error who "stale generation; reopen active store")))
(define (index-store-current store)
  (with-active-store store 'index-store-current
    (lambda () (journal-current (index-store-journal store)))))
(define (index-store-apply! store change)
  (with-active-store store 'index-store-apply!
    (lambda ()
      (assert-current-generation! store 'index-store-apply!)
      (journal-apply! (index-store-journal store) change))))
(define (index-store-recover! store)
  (with-active-store store 'index-store-recover!
    (lambda ()
      (assert-current-generation! store 'index-store-recover!)
      (journal-recover! (index-store-journal store)))))

;; A cheap maintenance hint, not a scheduler. The exclusive owner chooses
;; an idle maintenance window and calls compact! explicitly. Bound both
;; replay size and linear overlay search; use a minimum tombstone count
;; to avoid rebuilding tiny indexes repeatedly.
(define (index-store-compaction-needed? store
                                       #:wal-bytes [wal-bytes (* 16 1024 1024)]
                                       #:overlay-count [overlay-count 4096]
                                       #:min-dead [min-dead 1024])
  (for ([limit (in-list (list wal-bytes overlay-count min-dead))])
    (unless (exact-positive-integer? limit)
      (raise-argument-error 'index-store-compaction-needed? "exact-positive-integer?" limit)))
  (with-active-store store 'index-store-compaction-needed?
    (lambda ()
      (assert-current-generation! store 'index-store-compaction-needed?)
      (define snapshot (journal-current (index-store-journal store)))
      (define total (snapshot-next-ordinal snapshot))
      (define dead (- total (snapshot-count snapshot)))
      (define wal (build-path (index-store-directory store)
                              (manifest-wal-name (index-store-manifest store))))
      (or (>= (file-size wal) (+ 28 wal-bytes))
          (>= (snapshot-overlay-count snapshot) overlay-count)
          (and (>= dead min-dead) (>= (* 4 dead) total))))))

;; Offline compaction for one exclusive owner. Return a fresh store with
;; new snapshot-local ordinals. Retire the old handle BEFORE publication,
;; even on failure, so callers must reopen whichever generation is active.
;; Previously returned immutable snapshots remain readable.
(define (index-store-compact! store #:batch-size [batch-size 65536])
  (with-active-store store 'index-store-compact!
    (lambda ()
      (assert-current-generation! store 'index-store-compact!)
      (unless (exact-positive-integer? batch-size)
        (raise-argument-error 'index-store-compact! "exact-positive-integer?" batch-size))
      (define snapshot (journal-current (index-store-journal store)))
      (define dir (index-store-directory store))
      (set-index-store-retired?! store #t)
      (create-index-generation! dir (in-snapshot-live-paths snapshot)
                                #:windows? (index-manifest-windows? (index-store-manifest store))
                                #:batch-size batch-size)
      (open-index-store dir))))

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
