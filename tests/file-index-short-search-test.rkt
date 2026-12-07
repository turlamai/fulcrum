#lang racket/base
(require rackunit racket/list racket/string "../app/core/file-index-segment.rkt")
(test-case "short term blocks preserve literal results and restore"
  (define names
    (for/vector ([i (in-range 1031)])
      (cond [(= i 1024) "文报告"]
            [(= i 256) "Straße"]
            [(zero? (modulo i 17)) "AB_%"]
            [else "regular.txt"])))
  (define idx (build-filename-segment names))
  (define restored (segment-import-postings names (segment-export-postings idx)))
  (for* ([q (in-list '("文" "报告" "文报" "SS" "a" "AB" "_%" "不存在" "ZZ" ""))]
         [limit (in-list '(0 1 10 256 2000))])
    (define expected
      (if (string=? q "") '()
          (for/list ([name (in-vector names)] [id (in-naturals)]
                     #:when (string-contains? (string-foldcase name) (string-foldcase q)))
            id)))
    (define wanted (take expected (min limit (length expected))))
    (check-equal? (segment-infix-search idx q #:limit limit) wanted)
    (check-equal? (segment-infix-search restored q #:limit limit) wanted)))
