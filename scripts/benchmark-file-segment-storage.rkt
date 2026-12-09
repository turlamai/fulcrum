#lang racket/base
;; End-to-end synthetic path index benchmark. Never scans real user files.
(require racket/cmdline racket/file racket/format racket/generator racket/list racket/string
         "../app/core/file-segment.rkt"
         "../app/core/file-segment-storage.rkt")
(define entries 1000000)
(define queries 120)
(command-line #:once-each
 [("--entries") n "Synthetic paths" (set! entries (string->number n))]
 [("--queries") n "Mixed query count" (set! queries (string->number n))])
(unless (and (exact-positive-integer? entries) (exact-positive-integer? queries))
  (raise-user-error 'benchmark "positive counts required"))
(define (name i)
  (format "~a-~a-~a.txt"
          (list-ref '("document" "设计报告" "archive" "notes" "freshness") (modulo i 5))
          (~r i #:min-width 8 #:pad-string "0")
          (cond [(= i (sub1 entries)) "rare-marker-final-罕见"]
                [(zero? (modulo i 17)) "literal%_final"]
                [else "final"])))
(define (path i)
  (format "/volume~a/project~a/sub~a/~a"
          (modulo i 4) (modulo (quotient i 4) 100)
          (modulo (quotient i 400) 20) (name i)))
(define (timed thunk)
  (define start (current-inexact-monotonic-milliseconds))
  (define value (thunk))
  (values value (- (current-inexact-monotonic-milliseconds) start)))
(define (heap)
  (collect-garbage)
  (collect-garbage)
  (current-memory-use))
(define (percentile xs p)
  (define sorted (sort xs <))
  (list-ref sorted (max 0 (sub1 (inexact->exact (ceiling (* p (length sorted))))))))
(define (oracle q)
  (define folded (string-foldcase q))
  (reverse
   (for/fold ([hits '()] [count 0] #:result hits)
             ([id (in-range entries)] #:break (= count 256))
     (if (string-contains? (string-foldcase (name id)) folded)
         (values (cons (path id) hits) (add1 count))
         (values hits count)))))
(define dir (make-temporary-file "fulcrum-full-index-bench-~a" 'directory))
(dynamic-wind
 void
 (lambda ()
   (define target (build-path dir "segment.bin"))
   (define baseline (heap))
   (define-values (idx build-ms)
     (timed (lambda ()
              (build-file-segment
               (in-generator (for ([i (in-range entries)]) (yield (path i))))))))
   (define built-heap (- (heap) baseline))
   (define-values (_ save-ms) (timed (lambda () (file-segment-save! idx target))))
   (define disk (file-size target))
   (set! idx #f)
   (define load-baseline (heap))
   (define-values (restored load-ms) (timed (lambda () (file-segment-load target))))
   (define loaded-heap (- (heap) load-baseline))
   (unless (= (file-segment-count restored) entries)
     (raise-user-error 'benchmark "restored count mismatch"))
   (define samples (make-hash))
   (for ([i (in-range queries)])
     (define-values (kind q)
       (case (modulo i 12)
         [(0) (values 'dense "final")]
         [(1) (values 'rare-tail "rare-marker-final")]
         [(2) (values 'unicode "计报告")]
         [(3) (values 'miss "missing-zqx")]
         [(4) (values 'short-miss-one "文")]
         [(6) (values 'short-dense-one "计")]
         [(7) (values 'short-dense-two "报告")]
         [(8) (values 'short-rare-one "罕")]
         [(9) (values 'short-rare-two "罕见")]
         [(10) (values 'short-miss-two "文档")]
         [(5) (values 'literal "%_f")]
         [else (values 'numeric (~r (modulo (* i 7919) entries) #:min-width 8 #:pad-string "0"))]))
     (define-values (actual ms) (timed (lambda () (file-segment-search restored q))))
     (unless (equal? actual (oracle q))
       (raise-user-error 'benchmark "full path oracle mismatch for ~s" q))
     (hash-update! samples kind (lambda (xs) (cons ms xs)) '()))
   (define all (apply append (hash-values samples)))
   (printf "entries=~a queries=~a build_ms=~a save_ms=~a load_ms=~a disk_bytes=~a built_heap_delta_bytes=~a loaded_heap_delta_bytes=~a oracle=pass\n"
           entries queries build-ms save-ms load-ms disk built-heap loaded-heap)
   (for ([kind (in-list (sort (hash-keys samples) symbol<?))])
     (define xs (hash-ref samples kind))
     (printf "~a n=~a p50_ms=~a p95_ms=~a max_ms=~a\n"
             kind (length xs) (percentile xs .5) (percentile xs .95) (apply max xs)))
   (printf "overall_p50_ms=~a overall_p95_ms=~a overall_max_ms=~a\n"
           (percentile all .5) (percentile all .95) (apply max all))
   (printf "targets disk_under_150MiB=~a heap_delta_under_80MiB=~a p95_under_50ms=~a\n"
           (< disk (* 150 1024 1024)) (< loaded-heap (* 80 1024 1024))
           (< (percentile all .95) 50)))
 (lambda () (delete-directory/files dir)))
