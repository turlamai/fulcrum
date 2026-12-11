#lang racket/base
(require db rackunit racket/file
         "../app/core/file-index.rkt"
         "../app/core/file-index-import.rkt"
         "../app/core/file-index-store.rkt"
         "../app/core/file-index-snapshot.rkt"
         "../app/core/file-index-manifest.rkt"
         "../app/core/file-index-manifest-storage.rkt")
(define (with-directory proc)
  (define dir (make-temporary-file "fulcrum-import-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir))
                (lambda () (delete-directory/files dir))))
(test-case "import a real catalog in bounded segments without changing source"
  (with-directory
    (lambda (dir)
      (define db (build-path dir "files.sqlite3"))
      (define target (build-path dir "segments"))
      (check-true (file-index-upsert-hits! db
                   '(("report.txt" . "/a/report.txt")
                     ("报告.txt" . "/b/报告.txt")
                     ("report.txt" . "/c/report.txt"))))
      (define manifest (import-file-catalog! db target #:windows? #f #:batch-size 2))
      (check-equal? (index-manifest-count manifest) 3)
      (check-equal? (length (index-manifest-segments manifest)) 2)
      (define snapshot (index-store-current (open-index-store target)))
      (check-equal? (snapshot-search snapshot "report") '("/a/report.txt" "/c/report.txt"))
      (check-equal? (snapshot-search snapshot "报告") '("/b/报告.txt"))
      (check-equal? (file-index-count db) 3)
      (check-true (file-index-rename! db "/a/report.txt" "/a/new.txt"))
      (check-equal? (snapshot-search snapshot "new") '())
      (import-file-catalog! db target #:windows? #f #:batch-size 1)
      (check-equal? (snapshot-search (index-store-current (open-index-store target)) "new")
                    '("/a/new.txt"))
      (check-equal? (file-index-count db) 3))))
(test-case "missing or obsolete source cannot replace an existing generation"
  (with-directory
    (lambda (dir)
      (define target (build-path dir "segments"))
      (define original (create-index-generation! target '("/keep.txt")))
      (define missing (build-path dir "missing.sqlite3"))
      (check-exn exn:fail? (lambda () (import-file-catalog! missing target)))
      (check-false (file-exists? missing))
      (define obsolete (build-path dir "obsolete.sqlite3"))
      (define connection (sqlite3-connect #:database obsolete #:mode 'create))
      (query-exec connection "PRAGMA user_version = 4")
      (disconnect connection)
      (check-exn exn:fail? (lambda () (import-file-catalog! obsolete target)))
      (check-equal? (read-index-manifest target) original)
      (check-equal? (snapshot-search (index-store-current (open-index-store target)) "keep")
                    '("/keep.txt")))))
(test-case "empty committed catalog is distinct from import failure"
  (with-directory
    (lambda (dir)
      (define db (build-path dir "files.sqlite3"))
      (check-true (file-index-upsert-hits! db '()))
      ;; count initializes an empty schema when needed.
      (check-equal? (file-index-count db) 0)
      (define target (build-path dir "segments"))
      (check-equal? (index-manifest-count (import-file-catalog! db target)) 0)
      (check-equal? (snapshot-count (index-store-current (open-index-store target))) 0))))
