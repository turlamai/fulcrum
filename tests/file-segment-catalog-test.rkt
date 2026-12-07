#lang racket/base
(require rackunit racket/generator racket/list
         "../app/core/file-segment.rkt"
         "../app/core/file-segment-catalog.rkt")

(test-case "partitioned catalog matches single segment across boundaries"
  (define paths
    (append '("/a/Report.TXT" "/b/报告.txt" "/c/other" "/a/Report.TXT")
            (for/list ([i (in-range 300)]) (format "/x/~a/final-~a.txt" (modulo i 9) i))))
  (define single (build-file-segment paths))
  (for ([size (in-list '(1 3 128 1000))])
    (define idx (build-segment-catalog
                 (in-generator (for ([p (in-list paths)]) (yield p)))
                 #:batch-size size))
    (check-equal? (segment-catalog-count idx) (length paths))
    (check-equal? (segment-catalog-segment-count idx)
                  (quotient (+ (length paths) (sub1 size)) size))
    (for ([p (in-list paths)] [id (in-naturals)])
      (check-equal? (segment-catalog-ref idx id) p))
    (for* ([q (in-list '("REPORT" "报告" "final" "299.txt" "missing" ""))]
           [limit (in-list '(0 1 2 17 256 500))])
      (check-equal? (segment-catalog-search-ids idx q #:limit limit)
                    (file-segment-search-ids single q #:limit limit))
      (check-equal? (segment-catalog-search idx q #:limit limit)
                    (file-segment-search single q #:limit limit)))))
(test-case "empty catalog and invalid arguments"
  (define idx (build-segment-catalog '() #:batch-size 3))
  (check-equal? (segment-catalog-count idx) 0)
  (check-equal? (segment-catalog-segment-count idx) 0)
  (check-equal? (segment-catalog-search idx "txt") '())
  (check-exn exn:fail? (lambda () (segment-catalog-ref idx 0)))
  (check-exn exn:fail? (lambda () (build-segment-catalog '() #:batch-size 0)))
  (check-exn exn:fail? (lambda () (segment-catalog-search idx "txt" #:limit -1))))
(test-case "Windows paths preserve spelling and duplicate ordinals"
  (define paths '("C:\\a\\X.txt" "\\\\server\\share\\x.TXT" "D:\\b\\z" "C:\\a\\X.txt"))
  (define idx (build-segment-catalog paths #:windows? #t #:batch-size 2))
  (check-equal? (segment-catalog-search-ids idx "x.txt") '(0 1 3))
  (check-equal? (segment-catalog-search idx "x.txt") (list (first paths) (second paths) (fourth paths))))

(test-case "restore catalog without rebuilding segments or losing ordinals"
  (define original (build-segment-catalog '("/a/x.txt" "/b/x.txt" "/a/x.txt" "/c/y.txt")
                                          #:batch-size 2))
  (define segments (segment-catalog-segments original))
  (define restored (restore-segment-catalog (in-list segments)))
  (check-equal? (segment-catalog-count restored) 4)
  (check-equal? (segment-catalog-segment-count restored) 2)
  (for ([a (in-list segments)] [b (in-list (segment-catalog-segments restored))])
    (check-eq? a b))
  (for ([id (in-range 4)])
    (check-equal? (segment-catalog-ref restored id) (segment-catalog-ref original id)))
  (check-equal? (segment-catalog-search-ids restored "x" #:limit 2) '(0 1))
  (check-equal? (segment-catalog-search-ids restored "x") '(0 1 2))
  (check-equal? (segment-catalog-count (restore-segment-catalog '())) 0)
  (check-exn exn:fail? (lambda () (restore-segment-catalog (list (build-file-segment '()))))))
