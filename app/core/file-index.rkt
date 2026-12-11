#lang racket/base

;; Fulcrum's persistent filename index.
;;
;; This storage slice implements the queries SQLite's ordinary B-tree can
;; answer predictably at million-file scale: exact name, exact stem, and
;; filename prefix. When those tiers cannot fill a page, a bounded infix
;; LIKE scan answers substring queries from the catalog itself (a few
;; hundred milliseconds at million-file scale) instead of shelling out to
;; the platform stage's multi-second crawl. Platform indexes remain the
;; candidate source for scopes the catalog does not walk and for content
;; queries; the Racket backend remains the owner of merging and ranking.

(require db
         racket/file
         racket/list
         racket/path
         racket/set
         racket/string
         "path-normalize.rkt"
         "search-normalize.rkt")

(provide file-index-count
         (struct-out file-index-query)
         file-index-search/status
         file-index-search
         file-index-upsert-hits!
         file-index-upsert-scan-hits!
         file-index-reconcile-directory!
         file-index-finish-scan!
         file-index-remove-paths!
         file-index-rename!
         call-with-file-index-paths)

;; Distinguish a successful empty lookup from an inaccessible/failed cache.
;; Consumers can still use file-index-search for the historical list API.
(struct file-index-query (hits status) #:transparent)

;; Schema 5 stores one canonical Windows path spelling (backslashes).
;; Schema 4 let SYSTEMINDEX's forward-slash file: URLs seed a second row
;; for a file the scan already held in backslash form — duplicate results
;; that reconcile's prefix scans could never prune. The index is an
;; explicitly rebuildable cache, so the version bump rebuilds it once and
;; clears the legacy mixed-spelling rows.
(define schema-version 5)
(define max-candidates 256)

(define (fold text)
  (string-foldcase text))

;; Escape LIKE metacharacters so a query containing % or _ matches
;; literally; the SQL statements declare ESCAPE '\'.
(define (like-escape text)
  (regexp-replace* #px"[\\\\%_]" text
                   (lambda (match) (string-append "\\" match))))

(define (portable-file-name path)
  (define pieces (regexp-split #px"[/\\\\]+" path))
  (if (null? pieces) path (last pieces)))

(define (corrupt-database-error? exn)
  (regexp-match? #px"(?i:not a database|database disk image is malformed)"
                 (exn-message exn)))

(define (sidecar-path path suffix)
  (string->path (string-append (path->string path) suffix)))

(define (remove-index-files! path)
  ;; This database is explicitly a rebuildable cache. Limit recovery to the
  ;; exact index path and SQLite's two exact sidecar names.
  (for ([candidate (in-list (list path
                                  (sidecar-path path "-wal")
                                  (sidecar-path path "-shm")))])
    (with-handlers ([exn:fail:filesystem? (lambda (_) (void))])
      (when (file-exists? candidate) (delete-file candidate)))))

(define (initialize! connection)
  (query-exec connection "PRAGMA busy_timeout = 1000")
  (query-exec connection "PRAGMA journal_mode = WAL")
  (query-exec connection "PRAGMA synchronous = NORMAL")
  ;; Memory-map the database for read-heavy scans. The SQLite bundled
  ;; with Racket's db lib (3.36) reads pages through the VFS one pread
  ;; at a time: on a real 518k-row / 282 MB index the infix LIKE scan
  ;; took ~2.7 s per query; with mmap the same scan takes ~0.6 s on the
  ;; same machine. This reserves address space, not committed RAM, and
  ;; is compatible with WAL. Per-connection, like the pragmas above.
  (query-exec connection "PRAGMA mmap_size = 300000000")
  (define version (query-value connection "PRAGMA user_version"))
  (unless (= version schema-version)
    (call-with-transaction
     connection
     (lambda ()
       ;; Re-check under the write lock. A concurrent connection can migrate
       ;; (and commit scan rows) between the read above and this transaction
       ;; acquiring the lock; dropping the tables then would erase the first
       ;; root's freshly committed rows — the packaged first launch lost its
       ;; Desktop root exactly this way.
       (unless (= (query-value connection "PRAGMA user_version") schema-version)
         (query-exec connection "DROP TABLE IF EXISTS files")
         (query-exec connection "DROP TABLE IF EXISTS file_pinyin")
         (query-exec connection "DROP TABLE IF EXISTS roots")
         (query-exec
          connection
          "CREATE TABLE roots (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE)")
         (query-exec
          connection
          (string-append
           "CREATE TABLE files ("
           "path TEXT PRIMARY KEY NOT NULL,"
           "name TEXT NOT NULL,"
           "folded_name TEXT NOT NULL,"
           "root_id INTEGER NOT NULL DEFAULT 0,"
           "generation INTEGER NOT NULL DEFAULT 0"
           ") WITHOUT ROWID"))
         (query-exec
          connection
          (string-append
           "CREATE TABLE file_pinyin ("
           "path TEXT NOT NULL,"
           "term TEXT NOT NULL,"
           "PRIMARY KEY(path,term)"
           ") WITHOUT ROWID"))
         (query-exec connection
                     "CREATE INDEX files_name_prefix ON files(folded_name, path)")
         (query-exec connection
                     "CREATE INDEX file_pinyin_prefix ON file_pinyin(term,path)")
         (query-exec
          connection
          (string-append
           "CREATE TRIGGER files_delete_pinyin AFTER DELETE ON files "
           "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END"))
         (query-exec
          connection
          (string-append
           "CREATE TRIGGER files_rename_pinyin AFTER UPDATE OF path,name ON files "
           "WHEN OLD.path <> NEW.path OR OLD.name <> NEW.name "
           "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END"))
         (query-exec connection (format "PRAGMA user_version = ~a" schema-version))))))
  ;; A current-version database can predate the index if creation was
  ;; interrupted. These statements are idempotent and cheap at open time.
  (query-exec connection
              "CREATE INDEX IF NOT EXISTS files_name_prefix ON files(folded_name, path)")
  (query-exec
   connection
   (string-append
    "CREATE TABLE IF NOT EXISTS file_pinyin ("
    "path TEXT NOT NULL, term TEXT NOT NULL, PRIMARY KEY(path,term)"
    ") WITHOUT ROWID"))
  (query-exec connection
              "CREATE INDEX IF NOT EXISTS file_pinyin_prefix ON file_pinyin(term,path)")
  (query-exec
   connection
   (string-append
    "CREATE TRIGGER IF NOT EXISTS files_delete_pinyin AFTER DELETE ON files "
    "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END"))
  (query-exec
   connection
   (string-append
    "CREATE TRIGGER IF NOT EXISTS files_rename_pinyin AFTER UPDATE OF path,name ON files "
    "WHEN OLD.path <> NEW.path OR OLD.name <> NEW.name "
    "BEGIN DELETE FROM file_pinyin WHERE path=OLD.path; END")))

(define (connect path)
  (define parent (path-only path))
  (when parent (make-directory* parent))
  (define connection (sqlite3-connect #:database path #:mode 'create))
  (with-handlers ([exn:fail?
                   (lambda (exn)
                     (disconnect connection)
                     (raise exn))])
    (initialize! connection)
    connection))

;; One connect+initialize at a time per process. On a fresh database the
;; first scan flush and the first search open connections concurrently;
;; without serialization both can enter the schema migration, or trip the
;; corrupt-recovery on a half-created file, and erase the first root's
;; committed rows. The in-transaction version re-check covers other
;; processes sharing the same index path.
(define initialize-lock (make-semaphore 1))

(define (call-with-index path default proc [recovery? #t])
  (with-handlers
      ([exn:fail?
        (lambda (exn)
          (if (and recovery? (corrupt-database-error? exn))
              (begin
                (remove-index-files! path)
                (call-with-index path default proc #f))
              default))])
    (define connection
      (call-with-semaphore initialize-lock (lambda () (connect path))))
    (dynamic-wind
      void
      (lambda () (proc connection))
      (lambda () (disconnect connection)))))

;; A warm lookup needs neither a writer connection nor the global schema
;; initialization lock. Open a short-lived read-only connection instead;
;; retain the original initialization/recovery path for cold, old, corrupt,
;; or incomplete caches, and for filesystems without read-only WAL support.
;; No connection is retained across queries or index replacement.
(define (call-with-query-index path proc)
  (define warm-result
    (and (file-exists? path)
         (with-handlers ([exn:fail? (lambda (_) #f)])
           (define connection
             (sqlite3-connect #:database path #:mode 'read-only))
           (dynamic-wind
             void
             (lambda ()
               (query-exec connection "PRAGMA busy_timeout = 1000")
               (query-exec connection "PRAGMA mmap_size = 300000000")
               (and (= (query-value connection "PRAGMA user_version")
                       schema-version)
                    (proc connection)))
             (lambda () (disconnect connection))))))
  ;; An empty list is a successful result in Racket, not a cache failure.
  (if warm-result warm-result (call-with-index path #f proc)))

;; Experimental export for a derived immutable index. Never initialize,
;; migrate, repair or delete the authoritative SQLite cache here. Consume
;; the sequence inside the callback; the connection closes even on error.
;; A single SELECT cursor observes one SQLite read snapshot. The callback
;; must not retain the sequence or use it from another thread.
(define (call-with-file-index-paths path consume)
  (define connection (sqlite3-connect #:database path #:mode 'read-only))
  (dynamic-wind
    void
    (lambda ()
      (query-exec connection "PRAGMA busy_timeout = 1000")
      (unless (= (query-value connection "PRAGMA user_version") schema-version)
        (raise-user-error 'call-with-file-index-paths "unsupported catalog schema"))
      (consume (in-query connection "SELECT path FROM files ORDER BY path")))
    (lambda () (disconnect connection))))

(define (valid-hit? hit)
  (and (pair? hit) (string? (car hit)) (string? (cdr hit))))

(define (name-pinyin-terms name)
  (remove-duplicates
   (filter (lambda (term) (not (string=? term "")))
           (append*
            (for/list ([variant (in-list (pinyin-variants name))])
              (list (car variant) (cdr variant)))))
   string=?))

(define (insert-pinyin-terms! connection statement path name)
  (for ([term (in-list (name-pinyin-terms name))])
    (query-exec connection statement path term)))

(define (file-index-upsert-hits! path hits)
  (call-with-index
   path #f
   (lambda (connection)
     (define upsert
       (prepare
        connection
        (string-append
         "INSERT INTO files(path,name,folded_name) VALUES(?,?,?) "
         "ON CONFLICT(path) DO UPDATE SET "
         "name=excluded.name, folded_name=excluded.folded_name")))
     (define insert-pinyin
       (prepare connection
                "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
     (call-with-transaction
      connection
      (lambda ()
        (for ([hit (in-list hits)] #:when (valid-hit? hit))
          (define name (car hit))
          (define full-path (normalize-file-path (cdr hit)))
          (query-exec connection upsert
                      full-path name (fold name))
          (insert-pinyin-terms! connection insert-pinyin full-path name))))
     #t)))

(define (root-id connection root)
  (query-exec connection "INSERT OR IGNORE INTO roots(path) VALUES(?)" root)
  (query-value connection "SELECT id FROM roots WHERE path = ?" root))

;; Scan writes carry a root and generation. A completed scan can therefore
;; remove paths that disappeared without touching platform-learned rows or a
;; different root. Interrupted scans never call finish and never prune.
(define (file-index-upsert-scan-hits! path root generation hits)
  (call-with-index
   path #f
   (lambda (connection)
     (define rid (root-id connection root))
     (define upsert
       (prepare
        connection
        (string-append
         "INSERT INTO files(path,name,folded_name,root_id,generation) VALUES(?,?,?,?,?) "
         "ON CONFLICT(path) DO UPDATE SET "
         "name=excluded.name, folded_name=excluded.folded_name, "
         "root_id=excluded.root_id, generation=excluded.generation")))
     (define insert-pinyin
       (prepare connection
                "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
     (call-with-transaction
      connection
      (lambda ()
        (for ([hit (in-list hits)] #:when (valid-hit? hit))
          (define name (car hit))
          (define full-path (normalize-file-path (cdr hit)))
          (query-exec connection upsert
                      full-path name (fold name) rid generation)
          (insert-pinyin-terms! connection insert-pinyin full-path name))))
     #t)))

(define sep-string
  (if (eq? (system-type 'os) 'windows) "\\" "/"))

;; Directory prefixes end with an ASCII separator. Incrementing that
;; separator gives an exclusive upper bound for the entire subtree under
;; SQLite's BINARY ordering, including names containing maximal Unicode.
;; Unlike substr(path,...), these predicates can seek on the path primary key.
(define (directory-prefix-upper prefix)
  (define last-index (sub1 (string-length prefix)))
  (string-append (substring prefix 0 last-index)
                 (string (integer->char
                          (add1 (char->integer (string-ref prefix last-index)))))))

(define (file-index-reconcile-directory! path root generation
                                         dir file-hits child-dirs)
  (call-with-index
   path #f
   (lambda (connection)
     (define rid (root-id connection root))
     ;; A drive-root directory already ends in a separator ("C:\");
     ;; appending another builds a double-separator prefix that never
     ;; matches the single-separator paths stored in the index.
     (define dir-string (path->string (simple-form-path dir)))
     (define prefix
       (if (or (string-suffix? dir-string "\\")
               (string-suffix? dir-string "/"))
           dir-string
           (string-append dir-string sep-string)))
     (define prefix-len (string-length prefix))
     (define prefix-upper (directory-prefix-upper prefix))
     (define fresh-children
       (for/set ([child (in-list child-dirs)])
         (path->string (simple-form-path child))))
     (call-with-transaction
      connection
      (lambda ()
        (define upsert
          (prepare
           connection
           (string-append
            "INSERT INTO files(path,name,folded_name,root_id,generation) VALUES(?,?,?,?,?) "
            "ON CONFLICT(path) DO UPDATE SET "
            "name=excluded.name, folded_name=excluded.folded_name, "
            "root_id=excluded.root_id, generation=excluded.generation")))
        (define insert-pinyin
          (prepare connection
                   "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
        (for ([hit (in-list file-hits)] #:when (valid-hit? hit))
          (define full-path (normalize-file-path (cdr hit)))
          (query-exec connection upsert
                      full-path (car hit) (fold (car hit)) rid generation)
          (insert-pinyin-terms! connection insert-pinyin full-path (car hit)))
        ;; Direct children with indexed rows under this directory.
        ;; Platform-learned rows (root_id 0, seeded from OS search results)
        ;; are included: a watcher reconcile is the only chance to prune a
        ;; SYSTEMINDEX-learned file that was later deleted, and re-upserting
        ;; a still-present one adopts it into the scanned root.
        (define indexed-children
          (for/set ([row (in-query
                          connection
                          "SELECT path FROM files WHERE root_id IN (0, ?) AND path >= ? AND path < ?"
                          rid prefix prefix-upper)])
            (define rest (substring row prefix-len))
            (path->string
             (simple-form-path
              (string-append prefix
                             (car (regexp-split #px"[/\\\\]+" rest)))))))

        ;; A child that is in neither the fresh listing's files nor its
        ;; directories has vanished: remove its exact row (vanished
        ;; file) and its whole indexed subtree (vanished directory).
        ;; The listing — captured once, before these checks — is the
        ;; authority: a just-deleted file can sit in Windows
        ;; delete-pending state, where file-exists? still answers #t
        ;; while another process (antivirus, an indexer) holds a handle
        ;; to it, and trusting that here made prune skip deleted rows
        ;; for whole test budgets on CI.
        (define fresh-files
          (for/set ([hit (in-list file-hits)] #:when (valid-hit? hit))
            (normalize-file-path (cdr hit))))
        (when (getenv "FULCRUM_INDEX_DEBUG")
          (eprintf "[idx-debug] dir=~s prefix=~s rows=~a fresh-files=~a fresh-children=~a\n"
                   dir prefix (set-count indexed-children)
                   (set-count fresh-files) (set-count fresh-children)))
        (define stale
          (for/set ([child (in-set indexed-children)]
                    #:unless (or (set-member? fresh-children child)
                                 (set-member? fresh-files child)))
            child))
        (when (getenv "FULCRUM_INDEX_DEBUG")
          (eprintf "[idx-debug] stale=~a deletes=~a\n"
                   (set-count stale)
                   (length (set->list stale))))
        (for ([child (in-set stale)])
          (define child-prefix
            (string-append (path->string (simple-form-path child))
                           sep-string))
          (define child-prefix-upper (directory-prefix-upper child-prefix))
          (for ([row (in-query
                      connection
                      "SELECT path FROM files WHERE root_id IN (0, ?) AND path >= ? AND path < ?"
                      rid child-prefix child-prefix-upper)])
             (query-exec connection "DELETE FROM files WHERE path = ?" row))
           (query-exec connection "DELETE FROM files WHERE root_id IN (0, ?) AND path = ?"
                       rid (path->string (simple-form-path child))))
     #t)))))
(define (file-index-finish-scan! path root generation)
  (call-with-index
   path #f
   (lambda (connection)
     (define rid
       (query-maybe-value connection "SELECT id FROM roots WHERE path = ?" root))
     (when rid
       (query-exec connection
                   "DELETE FROM files WHERE root_id = ? AND generation <> ?"
                   rid generation))
     #t)))

(define (file-index-count path)
  (call-with-index path 0
                   (lambda (connection)
                       (query-value connection "SELECT count(*) FROM files"))))

(define (row->hit row)
  (cons (vector-ref row 0) (vector-ref row 1)))

(define (file-index-search/status path query [limit 8])
  (define q (fold (string-trim query)))
  (cond
    [(or (string=? q "") (<= limit 0))
     (file-index-query '() 'ok)]
    [else
     (let ([hits
              (call-with-query-index
               path
               (lambda (connection)
          ;; Appending the greatest Unicode scalar creates an exclusive upper
          ;; bound for every string beginning with q under SQLite BINARY order.
          (define upper (string-append q "\U0010FFFF"))
          ;; q." through q/ is the exact-stem-with-extension range. Query it
          ;; separately so report.md cannot be crowded out by thousands of
          ;; report-* names, while both statements still stop on the B-tree
          ;; instead of sorting an entire one-character prefix.
          (define stem-rows
            (query-rows
             connection
             "SELECT name,path FROM files WHERE folded_name >= ? AND folded_name < ? ORDER BY folded_name,path LIMIT ?"
             (string-append q ".") (string-append q "/")
             (min limit max-candidates)))
          (define prefix-rows
            (query-rows
             connection
             "SELECT name,path FROM files WHERE folded_name >= ? AND folded_name < ? ORDER BY folded_name,path LIMIT ?"
             q upper (min limit max-candidates)))
          (define pinyin-rows
            (query-rows
             connection
             (string-append
              "SELECT files.name,files.path FROM file_pinyin "
              "JOIN files ON files.path=file_pinyin.path "
              "WHERE file_pinyin.term >= ? AND file_pinyin.term < ? "
              "ORDER BY file_pinyin.term,files.path LIMIT ?")
             q upper (min limit max-candidates)))
          ;; The prefix range is already sorted by folded_name, so literal
          ;; full-name matches occur first. Promote them before the stem
          ;; tier without another SQL statement or a wider candidate scan.
          ;; Otherwise report.txt.bak can displace report.txt at limit 1.
          (define exact-rows
            (filter (lambda (row) (string=? (fold (vector-ref row 0)) q))
                    prefix-rows))
          (define base-hits
            (remove-duplicates
             (append (map row->hit exact-rows)
                     (map row->hit stem-rows)
                     (map row->hit prefix-rows)
                     (map row->hit pinyin-rows))
             string=?
             #:key (lambda (hit) (file-path-key (cdr hit)))))
          ;; Infix fallback: when the B-tree tiers cannot fill the page,
          ;; a bounded LIKE scan answers substring queries ("freshness"
          ;; inside fulcrum_freshness_probe_…) from the catalog itself,
          ;; keeping `find` off the multi-second platform crawl for files
          ;; the catalog already holds. One character stays prefix-only:
          ;; a %x% scan would match most of the disk for no useful gain.
          (define infix-rows
            (if (and (< (length base-hits) limit)
                     (>= (string-length q) 2))
                (query-rows
                 connection
                 "SELECT name,path FROM files WHERE folded_name LIKE ? ESCAPE '\\' ORDER BY folded_name,path LIMIT ?"
                 (string-append "%" (like-escape q) "%")
                 (min limit max-candidates))
                '()))
          (define hits
            (remove-duplicates
             (append base-hits (map row->hit infix-rows))
             string=?
             #:key (lambda (hit) (file-path-key (cdr hit)))))
          (take hits (min limit (length hits)))))])
       (if hits
           (file-index-query hits 'ok)
           (file-index-query '() 'error)))]))

(define (file-index-search path query [limit 8])
  (file-index-query-hits (file-index-search/status path query limit)))

(define (file-index-remove-paths! path paths)
  (call-with-index
   path #f
   (lambda (connection)
     (call-with-transaction
      connection
      (lambda ()
        (for ([full-path (in-list paths)] #:when (string? full-path))
          (query-exec connection "DELETE FROM files WHERE path = ?"
                      (normalize-file-path full-path)))))
     #t)))

(define (file-index-rename! path old-path new-path)
  (define old-normalized (normalize-file-path old-path))
  (define new-normalized (normalize-file-path new-path))
  (call-with-index
   path #f
   (lambda (connection)
     (call-with-transaction
      connection
      (lambda ()
        (query-exec connection "DELETE FROM files WHERE path = ?" old-normalized)
        (define name (portable-file-name new-normalized))
        (define insert-pinyin
          (prepare connection
                   "INSERT OR IGNORE INTO file_pinyin(path,term) VALUES(?,?)"))
        (query-exec
         connection
         (string-append
          "INSERT INTO files(path,name,folded_name) VALUES(?,?,?) "
          "ON CONFLICT(path) DO UPDATE SET "
          "name=excluded.name, folded_name=excluded.folded_name")
         new-normalized name (fold name))
        (insert-pinyin-terms! connection insert-pinyin new-normalized name)))
     #t)))
