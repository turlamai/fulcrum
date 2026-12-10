#lang racket/base
(require rackunit racket/file file/sha1
         "../app/core/file-index-manifest.rkt"
         "../app/core/file-index-manifest-storage.rkt")
(define (with-directory proc)
  (define dir (make-temporary-file "fulcrum-manifest-~a" 'directory))
  (dynamic-wind void (lambda () (proc dir))
                (lambda () (delete-directory/files dir))))
(define (manifest-for data)
  (make-index-manifest #f
    (list (segment-metadata 1 (bytes-length data)
                            (sha1-bytes (open-input-bytes data))))))
(define (write-segment dir m data)
  (call-with-output-file* (build-path dir (manifest-segment-name m 0))
    #:exists 'truncate
    (lambda (out) (write-bytes data out))))
(test-case "manifest publication and successful generation replacement"
  (with-directory
    (lambda (dir)
      (define a (manifest-for #"old"))
      (define b (manifest-for #"new"))
      (write-segment dir a #"old")
      (publish-index-manifest! dir a)
      (check-equal? (read-index-manifest dir) a)
      (write-segment dir b #"new")
      (publish-index-manifest! dir b)
      (check-equal? (read-index-manifest dir) b)
      (check-true (file-exists? (build-path dir (manifest-segment-name a 0))))
      (check-equal? (length (directory-list dir)) 3))))
(test-case "missing or corrupt new segment cannot replace active manifest"
  (with-directory
    (lambda (dir)
      (define a (manifest-for #"old"))
      (define b (manifest-for #"new"))
      (write-segment dir a #"old")
      (publish-index-manifest! dir a)
      (check-exn exn:fail? (lambda () (publish-index-manifest! dir b)))
      (check-equal? (read-index-manifest dir) a)
      (write-segment dir b #"bad")
      (check-exn exn:fail? (lambda () (publish-index-manifest! dir b)))
      (check-equal? (read-index-manifest dir) a)
      (write-segment dir b #"too long")
      (check-exn exn:fail? (lambda () (publish-index-manifest! dir b)))
      (check-equal? (read-index-manifest dir) a)
      (check-equal? (length (directory-list dir)) 3))))
(test-case "invalid active manifest closes input before replacement"
  (with-directory
    (lambda (dir)
      (define m (make-index-manifest #f '()))
      (call-with-output-file* (build-path dir "manifest.bin")
        (lambda (out) (write-bytes #"bad" out)))
      (check-exn exn:fail? (lambda () (read-index-manifest dir)))
      (publish-index-manifest! dir m)
      (check-equal? (read-index-manifest dir) m)
      (check-equal? (length (directory-list dir)) 1))))
