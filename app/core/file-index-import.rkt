#lang racket/base
;; Experimental one-way import. SQLite remains authoritative. This generation
;; is only a point-in-time filename snapshot, not a live search replacement.
(require "file-index.rkt" "file-index-store.rkt")
(provide import-file-catalog!)
(define (import-file-catalog! database directory
                              #:windows? [windows? (eq? (system-type 'os) 'windows)]
                              #:batch-size [batch-size 65536])
  (call-with-file-index-paths
   database
   (lambda (paths)
     (create-index-generation! directory paths
                               #:windows? windows?
                               #:batch-size batch-size))))
