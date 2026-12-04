#lang racket/base
(require rackunit racket/generator racket/list "../app/core/file-segment.rkt")
(test-case "Windows path reconstruction follows matching ordinal"
  (define paths '("C:\\reports\\Report.TXT"
                  "D:\\reports\\report.txt"
                  "\\\\server\\share\\设计报告.txt"
                  "C:\\report.txt\\unrelated.bin"
                  "C:\\reports\\Report.TXT"))
  (define idx (build-file-segment paths #:windows? #t))
  (check-equal? (file-segment-count idx) 5)
  (check-equal? (file-segment-search-ids idx "REPORT.TXT") '(0 1 4))
  (check-equal? (file-segment-search idx "report.txt")
                (list (first paths) (second paths) (fifth paths)))
  (check-equal? (file-segment-search idx "计报告") (list (third paths)))
  (check-equal? (file-segment-search idx "REPORT.TXT" #:limit 1) (list (first paths)))
  (check-equal? (file-segment-search idx "REPORT.TXT" #:limit 0) '())
  (check-equal? (file-segment-search idx "missing") '())
  (check-true (positive? (file-segment-posting-bytes idx)))
  (check-true (positive? (file-segment-string-bytes idx))))
(test-case "single-use input sequence and POSIX literal backslash"
  (define idx
    (build-file-segment
     (in-generator
       (yield "/tmp/a\\b.txt")
       (yield "/tmp/中文.txt")
       (yield "/tmp/sub/中文.txt"))))
  (check-equal? (file-segment-count idx) 3)
  (check-equal? (file-segment-directory-count idx) 3)
  (check-equal? (file-segment-search idx "a\\b") '("/tmp/a\\b.txt"))
  (check-equal? (file-segment-search idx "中文")
                '("/tmp/中文.txt" "/tmp/sub/中文.txt"))
  (check-equal? (file-segment-ref idx 2) "/tmp/sub/中文.txt")
  (check-equal? (file-segment-search (build-file-segment '()) "txt") '()))
