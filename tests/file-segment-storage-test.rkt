#lang racket/base
(require rackunit racket/file racket/list file/sha1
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
      ;; ASCII '9' is unsupported by both V1 and V2 readers.
      (bytes-set! wrong-version 7 57)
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

;; Construct the historical V1 container independently of the V2 writer.
(define (fixture-v1 index)
  (define-values (pool dirs records entries) (file-segment-export index))
  (define out (open-output-bytes))
  (define (u32 n) (write-bytes (integer->integer-bytes n 4 #f #f) out))
  (define (block b) (u32 (bytes-length b)) (write-bytes b out))
  (for ([b (in-list (list pool dirs records))]) (block b))
  (u32 (length entries))
  (for ([entry (in-list entries)])
    (block (string->bytes/utf-8 (car entry)))
    (u32 (cadr entry))
    (block (caddr entry))
    (u32 (length (cadddr entry)))
    (for ([point (in-list (cadddr entry))])
      (u32 (car point))
      (u32 (cdr point))))
  (define payload (get-output-bytes out))
  (bytes-append #"FULIDX01"
                (integer->integer-bytes (bytes-length payload) 4 #f #f)
                (sha1-bytes (open-input-bytes payload)) payload))

(test-case "V1 legacy fixture upgrades to V2 without losing short matches"
  (define dir (make-temporary-file "fulcrum-format-upgrade-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define v1 (build-path dir "v1.bin"))
      (define v2 (build-path dir "v2.bin"))
      (define idx (build-file-segment
                   (append (for/list ([i (in-range 520)]) (format "/common-~a.txt" i))
                           '("/罕见.txt" "/Straße.txt"))))
      (call-with-output-file v1 (lambda (out) (write-bytes (fixture-v1 idx) out)))
      (define legacy (file-segment-load v1))
      (file-segment-save! legacy v2)
      (check-equal? (subbytes (file->bytes v2) 0 8) #"FULIDX02")
      (define restored (file-segment-load v2))
      (for ([q (in-list '("c" "om" "罕" "罕见" "SS" "missing" "文" ""))])
        (check-equal? (file-segment-search legacy q) (file-segment-search idx q))
        (check-equal? (file-segment-search restored q) (file-segment-search idx q)))
      (check-equal? (file-segment-export-short-postings restored)
                    (file-segment-export-short-postings idx))
      (define-values (pool dirs records entries) (file-segment-export idx))
      (for ([bad (in-list (list (list (list "abc" 1 (bytes 0) '()))
                                (list (list "罕" 1 (bytes 99) '()))
                                (list (list "罕" 1 (bytes 0) '())
                                      (list "罕" 1 (bytes 0) '()))))])
        (check-exn exn:fail?
                   (lambda ()
                     (file-segment-import pool dirs records entries #:short-postings bad)))))
    (lambda () (delete-directory/files dir))))
