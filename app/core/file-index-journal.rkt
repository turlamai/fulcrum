#lang racket/base
;; One owner per WAL path. Readers retain immutable published snapshots.
;; This is an in-process lock, not an interprocess lock or fsync guarantee.
(require racket/file "file-index-wal.rkt" "file-index-snapshot.rkt")
(provide open-index-journal journal-current journal-apply! journal-recover!)

(struct state (snapshot sequence boundary) #:transparent)
(struct journal (path generation base lock published failed?) #:mutable)

(define (recover path generation base)
  (define-values (s seq boundary) (index-wal-replay path generation base))
  ;; Replay must succeed before touching the file. Only an incomplete tail
  ;; identified by the decoder is removed, never a bad complete record.
  (unless (= (file-size path) boundary)
    (call-with-output-file path #:exists 'update
      (lambda (out)
        (file-truncate out boundary)
        (flush-output out))))
  (state s seq boundary))

(define (open-index-journal path generation base)
  (define target (path->complete-path path))
  (define frozen (bytes->immutable-bytes generation))
  (unless (file-exists? target) (index-wal-create! target frozen))
  (journal target frozen base (make-semaphore 1)
           (recover target frozen base) #f))

(define (journal-current j)
  (call-with-semaphore (journal-lock j)
    (lambda ()
      (when (journal-failed? j)
        (raise-user-error 'journal-current "journal requires recovery"))
      (state-snapshot (journal-published j)))))

;; Publish only after the WAL append completes. If any exception or break
;; interrupts the transaction, block further access until replay resolves
;; whether a complete record was written.
(define (journal-apply! j change)
  (call-with-semaphore (journal-lock j)
    (lambda ()
      (when (journal-failed? j)
        (raise-user-error 'journal-apply! "journal requires recovery"))
      (define old (journal-published j))
      (dynamic-wind
        (lambda () (set-journal-failed?! j #t))
        (lambda ()
          (define-values (s seq boundary)
            (index-wal-append! (journal-path j) (journal-generation j)
                               (state-snapshot old) (state-sequence old)
                               (state-boundary old) change))
          (parameterize-break #f
            (set-journal-published! j (state s seq boundary))
            (set-journal-failed?! j #f))
          s)
        void))))

(define (journal-recover! j)
  (call-with-semaphore (journal-lock j)
    (lambda ()
      (set-journal-failed?! j #t)
      (define restored
        (recover (journal-path j) (journal-generation j) (journal-base j)))
      (parameterize-break #f
        (set-journal-published! j restored)
        (set-journal-failed?! j #f))
      (state-snapshot restored))))
