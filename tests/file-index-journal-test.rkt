#lang racket/base
(require rackunit racket/file racket/list
         "../app/core/file-segment-catalog.rkt"
         "../app/core/file-index-snapshot.rkt"
         "../app/core/file-index-wal.rkt"
         "../app/core/file-index-journal.rkt")
(test-case "journal publication, restart and incomplete tail repair"
  (define dir (make-temporary-file "fulcrum-journal-test-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define path (build-path dir "index.wal"))
      (define generation (make-bytes 20 9))
      (define base (make-index-snapshot (build-segment-catalog '("/a/old.txt"))))
      (define j (open-index-journal path generation base))
      (define old (journal-current j))
      (journal-apply! j (wal-change 'rename 0 "/a/new.txt"))
      (journal-apply! j (wal-change 'add 1 "/a/next.txt"))
      (check-equal? (snapshot-search old "old") '("/a/old.txt"))
      (check-equal? (snapshot-search (journal-current j) ".txt")
                    '("/a/new.txt" "/a/next.txt"))
      (define size (file-size path))
      (call-with-output-file path #:exists 'append
        (lambda (out) (write-bytes (bytes 17 0) out)))
      (define reopened (open-index-journal path generation base))
      (check-equal? (file-size path) size)
      (check-equal? (snapshot-count (journal-current reopened)) 2)
      (check-exn exn:fail?
                 (lambda () (journal-apply! reopened (wal-change 'add 99 "/bad"))))
      (check-exn exn:fail? (lambda () (journal-current reopened)))
      (check-equal? (snapshot-count (journal-recover! reopened)) 2)
      (journal-apply! reopened (wal-change 'delete 1 #f))
      (define-values (replayed seq boundary) (index-wal-replay path generation base))
      (check-equal? seq 3)
      (check-equal? boundary (file-size path))
      (check-equal? (snapshot-search replayed ".txt") '("/a/new.txt"))
      ;; Concurrent renames of distinct IDs must not lose any update.
      (define many-base
        (make-index-snapshot
         (build-segment-catalog
          (for/list ([i (in-range 32)]) (format "/old/~a.txt" i)))))
      (define many-path (build-path dir "many.wal"))
      (define many (open-index-journal many-path generation many-base))
      (define workers
        (for/list ([i (in-range 32)])
          (thread (lambda ()
                    (journal-apply! many
                                    (wal-change 'rename i (format "/new/new-~a.txt" i)))))))
      (for ([worker (in-list workers)]) (thread-wait worker))
      (define expected (for/list ([i (in-range 32)]) (format "/new/new-~a.txt" i)))
      (check-equal? (snapshot-search (journal-current many) "new-") expected)
      (define-values (many-replayed many-seq many-boundary)
        (index-wal-replay many-path generation many-base))
      (check-equal? many-seq 32)
      (check-equal? many-boundary (file-size many-path))
      (check-equal? (snapshot-search many-replayed "new-") expected))
    (lambda () (delete-directory/files dir))))
