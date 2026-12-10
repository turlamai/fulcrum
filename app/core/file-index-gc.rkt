#lang racket/base
;; Explicit maintenance only. The caller must exclusively own the private
;; index directory and quiesce every store before planning or collecting.
;; Never follow links, recurse into staging directories, or delete unknown files.
(require racket/list racket/file
         "file-index-manifest.rkt" "file-index-manifest-storage.rkt")
(provide index-gc-plan index-gc-collect!
         (struct-out gc-result))
(struct gc-result (removed bytes) #:transparent)
(define owned-name
  #px"^(?:segment-[0-9a-f]{40}-(?:0|[1-9][0-9]*)[.]bin|wal-[0-9a-f]{40}[.]bin)$")
(define (active-names m)
  (for/fold ([names (hash (manifest-wal-name m) #t)])
            ([e (in-list (index-manifest-segments m))] [i (in-naturals)])
    (hash-set names (manifest-segment-name m i) #t)))
(define (candidate? dir name active)
  (define path (build-path dir name))
  (and (regexp-match? owned-name name)
       (not (hash-has-key? active name))
       (not (link-exists? path))
       (file-exists? path)))
(define (checked-manifest dir)
  (define m (read-index-manifest dir))
  (verify-manifest-segments! dir m)
  (define wal (build-path dir (manifest-wal-name m)))
  (unless (and (not (link-exists? wal)) (file-exists? wal))
    (raise-user-error 'index-gc "active WAL missing or linked"))
  m)
(define (plan dir m)
  (define active (active-names m))
  (sort (for/list ([p (in-list (directory-list dir))]
                  #:do [(define name (path->string p))]
                  #:when (candidate? dir name active))
          name)
        string<?))
(define (index-gc-plan directory)
  (define dir (path->complete-path directory))
  (plan dir (checked-manifest dir)))
;; Recompute the plan rather than accepting arbitrary paths from callers.
;; Keep the active generation unchanged throughout the operation. A failed
;; deletion is reported as an exception; retrying is safe under exclusivity.
(define (index-gc-collect! directory)
  (define dir (path->complete-path directory))
  (define m (checked-manifest dir))
  (define active (active-names m))
  (define-values (removed bytes)
    (for/fold ([removed '()] [bytes 0])
              ([name (in-list (plan dir m))])
      (unless (equal? m (read-index-manifest dir))
        (raise-user-error 'index-gc-collect! "active generation changed"))
      (unless (candidate? dir name active)
        (raise-user-error 'index-gc-collect! "candidate changed: ~a" name))
      (define path (build-path dir name))
      (define size (file-size path))
      (delete-file path)
      (values (cons name removed) (+ bytes size))))
  (gc-result (reverse removed) bytes))
