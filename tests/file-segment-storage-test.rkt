#lang racket/base
(require rackunit racket/file racket/list
         "../app/core/file-segment.rkt"
         "../app/core/file-segment-storage.rkt")
(test-case "binary segment roundtrip and ordinary replacement"
  (define dir (make-temporary-file "fulcrum-segment-test-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define target (build-path dir "index.bin"))
      (define paths
        (append '("C:\\reports\\Report.TXT" "\\\\server\\share\\设计报告.txt")
                (for/list ([i (in-range 500)])
                  (format "D:\\shared\\common-~a-final.txt" i))))
      (define idx (build-file-segment paths #:windows? #t))
      (file-segment-save! idx target)
      (define original (file->bytes target))
      (define restored (file-segment-load target))
      (check-equal? (file-segment-count restored) (length paths))
      (for ([path (in-list paths)] [id (in-naturals)])
        (check-equal? (file-segment-ref restored id) path))
      (for ([q (in-list '("REPORT" "计报告" "common" "499-final" "文" "missing" ""))])
        (check-equal? (file-segment-search restored q)
                      (file-segment-search idx q)))
      (with-check-info (['phase "replace restored index"])
        (file-segment-save! restored target)
        (check-equal? (file->bytes target) original))
      (define (reject bytes)
        (call-with-output-file target #:exists 'truncate
          (lambda (out) (write-bytes bytes out)))
        (check-exn exn:fail? (lambda () (file-segment-load target))))
      (reject (subbytes original 0 8))
      (reject (subbytes original 0 (sub1 (bytes-length original))))
      (reject (bytes-append original (bytes 0)))
      (define corrupt (bytes-copy original))
      (bytes-set! corrupt 32 (bitwise-xor (bytes-ref corrupt 32) 1))
      (reject corrupt)
      (define wrong-version (bytes-copy original))
      (bytes-set! wrong-version 7 50)
      (reject wrong-version)
      (with-check-info (['phase "replace rejected corrupt index with empty index"])
        (file-segment-save! (build-file-segment '()) target)
        (check-equal? (file-segment-count (file-segment-load target)) 0))
      (check-equal? (length (directory-list dir)) 1))
    (lambda () (delete-directory/files dir))))

(test-case "replace different contents at Unicode destination"
  (define dir (make-temporary-file "fulcrum-replace-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define target (build-path dir "索引文件.bin"))
      (file-segment-save! (build-file-segment '("/old.txt")) target)
      (file-segment-save! (build-file-segment '("/new.txt" "/设计报告.txt")) target)
      (define restored (file-segment-load target))
      (check-equal? (file-segment-count restored) 2)
      (check-equal? (file-segment-search restored "报告") '("/设计报告.txt"))
      (check-equal? (file-segment-search restored "old") '())
      (check-equal? (length (directory-list dir)) 1))
    (lambda () (delete-directory/files dir))))

(test-case "failed validation closes the input handle before replacement"
  (define dir (make-temporary-file "fulcrum-invalid-replace-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define target (build-path dir "index.bin"))
      (define good (build-file-segment '("/known.txt")))
      (for ([bad (in-list (list #"FULIDX01" #"invalid!"))])
        (call-with-output-file target #:exists 'truncate
          (lambda (out) (write-bytes bad out)))
        (check-exn exn:fail? (lambda () (file-segment-load target)))
        (file-segment-save! good target)
        (check-equal? (file-segment-search (file-segment-load target) "known")
                      '("/known.txt"))))
    (lambda () (delete-directory/files dir))))
