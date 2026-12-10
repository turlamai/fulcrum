#lang racket/base

(require racket/file
         rackunit
         "../app/core/clipboard.rkt"
         "../app/core/store.rkt")

(define (with-history thunk)
  (define dir (make-temporary-file "fulcrum-clipboard-~a" 'directory))
  (dynamic-wind void
                (lambda () (thunk (build-path dir "history.json")))
                (lambda () (delete-directory/files dir))))

(test-case "invalid history records do not prevent valid entries loading"
  (with-history
   (lambda (path)
     (write-json-atomic!
      path
      (list (hasheq 'id "valid" 'text "hello" 'ts 123 'pinned #t)
            (hasheq 'id 12 'text "bad id")
            (hasheq 'id "bad" 'text 12)
            (hasheq 'id "legacy" 'text "old" 'ts "invalid" 'pinned "false")
            'null))
     (define store (make-clipboard-store path))
     (check-equal? (clipboard-count store) 2)
     (check-equal? (clipboard-item-text (clipboard-item-ref store "valid")) "hello")
     (check-true (clipboard-item-pinned? (clipboard-item-ref store "valid")))
     (check-false (clipboard-item-pinned? (clipboard-item-ref store "legacy")))
     (check-equal? (clipboard-item-ts (clipboard-item-ref store "legacy")) 0)
     (check-equal? (length (read-json-file path '())) 2)
     (check-equal? (clipboard-count (make-clipboard-store path)) 2))))

(test-case "startup retention removes expired unpinned rows on disk"
  (with-history
   (lambda (path)
     (write-json-atomic!
      path
      (list (hasheq 'id "fresh" 'text "recent" 'ts (current-inexact-milliseconds))
            (hasheq 'id "expired" 'text "old" 'ts 0)
            (hasheq 'id "pinned" 'text "keep" 'ts 0 'pinned #t)))
     (define store (make-clipboard-store path #:retention-days 1))
     (check-equal? (clipboard-count store) 2)
     (check-false (clipboard-item-ref store "expired"))
     (check-not-false (clipboard-item-ref store "pinned"))
     ;; Reopen with retention disabled: the expired row must not reappear.
     (check-false (clipboard-item-ref (make-clipboard-store path) "expired")))))

(test-case "unreadable snapshot is not replaced merely by starting the store"
  (with-history
   (lambda (path)
     (display-to-file "invalid json" path)
     (check-equal? (clipboard-count (make-clipboard-store path #:retention-days 1)) 0)
     (check-equal? (file->string path) "invalid json"))))

(test-case "unpin immediately restores capacity even without another copy"
  (with-history
   (lambda (path)
     (write-json-atomic!
      path
      (list (hasheq 'id "older" 'text "first" 'ts 10 'pinned #t)
            (hasheq 'id "newer" 'text "second" 'ts 20 'pinned #t)))
     (define store (make-clipboard-store path #:limit 1))
     (check-equal? (clipboard-count store) 2)
     (check-equal? (map clipboard-item-id (clipboard-list store)) '("newer" "older"))
     (check-not-false (clipboard-toggle-pin! store "older"))
     (check-equal? (clipboard-count store) 1)
     (check-false (clipboard-item-ref store "older"))
     (check-equal? (map clipboard-item-id (clipboard-list (make-clipboard-store path))) '("newer")))))

(test-case "capacity eviction follows timestamps rather than snapshot order"
  (with-history
   (lambda (path)
     (write-json-atomic!
      path
      (list (hasheq 'id "old" 'text "old" 'ts 10)
            (hasheq 'id "new" 'text "new" 'ts 30)
            (hasheq 'id "middle" 'text "middle" 'ts 20)))
     (define store (make-clipboard-store path #:limit 2))
     (check-equal? (map clipboard-item-id (clipboard-list store)) '("new" "middle"))
     (check-false (clipboard-item-ref (make-clipboard-store path) "old")))))

(test-case "clipboard snapshots are owner-only on POSIX before and after mutation"
  (unless (eq? (system-type 'os) 'windows)
    (with-history
     (lambda (path)
       (write-json-atomic!
        path (list (hasheq 'id "legacy" 'text "old" 'ts 123)))
       (file-or-directory-permissions path #o644)
       (let ([store (make-clipboard-store path)])
         (check-equal? (bitwise-and (file-or-directory-permissions path 'bits) #o777) #o600)
         (check-not-false (clipboard-item-ref store "legacy"))
         (clipboard-record! store "new")
         (check-equal? (bitwise-and (file-or-directory-permissions path 'bits) #o777) #o600)
         (check-equal? (clipboard-count (make-clipboard-store path)) 2))))))

(test-case "duplicate IDs are repaired without discarding distinct clipboard contents"
  (with-history
   (lambda (path)
     (write-json-atomic!
      path
      (list (hasheq 'id "same" 'text "first" 'ts 10 'pinned #t)
            (hasheq 'id "same" 'text "second" 'ts 20)
            (hasheq 'id "same-recovered-1" 'text "reserved" 'ts 30)))
     (let ([store (make-clipboard-store path)])
       (check-equal? (clipboard-count store) 3)
       (check-equal? (clipboard-item-text (clipboard-item-ref store "same")) "first")
       (check-equal? (clipboard-item-text (clipboard-item-ref store "same-recovered-2")) "second")
       (check-equal? (clipboard-item-text (clipboard-item-ref store "same-recovered-1")) "reserved")
       (check-true (clipboard-remove! store "same-recovered-2"))
       (check-equal? (clipboard-count (make-clipboard-store path)) 2)
       (check-not-false (clipboard-item-ref store "same"))))))

(test-case "metadata-only recovery is persisted on startup"
  (with-history
   (lambda (path)
     (write-json-atomic!
      path (list (hasheq 'id "legacy" 'text "plain" 'ts "invalid"
                         'pinned "true" 'sensitive #t)))
     (check-equal? (clipboard-count (make-clipboard-store path)) 1)
     (let ([entry (car (read-json-file path '()))])
       (check-equal? (hash-ref entry 'ts) 0)
       (check-false (hash-ref entry 'pinned))
       (check-false (hash-ref entry 'sensitive))))))
