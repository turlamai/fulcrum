#lang racket/base
(require racket/generator "file-index-path-table.rkt" "file-index-segment.rkt")
(provide build-file-segment file-segment-count file-segment-ref
         file-segment-search file-segment-search-ids
         file-segment-posting-bytes file-segment-string-bytes
         file-segment-directory-count file-segment-export file-segment-import)

;; Both components share the input ordinal. Preserve duplicate paths;
;; deduplication and ranking are responsibilities of the catalog layer.
(struct file-segment (paths names) #:transparent)
(define (build-file-segment paths #:windows? [windows? #f])
  (define table (build-path-table paths #:windows? windows?))
  (define names
    (build-filename-segment
     (in-generator
      (for ([id (in-range (path-table-count table))])
        (yield (path-table-name table id))))))
  (file-segment table names))
(define (file-segment-count index)
  (path-table-count (file-segment-paths index)))
(define (file-segment-ref index id)
  (path-table-ref (file-segment-paths index) id))
(define (file-segment-search-ids index query #:limit [limit 256])
  (segment-infix-search (file-segment-names index) query #:limit limit))
(define (file-segment-search index query #:limit [limit 256])
  (for/list ([id (in-list (file-segment-search-ids index query #:limit limit))])
    (file-segment-ref index id)))
(define (file-segment-posting-bytes index)
  (segment-posting-bytes (file-segment-names index)))
(define (file-segment-string-bytes index)
  (path-table-string-bytes (file-segment-paths index)))
(define (file-segment-directory-count index)
  (path-table-directory-count (file-segment-paths index)))

;; Keep storage framing separate from in-memory search representation.
(define (file-segment-export index)
  (define-values (pool dirs records)
    (path-table-export (file-segment-paths index)))
  (values pool dirs records (segment-export-postings (file-segment-names index))))

(define (file-segment-import pool dirs records postings)
  (define table (path-table-import pool dirs records))
  (file-segment
   table
   (segment-import-postings
    (in-generator
     (for ([id (in-range (path-table-count table))])
       (yield (path-table-name table id))))
    postings)))
