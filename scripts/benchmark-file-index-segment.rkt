#lang racket/base
;; Synthetic feasibility benchmark. Does not access production files.
(require racket/cmdline racket/format racket/list racket/string
         "../app/core/file-index-segment.rkt")
(define entries 1000000)
(define queries 100)
(command-line #:once-each
 [("--entries") n "Filename count" (set! entries (string->number n))]
 [("--queries") n "Query count" (set! queries (string->number n))])
(unless (and (exact-positive-integer? entries) (exact-positive-integer? queries))
  (raise-user-error 'benchmark "positive counts required"))
(define (name i)
  (format "~a-~a-~a.txt"
          (list-ref '("document" "设计报告" "archive" "notes" "freshness") (modulo i 5))
          (~r i #:min-width 8 #:pad-string "0")
          (if (= i (sub1 entries)) "rare-marker-final" "final")))
(define names (for/vector ([i (in-range entries)]) (string-foldcase (name i))))
(define (timed thunk)
  (define start (current-inexact-monotonic-milliseconds))
  (define value (thunk))
  (values value (- (current-inexact-monotonic-milliseconds) start)))
(define (percentile xs p)
  (define sorted (sort xs <))
  (list-ref sorted (min (sub1 (length sorted))
                        (max 0 (sub1 (inexact->exact (ceiling (* p (length sorted)))))))))
(collect-garbage)
(define before (current-memory-use))
(define-values (idx build-ms) (timed (lambda () (build-filename-segment names))))
(collect-garbage)
(define after (current-memory-use))
(define (oracle q)
  (define folded (string-foldcase q))
  (reverse
   (for/fold ([hits '()] [count 0] #:result hits)
             ([name (in-vector names)] [id (in-naturals)] #:break (= count 256))
     (if (string-contains? name folded)
         (values (cons id hits) (add1 count))
         (values hits count)))))
(define samples (make-hash))
(define scans (make-hash))
(for ([i (in-range queries)])
  (define-values (kind q)
    (case (modulo i 6)
      [(0) (values 'dense "final")]
      [(1) (values 'rare-tail "rare-marker-final")]
      [(2) (values 'unicode "计报告")]
      [(3) (values 'miss "missing-zqx")]
      [(4) (values 'short "文")]
      [else (values 'numeric (~r (modulo (* i 7919) entries) #:min-width 8 #:pad-string "0"))]))
  (define-values (actual ms) (timed (lambda () (segment-infix-search idx q))))
  (define-values (expected scan-ms) (timed (lambda () (oracle q))))
  (unless (equal? actual expected)
    (raise-user-error 'benchmark "oracle mismatch: ~s" q))
  (hash-update! samples kind (lambda (xs) (cons ms xs)) '())
  (hash-update! scans kind (lambda (xs) (cons scan-ms xs)) '()))
(printf "entries=~a queries=~a build_ms=~a posting_payload_bytes=~a heap_delta_bytes=~a oracle=pass\n"
        entries queries build-ms (segment-posting-bytes idx) (- after before))
(for ([kind (in-list (sort (hash-keys samples) symbol<?))])
  (define xs (hash-ref samples kind))
  (define ys (hash-ref scans kind))
  (printf "~a n=~a indexed_p50_ms=~a indexed_p95_ms=~a indexed_max_ms=~a scan_p95_ms=~a\n"
          kind (length xs) (percentile xs .5) (percentile xs .95)
          (apply max xs) (percentile ys .95)))
