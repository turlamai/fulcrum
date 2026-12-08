#lang racket/base
(require rackunit racket/list "../app/core/file-index-path-table.rkt")
(test-case "Windows drive, UNC, mixed separators and Unicode round trip"
  (define paths '("C:\\Projects\\src\\main.cpp"
                  "C:\\Projects\\src\\设计.cpp"
                  "C:\\Projects\\src\\main.cpp"
                  "\\\\server\\share\\a b.txt"
                  "D:/mixed\\path//file.txt"
                  "C:\\" "relative.txt" ""))
  (define table (build-path-table paths #:windows? #t))
  (check-equal? (path-table-count table) (length paths))
  (for ([path (in-list paths)] [id (in-naturals)])
    (check-equal? (path-table-ref table id) path))
  (check-equal? (path-table-name table 1) "设计.cpp")
  (check-equal? (path-table-name table 5) ""))
(test-case "POSIX backslashes are literal and directory prefixes shared"
  (define paths '("/home/user/src/a\\b" "/home/user/src/中文"
                  "/home/user/docs/中文" "/home/user/src/a\\b"))
  (define table (build-path-table paths))
  (check-equal? (path-table-directory-count table) 5)
  (check-equal? (path-table-name table 0) "a\\b")
  (for ([path (in-list paths)] [id (in-naturals)])
    (check-equal? (path-table-ref table id) path))
  (check-true (< (path-table-string-bytes table)
                 (for/sum ([path (in-list paths)])
                   (bytes-length (string->bytes/utf-8 path))))))
(test-case "empty table and large shared directory"
  (check-equal? (path-table-count (build-path-table '())) 0)
  (define paths (for/list ([i (in-range 10000)]) (format "/project/src/file-~a" i)))
  (define table (build-path-table paths))
  (check-equal? (path-table-directory-count table) 3)
  (check-equal? (path-table-ref table 9999) (last paths))
  (check-equal? (path-table-ref table 0) (car paths)))

(test-case "packed metadata has fixed width and validates ordinals"
  (define table (build-path-table '("/one/two/a" "/one/two/b" "/one/c" "relative")))
  (check-equal? (path-table-directory-count table) 3)
  (check-equal? (path-table-record-bytes table) (* 12 7))
  (check-equal? (path-table-ref table 0) "/one/two/a")
  (check-equal? (path-table-ref table 3) "relative")
  (check-exn exn:fail? (lambda () (path-table-ref table -1)))
  (check-exn exn:fail? (lambda () (path-table-name table 4)))
  (check-equal? (path-table-record-bytes (build-path-table '())) 0))

(test-case "binary path sections round trip and reject corrupted references"
  (define paths '("/a/中文.txt" "/a/b/c.txt" "relative"))
  (define-values (pool dirs records) (path-table-export (build-path-table paths)))
  (define restored (path-table-import pool dirs records))
  (for ([path (in-list paths)] [id (in-naturals)])
    (check-equal? (path-table-ref restored id) path))
  (check-exn exn:fail? (lambda () (path-table-import pool dirs (subbytes records 1))))
  (define cycle (bytes-copy dirs))
  (bytes-set! cycle 0 1)
  (check-exn exn:fail? (lambda () (path-table-import pool cycle records)))
  (define invalid-span (bytes-copy records))
  (bytes-set! invalid-span 7 255)
  (check-exn exn:fail? (lambda () (path-table-import pool dirs invalid-span)))
  (check-exn exn:fail? (lambda () (path-table-import (bytes 255) #() #""))))
