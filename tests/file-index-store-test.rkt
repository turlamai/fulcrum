#lang racket/base
(require rackunit racket/file
         "../app/core/file-index-store.rkt"
         "../app/core/file-index-manifest.rkt"
         "../app/core/file-index-manifest-storage.rkt"
         "../app/core/file-index-snapshot.rkt"
         "../app/core/file-index-wal.rkt")
(define (with-directory proc)
  (define dir (make-temporary-file "fulcrum-store-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir))
                (lambda () (delete-directory/files dir))))
(test-case "persistent multi-segment store replays all mutations on restart"
  (with-directory
    (lambda (dir)
      (define m (create-index-generation! dir
                    '("/a/report.txt" "/b/report.txt" "/c/other.log") #:batch-size 2))
      (check-equal? (length (index-manifest-segments m)) 2)
      (define store (open-index-store dir))
      (define before (index-store-current store))
      (check-equal? (snapshot-search-ids before "report") '(0 1))
      (index-store-apply! store (wal-change 'delete 0 #f))
      (index-store-apply! store (wal-change 'rename 1 "/b/renamed.txt"))
      (index-store-apply! store (wal-change 'add 3 "/d/report-new.txt"))
      (define after (index-store-current store))
      (check-equal? (snapshot-count after) 3)
      (check-equal? (snapshot-search-ids after "report") '(3))
      (check-equal? (snapshot-search-ids before "report") '(0 1))
      ;; Store holds no persistent open file handles. Stop using the
      ;; first owner before opening a new owner of the same directory.
      (define restarted (open-index-store dir))
      (define recovered (index-store-current restarted))
      (check-equal? (index-store-manifest restarted) m)
      (check-equal? (snapshot-next-ordinal recovered) 4)
      (for ([id (in-range 4)])
        (check-equal? (snapshot-ref recovered id) (snapshot-ref after id)))
      (check-equal? (snapshot-search recovered "report") '("/d/report-new.txt"))
      (index-store-apply! restarted (wal-change 'add 4 "/e/last.log"))
      (check-equal? (snapshot-ref (index-store-current (open-index-store dir)) 4)
                    "/e/last.log"))))
(test-case "identical base generation does not replay retired WAL"
  (with-directory
    (lambda (dir)
      (define paths '("/a/one.txt" "/b/two.txt"))
      (define a (create-index-generation! dir paths #:batch-size 1))
      (define store (open-index-store dir))
      (index-store-apply! store (wal-change 'delete 0 #f))
      (define b (create-index-generation! dir paths #:batch-size 1))
      (check-not-equal? (index-manifest-generation a) (index-manifest-generation b))
      (check-true (file-exists? (build-path dir (manifest-wal-name a))))
      (check-equal? (snapshot-ref (index-store-current (open-index-store dir)) 0)
                    "/a/one.txt"))))
(test-case "missing WAL fails closed without silently replacing lost history"
  (with-directory
    (lambda (dir)
      (define m (create-index-generation! dir '("/one.txt")))
      (define wal (build-path dir (manifest-wal-name m)))
      (delete-file wal)
      (check-exn exn:fail? (lambda () (open-index-store dir)))
      (check-false (file-exists? wal))
      (check-equal? (read-index-manifest dir) m))))
(test-case "corrupt segment is rejected before replay"
  (with-directory
    (lambda (dir)
      (define m (create-index-generation! dir '("/one.txt")))
      (define segment (build-path dir (manifest-segment-name m 0)))
      (define wal (build-path dir (manifest-wal-name m)))
      (define original-wal (file->bytes wal))
      (call-with-output-file* segment #:exists 'truncate
        (lambda (out) (write-bytes #"invalid" out)))
      (check-exn exn:fail? (lambda () (open-index-store dir)))
      (check-equal? (file->bytes wal) original-wal))))
(test-case "empty generation supports subsequent additions"
  (with-directory
    (lambda (dir)
      (create-index-generation! dir '())
      (define store (open-index-store dir))
      (check-equal? (snapshot-count (index-store-current store)) 0)
      (index-store-apply! store (wal-change 'add 0 "/first.txt"))
      (check-equal? (snapshot-search (index-store-current (open-index-store dir)) "first")
                    '("/first.txt")))))
