#lang racket/base
(require rackunit racket/list
         "../app/core/file-segment-catalog.rkt"
         "../app/core/file-index-snapshot.rkt")
(test-case "snapshot isolation and deletion-aware global limits"
  (define base (build-segment-catalog
                (for/list ([i (in-range 300)]) (format "/a/final-~a.txt" i))
                #:batch-size 32))
  (define old (make-index-snapshot base))
  (define deleted
    (for/fold ([s old]) ([id (in-range 270)]) (snapshot-delete s id)))
  (check-equal? (snapshot-count old) 300)
  (check-equal? (snapshot-count deleted) 30)
  (check-equal? (snapshot-search-ids old "final" #:limit 3) '(0 1 2))
  (check-equal? (snapshot-search-ids deleted "final" #:limit 3) '(270 271 272))
  (define changed (snapshot-rename deleted 270 "/b/设计报告.txt"))
  (define added (snapshot-add changed "/b/final-new.txt"))
  (check-equal? (snapshot-search-ids added "final" #:limit 31)
                (append (range 271 300) '(300)))
  (check-equal? (snapshot-search added "计报告") '("/b/设计报告.txt"))
  (check-equal? (snapshot-ref deleted 270) "/a/final-270.txt")
  (check-equal? (snapshot-count added) 31)
  (check-equal? (snapshot-count (snapshot-delete deleted 0)) 30)
  (check-exn exn:fail? (lambda () (snapshot-rename deleted 0 "new")))
  (check-equal? (snapshot-search added "final" #:limit 0) '()))
(test-case "Windows basename and replacement semantics"
  (define old (make-index-snapshot
               (build-segment-catalog '("C:\\x\\one.txt" "D:\\x\\two.txt")
                                      #:windows? #t)
               #:windows? #t))
  (define s (snapshot-add (snapshot-rename old 0 "C:\\one.txt\\other.bin")
                          "\\\\server\\share\\TWO.TXT"))
  (check-equal? (snapshot-search s "one.txt") '())
  (check-equal? (snapshot-search-ids s "two.txt") '(1 2))
  (check-equal? (snapshot-search-ids (snapshot-delete s 2) "two.txt") '(1))
  (check-equal? (snapshot-search s "") '()))

(test-case "compaction input streams live paths and preserves duplicates"
  (define base (make-index-snapshot (build-segment-catalog '("/a.txt" "/b.txt" "/a.txt") #:batch-size 2)))
  (define changed (snapshot-add (snapshot-rename (snapshot-delete base 1) 0 "/renamed.txt") "/a.txt"))
  (define final (snapshot-delete changed 3))
  (check-equal? (for/list ([p (in-snapshot-live-paths base)]) p)
                '("/a.txt" "/b.txt" "/a.txt"))
  (check-equal? (for/list ([p (in-snapshot-live-paths changed)]) p)
                '("/renamed.txt" "/a.txt" "/a.txt"))
  (check-equal? (for/list ([p (in-snapshot-live-paths final)]) p)
                '("/renamed.txt" "/a.txt"))
  (check-equal? (for/list ([p (in-snapshot-live-paths (make-index-snapshot (build-segment-catalog '())))]) p) '()))
