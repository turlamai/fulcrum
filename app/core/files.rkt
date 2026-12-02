#lang racket/base

;; File search — per-platform, always available on desktop:
;;   macOS: Spotlight (`mdfind -name`) — millisecond responses, deep index
;;   Linux: `locate -i` (the mlocate/plocate index) or `find` as fallback
;;   Windows: the Windows Search index (SYSTEMINDEX) when the service is
;;     up, falling back in-process to a bounded `Get-ChildItem -Recurse`
;;     scan when it is not
;; Claims `find <query>` queries so it never clutters unrelated searches.
;; Opening a result uses the platform opener, the same side-effect path
;; application launches use.

(require racket/bool
         racket/contract
         racket/list
         racket/path
         racket/string
         net/uri-codec
         "file-index.rkt"
         "fuzzy.rkt"
         "path-normalize.rkt"
         "proc.rkt"
         "search-normalize.rkt")

(provide (struct-out file-search-result)
         file-search-available?
         parse-paths
         rank-file-hits
         file-search/status
         file-search
         file-open!
         file-reveal!
         windows-fixed-volume-roots)

(struct file-search-result (hits status backend) #:transparent)

;; Platform indices are good candidate generators, but their first eight rows
;; are not a relevance contract.  Pull a modest bounded set and apply the same
;; deterministic Fulcrum ranking on every host. 256 (not 128): the SQL tiers
;; return rows in folded-name order, so a popular prefix can fill a smaller
;; pool alphabetically before the ranker ever sees the best working files.
(define file-search-candidate-limit 256)

;; At most one platform query per text is useful. Native hosts
;; generation-guard their UI, but without backend cancellation every
;; superseded re-run of the same text (the revision nudge) still left a
;; PowerShell/mdfind/locate process running until timeout.
;;
;; The claim carries its query and supersedes only another claim for the
;; SAME text. RVT1 workers run concurrently, so claim order is not request
;; order; cancelling across queries let an older request kill the newest
;; one's platform stage, and on Windows the newest visible query then
;; painted with its file rows silently missing. Different queries race to
;; completion instead — the host's generation guard drops stale responses,
;; so cross-query cancellation bought nothing but that breakage.
(define active-search-lock (make-semaphore 1))
;; Track the newest active claim independently for each query. A single
;; slot loses A's handle as soon as B starts, so A / B / A used to leave
;; the first A process running until timeout.
(define active-search-cancels (make-hash))

(define (claim-file-search! query)
  (define cancel (make-semaphore 0))
  (call-with-semaphore
   active-search-lock
   (lambda ()
     (define previous (hash-ref active-search-cancels query #f))
     (when previous (semaphore-post previous))
     (hash-set! active-search-cancels query cancel)))
  cancel)

(define (release-file-search! query cancel)
  (call-with-semaphore
   active-search-lock
   (lambda ()
     ;; A late completion must never clear the newer query's cancellation
     ;; handle. Retire only the matching claim.
     (when (eq? cancel (hash-ref active-search-cancels query #f))
       (hash-remove! active-search-cancels query)))))

(define (file-search-backend os resolver)
  (case os
    [(macosx) (and (resolver "mdfind") 'mdfind)]
    [(unix) (cond [(resolver "locate") 'locate]
                  [(resolver "find") 'find]
                  [else #f])]
    [(windows) (and (resolver "powershell.exe") 'powershell)]
    [else #f]))

;; ---- availability ---------------------------------------------------------

(define (file-search-available?)
  (not (false? (file-search-backend (system-type 'os) resolve-program))))

;; ---- search ---------------------------------------------------------------

;; A file: URL can name a Windows drive, a UNC share, or a POSIX path.
;; Remove only the URL scheme and the drive's URI leading slashes:
;; dropping all slashes also drops a UNC server (file://host/share) and
;; converts an absolute POSIX file URL into a relative path.
(define (file-url->path line)
  (if (string-prefix? line "file:")
      (let ([path (uri-decode (substring line (string-length "file:")))])
        (cond
          [(regexp-match? #px"^/+[A-Za-z]:/" path)
           (regexp-replace #px"^/+" path "")]
          [(string-prefix? path "///")
           (substring path 2)]
          [else path]))
      line))

;; Universal path-list parser: newline-separated absolute paths →
;; (name path) pairs, bounded and deduplicated. Works for mdfind, locate,
;; find, and PowerShell output alike.
(define (path-like? line)
  (or (string-contains? line "/")
      (string-contains? line "\\")))

(define (portable-file-name path)
  ;; Do not use the host OS path convention here: tests, remote output and
  ;; file: URLs can carry Windows and POSIX paths on either platform.
  (define pieces (regexp-split #px"[/\\\\]+" path))
  (if (null? pieces) path (last pieces)))

(define (clean-output-line line)
  ;; PowerShell writes CRLF.  Splitting only on newline otherwise leaves a
  ;; carriage return in the path, producing a result that cannot be opened.
  ;; Remove exactly the transport delimiter, not legitimate path whitespace.
  (regexp-replace #px"\r$" line ""))

(define (parse-paths output [limit 8])
  (if (not (string? output))
      '()
      (take-min
       (remove-duplicates
        (for/list ([line (in-list
                          (filter (lambda (s)
                                    (and (not (string=? s ""))
                                         (path-like? s)))
                                  (map clean-output-line
                                       (string-split output "\n"))))])
          ;; One canonical spelling per file: SYSTEMINDEX file: URLs decode
          ;; to forward slashes while the catalog scan stores backslashes;
          ;; without normalization the same file seeds a second index row
          ;; and paints twice. Dedup by the case-folded Windows identity so
          ;; two spellings (or two cases) of one path collapse to one hit.
          (define path (normalize-file-path (file-url->path line)))
          (cons (portable-file-name path) path))
        string=?
        #:key (lambda (hit) (file-path-key (cdr hit))))
       limit)))

(define (take-min xs n)
  (if (> (length xs) n) (take xs n) xs))

;; ---- cross-platform relevance --------------------------------------------

(define noisy-path-components
  '(".git" ".hg" ".svn" "node_modules" "build" "dist" "target"
    "cache" "caches" "__pycache__"
    ;; Deleted copies must not outrank the live working file: on a real
    ;; machine `find aod192` showed twelve D:\Notes\.trash rows above the
    ;; project's AOD192_DTC_LIST.xlsx because trash carried no penalty.
    ".trash" ".trashes" "$recycle.bin"))

(define (normalized-path-components path)
  (filter (lambda (part) (not (string=? part "")))
          (regexp-split #px"[/\\\\]+" (string-downcase path))))

(define (file-stem name)
  ;; Treat the final extension as metadata for ranking ("report" should put
  ;; report.md ahead of report-old.md). Dotfiles keep their complete name.
  (if (string-prefix? name ".")
      name
      (regexp-replace #px"\\.[^.]*$" name "")))

(define (file-hit-score query hit)
  (define q (string-downcase (string-trim query)))
  (define name (string-downcase (car hit)))
  (define path (string-downcase (cdr hit)))
  (define stem (file-stem name))
  (define fuzzy
    (or (fuzzy-score-fields
         q
         (search-fields-with-pinyin
          (list (cons 1.0 name)
                (cons 0.35 path))))
        0))
  (define intent-bonus
    (cond
      [(string=? q name) 2000]
      [(string=? q stem) 1900]
      [(string-prefix? name q) 1400]
      [(string-contains? name q) 900]
      [else 0]))
  (define components (normalized-path-components path))
  (define noise-penalty
    (if (for/or ([part (in-list components)])
          (member part noisy-path-components))
        250
        0))
  ;; Prefer a nearby human-facing path when relevance is otherwise equal.
  (+ fuzzy intent-bonus
     (- (min 80 (* 2 (length components))))
     (- noise-penalty)))

(define/contract (rank-file-hits query hits [limit 8])
  (->* (string? (listof (cons/c string? string?)))
       (exact-nonnegative-integer?)
       (listof (cons/c string? string?)))
  (define scored
    (for/list ([hit (in-list hits)])
      (vector (file-hit-score query hit) hit)))
  (define sorted
    (sort scored
          (lambda (a b)
            (define a-score (vector-ref a 0))
            (define b-score (vector-ref b 0))
            (if (= a-score b-score)
                (string-ci<? (cdr (vector-ref a 1))
                             (cdr (vector-ref b 1)))
                (> a-score b-score)))))
  (take-min (map (lambda (entry) (vector-ref entry 1)) sorted) limit))

;; Keep "no matches", "no tool", and "tool timed out" distinct. The old
;; list-only API collapsed all three to '(), which made stock Ubuntu's slow
;; `find` fallback look like a successful empty search.
(define (file-search/status query [limit 8]
                            #:os [os (system-type 'os)]
                            #:resolve [resolver resolve-program]
                            #:run [runner run-command/cancellable]
                            #:index-path [index-path #f]
                            #:catalog-ready? [catalog-ready? #f]
                            #:platform-stage? [platform-stage? #t])
  ;; platform-stage? #f answers from the catalog alone and reports a miss as
  ;; 'deferred: the caller owns the platform stage (the engine runs it as a
  ;; background pass on Windows, where it is a multi-second PowerShell crawl).
  (define backend (and platform-stage? (file-search-backend os resolver)))
  ;; Claim before touching the persistent index. Otherwise an older request
  ;; delayed in SQLite could claim after a newer request and cancel the wrong
  ;; process when RVT1 workers run concurrently.
  (define cancel (and backend (claim-file-search! query)))
  (define cache-result
    (and index-path
         (file-index-search/status index-path query file-search-candidate-limit)))
  (define cached (if cache-result (file-index-query-hits cache-result) '()))
  (define cache-error?
    (and cache-result (eq? (file-index-query-status cache-result) 'error)))
  ;; The live catalog is the authoritative source on Windows once its scan
  ;; completes: the watcher reconciles every mutation, so spawning
  ;; powershell.exe per query adds seconds of latency for coverage the
  ;; catalog already holds. A thin or still-scanning catalog keeps the
  ;; platform stage to fill the gaps and seed the index.
  (define skip-platform? (or (not platform-stage?)
                             (and catalog-ready? (pair? cached))))
  (if (or (false? backend) skip-platform?)
      (begin
        ;; No platform stage runs on this branch; a claimed handle must not
        ;; linger in the claim table for the next same-query claim to post into.
        (when cancel (release-file-search! query cancel))
        (if (null? cached)
            (file-search-result '()
                                (cond [cache-error? 'index-error]
                                      [platform-stage? 'unavailable]
                                      [else 'deferred])
                                #f)
            (file-search-result (rank-file-hits query cached limit)
                                'ok 'fulcrum-index)))
      (let-values ([(program args)
                    (case backend
                      [(mdfind) (values "mdfind" (list "-name" query))]
                      [(locate)
                       (values "locate"
                               (list "-i" "-l"
                                     (number->string file-search-candidate-limit)
                                     query))]
                      [(find)
                       (values "find"
                               (list (path->string (find-system-path 'home-dir))
                                     "-maxdepth" "4"
                                     "-iname" (string-append "*" query "*")
                                     "-type" "f"))]
                      [(powershell)
                       (values "powershell.exe"
                               (list "-NoProfile" "-Command"
                                     (windows-find-script query)))])])
        (define output
          (dynamic-wind
            void
            (lambda ()
              (runner program args
                      #:timeout-ms (if (eq? os 'windows) 9000 3000)
                      #:cancel-evt (semaphore-peek-evt cancel)))
            (lambda () (release-file-search! query cancel))))
        (cond
          [(eq? output 'cancelled)
           ;; A same-query re-claim (the revision nudge) cancelled the
           ;; platform stage. Degrade to the catalog hits like a timeout
           ;; does: on Windows, silently dropping them left the newest
           ;; visible query stuck on unrelated app rows with no file rows
           ;; at all.
           (if (null? cached)
               (file-search-result '() 'cancelled backend)
               (file-search-result (rank-file-hits query cached limit)
                                   'ok 'fulcrum-index))]
          [(false? output)
           (if (null? cached)
               (file-search-result '() 'timeout backend)
               (file-search-result (rank-file-hits query cached limit)
                                   'ok 'fulcrum-index))]
          [else
           (define platform-hits
             (parse-paths output file-search-candidate-limit))
           (when (and index-path (pair? platform-hits))
             (file-index-upsert-hits! index-path platform-hits))
           ;; Cached rows first: the walker's on-disk spelling wins the
           ;; dedupe over a platform URL whose case may differ.
           (define candidates
             (remove-duplicates (append cached platform-hits)
                                string=?
                                #:key (lambda (hit)
                                        (file-path-key (cdr hit)))))
           (file-search-result
            (rank-file-hits
             query
             candidates
             limit)
            (if (and cache-error? (null? candidates)) 'index-error 'ok)
            (if (and (null? platform-hits) (pair? cached))
                'fulcrum-index
                backend))]))))

;; Compatibility API for callers that only need hits.
(define (file-search query [limit 8])
  (file-search-result-hits (file-search/status query limit)))

;; ---- Windows: fixed-volume discovery for the file catalog ----------------

;; One PowerShell call listing the fixed local volumes' drive letters.
;; The catalog indexes fixed volumes full-depth (issue #116), so the
;; filter matters: DriveType "Fixed" excludes mapped network shares and
;; removable/CD media — walking those uninvited could grind through a
;; terabyte NAS share for minutes on every refresh. On any failure
;; (PowerShell missing, timeout) this returns '(): the catalog then
;; covers only the home roots, honestly, and the SYSTEMINDEX stage still
;; answers for whatever the OS index reaches.
;;
;; The enumeration uses .NET DriveInfo, NOT Get-Volume: Get-Volume goes
;; through the Storage module's CIM/WMI providers, whose first call on a
;; multi-drive workstation can take tens of seconds — past this budget —
;; and a timeout silently dropped EVERY fixed drive from the catalog,
;; leaving find blind to files outside the home folders. DriveInfo reads
;; the drive table directly (GetLogicalDriveStrings + GetDriveType), no
;; WMI, no module load, milliseconds even on many-drive machines.
(define (windows-fixed-volume-roots
         #:os [os (system-type 'os)]
         #:run [runner run-command/cancellable])
  (case os
    [(windows)
     (with-handlers ([exn:fail? (lambda (_) '())])
       (define script
         (string-append
          "[Console]::OutputEncoding=[Text.Encoding]::UTF8;"
          "[System.IO.DriveInfo]::GetDrives() |"
          " Sort-Object Name | ForEach-Object { try {"
          " if ($_.DriveType -eq 'Fixed' -and $_.IsReady) { $_.Name.Substring(0,1) }"
          " } catch {} }"))
       (define output
         (runner "powershell.exe"
                 (list "-NoProfile" "-NonInteractive" "-Command" script)
                 #:timeout-ms 5000
                 #:cancel-evt never-evt))
       (if (string? output)
           (for/list ([letter (in-list
                              (sort
                               (remove-duplicates
                                (for/list ([line (in-list (string-split output "\n"))]
                                           #:when (regexp-match? #rx"^[A-Za-z]$" (string-trim line)))
                                  (string-upcase (string-trim line)))
                                string=?)
                               string<?))])
             (string->path (string-append letter ":\\")))
           '()))]
    [else '()]))

;; ---- Windows: known folders before index and bounded fallback -----------

;; One PowerShell invocation for explicit find only, inside a 9-second budget:
;;   1. User's shell-known Desktop, Documents and Downloads, including
;;      redirected OneDrive folders — avoid being starved by broken OLE DB.
;;   2. Windows Search (SYSTEMINDEX), but only if no known-folder matches.
;;   3. Ready mapped network drives, bounded (Depth 3, 128 hits), only if
;;      neither earlier tier found files — the background catalog never
;;      walks shares (issue #116), but an explicit query is user intent.
;;   4. Bounded user-profile fallback, when no earlier tier found files.
;; The script is defensive on purpose: any index failure lands in the
;; catch and the scan still answers. Two query spellings travel in the
;; script: $q is the raw text (the scan's -Filter wants it literal) and
;; $qs is SQL-escaped for the index queries. Both are embedded as
;; PowerShell single-quoted literals, where a literal ' is written '' —
;; so a filename like o'brien arrives intact at every layer without
;; breaking out of anything.
(define (windows-find-script query)
  (define (ps-literal s) (string-replace s "'" "''"))
  (define raw-q (regexp-replace* #px"[\u000d\u000a\u0000]" query " "))
  (define sql-q (string-replace raw-q "'" "''"))
  (string-append
   "$ErrorActionPreference='SilentlyContinue';"
   ;; Windows PowerShell 5.1 defaults stdout to the OEM code page. Racket
   ;; expects UTF-8, so Chinese/other Unicode file names can be mangled.
   "[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false);"
   "$out=@();"
   "$q='" (ps-literal raw-q) "';"
   "$qs='" (ps-literal sql-q) "';"
   "$roots=@([Environment]::GetFolderPath('DesktopDirectory'),"
   "[Environment]::GetFolderPath('MyDocuments'),"
   "(Join-Path $env:USERPROFILE 'Downloads'));"
   "foreach($cloud in @($env:OneDriveConsumer,$env:OneDrive)){"
   "if($cloud){$roots+=@((Join-Path $cloud 'Desktop'),"
   "(Join-Path $cloud 'Documents'))}};"
   "foreach($root in ($roots|Where-Object{$_ -and (Test-Path -LiteralPath $_ -PathType Container)}|Select-Object -Unique)){"
   "try{$out+=@(Get-ChildItem -LiteralPath $root -Recurse -Depth 4 -File "
   "-Filter ('*'+$q+'*') -ErrorAction SilentlyContinue|"
   "Select-Object -First 128 -ExpandProperty FullName)}catch{};"
   "if($out.Count -ge 128){break}"
   "};"
   "if($out.Count -eq 0){try{"
   "$c=New-Object System.Data.OleDb.OleDbConnection(\"Provider=Search.CollatorDSO;Extended Properties='Application=Windows'\");"
   "$c.Open();$cmd=$c.CreateCommand();"
   "$cmd.CommandText=\"SELECT TOP 128 System.ItemUrl FROM SYSTEMINDEX WHERE CONTAINS(System.FileName,'`\"$qs*`\"') AND SCOPE='file:'\";"
   "$r=$cmd.ExecuteReader();while($r.Read()){$out+=$r.GetString(0)};$r.Close();"
   "if($out.Count -eq 0){"
   "$cmd.CommandText=\"SELECT TOP 128 System.ItemUrl FROM SYSTEMINDEX WHERE FREETEXT(System.FileName,'`\"$qs`\"') AND SCOPE='file:'\";"
   "$r=$cmd.ExecuteReader();while($r.Read()){$out+=$r.GetString(0)};$r.Close()"
   "}"
   "$c.Close()"
   "}catch{}};"
   ;; Bounded mapped-network tier: explicit find only, and only when the
   ;; known folders and the OS index found nothing. The background catalog
   ;; still never walks network shares (issue #116); an explicit query is
   ;; the user's intent, so ready mapped drives get a shallow, capped pass
   ;; (Depth 3, 128 hits) instead of being invisible to every tier.
   "if($out.Count -eq 0){"
   "$net=@([System.IO.DriveInfo]::GetDrives()|"
   "Where-Object{$_.DriveType -eq 'Network' -and $_.IsReady}|"
   "ForEach-Object{$_.Name});"
   "foreach($root in $net){"
   "try{$out+=@(Get-ChildItem -LiteralPath $root -Recurse -Depth 3 -File "
   "-Filter ('*'+$q+'*') -ErrorAction SilentlyContinue|"
   "Select-Object -First 128 -ExpandProperty FullName)}catch{};"
   "if($out.Count -ge 128){break}"
   "}};"
   "if($out.Count -gt 0){"
   ;; Preserve the original file: URLs. parse-paths does the one and only
   ;; decode and knows how to retain UNC authorities and arbitrary drives.
   ;; Stripping file:/+ here destroyed the leading //server/share.
   "$out|Select-Object -Unique -First 128"
   "}else{"
   "Get-ChildItem -Path $env:USERPROFILE -Recurse -Depth 3 -Filter ('*'+$q+'*') -File -ErrorAction SilentlyContinue|Select-Object -First 128 -ExpandProperty FullName"
   "}"))

(define (opener-for-platform)
  (case (system-type 'os)
    [(macosx) "open"]
    [(windows) "explorer.exe"]
    [else "xdg-open"]))

;; Fire-and-forget, like application launches. #f means the opener could
;; not run at all.
(define (file-open! path)
  (spawn-command (opener-for-platform) (list (path->string (simple-form-path path)))))

;; Open the containing folder — the "where is this file even" companion to
;; file-open!. Opening the parent directory works on all three platforms
;; with the same openers; selecting the file inside would need a different
;; mechanism per platform (open -R, explorer /select; xdg-open has none).
(define (file-reveal! path)
  (define full (simple-form-path path))
  (define parent (path-only full))
  (spawn-command (opener-for-platform)
                 (list (path->string (or parent (simple-form-path "."))))))
