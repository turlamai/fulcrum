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

(test-case "compaction preserves live paths and retires old store"
  (with-directory
    (lambda (dir)
      (define a (create-index-generation! dir
                    '("/a/old.txt" "/b/keep.txt" "/c/remove.txt" "/b/keep.txt")
                    #:batch-size 2))
      (define old (open-index-store dir))
      (index-store-apply! old (wal-change 'rename 0 "/a/new.txt"))
      (index-store-apply! old (wal-change 'delete 2 #f))
      (index-store-apply! old (wal-change 'add 4 "/d/extra.txt"))
      (define snapshot (index-store-current old))
      (define old-wal (build-path dir (manifest-wal-name a)))
      (define history (file->bytes old-wal))
      (define fresh (index-store-compact! old #:batch-size 2))
      (define b (index-store-manifest fresh))
      (check-not-equal? (index-manifest-generation a) (index-manifest-generation b))
      (check-equal? (index-manifest-count b) 4)
      (check-equal? (length (index-manifest-segments b)) 2)
      (define live (index-store-current fresh))
      (check-equal? (snapshot-next-ordinal live) 4)
      (check-equal? (for/list ([p (in-snapshot-live-paths live)]) p)
                    '("/a/new.txt" "/b/keep.txt" "/b/keep.txt" "/d/extra.txt"))
      (check-equal? (snapshot-search-ids live "keep") '(1 2))
      (check-equal? (snapshot-search live "remove") '())
      (check-equal? (snapshot-search live "old") '())
      (check-equal? (snapshot-ref snapshot 4) "/d/extra.txt")
      (check-false (snapshot-ref snapshot 2))
      (check-exn exn:fail? (lambda () (index-store-current old)))
      (check-exn exn:fail? (lambda () (index-store-recover! old)))
      (check-exn exn:fail? (lambda () (index-store-apply! old (wal-change 'add 5 "/bad.txt"))))
      (check-equal? (file->bytes old-wal) history)
      (check-equal? (file-size (build-path dir (manifest-wal-name b))) 28)
      (index-store-apply! fresh (wal-change 'add 4 "/next.log"))
      (define restarted (open-index-store dir))
      (check-equal? (index-store-manifest restarted) b)
      (check-equal? (snapshot-ref (index-store-current restarted) 4) "/next.log"))))
(test-case "compaction of entirely deleted generation supports empty base"
  (with-directory
    (lambda (dir)
      (create-index-generation! dir '("/gone.txt"))
      (define old (open-index-store dir))
      (index-store-apply! old (wal-change 'delete 0 #f))
      (define fresh (index-store-compact! old))
      (check-equal? (index-manifest-count (index-store-manifest fresh)) 0)
      (check-equal? (snapshot-next-ordinal (index-store-current fresh)) 0)
      (index-store-apply! fresh (wal-change 'add 0 "/first.log"))
      (check-equal? (snapshot-ref (index-store-current (open-index-store dir)) 0) "/first.log"))))
(test-case "stale owner refuses writes after external generation replacement"
  (with-directory
    (lambda (dir)
      (define a (create-index-generation! dir '("/old.txt")))
      (define old (open-index-store dir))
      (define wal (build-path dir (manifest-wal-name a)))
      (define before (file->bytes wal))
      (create-index-generation! dir '("/new.txt"))
      (check-exn exn:fail? (lambda () (index-store-apply! old (wal-change 'add 1 "/stale.txt"))))
      (check-equal? (file->bytes wal) before)
      (check-equal? (snapshot-search (index-store-current (open-index-store dir)) "new") '("/new.txt")))))

(test-case "maintenance hint bounds WAL and overlay growth without mutating store"
  (with-directory
    (lambda (dir)
      (create-index-generation! dir '("/a.txt" "/b.txt" "/c.txt" "/d.txt"))
      (define store (open-index-store dir))
      (define (needed? #:wal [wal 1000000] #:overlay [overlay 100] #:dead [dead 100])
        (index-store-compaction-needed? store #:wal-bytes wal
                                      #:overlay-count overlay #:min-dead dead))
      (check-false (needed? #:wal 1 #:overlay 1 #:dead 1))
      (index-store-apply! store (wal-change 'rename 0 "/renamed.txt"))
      (check-true (needed? #:wal 1))
      (check-true (needed? #:overlay 1))
      (check-false (needed?))
      (index-store-apply! store (wal-change 'delete 1 #f))
      (check-true (needed? #:dead 1))
      (check-false (needed? #:dead 2))
      (check-equal? (snapshot-search (index-store-current store) "renamed") '("/renamed.txt"))
      (check-exn exn:fail:contract? (lambda () (needed? #:wal 0)))
      (define fresh (index-store-compact! store))
      (check-false (index-store-compaction-needed? fresh #:wal-bytes 1
                                                 #:overlay-count 1 #:min-dead 1))
      (check-exn exn:fail? (lambda () (needed?))))))
