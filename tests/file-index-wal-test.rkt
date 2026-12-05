#lang racket/base
(require rackunit racket/file
         "../app/core/file-segment-catalog.rkt"
         "../app/core/file-index-snapshot.rkt"
         "../app/core/file-index-wal.rkt")
(test-case "journal replay, generation binding and every truncated tail"
  (define dir (make-temporary-file "fulcrum-wal-test-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define path (build-path dir "index.wal"))
      (define generation (make-bytes 20 7))
      (define base (make-index-snapshot
                    (build-segment-catalog '("/a/report.txt" "/b/old.txt"))))
      (index-wal-create! path generation)
      (define-values (s0 q0 b0) (index-wal-replay path generation base))
      (check-equal? q0 0)
      (check-equal? b0 28)
      (define-values (s1 q1 b1)
        (index-wal-append! path generation s0 q0 b0
                           (wal-change 'add 2 "/a/设计报告.txt")))
      (define-values (s2 q2 b2)
        (index-wal-append! path generation s1 q1 b1
                           (wal-change 'delete 0 #f)))
      (define-values (s3 q3 b3)
        (index-wal-append! path generation s2 q2 b2
                           (wal-change 'rename 1 "/b/new.txt")))
      (define full (file->bytes path))
      (define (replace! bytes)
        (call-with-output-file path #:exists 'truncate
          (lambda (out) (write-bytes bytes out))))
      (define-values (recovered seq boundary)
        (index-wal-replay path generation base))
      (check-equal? seq 3)
      (check-equal? boundary b3)
      (check-equal? (snapshot-count recovered) 2)
      (check-equal? (snapshot-search recovered ".txt")
                    (snapshot-search s3 ".txt"))
      (check-equal? (snapshot-search recovered "old") '())
      (check-equal? (snapshot-search recovered "设计") '("/a/设计报告.txt"))
      (check-exn exn:fail?
                 (lambda () (index-wal-replay path (make-bytes 20 8) base)))
      (check-exn exn:fail?
                 (lambda () (index-wal-append! path generation s2 q2 b2
                                               (wal-change 'rename 1 "stale"))))
      (check-exn exn:fail?
                 (lambda () (index-wal-append! path generation s3 q3 b3
                                               (wal-change 'add 99 "/invalid"))))
      (check-equal? (file->bytes path) full)
      (for ([end (in-range b2 b3)])
        (replace! (subbytes full 0 end))
        (define-values (partial q b) (index-wal-replay path generation base))
        (check-equal? q 2)
        (check-equal? b b2)
        (check-equal? (snapshot-search partial ".txt") (snapshot-search s2 ".txt")))
      (define corrupt (bytes-copy full))
      (bytes-set! corrupt (+ b1 24) (bitwise-xor 1 (bytes-ref corrupt (+ b1 24))))
      (replace! corrupt)
      (check-exn exn:fail? (lambda () (index-wal-replay path generation base))))
    (lambda () (delete-directory/files dir))))
