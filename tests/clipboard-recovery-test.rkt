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
