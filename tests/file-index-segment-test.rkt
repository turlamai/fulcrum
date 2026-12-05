#lang racket/base
(require rackunit racket/list racket/string "../app/core/file-index-segment.rkt")
(test-case "delta varints preserve sparse IDs and reject malformed data"
  (for ([ids (in-list '(() (0) (0 1 127 128 16384 10000000) (7 9 1000)))])
    (check-equal? (decode-postings (encode-postings ids)) ids))
  (check-exn exn:fail? (lambda () (encode-postings '(1 1))))
  (check-exn exn:fail? (lambda () (decode-postings (bytes 128))))
  (check-exn exn:fail? (lambda () (decode-postings (bytes 1 0)))))
(test-case "literal Unicode and repeated gram search matches brute force"
  (define names
    (append '("Report.TXT" "设计报告.txt" "Straße" "strasse" "a%_b" "aaaaaa"
              "aaa" "abcXbcd" "abcd" "a b" "Report.TXT" "报告")
            (for/list ([i (in-range 1000)]) (format "document-~a-final.txt" i))))
  (define idx (build-filename-segment names))
  (check-true (> (segment-posting-bytes idx) 0))
  (for* ([q (in-list '("REPORT" "计报告" "STRASSE" "%_" "aaaa" "abcd" " " "文" "missing" "final" "123" ""))]
         [limit (in-list '(0 1 10 256 2000))])
    (define expected
      (if (string=? q "") '()
          (for/list ([name (in-list names)] [i (in-naturals)]
                     #:when (string-contains? (string-foldcase name) (string-foldcase q))) i)))
    (check-equal? (segment-infix-search idx q #:limit limit)
                  (take expected (min limit (length expected)))
                  (format "~s limit ~a" q limit))))

(test-case "streaming intersection handles sparse and dense postings and early exhaustion"
  (define names
    (for/list ([i (in-range 20000)])
      (cond [(= i 19999) "common-rare-final"]
            [(= i 17) "rare-other"]
            [else "common-final"])))
  (define idx (build-filename-segment names))
  (check-equal? (segment-infix-search idx "common" #:limit 3) '(0 1 2))
  (check-equal? (segment-infix-search idx "rare-final") '(19999))
  (check-equal? (segment-infix-search idx "rare-other") '(17))
  (check-equal? (segment-infix-search idx "common-rare-final") '(19999))
  (check-equal? (segment-infix-search idx "rare-common") '()))

(test-case "checkpoint seek preserves boundary hits, sparse gaps and final ordinal"
  (define special '(0 126 127 128 129 255 256 4095 4096 8191 8192 19999))
  (define names
    (for/list ([i (in-range 20000)])
      (if (member i special) "common-marker-final" "common-final")))
  (define idx (build-filename-segment names))
  (check-equal? (segment-infix-search idx "common-marker-final") special)
  (check-equal? (segment-infix-search idx "common-marker-final" #:limit 5)
                (take special 5))
  (check-equal? (segment-infix-search idx "marker-final-common") '())
  (check-equal? (segment-infix-search idx "common" #:limit 130)
                (range 130)))

(test-case "single-pass builder preserves posting payload and checkpoints"
  ;; Repeated trigrams must occur only once per file. A sparse gram
  ;; crosses both the varint byte boundary and checkpoint boundary.
  (define ids (for/list ([i (in-range 300)]) (* i 137)))
  (define names
    (for/vector ([i (in-range 41000)])
      (if (zero? (modulo i 137))
          (if (< (quotient i 137) 300) "aaaa" "x")
          "x")))
  (define idx (build-filename-segment names))
  (check-equal? (segment-posting-bytes idx) (bytes-length (encode-postings ids)))
  (check-equal? (segment-infix-search idx "aaa" #:limit 500) ids)
  (check-equal? (segment-infix-search idx "aaaa" #:limit 129) (take ids 129))
  (check-equal? (segment-infix-search (build-filename-segment '()) "aaa") '()))
