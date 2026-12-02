#lang racket/base
;; Compare literal infix scanning with SQLite FTS5 trigram on a synthetic
;; filename catalog. No production database is opened or modified.
(require db racket/cmdline racket/file racket/format racket/list racket/string)
(define entries 100000)
(define queries 100)
(command-line #:program "benchmark-file-trigram.rkt"
 #:once-each
 [("--entries") n "Synthetic filenames" (set! entries (string->number n))]
 [("--queries") n "Number of mixed queries" (set! queries (string->number n))])
(unless (and (exact-positive-integer? entries) (exact-positive-integer? queries))
  (raise-user-error 'benchmark "positive integer counts required"))
(define dir (make-temporary-file "fulcrum-trigram-bench-~a" 'directory))
(define path (build-path dir "index.sqlite3"))
(define (name i)
  (string-foldcase
   (format "~a-~a-~a.txt"
           (list-ref '("document" "设计报告" "freshness" "notes" "archive")
                     (modulo i 5))
           (~r i #:min-width 8 #:pad-string "0")
           (if (zero? (modulo i 17)) "literal%_quote-a\"b" "final"))))
(define (percentile samples p)
  (define ordered (sort samples <))
  (list-ref ordered (min (sub1 (length ordered))
                         (inexact->exact (floor (* p (length ordered)))))))
(define (timed thunk)
  (define started (current-inexact-monotonic-milliseconds))
  (define result (thunk))
  (values result (- (current-inexact-monotonic-milliseconds) started)))
;; FTS query syntax is not user syntax. Double embedded quotes and wrap the
;; entire literal in a phrase. Verify candidates against the folded name.
(define (phrase q) (string-append "\"" (string-replace q "\"" "\"\"") "\""))
(dynamic-wind
 void
 (lambda ()
   (define c (sqlite3-connect #:database path #:mode 'create))
   (dynamic-wind
    void
    (lambda ()
      (query-exec c "CREATE TABLE files(id INTEGER PRIMARY KEY, folded_name TEXT NOT NULL)")
      (query-exec c "CREATE INDEX files_name ON files(folded_name,id)")
      (define insert (prepare c "INSERT INTO files(id,folded_name) VALUES(?,?)"))
      (call-with-transaction c
       (lambda ()
         (for ([i (in-range entries)])
           (query-exec c insert (add1 i) (name i)))))
      (define baseline-bytes (file-size path))
      (printf "sqlite=~a entries=~a baseline_bytes=~a\n"
              (query-value c "SELECT sqlite_version()") entries baseline-bytes)
      ;; Missing optional SQLite capabilities are measured, not treated
      ;; as a failed product test. Unexpected SQL failures still fail.
      (define (missing-trigram? exn)
        (regexp-match? #rx"no such module: fts5|no such tokenizer: trigram|unknown tokenizer: trigram"
                       (exn-message exn)))
      (define-values (supported? build-ms)
        (timed (lambda ()
                 (with-handlers ([exn:fail? (lambda (exn)
                                              (if (missing-trigram? exn)
                                                  #f
                                                  (raise exn)))])
                   (query-exec c "CREATE VIRTUAL TABLE grams USING fts5(folded_name, content='files', content_rowid='id', tokenize='trigram')")
                   (query-exec c "INSERT INTO grams(grams) VALUES('rebuild')")
                   #t))))
      (if (not supported?)
          (printf "trigram_supported=no reason=missing_sqlite_capability; no indexed latency reported\n")
          (let ()
      (printf "trigram_supported=yes\n")
      (define index-bytes (- (file-size path) baseline-bytes))
      (define (scan q)
        (query-list c "SELECT id FROM files WHERE instr(folded_name,?)>0 ORDER BY folded_name,id LIMIT 256" q))
      (define (indexed q)
        (query-list c "SELECT files.id FROM grams JOIN files ON files.id=grams.rowid WHERE grams MATCH ? AND instr(files.folded_name,?)>0 ORDER BY files.folded_name,files.id LIMIT 256"
                    (phrase q) q))
      (define scan-times '())
      (define indexed-times '())
      (for ([n (in-range queries)])
        (define q
          (case (modulo n 8)
            [(0) "missing-zqx"]
            [(1) "ment-"]
            [(2) "计报告"]
            [(3) "%_q"]
            [(4) "final"]
            [(5) ".txt"]
            [(6) "a\"b"]
            [else (~r (modulo (* n 7919) entries) #:min-width 8 #:pad-string "0")]))
        (define-values (expected scan-ms) (timed (lambda () (scan q))))
        (define-values (actual index-ms) (timed (lambda () (indexed q))))
        (unless (equal? expected actual)
          (raise-user-error 'benchmark "result mismatch for ~s" q))
        (set! scan-times (cons scan-ms scan-times))
        (set! indexed-times (cons index-ms indexed-times)))
      (printf "trigram_build_ms=~a added_bytes=~a queries=~a oracle=pass\n" build-ms index-bytes queries)
      (printf "scan_p50_ms=~a scan_p95_ms=~a trigram_p50_ms=~a trigram_p95_ms=~a\n"
              (percentile scan-times .5) (percentile scan-times .95)
              (percentile indexed-times .5) (percentile indexed-times .95)))))
    (lambda () (disconnect c))))
 (lambda () (delete-directory/files dir)))
