# modules/apps/recall.nix — local recall: "the PDF about roof flashing I had
# open Tuesday". An on-device search index over what the user has touched,
# queried on demand.
#
#   recall "<words>" [--since 7d] [--source files|web|shell] [--limit N] [--json]
#   recall --status | --forget <path-or-url-glob> | --purge
#   recall --card "<words>"       the summon's entry point (lib/keybindings.nix)
#   claudeos-recall-index         one indexer run by hand (the timer does this)
#
# PRIVACY: content is read, and none of it leaves the machine (owner decision,
# 2026-12). Indexing and querying make no network and no model-API calls: the
# only model is a small embedding model that is part of the system closure and
# runs in a network-less namespace, talking over a Unix socket. The indexer
# unit itself runs with PrivateNetwork. The index lives in
# ~/.local/share/claudeos-recall/ (mode 700) and is never synced or committed.
#
# Shape: three dumb collectors (files, web, shell) emit records of
# {source, uri, title, timestamp, text} into a staging file; one filter drops
# secret-looking material; SQLite FTS5 stores the rest. Where the embedding
# model is enabled, the indexer also stores one int8 vector per text chunk
# (sqlite-vec) and a query fuses keyword rank, vector rank and recency.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.claude-os.recall;
  claudeLib = import ../../lib/claude-script.nix { inherit pkgs lib; };

  # BAAI bge-small-en-v1.5 (MIT), 8-bit GGUF: 384 dimensions, 35 MiB, about
  # ten 1000-character chunks a second on two laptop cores. Pinned to a commit
  # of the conversion repo and to a hash, so the weights cannot change under us.
  defaultModel = pkgs.fetchurl {
    name = "bge-small-en-v1.5-q8_0.gguf";
    url = "https://huggingface.co/CompendiumLabs/bge-small-en-v1.5-gguf/resolve/d32f8c040ea3b516330eeb75b72bcc2d3a780ab7/bge-small-en-v1.5-q8_0.gguf";
    hash = "sha256-7Djo2hQllrqpExJK5QVQ3ihLaRa/WVd+8vDLlmDC9RQ=";
  };

  linesFile = name: lines: pkgs.writeText name (lib.concatMapStrings (l: l + "\n") lines);
  secretsFile = linesFile "claudeos-recall-secret-patterns" cfg.secretPatterns;
  shellPatFile = linesFile "claudeos-recall-shell-patterns" cfg.shellExcludePatterns;

  # The one filter every record passes on its way into the index. Records are
  # separated by 0x1E, fields by 0x1F (the collectors strip both from text).
  # A web or shell record that matches a secret pattern is dropped whole; a
  # file keeps its other lines and loses the matching ones.
  filterAwk = pkgs.writeText "claudeos-recall-filter.awk" ''
    BEGIN {
      # The pattern files are read one per line, so before RS changes.
      while ((getline line < secrets) > 0)
        if (line != "") sec = sec (sec == "" ? "" : "|") "(" line ")"
      while ((getline line < shellpat) > 0)
        if (line != "") shp = shp (shp == "" ? "" : "|") "(" line ")"
      RS = "\036"; FS = "\037"; ORS = "\036"; OFS = "\037"; IGNORECASE = 1
    }
    NF < 6 { next }
    $1 == "files" {
      n = split($6, L, "\n"); out = ""
      for (i = 1; i <= n; i++) {
        if (sec != "" && L[i] ~ sec) { redacted++; continue }
        out = out L[i] "\n"
      }
      $6 = out; print; next
    }
    {
      if (sec != "" && ($2 "\n" $3) ~ sec) { dropped++; next }
      if ($1 == "shell" && shp != "" && $2 ~ shp) { dropped++; next }
      print
    }
    END { printf "%d %d\n", redacted, dropped > "/dev/stderr" }
  '';

  # fish_history → one record per distinct command, stamped with its latest use.
  fishAwk = pkgs.writeText "claudeos-recall-fish.awk" ''
    /^- cmd: / { cmd = substr($0, 8); next }
    /^  when: / {
      w = $2 + 0
      if (cmd != "" && w > wm && length(cmd) >= 3 && (!(cmd in last) || w > last[cmd])) last[cmd] = w
      cmd = ""; next
    }
    END {
      for (c in last) {
        t = c
        gsub(/\\n/, " ", t); gsub(/\\\\/, "\\", t); gsub(/[\036\037]/, "", t)
        t = substr(t, 1, 2000)
        printf "shell\037%s\037%s\037%d\0370\037\036", t, t, last[c]
      }
    }
  '';

  # recently-used.xbel → "path 0x1F epoch 0x1E" for every file:// bookmark.
  xbelAwk = pkgs.writeText "claudeos-recall-xbel.awk" ''
    function attr(s, name,    m) {
      return match(s, name "=\"[^\"]*\"", m) ? substr(m[0], length(name) + 3, length(m[0]) - length(name) - 3) : ""
    }
    function epoch(iso,    p) {
      return (iso ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}/) ? \
        mktime(substr(iso, 1, 4) " " substr(iso, 6, 2) " " substr(iso, 9, 2) " " substr(iso, 12, 2) " " substr(iso, 15, 2) " " substr(iso, 18, 2), 1) : 0
    }
    /<bookmark / {
      href = attr($0, "href")
      if (href !~ /^file:\/\/\//) next
      t = epoch(attr($0, "visited")); if (t <= 0) t = epoch(attr($0, "modified"))
      gsub(/&amp;/, "\\&", href)
      printf "%s\037%d\036", href, t
    }
  '';

  common = ''
    umask 077
    RECALL_HOME="''${CLAUDEOS_RECALL_HOME:-$HOME}"
    RECALL_DIR="''${CLAUDEOS_RECALL_DIR:-$RECALL_HOME/.local/share/claudeos-recall}"
    DB="$RECALL_DIR/index.db"
    VEC=${pkgs.sqlite-vec}/lib/vec0
    SEMANTIC=${if cfg.semantic.enable then "1" else "0"}
    MODEL=${if cfg.semantic.enable then "${cfg.semantic.model}" else ""}
    # A chunk is CH characters, the next one starts STRIDE later (so they
    # overlap); a file contributes at most MAXCH of them. Chunk 0 also carries
    # the title. Changing any of these means `recall --purge` and a re-index.
    # A chunk's text is then cut back to whole words at both ends; the
    # offsets do not move, so vectors stored before that rule stay valid.
    CH=1000
    STRIDE=900
    MAXCH=${toString cfg.semantic.maxChunksPerFile}
    # Web titles are embedded only on request; keyword search covers them.
    EMBED_WEB=${if cfg.semantic.embedWeb then "1" else "0"}
    # Seconds the query-side embedder stays up after the last query (0: never).
    WARM_IDLE=${toString cfg.semantic.warmSeconds}
    RETENTION_DAYS=${toString cfg.retentionDays}
    US=$'\037'
    RS=$'\036'

    # SQL string literal. Everything that is not a number reaches SQLite
    # through this.
    q() { printf "'%s'" "''${1//\'/\'\'}"; }
    sq() { sqlite3 -batch -bail -cmd ".timeout 8000" "$DB" "$@"; }
    sqv() { sqlite3 -batch -bail -cmd ".timeout 8000" -cmd ".load $VEC" "$DB" "$@"; }

    recall_init() {
      { mkdir -p "$RECALL_DIR" && chmod 700 "$RECALL_DIR"; } || return 1
      sq "PRAGMA journal_mode=WAL;" >/dev/null || return 1
      sq "
        CREATE TABLE IF NOT EXISTS docs(
          id INTEGER PRIMARY KEY, source TEXT NOT NULL, uri TEXT NOT NULL,
          title TEXT NOT NULL DEFAULT ''', ts INTEGER NOT NULL,
          mtime INTEGER NOT NULL DEFAULT 0,
          -- 0 waiting for the embedder, 1 embedded, 2 never embedded (shell), 3 failed
          embedded INTEGER NOT NULL DEFAULT 0,
          -- sha3 of a file's kept text (''' when it has none): equal hashes
          -- are one result. NULL only on rows from before the column existed.
          hash TEXT,
          UNIQUE(source, uri));
        CREATE INDEX IF NOT EXISTS docs_ts ON docs(ts);
        CREATE INDEX IF NOT EXISTS docs_pending ON docs(source, ts) WHERE embedded = 0;
        CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(
          title, uri, body, tokenize = 'porter unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS vecs(
          doc INTEGER NOT NULL, seq INTEGER NOT NULL, vec BLOB NOT NULL,
          PRIMARY KEY(doc, seq)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS forgotten(pattern TEXT PRIMARY KEY, at INTEGER);
      " || return 1
      recall_migrate
    }
    # Schema 2 (2026-12): docs.hash, and ftx, a second index of the same
    # text WITHOUT stemming and without a copy of it, so a query can tell the
    # word it was given from one that merely shares its stem. Both commands
    # call this, so a query never meets an index it cannot read; filling the
    # new parts in for rows that predate them is the indexer's job
    # (recall_backfill), and until it has run those rows simply have no hash
    # and no exact-word credit.
    recall_migrate() {
      [[ "$(sq "PRAGMA user_version;" 2>/dev/null)" == 2 ]] && return 0
      if [[ "$(sq "SELECT count(*) FROM pragma_table_info('docs') WHERE name = 'hash';")" == 0 ]]; then
        sq "ALTER TABLE docs ADD COLUMN hash TEXT;" || return 1
      fi
      sq "CREATE VIRTUAL TABLE IF NOT EXISTS ftx USING fts5(
            title, uri, body, content = ''', contentless_delete = 1,
            tokenize = 'unicode61 remove_diacritics 2');
          PRAGMA user_version = 2;"
    }
    recall_backfill() {
      sq "BEGIN IMMEDIATE;
          INSERT INTO ftx(rowid, title, uri, body)
            SELECT rowid, title, uri, body FROM fts WHERE rowid NOT IN (SELECT rowid FROM ftx);
          UPDATE docs SET hash = coalesce((SELECT CASE WHEN length(trim(f.body)) > 0
              THEN lower(hex(sha3(f.body, 224))) ELSE ''' END FROM fts f WHERE f.rowid = docs.id), ''')
            WHERE hash IS NULL AND source = 'files';
          COMMIT;"
    }

    # Same test as hypridle's suspend-on-battery (home/hyprland.nix): sysfs
    # `online` exists only on AC supplies; a machine with none is a desktop.
    on_ac() {
      local f seen=0
      for f in "''${CLAUDEOS_RECALL_POWER_DIR:-/sys/class/power_supply}"/*/online; do
        [[ -e "$f" ]] || continue
        seen=1
        [[ "$(<"$f")" == 1 ]] && return 0
      done
      ((seen == 0))
    }
    meta_set() { sq "INSERT INTO meta(k, v) VALUES($(q "$1"), $(q "$2")) ON CONFLICT(k) DO UPDATE SET v = excluded.v;"; }
    meta_get() { sq "SELECT v FROM meta WHERE k = $(q "$1");" 2>/dev/null; }
    # Rows that lost their doc, then really erase them: FTS5 keeps deleted
    # text in its segments until they are merged.
    recall_gc() {
      sq "PRAGMA secure_delete = ON;
          DELETE FROM fts WHERE rowid NOT IN (SELECT id FROM docs);
          DELETE FROM ftx WHERE rowid NOT IN (SELECT id FROM docs);
          DELETE FROM vecs WHERE doc NOT IN (SELECT id FROM docs);" >/dev/null
    }
    recall_scrub() {
      sq "PRAGMA secure_delete = ON; INSERT INTO fts(fts) VALUES('optimize');
          INSERT INTO ftx(ftx) VALUES('optimize'); VACUUM;" >/dev/null
    }

    # The embedder: llama-server in a namespace with no network at all,
    # reachable only through a Unix socket in the user's runtime dir. It is
    # told to die with the shell that started it (pdeathsig), so a killed
    # indexer or wrapper cannot leave one behind.
    EMBED_PID=""
    EMBED_SOCK=""
    embed_start() { # THREADS [SOCKET]
      local i
      EMBED_SOCK="''${2:-''${XDG_RUNTIME_DIR:-$RECALL_DIR}/claudeos-recall-$$.sock}"
      rm -f "$EMBED_SOCK"
      # The thread caps matter: nixpkgs builds llama-cpp with a BLAS backend
      # whose OpenMP pool otherwise takes every core and spins while idle,
      # whatever -t says (measured: seven times the CPU for the same work).
      OMP_NUM_THREADS="$1" OPENBLAS_NUM_THREADS="$1" OMP_WAIT_POLICY=passive \
        unshare -rn setpriv --pdeathsig TERM \
        llama-server -m "$MODEL" --embedding --offline --no-webui --no-warmup \
        -t "$1" -c 512 -b 512 -ub 512 --host "$EMBED_SOCK" --log-disable >/dev/null 2>&1 8>&- 9>&- &
      EMBED_PID=$!
      for ((i = 0; i < 400; i++)); do
        if [[ -S "$EMBED_SOCK" ]] &&
          curl -s -m 2 --unix-socket "$EMBED_SOCK" http://recall/health 2>/dev/null | grep -q '"ok"'; then
          return 0
        fi
        kill -0 "$EMBED_PID" 2>/dev/null || break
        sleep 0.025
      done
      embed_stop
      return 1
    }
    embed_stop() {
      if [[ -n "$EMBED_PID" ]]; then
        kill "$EMBED_PID" 2>/dev/null
        wait "$EMBED_PID" 2>/dev/null
      fi
      [[ -n "$EMBED_SOCK" ]] && rm -f "$EMBED_SOCK"
      EMBED_PID=""
    }
    # embed_post REQUEST_FILE → the server's JSON on stdout; fails only when
    # the server could not be reached.
    embed_post() {
      curl -s -m 120 --unix-socket "$EMBED_SOCK" http://recall/v1/embeddings \
        -H 'content-type: application/json' -d @"$1"
    }
  '';

  indexer = claudeLib.mkClaudeScriptBin {
    name = "claudeos-recall-index";
    runtimeInputs = [
      pkgs.sqlite
      pkgs.findutils
      pkgs.poppler-utils
      pkgs.unzip
      pkgs.util-linux
    ]
    ++ lib.optional cfg.semantic.enable pkgs.llama-cpp;
    text = ''
      ${common}
      BUDGET=${toString cfg.budgetSeconds}
      BATTERY_BUDGET=${toString cfg.batteryBudgetSeconds}
      MAX_TEXT=${toString cfg.maxTextBytes}
      MAX_MB=${toString cfg.maxFileSizeMB}
      PDF_PAGES=${toString cfg.maxPdfPages}
      THREADS=${toString cfg.semantic.threads}
      SOURCES=" ${lib.concatStringsSep " " cfg.sources} "
      EXTS=" ${lib.concatStringsSep " " (map lib.toLower cfg.extensions)} "
      ROOT_SPECS=(${lib.escapeShellArgs cfg.roots})
      EXCLUDES=(${lib.escapeShellArgs cfg.exclude})
      HISTORY_GLOBS=(${lib.escapeShellArgs cfg.browserHistoryGlobs})
      SECRETS_FILE=${secretsFile}
      SHELLPAT_FILE=${shellPatFile}

      force=0
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --on-battery) force=1 ;;
          --budget)
            [[ "''${2:-}" =~ ^[0-9]+$ ]] || { echo "usage: claudeos-recall-index [--on-battery] [--budget SECONDS]" >&2; exit 2; }
            BUDGET="$2"
            shift
            ;;
          *)
            echo "usage: claudeos-recall-index [--on-battery] [--budget SECONDS]" >&2
            exit 2
            ;;
        esac
        shift
      done

      # On battery the run only collects: new files, pages and commands
      # become keyword-searchable within the short battery budget, and the
      # embedder (the expensive half) waits for AC. A day unplugged used to
      # mean nothing touched that day could be found at all.
      collect_only=0
      if ((force == 0)) && ! on_ac; then
        collect_only=1
        ((BUDGET > BATTERY_BUDGET)) && BUDGET=$BATTERY_BUDGET
      fi
      recall_init || { echo "cannot open the index in $RECALL_DIR" >&2; exit 1; }
      exec 9>"$RECALL_DIR/lock"
      flock -n 9 || { echo "another indexer run holds the lock"; exit 0; }
      # An index written by an earlier version: fill in what it lacks, once.
      recall_backfill || echo "recall index: could not bring older rows up to date" >&2
      # Web titles and the embedder: off means no web vectors at all.
      if ((EMBED_WEB)); then
        sq "UPDATE docs SET embedded = 0 WHERE source = 'web' AND embedded = 2;"
      else
        sq "BEGIN IMMEDIATE;
            DELETE FROM vecs WHERE doc IN (SELECT id FROM docs WHERE source = 'web');
            UPDATE docs SET embedded = 2 WHERE source = 'web' AND embedded != 2;
            COMMIT;"
      fi

      started=$(date +%s)
      deadline=$((started + BUDGET))
      cutoff=$((started - RETENTION_DAYS * 86400))
      tmp="$RECALL_DIR/tmp"
      rm -rf "$tmp"
      mkdir -p "$tmp"
      result="ok"
      n_files=0
      n_web=0
      n_shell=0
      n_vecs=0
      n_redacted=0
      n_dropped=0
      collect_secs=0
      watcher=""

      cleanup() {
        [[ -n "$watcher" ]] && kill "$watcher" 2>/dev/null
        embed_stop
        rm -rf "$tmp"
      }
      finish() {
        local secs=$(($(date +%s) - started))
        cleanup
        meta_set last_run "$started"
        meta_set last_secs "$secs"
        meta_set last_result "$1"
        echo "recall index: $1 in ''${secs}s (collecting ''${collect_secs}s); files +$n_files, web +$n_web, shell +$n_shell, vectors +$n_vecs; redacted lines $n_redacted, dropped records $n_dropped"
        exit 0
      }
      trap cleanup EXIT
      trap 'finish "stopped: on battery"' TERM
      trap 'finish "stopped: interrupted"' INT

      # Leaving AC stops the embedding stage within a few seconds: the
      # watcher signals this shell and ends the child it is waiting on (the
      # embedder). Every write is one transaction, so a stop loses the batch
      # in flight and nothing else. Collection is not watched: it is the
      # part that may run on battery.
      watch_power() {
        ((force == 0)) || return 0
        main=$$
        (
          exec 9>&- # not the lock: a lingering sleep would hold it past the run
          while sleep 3; do
            on_ac && continue
            kill -TERM "$main" 2>/dev/null
            pkill -TERM -P "$main" 2>/dev/null
            exit 0
          done
        ) &
        watcher=$!
      }

      out_of_time() { (($(date +%s) >= deadline)); }
      has_source() { [[ "$SOURCES" == *" $1 "* ]]; }

      # ---- roots and exclusions ---------------------------------------------
      ROOTS=()
      for spec in "''${ROOT_SPECS[@]}"; do
        case "$spec" in
          \~) r="$RECALL_HOME" ;;
          \~/*) r="$RECALL_HOME/''${spec#\~/}" ;;
          *) r="$spec" ;;
        esac
        r="''${r%/}"
        [[ -d "$r" && "$r" != /nix && "$r" != /nix/* ]] && ROOTS+=("$r")
      done
      # Longest first, so a path under a nested root is judged against it.
      mapfile -t ROOTS < <(printf '%s\n' "''${ROOTS[@]}" | awk 'NF { print length($0) "\t" $0 }' | sort -rn | cut -f2-)

      # recall_allowed ABSOLUTE_PATH — under a root, and no exclusion glob
      # matches it or any directory above it (below that root).
      recall_allowed() {
        local p="$1" root rel g
        [[ "$p" == /nix/* ]] && return 1
        for root in "''${ROOTS[@]}"; do
          [[ "$p" == "$root"/* ]] || continue
          rel="./''${p#"$root"/}"
          for g in "''${EXCLUDES[@]}"; do
            # shellcheck disable=SC2053
            [[ "$rel" == $g || "$rel" == $g/* ]] && return 1
          done
          return 0
        done
        return 1
      }

      # ---- staging → index ---------------------------------------------------
      stage="$tmp/stage"
      : >"$stage"
      upsert_stage() {
        local stats
        [[ -s "$stage" ]] || return 0
        stats=$(LC_ALL=C gawk -v secrets="$SECRETS_FILE" -v shellpat="$SHELLPAT_FILE" \
          -f ${filterAwk} "$stage" 2>&1 >"$tmp/stage.clean")
        : >"$stage"
        if [[ "$stats" =~ ^([0-9]+)\ ([0-9]+)$ ]]; then
          n_redacted=$((n_redacted + BASH_REMATCH[1]))
          n_dropped=$((n_dropped + BASH_REMATCH[2]))
        fi
        [[ -s "$tmp/stage.clean" ]] || return 0
        (
          cd "$tmp" && sq \
            "CREATE TEMP TABLE stage(source, uri, title, ts, mtime, body);" \
            ".mode ascii" \
            ".import stage.clean stage" \
            "BEGIN IMMEDIATE;
             DELETE FROM stage WHERE EXISTS (SELECT 1 FROM forgotten f WHERE stage.uri GLOB f.pattern);
             CREATE TEMP TABLE st AS
               SELECT source, uri, title, max(CAST(ts AS INTEGER)) AS ts, CAST(mtime AS INTEGER) AS mtime, body
               FROM stage WHERE uri != ''' GROUP BY source, uri;
             CREATE TEMP TABLE stale AS
               SELECT d.id FROM docs d JOIN st s ON s.source = d.source AND s.uri = d.uri
               WHERE d.source = 'files' OR d.title IS NOT s.title;
             DELETE FROM vecs WHERE doc IN (SELECT id FROM stale);
             DELETE FROM fts WHERE rowid IN
               (SELECT d.id FROM docs d JOIN st s ON s.source = d.source AND s.uri = d.uri);
             DELETE FROM ftx WHERE rowid IN
               (SELECT d.id FROM docs d JOIN st s ON s.source = d.source AND s.uri = d.uri);
             INSERT INTO docs(source, uri, title, ts, mtime, embedded, hash)
               SELECT source, uri, title, ts, mtime,
                 CASE WHEN source = 'files' OR (source = 'web' AND $EMBED_WEB) THEN 0 ELSE 2 END,
                 CASE WHEN source = 'files' AND length(trim(body)) > 0 THEN lower(hex(sha3(body, 224))) ELSE ''' END
               FROM st WHERE true
               ON CONFLICT(source, uri) DO UPDATE SET
                 title = excluded.title, ts = max(docs.ts, excluded.ts), mtime = excluded.mtime, hash = excluded.hash;
             UPDATE docs SET embedded = 0 WHERE id IN (SELECT id FROM stale)
               AND (source = 'files' OR (source = 'web' AND $EMBED_WEB));
             INSERT INTO fts(rowid, title, uri, body)
               SELECT d.id, s.title, CASE s.source WHEN 'shell' THEN ''' ELSE s.uri END, s.body
               FROM st s JOIN docs d ON d.source = s.source AND d.uri = s.uri;
             INSERT INTO ftx(rowid, title, uri, body)
               SELECT d.id, s.title, CASE s.source WHEN 'shell' THEN ''' ELSE s.uri END, s.body
               FROM st s JOIN docs d ON d.source = s.source AND d.uri = s.uri;
             COMMIT;"
        ) || echo "recall index: a batch failed to import and was skipped" >&2
      }

      # ---- browser history copies -------------------------------------------
      # Chrome holds its History database locked while it runs, so work from a
      # copy (inside the 700 dir, removed with the rest of tmp).
      hist_keys=()
      hist_copies=()
      if has_source web || has_source files; then
        i=0
        for g in "''${HISTORY_GLOBS[@]}"; do
          # shellcheck disable=SC2231
          for h in "$RECALL_HOME"/$g; do
            [[ -f "$h" ]] || continue
            i=$((i + 1))
            cp --reflink=auto "$h" "$tmp/history.$i" 2>/dev/null || continue
            hist_keys+=("''${h#"$RECALL_HOME"/}")
            hist_copies+=("$tmp/history.$i")
          done
        done
      fi

      # ---- files -------------------------------------------------------------
      extract() { # PATH EXT → text on stdout
        case "$2" in
          pdf) timeout 30 pdftotext -q -enc UTF-8 -l "$PDF_PAGES" "$1" - 2>/dev/null ;;
          docx)
            timeout 30 unzip -p "$1" word/document.xml 2>/dev/null |
              sed -e 's/<\/w:p>/\n/g' -e 's/<[^>]*>//g' -e 's/&amp;/\&/g; s/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g'
            ;;
          pptx)
            timeout 30 unzip -p "$1" 'ppt/slides/slide*.xml' 2>/dev/null |
              sed -e 's/<\/a:p>/\n/g' -e 's/<[^>]*>//g' -e 's/&amp;/\&/g; s/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g'
            ;;
          odt | odp | ods)
            timeout 30 unzip -p "$1" content.xml 2>/dev/null |
              sed -e 's/<\/text:p>/\n/g' -e 's/<[^>]*>//g' -e 's/&amp;/\&/g; s/&lt;/</g; s/&gt;/>/g; s/&quot;/"/g'
            ;;
          *) grep -Iq . "$1" 2>/dev/null && cat -- "$1" ;; # -I: not a binary
        esac
      }

      # add_opened PATH EPOCH — a file some app reports having opened. It
      # joins the listing only if it passes the same rules as a found file.
      add_opened() {
        local p="$1" t="$2" ext st
        [[ "$t" =~ ^[0-9]+$ ]] || return 0
        ((t >= cutoff)) || return 0
        [[ "$p" == /* && "$p" != *"$US"* && "$p" != *"$RS"* && "$p" != *$'\n'* ]] || return 0
        ext="''${p##*.}"
        [[ "$EXTS" == *" ''${ext,,} "* ]] || return 0
        recall_allowed "$p" || return 0
        [[ -f "$p" && -r "$p" ]] || return 0
        st=$(stat -c '%Y %s' -- "$p" 2>/dev/null) || return 0
        ((''${st#* } < MAX_MB * 1048576)) || return 0
        printf '%s\037%s\037%s\037%s\036' "$p" "''${st% *}" "''${st#* }" "$t" >>"$tmp/opened.rec"
      }
      url_path() { # file:///a%20b → /a b
        local u="''${1#file://}"
        u="''${u%%[?#]*}"
        printf '%b' "''${u//%/\\x}"
      }

      collect_files() {
        local root g e prune=() names=() ok=1 path mtime ts ext
        ((''${#ROOTS[@]})) || { echo "recall index: no usable root, files skipped" >&2; return 0; }
        for g in "''${EXCLUDES[@]}"; do prune+=(-o -path "$g"); done
        if ((''${#prune[@]})); then prune=("''${prune[@]:1}"); else prune=(-false); fi
        for e in $EXTS; do names+=(-o -iname "*.$e"); done
        ((''${#names[@]})) || return 0
        names=("''${names[@]:1}")

        sq "DROP TABLE IF EXISTS listing;
            CREATE TABLE listing(path TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, opened INTEGER NOT NULL DEFAULT 0);"
        for root in "''${ROOTS[@]}"; do
          (cd "$root" && find . \( "''${prune[@]}" \) -prune -o -type f \( "''${names[@]}" \) \
            -newermt "@$cutoff" -size "-''${MAX_MB}M" -printf '%P\037%T@\037%s\036') >"$tmp/find.rec" 2>/dev/null
          # find exits non-zero for one unreadable directory too; only a
          # missing listing must stop the "no longer there" sweep below.
          [[ -e "$tmp/find.rec" ]] || ok=0
          [[ -s "$tmp/find.rec" ]] || continue
          (cd "$tmp" && sq \
            "CREATE TEMP TABLE fl(rel, mtime, size);" ".mode ascii" ".import find.rec fl" \
            "INSERT OR REPLACE INTO listing(path, mtime, size)
               SELECT $(q "$root") || '/' || rel, CAST(mtime AS INTEGER), CAST(size AS INTEGER)
               FROM fl WHERE instr(rel, char(10)) = 0;") || ok=0
        done

        # Files an app says it opened: the freedesktop recently-used list and
        # Chrome's file:// visits (its PDF viewer). Timestamps only.
        : >"$tmp/opened.rec"
        if [[ -r "$RECALL_HOME/.local/share/recently-used.xbel" ]]; then
          while IFS="$US" read -r -d "$RS" path ts; do
            add_opened "$(url_path "$path")" "$ts"
          done < <(LC_ALL=C gawk -f ${xbelAwk} "$RECALL_HOME/.local/share/recently-used.xbel" 2>/dev/null)
        fi
        for h in "''${hist_copies[@]}"; do
          while IFS="$US" read -r -d "$RS" path ts; do
            add_opened "$(url_path "$path")" "$ts"
          done < <(sqlite3 -batch -readonly -ascii "$h" \
            "SELECT url, last_visit_time / 1000000 - 11644473600 FROM urls
             WHERE url LIKE 'file:///%' AND last_visit_time / 1000000 - 11644473600 >= $cutoff;" 2>/dev/null)
        done
        if [[ -s "$tmp/opened.rec" ]]; then
          (cd "$tmp" && sq \
            "CREATE TEMP TABLE op(path, mtime, size, opened);" ".mode ascii" ".import opened.rec op" \
            "INSERT INTO listing(path, mtime, size, opened)
               SELECT path, CAST(mtime AS INTEGER), CAST(size AS INTEGER), max(CAST(opened AS INTEGER)) FROM op GROUP BY path
               ON CONFLICT(path) DO UPDATE SET opened = max(listing.opened, excluded.opened);")
        fi

        ((ok)) || { echo "recall index: listing incomplete, files left as they were" >&2; return 0; }
        # The index mirrors the listing: gone, aged-out, newly excluded and
        # forgotten files leave; a file's time is its last change or opening.
        sq "BEGIN IMMEDIATE;
            DELETE FROM listing WHERE EXISTS (SELECT 1 FROM forgotten f WHERE listing.path GLOB f.pattern);
            DELETE FROM docs WHERE source = 'files' AND uri NOT IN (SELECT path FROM listing);
            UPDATE docs SET ts = (SELECT max(l.mtime, l.opened) FROM listing l WHERE l.path = docs.uri)
              WHERE source = 'files';
            COMMIT;" || return 0
        sq -ascii "SELECT l.path, l.mtime, max(l.mtime, l.opened) FROM listing l
                   LEFT JOIN docs d ON d.source = 'files' AND d.uri = l.path
                   WHERE d.id IS NULL OR d.mtime != l.mtime
                   ORDER BY max(l.mtime, l.opened) DESC;" >"$tmp/todo.rec"

        # Newest first, so a run that hits its budget has done the files most
        # likely to be asked about; the rest wait for the next run.
        while IFS="$US" read -r -d "$RS" path mtime ts; do
          if out_of_time; then
            result="budget reached, more files next run"
            break
          fi
          [[ -f "$path" && -r "$path" ]] || continue
          ext="''${path##*.}"
          printf 'files\037%s\037%s\037%s\037%s\037' "$path" "''${path##*/}" "$ts" "$mtime" >>"$stage"
          extract "$path" "''${ext,,}" | tr -d '\000\036\037' | head -c "$MAX_TEXT" >>"$stage"
          printf '\036' >>"$stage"
          n_files=$((n_files + 1))
          ((n_files % 20 == 0)) && upsert_stage
        done <"$tmp/todo.rec"
        upsert_stage
        sq "DROP TABLE IF EXISTS listing;"
      }

      # ---- web: URL, title and last visit. Never page content. ---------------
      collect_web() {
        local i wm before
        before=$(sq "SELECT count(*) FROM docs WHERE source = 'web';")
        for i in "''${!hist_copies[@]}"; do
          # An hour of overlap: Chrome commits visits a little after they happen.
          wm=$(meta_get "web_wm:''${hist_keys[$i]}")
          [[ "$wm" =~ ^[0-9]+$ ]] || wm=0
          ((wm < cutoff)) && wm=$cutoff
          sqlite3 -batch -readonly -ascii "''${hist_copies[$i]}" \
            "SELECT 'web',
                    substr(replace(replace(url, char(30), '''), char(31), '''), 1, 2000),
                    substr(replace(replace(title, char(30), '''), char(31), '''), 1, 300),
                    last_visit_time / 1000000 - 11644473600, 0, '''
             FROM urls
             WHERE hidden = 0 AND (url LIKE 'http://%' OR url LIKE 'https://%')
               AND last_visit_time / 1000000 - 11644473600 > $wm;" >>"$stage" 2>/dev/null || {
            echo "recall index: a browser history copy was unreadable this run" >&2
            : >"$stage"
            continue
          }
          upsert_stage
          meta_set "web_wm:''${hist_keys[$i]}" "$((started - 3600))"
        done
        n_web=$(($(sq "SELECT count(*) FROM docs WHERE source = 'web';") - before))
      }

      # ---- shell: fish commands with the time they last ran ------------------
      collect_shell() {
        local hist="$RECALL_HOME/.local/share/fish/fish_history" wm before
        [[ -r "$hist" ]] || return 0
        before=$(sq "SELECT count(*) FROM docs WHERE source = 'shell';")
        wm=$(meta_get shell_wm)
        [[ "$wm" =~ ^[0-9]+$ ]] || wm=0
        ((wm < cutoff)) && wm=$cutoff
        LC_ALL=C gawk -v wm="$wm" -f ${fishAwk} "$hist" >>"$stage" 2>/dev/null
        upsert_stage
        meta_set shell_wm "$((started - 3600))"
        n_shell=$(($(sq "SELECT count(*) FROM docs WHERE source = 'shell';") - before))
      }

      # ---- embeddings --------------------------------------------------------
      # embed_batch SOURCE DOCS_PER_BATCH → 0 more to do, 1 nothing left, 2 embedder gone
      embed_batch() {
        local ids i ok=1
        ids=$(sq "SELECT group_concat(id) FROM (SELECT id FROM docs
                  WHERE embedded = 0 AND source = $(q "$1") ORDER BY ts DESC LIMIT $2);")
        [[ -n "$ids" ]] || return 1
        : >"$tmp/vec.rec"
        if sq "WITH RECURSIVE
                 pend AS (SELECT d.id, d.title, f.body FROM docs d JOIN fts f ON f.rowid = d.id WHERE d.id IN ($ids)),
                 ch(doc, seq, title, body) AS (
                   SELECT id, 0, title, body FROM pend
                   UNION ALL
                   SELECT doc, seq + 1, title, body FROM ch
                   WHERE length(body) > (seq + 1) * $STRIDE AND seq + 1 < $MAXCH)
               SELECT json_group_array(json_object('doc', doc, 'seq', seq,
                 'cl', seq > 0, 'cr', length(body) > seq * $STRIDE + $CH, 'text',
                 trim(CASE seq WHEN 0 THEN title || char(10) ELSE ''' END || substr(body, seq * $STRIDE + 1, $CH))))
               FROM ch;" >"$tmp/chunks.json" &&
          # A chunk cut out of running text loses the part-word at each cut
          # end (the overlap means the next chunk has that word whole).
          jq -c '[.[]
                  | .text |= (if . == null then "" else . end)
                  | if .cl == 1 then .text |= sub("^\\S*\\s+"; "") else . end
                  | if .cr == 1 then .text |= sub("\\s+\\S*$"; "") else . end
                  | select(.text != "") | {doc, seq, text}]
                 | range(0; length; 16) as $i | .[$i:$i + 16]' \
            "$tmp/chunks.json" >"$tmp/groups.jsonl" 2>/dev/null; then
          while IFS= read -r group; do
            printf '%s' "$group" >"$tmp/group.json"
            jq -c '{input: map(.text)}' "$tmp/group.json" >"$tmp/req.json"
            embed_post "$tmp/req.json" >"$tmp/resp.json" || return 2
            if jq -e '.data | length > 0' "$tmp/resp.json" >/dev/null 2>&1; then
              jq -rj -n --slurpfile g "$tmp/group.json" --slurpfile r "$tmp/resp.json" \
                '$g[0] as $g | $r[0].data | sort_by(.index) | to_entries[]
                 | "\($g[.key].doc)\u001f\($g[.key].seq)\u001f\(.value.embedding | tojson)\u001e"' >>"$tmp/vec.rec"
              continue
            fi
            # One chunk longer than the model's 512 tokens fails the whole
            # request: retry them singly and shorter, and skip what still fails.
            for ((i = 0; i < $(jq 'length' "$tmp/group.json"); i++)); do
              jq -c --argjson i "$i" '{input: [.[$i].text[0:500]]}' "$tmp/group.json" >"$tmp/req.json"
              embed_post "$tmp/req.json" >"$tmp/resp.json" || return 2
              jq -rj -n --argjson i "$i" --slurpfile g "$tmp/group.json" --slurpfile r "$tmp/resp.json" \
                '$r[0].data[0].embedding as $e | select($e != null)
                 | "\($g[0][$i].doc)\u001f\($g[0][$i].seq)\u001f\($e | tojson)\u001e"' >>"$tmp/vec.rec" 2>/dev/null
            done
          done <"$tmp/groups.jsonl"
        else
          ok=0 # text SQLite could not turn into JSON: mark failed, move on
        fi
        if ((ok)); then
          (cd "$tmp" && sqv \
            "CREATE TEMP TABLE vs(doc, seq, v);" ".mode ascii" ".import vec.rec vs" \
            "BEGIN IMMEDIATE;
             INSERT OR REPLACE INTO vecs(doc, seq, vec)
               SELECT CAST(doc AS INTEGER), CAST(seq AS INTEGER), vec_quantize_int8(vec_normalize(vec_f32(v)), 'unit') FROM vs;
             UPDATE docs SET embedded = 1 WHERE id IN ($ids);
             COMMIT;") || return 2
          n_vecs=$((n_vecs + $(tr -cd '\036' <"$tmp/vec.rec" | wc -c)))
        else
          sq "UPDATE docs SET embedded = 3 WHERE id IN ($ids);"
        fi
        return 0
      }
      embed_pending() {
        local src per rc order=(files)
        # Documents first, newest first. Page titles, when they are embedded
        # at all, come after every document: keyword search already finds
        # them, and there are fifty times as many. Shell is never embedded.
        ((EMBED_WEB)) && order+=(web)
        [[ "$(sq "SELECT count(*) FROM docs WHERE embedded = 0;")" != 0 ]] || return 0
        if ! embed_start "$THREADS"; then
          echo "recall index: the embedder did not start; keyword search is unaffected" >&2
          result="embedder did not start"
          return 0
        fi
        for src in "''${order[@]}"; do
          per=6
          [[ "$src" == web ]] && per=64
          while true; do
            if out_of_time; then
              result="budget reached, more embeddings next run"
              break 2
            fi
            embed_batch "$src" "$per"
            rc=$?
            ((rc == 1)) && break
            if ((rc == 2)); then
              echo "recall index: the embedder stopped answering" >&2
              result="embedder stopped answering"
              break 2
            fi
          done
        done
        embed_stop
      }

      # ---- the run -----------------------------------------------------------
      has_source files && collect_files
      has_source web && ! out_of_time && collect_web
      has_source shell && ! out_of_time && collect_shell
      sq "DELETE FROM docs WHERE source IN ('web', 'shell') AND ts < $cutoff;"
      recall_gc
      collect_secs=$(($(date +%s) - started))
      if ((collect_only)) || { ((force == 0)) && ! on_ac; }; then
        # Started on battery, or unplugged while collecting.
        [[ "$result" == ok ]] && result="ok on battery: collected, embeddings wait for AC"
      elif ((SEMANTIC)) && ! out_of_time; then
        watch_power
        embed_pending
      fi
      finish "$result"
    '';
  };

  recall = claudeLib.mkClaudeScriptBin {
    name = "recall";
    runtimeInputs = [
      pkgs.sqlite
      pkgs.util-linux
      pkgs.xdg-utils
      pkgs.check-jsonschema # validator for the summon's results card (claudeos_card)
    ]
    ++ lib.optional cfg.semantic.enable pkgs.llama-cpp;
    text = ''
      ${common}
      # Furthest cosine distance at which a vector-only match is still shown.
      MAX_DIST=${cfg.semantic.maxDistance}
      MARGIN=0.06
      QUERY_THREADS=4
      WARM_SOCK="''${XDG_RUNTIME_DIR:-$RECALL_DIR}/claudeos-recall-warm.sock"
      WARM_STAMP="$WARM_SOCK.used"

      usage() {
        cat >&2 <<'EOF'
      usage: recall "<words>" [--since 7d] [--source files|web|shell] [--limit N] [--json] [--no-semantic]
             recall --status
             recall --recent [--since 2h] [--source files|web|shell] [--limit N]
             recall --forget <path-or-url-glob>
             recall --purge
      Searches the local index of files, web pages and shell commands you touched.
      Nothing leaves this machine. --since takes 12h, 7d, 2w, 3m, 1y or a date.
      A time phrase among the words narrows the search to it: today, yesterday,
      a weekday name, last week, this week, last month, "3 days ago".
      EOF
        exit 2
      }

      mode=query
      query=""
      since=""
      source=""
      limit=10
      json=0
      semantic=$SEMANTIC
      forget=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --since) since="''${2:-}"; [[ -n "$since" ]] || usage; shift ;;
          --source) source="''${2:-}"; [[ "$source" =~ ^(files|web|shell)$ ]] || usage; shift ;;
          --limit) limit="''${2:-}"; [[ "$limit" =~ ^[1-9][0-9]?$ ]] || usage; shift ;;
          --json) json=1 ;;
          --no-semantic) semantic=0 ;;
          --status) mode=status ;;
          --recent) mode=recent ;;
          --purge) mode=purge ;;
          --forget) mode=forget; forget="''${2:-}"; [[ -n "$forget" ]] || usage; shift ;;
          --card) mode=card ;;
          --embedder) mode=embedder ;;
          -h | --help) usage ;;
          --) shift; query+=" $*"; break ;;
          -*) usage ;;
          *) query+=" $1" ;;
        esac
        shift
      done

      human_size() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
      index_bytes() { du -sb "$RECALL_DIR" 2>/dev/null | cut -f1; }

      # ---- --embedder: the warm embedder (internal; a query starts it) ------
      # Loading the model is most of what a hybrid query costs, so the first
      # query on AC leaves the embedder running, and it serves the queries
      # that follow. It is the same network-less llama-server on a Unix
      # socket in the runtime dir. It goes away by itself: WARM_IDLE seconds
      # after the last query, within five seconds of the machine leaving AC,
      # and with this wrapper (embed_start ties its life to its parent).
      # Never started on battery: a query there uses a one-shot embedder.
      if [[ "$mode" == embedder ]]; then
        ((SEMANTIC && WARM_IDLE > 0)) || exit 0
        on_ac || exit 0
        exec 8>"$WARM_SOCK.lock"
        flock -n 8 || exit 0 # one is already up
        trap embed_stop EXIT
        trap 'exit 0' TERM INT HUP
        touch "$WARM_STAMP"
        embed_start "$QUERY_THREADS" "$WARM_SOCK" || exit 1
        while sleep 5; do
          on_ac || break
          kill -0 "$EMBED_PID" 2>/dev/null || break
          (($(date +%s) - $(stat -c %Y "$WARM_STAMP" 2>/dev/null || echo 0) < WARM_IDLE)) || break
        done
        exit 0
      fi

      if [[ "$mode" != status && ! -f "$DB" && "$mode" != query && "$mode" != card ]]; then
        echo "recall: no index yet ($RECALL_DIR)" >&2
        exit 0
      fi
      if [[ -f "$DB" ]]; then
        recall_migrate || { echo "recall: the index could not be read" >&2; exit 1; }
      fi

      case "$mode" in
        status)
          if [[ ! -f "$DB" ]]; then
            echo "recall: no index yet. The indexer runs every ${toString cfg.intervalMinutes} minutes; run claudeos-recall-index to start one now."
            exit 0
          fi
          last=$(meta_get last_run)
          printf 'Index      %s (%s)\n' "$RECALL_DIR" "$(human_size "$(index_bytes)")"
          if [[ "$last" =~ ^[0-9]+$ ]]; then
            printf 'Last run   %s, %ss: %s\n' "$(date -d "@$last" '+%a %Y-%m-%d %H:%M')" "$(meta_get last_secs)" "$(meta_get last_result)"
          else
            printf 'Last run   never finished one\n'
          fi
          printf 'Keeps      %s days\n\n' "$RETENTION_DAYS"
          printf '%-8s %8s %10s  %s\n' SOURCE ITEMS EMBEDDED NEWEST
          sq -separator $'\t' "SELECT source, count(*), sum(embedded = 1), strftime('%Y-%m-%d %H:%M', max(ts), 'unixepoch', 'localtime')
              FROM docs GROUP BY source ORDER BY source;" |
            while IFS=$'\t' read -r s n e newest; do
              [[ "$s" == shell ]] && e="-"
              [[ "$s" == web ]] && ((EMBED_WEB == 0)) && e="-"
              printf '%-8s %8s %10s  %s\n' "$s" "$n" "$e" "$newest"
            done
          if ((SEMANTIC)); then
            printf '\nSemantic   on: %s vectors, %s items waiting for the embedder\n' \
              "$(sq "SELECT count(*) FROM vecs v JOIN docs d ON d.id = v.doc WHERE d.source = 'files' OR $EMBED_WEB;")" \
              "$(sq "SELECT count(*) FROM docs WHERE embedded = 0 AND (source = 'files' OR (source = 'web' AND $EMBED_WEB));")"
            ((EMBED_WEB)) || printf '           web titles are not embedded (keyword search covers them)\n'
            if [[ -S "$WARM_SOCK" ]] && ! flock -n "$WARM_SOCK.lock" true 2>/dev/null; then
              printf '           embedder is warm; it exits %ss after the last query\n' "$WARM_IDLE"
            fi
          else
            printf '\nSemantic   off (keyword search only)\n'
          fi
          n=$(sq "SELECT count(*) FROM forgotten;")
          [[ "$n" != 0 ]] && printf 'Forgotten  %s pattern(s) the indexer will not take back\n' "$n"
          exit 0
          ;;
        purge)
          systemctl --user stop claudeos-recall-index.service 2>/dev/null
          n=$(sq "SELECT count(*) FROM docs;")
          sq "PRAGMA secure_delete = ON; DELETE FROM docs; DELETE FROM fts; DELETE FROM vecs; DELETE FROM meta;
              INSERT INTO ftx(ftx) VALUES('delete-all');" >/dev/null
          recall_scrub
          rm -rf "$RECALL_DIR/tmp"
          echo "recall: purged $n items. Forgotten patterns are kept; the next indexer run starts from nothing."
          exit 0
          ;;
        forget)
          case "$forget" in
            \~) forget="$RECALL_HOME" ;;
            \~/*) forget="$RECALL_HOME/''${forget#\~/}" ;;
          esac
          pats=("$forget")
          # A plain path also forgets everything beneath it.
          [[ "$forget" == *[\*\?\[]* ]] || pats+=("''${forget%/}/*")
          where=""
          for p in "''${pats[@]}"; do
            where+="''${where:+ OR }uri GLOB $(q "$p")"
            sq "INSERT OR REPLACE INTO forgotten(pattern, at) VALUES($(q "$p"), strftime('%s', 'now'));"
          done
          n=$(sq "SELECT count(*) FROM docs WHERE $where;")
          sq "PRAGMA secure_delete = ON; DELETE FROM docs WHERE $where;" >/dev/null
          recall_gc
          recall_scrub
          echo "recall: forgot $n items matching $forget, and the indexer will not take them back."
          exit 0
          ;;
        recent)
          # What was touched lately, newest first, with no search words: the
          # plugin's context tool reads this (plugin/tools/context.ts). Same
          # index, so the indexer's exclusions, secret patterns and forgotten
          # paths already apply. One line per item: epoch, source, uri.
          rsince="''${since:-2h}"
          [[ "$rsince" =~ ^([0-9]+)([hdw])$ ]] || usage
          case "''${BASH_REMATCH[2]}" in
            h) runit=3600 ;;
            d) runit=86400 ;;
            w) runit=604800 ;;
          esac
          rfrom=$(($(date +%s) - BASH_REMATCH[1] * runit))
          rwhere="ts >= $rfrom"
          [[ -n "$source" ]] && rwhere+=" AND source = $(q "$source")"
          sq -separator $'\t' "SELECT ts, source, replace(replace(uri, char(10), ' '), char(9), ' ')
              FROM docs WHERE $rwhere ORDER BY ts DESC LIMIT $limit;"
          exit 0
          ;;
      esac

      # ---- query -------------------------------------------------------------
      query="''${query# }"
      [[ -n "''${query// /}" ]] || usage
      if [[ ! -f "$DB" ]]; then
        if [[ "$mode" == card ]]; then
          claudeos_notify "Recall" "No index yet. It builds in the background; try again in a little while."
        else
          echo "recall: no index yet. The indexer runs in the background; run claudeos-recall-index to start one now." >&2
        fi
        exit 1
      fi

      now=$(date +%s)
      base_filter=""
      if [[ -n "$since" ]]; then
        if [[ "$since" =~ ^([0-9]+)([hdwmy])$ ]]; then
          case "''${BASH_REMATCH[2]}" in
            h) unit=3600 ;;
            d) unit=86400 ;;
            w) unit=604800 ;;
            m) unit=2592000 ;;
            y) unit=31536000 ;;
          esac
          from=$((now - BASH_REMATCH[1] * unit))
        else
          from=$(date -d "$since" +%s 2>/dev/null) || usage
        fi
        base_filter+=" AND d.ts >= $from"
      fi
      [[ -n "$source" ]] && base_filter+=" AND d.source = $(q "$source")"

      # Time phrases in the query become a window instead of search words:
      # today, yesterday, a weekday (its most recent past occurrence, the
      # whole day), last week, this week, last month, N days ago. Weeks start
      # on Monday. The first phrase found is the one used. An item has one
      # time, its last change, opening or visit, so a file opened on Tuesday
      # and edited on Friday is a Friday item; that is why an empty window
      # falls back to any time, and why the window is always printed.
      bare() { # lower case, punctuation off
        local w="''${1,,}"
        printf '%s' "''${w//[\"\'\(\)\,\;\:\!\?\*.]/}"
      }
      day() { date -d "$(date +%F) $1" +%s; } # midnight today, shifted: day "-3 days"
      read -r -a words <<<"$query"
      win_from=""
      win_to=""
      win_phrase=""
      rest=()
      i=0
      while ((i < ''${#words[@]})); do
        w=$(bare "''${words[$i]}")
        n1=$(bare "''${words[$((i + 1))]:-}")
        n2=$(bare "''${words[$((i + 2))]:-}")
        f=""
        t=""
        used=1
        if [[ -z "$win_phrase" ]]; then
          case "$w" in
            today) f=$(day "") t=$((now + 1)) ;;
            yesterday) f=$(day "-1 day") t=$(day "") ;;
            monday | tuesday | wednesday | thursday | friday | saturday | sunday)
              f=$(date -d "last $w" +%s)
              t=$(date -d "$(date -d "last $w" +%F) +1 day" +%s)
              ;;
            last | this)
              dow=$(date +%u)
              case "$w $n1" in
                "last week") f=$(day "-$((dow + 6)) days") t=$(day "-$((dow - 1)) days") used=2 ;;
                "this week") f=$(day "-$((dow - 1)) days") t=$((now + 1)) used=2 ;;
                "last month")
                  t=$(date -d "$(date +%Y-%m-01)" +%s)
                  f=$(date -d "$(date +%Y-%m-01) -1 month" +%s)
                  used=2
                  ;;
              esac
              ;;
            *)
              if [[ "$w" =~ ^[0-9]{1,3}$ && "$n1" =~ ^days?$ && "$n2" == ago ]]; then
                f=$(day "-$w days") t=$(day "-$((w - 1)) days") used=3
              fi
              ;;
          esac
        fi
        if [[ "$f" =~ ^[0-9]+$ && "$t" =~ ^[0-9]+$ ]]; then
          win_from=$f
          win_to=$t
          win_phrase="''${words[*]:$i:$used}"
          i=$((i + used))
          continue
        fi
        rest+=("''${words[$i]}")
        i=$((i + 1))
      done
      # A query that is nothing but a time phrase is searched as words.
      if ((''${#rest[@]} == 0)); then
        rest=("''${words[@]}")
        win_phrase=""
      fi
      win_filter=""
      win_note=""
      if [[ -n "$win_phrase" ]]; then
        if [[ -n "$since" ]]; then
          win_note="--since $since is used; \"$win_phrase\" in the query is ignored."
        else
          win_filter=" AND d.ts >= $win_from AND d.ts < $win_to"
          win_note="Window from \"$win_phrase\": $(date -d "@$win_from" '+%a %Y-%m-%d %H:%M') to $(date -d "@$((win_to - 1))" '+%a %Y-%m-%d %H:%M')."
        fi
      fi

      # Words → FTS5 queries. Every word is quoted, so nothing the user types
      # is FTS syntax; a word like roof-flashing.pdf becomes a phrase. Filler
      # words are left out.
      stop=" a an and are as at be but by did do for from had has have i in is it its me my of on or that the this to was were with about open opened saw read looked which what where when "
      toks=()
      every=()
      for w in "''${rest[@]}"; do
        w="''${w//[\"\'\(\)\,\;\:\!\?\*]/}"
        [[ -n "$w" ]] || continue
        every+=("$w")
        [[ "$stop" == *" ''${w,,} "* ]] || toks+=("$w")
      done
      ((''${#toks[@]})) || toks=("''${every[@]}")
      ((''${#toks[@]})) || usage
      toks=("''${toks[@]:0:12}")
      ntoks=''${#toks[@]}
      match_or=""
      # tm: which query word (w) each item has, by stem (x = 0, the fts
      # table) and as the very word typed (x = 1, ftx).
      tm_sql="CREATE TEMP TABLE tm(id INTEGER, w INTEGER, x INTEGER);"
      for i in "''${!toks[@]}"; do
        m=$(q "\"''${toks[$i]}\"")
        match_or+="''${match_or:+ OR }\"''${toks[$i]}\""
        tm_sql+="INSERT INTO tm SELECT rowid, $i, 0 FROM fts WHERE fts MATCH $m;"
        tm_sql+="INSERT INTO tm SELECT rowid, $i, 1 FROM ftx WHERE ftx MATCH $m;"
      done

      # The query's vector. Any failure here just means a keyword-only answer.
      # On AC the embedder is left running for WARM_IDLE seconds after the
      # last query (`recall --embedder`, above), so only the first query in a
      # while pays for loading the model. On battery it is started for this
      # query alone and stopped before the results print.
      qvec=""
      vec_of() { jq -c '.data[0].embedding // empty' 2>/dev/null; }
      if ((semantic)) && [[ "$(sq "SELECT EXISTS (SELECT 1 FROM vecs);" 2>/dev/null)" == 1 ]]; then
        req=$(mktemp "''${XDG_RUNTIME_DIR:-/tmp}/claudeos-recall-q.XXXXXX")
        # bge's retrieval instruction for the query side.
        jq -n --arg t "Represent this sentence for searching relevant passages: ''${rest[*]}" '{input: [$t[0:600]]}' >"$req"
        if ((WARM_IDLE > 0)) && on_ac; then
          EMBED_SOCK="$WARM_SOCK"
          touch "$WARM_STAMP" 2>/dev/null
          [[ -S "$WARM_SOCK" ]] && qvec=$(curl -s -m 20 --unix-socket "$WARM_SOCK" http://recall/v1/embeddings \
            -H 'content-type: application/json' -d @"$req" 2>/dev/null | vec_of)
          if [[ "$qvec" != \[*\] ]]; then
            setsid "$0" --embedder >/dev/null 2>&1 </dev/null &
            for ((i = 0; i < 400; i++)); do
              [[ -S "$WARM_SOCK" ]] && qvec=$(curl -s -m 5 --unix-socket "$WARM_SOCK" http://recall/v1/embeddings \
                -H 'content-type: application/json' -d @"$req" 2>/dev/null | vec_of)
              [[ "$qvec" == \[*\] ]] && break
              sleep 0.025
            done
          fi
          EMBED_SOCK="" # the warm embedder's socket is its own to remove
        else
          trap embed_stop EXIT
          if embed_start "$QUERY_THREADS"; then
            qvec=$(embed_post "$req" | vec_of)
          fi
          embed_stop
          trap - EXIT
        fi
        rm -f "$req"
        [[ "$qvec" == \[*\] ]] || qvec=""
      fi

      # search FILTER → raw rows as JSON, best first.
      #
      # Keyword side. If some item (within the filter) has every query word,
      # only such items count, ordered by bm25. If none has, the search is
      # PARTIAL: any word will do, and an item is ordered first by how many
      # of the words it has, then by how many of those are the exact word
      # rather than a stem relative ("flashing" typed, "flashed" found), and
      # only then by bm25 and the rest. The best few web and shell matches
      # are always carried along, whatever the files do, for the reserve rule
      # further down.
      # Vector side. Each item counts by its nearest chunk. Kept: those within
      # MAX_DIST and within MARGIN of the nearest item of all, so a query
      # with one clear answer does not drag in the merely similar. In a
      # partial search a vector-only match ranks with the best keyword tier.
      # Fusion. Reciprocal rank of the two lists, a recency lift of up to a
      # quarter that fades over about a month, and a slight preference for a
      # document over a page over a command when they tie.
      search() {
        local filter="$1" sem_setup sem_cte
        if [[ -n "$qvec" ]]; then
          sem_setup="CREATE TEMP TABLE qv AS SELECT vec_quantize_int8(vec_normalize(vec_f32('$qvec')), 'unit') AS v;"
          sem_cte="s0 AS (SELECT v.doc AS id, v.seq, min(vec_distance_cosine(vec_int8(v.vec), vec_int8((SELECT v FROM qv)))) AS dist
                     FROM vecs v JOIN docs d ON d.id = v.doc WHERE true $filter GROUP BY v.doc),
                   s AS (SELECT id, seq, dist FROM s0
                     WHERE dist <= $MAX_DIST AND dist <= (SELECT min(dist) FROM s0) + $MARGIN ORDER BY dist LIMIT 40),"
        else
          sem_setup="CREATE TEMP TABLE qv(v);"
          sem_cte="s(id, seq, dist) AS (SELECT 0, 0, 0.0 WHERE false),"
        fi
        sqv -json "$sem_setup" "$tm_sql" "
          CREATE TEMP TABLE tw AS
            SELECT t.id, count(DISTINCT t.w) AS nw, count(DISTINCT CASE WHEN t.x THEN t.w END) AS nx
            FROM tm t JOIN docs d ON d.id = t.id WHERE true $filter GROUP BY t.id;
          CREATE TEMP TABLE pm AS SELECT NOT EXISTS (SELECT 1 FROM tw WHERE nw = $ntoks) AS partial;" "
          WITH
            k AS (SELECT id, nw, CASE WHEN (SELECT partial FROM pm) THEN nw * 100 + nx ELSE 0 END AS key
                  FROM tw WHERE (SELECT partial FROM pm) OR nw = $ntoks),
            f0 AS (SELECT fts.rowid AS id, bm25(fts, 6.0, 3.0, 1.0) AS b
                   FROM fts WHERE fts MATCH $(q "$match_or") AND fts.rowid IN (SELECT id FROM k)),
            f1 AS (SELECT f0.id, k.key, k.nw,
                          row_number() OVER (ORDER BY k.key DESC, f0.b) AS r,
                          row_number() OVER (PARTITION BY d.source ORDER BY k.key DESC, f0.b) AS rs,
                          d.source
                   FROM f0 JOIN k ON k.id = f0.id JOIN docs d ON d.id = f0.id),
            fr AS (SELECT id, key, nw, r FROM f1 WHERE r <= 60 OR (source != 'files' AND rs <= 5)),
            $sem_cte
            sr AS (SELECT id, seq, dist, row_number() OVER (ORDER BY dist) AS r FROM s),
            u AS (SELECT id FROM fr UNION SELECT id FROM sr),
            res AS (
              SELECT d.id, d.source, d.title, d.uri, d.ts, coalesce(d.hash, ''') AS hash,
                     CASE WHEN fr.id IS NOT NULL AND sr.id IS NOT NULL THEN 'both'
                          WHEN fr.id IS NOT NULL THEN 'keyword' ELSE 'semantic' END AS match,
                     coalesce(fr.nw, 0) AS matched,
                     CASE WHEN fr.id IS NOT NULL THEN fr.key ELSE (SELECT coalesce(max(key), 0) FROM fr) END AS key,
                     sr.seq AS seq,
                     CASE WHEN fr.id IS NOT NULL THEN coalesce((SELECT snippet(fts, 2, ''', ''', ' … ', 20) FROM fts
                       WHERE fts MATCH $(q "$match_or") AND fts.rowid = d.id), ''') ELSE ''' END AS ksnip,
                     round((coalesce(1.0 / (60 + fr.r), 0) + coalesce(1.0 / (60 + sr.r), 0))
                           * (1 + 0.25 * exp(-max($now - d.ts, 0) / 2592000.0))
                           * CASE d.source WHEN 'files' THEN 1.0 WHEN 'web' THEN 0.95 ELSE 0.9 END, 5) AS score
              FROM u JOIN docs d ON d.id = u.id
                LEFT JOIN fr ON fr.id = u.id LEFT JOIN sr ON sr.id = u.id)
          SELECT res.source, res.title, res.uri, res.ts, res.hash, res.match, res.matched, res.score,
                 (SELECT partial FROM pm) AS partial,
                 CASE WHEN res.ksnip != ''' THEN res.ksnip
                      ELSE substr(b.body, coalesce(res.seq, 0) * $STRIDE + 1, 260) END AS snippet,
                 res.ksnip = ''' AND coalesce(res.seq, 0) > 0 AS cut_l,
                 res.ksnip = ''' AND length(b.body) > coalesce(res.seq, 0) * $STRIDE + 260 AS cut_r
          FROM res LEFT JOIN fts b ON b.rowid = res.id
          ORDER BY res.key DESC, res.score DESC, res.ts DESC LIMIT $((limit + 120));"
      }

      # settle RAW → sets hits (the final list) and count.
      #  1. A file that has gone since it was indexed is not a hit: it is
      #     left out, and taken out of the index.
      #  2. Files with the same content hash are one hit: the newest copy,
      #     in the place of the best-ranked one, the others listed under it.
      #  3. Reserve: files carry vectors and so tend to fill every place.
      #     When fewer than two of the top LIMIT are web or shell items, the
      #     best web or shell items further down take the last places, up to
      #     two in all, but only ones that have every query word. A partial
      #     match never qualifies, and nothing is reserved under --source.
      #  4. Snippets start and end on whole words, with an ellipsis where
      #     text was cut.
      settle() {
        local raw="$1" p gone=() reserve=true
        [[ -n "$source" ]] && reserve=false
        [[ -n "$raw" ]] || raw="[]"
        while IFS= read -r p; do
          [[ -n "$p" && ! -e "$p" ]] && gone+=("$p")
        done < <(jq -r '.[] | select(.source == "files") | .uri | select(contains("\n") | not)' <<<"$raw")
        if ((''${#gone[@]})); then
          for p in "''${gone[@]}"; do sq "DELETE FROM docs WHERE source = 'files' AND uri = $(q "$p");"; done
          recall_gc
        fi
        hits=$(jq -c --argjson limit "$limit" --argjson of "$ntoks" --argjson reserve "$reserve" '
          def clean: gsub("[[:space:]]+"; " ") | sub("^ "; "") | sub(" $"; "");
          def words($l; $r; $n):
            clean
            | (if $l then sub("^\\S* "; "") else . end)
            | (if $r or length > $n then (.[0:$n] | sub(" \\S*$"; "")) + " …" else . end)
            | (if $l then "… " + . else . end);
          [ .[] | select(.source != "files" or ((.uri as $u | $ARGS.positional | index($u)) | not)) ]
          | reduce .[] as $h ({order: [], g: {}};
              (if $h.source == "files" and $h.hash != "" then "h:" + $h.hash else "u:" + $h.source + ":" + $h.uri end) as $k
              | if .g[$k] then .g[$k] += [$h] else .order += [$k] | .g[$k] = [$h] end)
          | . as $c
          | [ $c.order[] | $c.g[.] | (max_by(.ts)) as $new
              | .[0] + {title: $new.title, uri: $new.uri, ts: $new.ts,
                        also_at: [sort_by(-.ts)[] | select(.uri != $new.uri) | .uri]} ]
          | . as $all
          | $all[0:$limit] as $top
          | ([$top[] | select(.source != "files")] | length) as $have
          | ([2 - $have, $limit - 1 - $have, 0] | if .[0] < .[1] then .[0] else .[1] end | if . < 0 then 0 else . end) as $room
          | (if $reserve then [$all[$limit:][] | select(.source != "files" and .partial == 0 and .match != "semantic" and .matched == $of)][0:$room]
             else [] end) as $extra
          | (if ($extra | length) == 0 then $top
             else
               # the lowest-placed files make room
               ([$top | to_entries[] | select(.value.source == "files") | .key] | .[-($extra | length):]) as $drop
               | [$top | to_entries[] | select(.key as $i | $drop | index($i) | not) | .value]
                 + [$extra[] | . + {reserved: true}]
             end)
          | to_entries | map(.value as $v | {
              rank: (.key + 1),
              source: $v.source,
              title: ($v.title | clean),
              uri: $v.uri,
              ts: $v.ts,
              when: ($v.ts | strflocaltime("%a %Y-%m-%d %H:%M")),
              match: $v.match,
              matched: $v.matched,
              of: $of,
              partial: ($v.partial == 1),
              score: $v.score,
              snippet: (($v.snippet // "") | words($v.cut_l == 1; $v.cut_r == 1; 240)),
              also_at: $v.also_at
            } + (if $v.reserved then {reserved: true} else {} end))' --args "''${gone[@]}" <<<"$raw")
        count=$(jq 'length' <<<"$hits")
      }

      win_dropped=0
      raw=$(search "$base_filter$win_filter") || { echo "recall: the index could not be read" >&2; exit 1; }
      settle "$raw"
      if ((count == 0)) && [[ -n "$win_filter" ]]; then
        raw=$(search "$base_filter") || { echo "recall: the index could not be read" >&2; exit 1; }
        settle "$raw"
        ((count > 0)) && win_dropped=1
      fi

      # What the reader must know before trusting the list.
      notes=()
      [[ -n "$win_note" ]] && notes+=("$win_note")
      ((win_dropped)) && notes+=("Nothing matched in that window. Showing matches from any time.")
      if ((count > 0)) && [[ "$(jq '.[0].partial' <<<"$hits")" == true ]]; then
        list=$(printf '%s, ' "''${toks[@]}")
        if [[ "$(jq 'any(.[]; .matched > 0)' <<<"$raw")" != true ]]; then
          notes+=("No item contains any of: ''${list%, }. Showing items close in meaning.")
        else
          notes+=("No item has all of: ''${list%, }. Showing partial matches.")
        fi
      fi

      if [[ "$mode" == query ]]; then
        if ((json)); then
          jq '.' <<<"$hits"
        elif ((count == 0)); then
          ((''${#notes[@]})) && printf '%s\n' "''${notes[@]}"
          echo "recall: nothing found for: $query"
        else
          ((''${#notes[@]})) && printf '%s\n' "''${notes[@]}" ""
          jq -r --arg home "$RECALL_HOME" '
            def tilde: if startswith($home + "/") then "~" + .[($home | length):] else . end;
            .[] | "\(.rank). \(.title | .[0:110])   [\(.source), \(.when)"
              + (if .partial and .match != "semantic" then ", \(.matched) of \(.of) words" else "" end) + "]"
              + (if .source == "shell" then "" else "\n   \(.uri | tilde)" end)
              + (if (.also_at | length) > 0 then "\n   also at: " + ([.also_at[] | tilde] | join(", ")) else "" end)
              + (if .snippet == "" or .source == "shell" then "" else "\n   \(.snippet)" end)
              + "\n"' <<<"$hits"
        fi
        ((count > 0)) || exit 1
        exit 0
      fi

      # ---- --card: the summon's "Recall" action -----------------------------
      # Results go on a card (links open the file or page; it stays until
      # dismissed), and a notification says they are there and offers the top
      # one. The card is replaced by the next recall.
      if ((count == 0)); then
        rm -f "$CLAUDEOS_CARDS_DIR/recall.json"
        claudeos_notify "Recall" "Nothing found for: $query"
        exit 0
      fi
      note=""
      ((''${#notes[@]})) && note="''${notes[*]} "
      card=$(mktemp "''${XDG_RUNTIME_DIR:-/tmp}/claudeos-recall-card.XXXXXX")
      jq --arg q "$query" --arg note "$note" '
        ([.[] | select(.source != "shell")][0:10]) as $open
        | ([.[] | select(.source == "shell")][0:6]) as $cmds
        | {
            title: ("Recall: " + $q)[0:120],
            sections: (
              [{type: "text", text: ($note + "\(length) found on this machine. \(.[0].title[0:90])"
                  + (if .[0].snippet != "" and .[0].source != "shell" then ": " + .[0].snippet[0:200] else "" end))[0:1900]}]
              + (if ($open | length) > 0 then [{type: "links", links: [$open[] | {
                    label: ("\(.title[0:60]) (\(.when)"
                      + (if .partial and .match != "semantic" then ", \(.matched) of \(.of) words" else "" end)
                      + (if (.also_at | length) > 0 then ", +\(.also_at | length) copies" else "" end) + ")")[0:100],
                    url: .uri[0:2000]}]}] else [] end)
              + (if ($cmds | length) > 0 then [{type: "kv", rows: [$cmds[] | {
                    label: .when[0:80], value: .title[0:400]}]}] else [] end)
              + [{type: "actions", actions: (
                    (if ($cmds | length) > 0 then [{type: "copy", label: "Copy top command", text: $cmds[0].title[0:4000]}] else [] end)
                    + [{type: "dismiss", label: "Dismiss"}])}]
            )
          }' <<<"$hits" >"$card"
      claudeos_card "$card" recall
      rm -f "$card"

      top=$(jq -r '[.[] | select(.source != "shell")][0].uri // empty' <<<"$hits")
      body=$(jq -r '.[0:3] | map("\(.rank). \(.title[0:70])") | join("\n")' <<<"$hits")
      [[ -n "$note" ]] && body="$note"$'\n'"$body"
      if [[ -n "$top" ]]; then
        CLAUDEOS_NOTIFY_WAIT=45
        choice=$(claudeos_notify_action -A "open=Open the top one" "Recall: $count found" "$body")
        [[ "$choice" == open ]] && xdg-open "$top" >/dev/null 2>&1
      else
        claudeos_notify "Recall: $count found" "$body"
      fi
      exit 0
    '';
  };
in
{
  options.claude-os.recall = {
    enable = lib.mkEnableOption "local recall: an on-device search index of files, browser history and shell history";

    sources = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "files"
          "web"
          "shell"
        ]
      );
      default = [
        "files"
        "web"
        "shell"
      ];
      description = "Which collectors run: documents under `roots`, browser history (URL and title only), fish history.";
    };

    retentionDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      description = "How far back the index reaches. Files untouched for longer, and web and shell entries older than this, leave it.";
    };

    intervalMinutes = lib.mkOption {
      type = lib.types.ints.between 5 60;
      default = 30;
      description = "How often the indexer runs. On battery it only collects (keyword search); embedding waits for AC power.";
    };

    budgetSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 240;
      description = "Wall-clock budget of one indexer run; what is left waits for the next one.";
    };

    batteryBudgetSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 45;
      description = ''
        Wall-clock budget of a run on battery, which only collects new items
        for keyword search and never starts the embedder. Newest files go
        first; what is left waits for the next run.
      '';
    };

    cpuQuota = lib.mkOption {
      type = lib.types.str;
      default = "150%";
      description = "systemd CPUQuota for the indexer unit (100% is one core).";
    };

    roots = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "~" ];
      example = [
        "~"
        "~/.config/claudeos"
      ];
      description = ''
        Directories whose documents are indexed (`~` is the home directory).
        Hidden directories are excluded by default, so one that should be
        indexed is added here as a root of its own; `exclude` still applies
        beneath it.
      '';
    };

    extensions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "txt"
        "md"
        "markdown"
        "org"
        "rst"
        "adoc"
        "tex"
        "pdf"
        "docx"
        "pptx"
        "odt"
        "odp"
        "ods"
      ];
      description = ''
        File name extensions treated as documents. pdf goes through
        pdftotext, the office formats through unzip; anything else listed is
        read as plain text.
      '';
    };

    maxTextBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 262144;
      description = "Text kept per file; the rest of a longer file is not indexed.";
    };

    maxFileSizeMB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 64;
      description = "Files this large or larger are skipped unread.";
    };

    maxPdfPages = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Pages read from the start of a PDF.";
    };

    browserHistoryGlobs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        ".config/google-chrome/*/History"
        ".config/chromium/*/History"
      ];
      description = ''
        Chromium-format History databases, relative to the home directory.
        Each is copied and read for URL, title and visit time; nothing else in
        a browser profile is touched.
      '';
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # Every hidden file and directory. This one line already covers the
        # dot-entries below; they are spelled out so they stay excluded when
        # a hidden directory is made a root or this line is removed.
        "*/.*"
        "*/.ssh"
        "*/.gnupg"
        "*/.password-store"
        "*/.local/share/keyrings"
        "*/.config/sops"
        "*/.config/age"
        "*/.config/google-chrome"
        "*/.config/chromium"
        "*/.mozilla"
        "*/.claude"
        "*/.claude.json"
        "*/.aws"
        "*/.kube"
        "*/.docker"
        "*/.netrc"
        "*/.env"
        "*/.env.*"
        "*/.git"
        "*/.cache"
        "*/.direnv"
        # Secrets by name
        "*/secrets"
        "*secret*"
        "*credential*"
        "*password*"
        "*passwd*"
        "*/keys.txt"
        "*id_rsa*"
        "*id_ed25519*"
        "*.pem"
        "*.key"
        "*.age"
        "*.gpg"
        "*.asc"
        "*.kdbx"
        "*.p12"
        "*.pfx"
        # Bulk that is nobody's document
        "*/node_modules"
        "*/cache"
        "*/Cache"
        "*/__pycache__"
        "*/site-packages"
        "*/vendor"
      ];
      description = ''
        Shell globs (`*` also matches `/`) tested against each path below its
        root, written `./dir/file`. A match excludes the file, or the whole
        directory. `/nix` is always excluded. The same list is applied to
        files reported as opened by other applications.
      '';
    };

    secretPatterns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        ''(pass(word|wd|phrase)?|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|client[_-]?secret|credential|authorization|bearer)[a-z0-9_]*["' ]*[=:] *[^ ]''
        "set +(-[a-z]+ +)*[a-z0-9_]*(pass|secret|token|key)[a-z0-9_]* +[^ ]"
        "-----BEGIN [A-Z ]*PRIVATE KEY"
        "AKIA[0-9A-Z]{16}"
        "gh[pousr]_[A-Za-z0-9]{20,}"
        "github_pat_[A-Za-z0-9_]{20,}"
        "sk-[A-Za-z0-9_-]{20,}"
        "xox[abprs]-[A-Za-z0-9-]{10,}"
        "AGE-SECRET-KEY-1[A-Z0-9]+"
        ''eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}''
        "[a-z][a-z0-9+.-]*://[^/ @:]+:[^/ @]+@"
        "[?&](access_token|id_token|refresh_token|code|sig|signature|key|apikey|api_key|auth|session|sessionid|sid|otp|password|pwd|secret|token|x-amz-[a-z-]+)="
      ];
      description = ''
        Case-insensitive extended regular expressions (gawk). A browser or
        shell entry matching one is not indexed; in a file, each matching
        line is left out.
      '';
    };

    shellExcludePatterns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "^ *(sudo +|doas +)?(pass|gopass|bw|rbw|op|secret-tool|keepassxc-cli|sops|age|age-keygen|rage|gpg|gpg2|ssh-keygen|ssh-add|openssl|htpasswd|mkpasswd|wg|vault)( |$)"
        "(curl|wget|xh|http|https)[^|;&]* (-u|--user|-H|--header|--oauth2-bearer) "
        "(mysql|mariadb|psql|redis-cli|mongosh?)[^|;&]* (-p[^ ]|--password)"
      ];
      description = "Further case-insensitive expressions for shell commands only; a matching command is not indexed.";
    };

    semantic = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Also store an embedding per text chunk and fuse vector rank into
          the results. Costs the llama-cpp package and a 35 MiB model in the
          closure, and a fraction of a second per query. Off leaves keyword
          search, which is complete on its own.
        '';
      };
      model = lib.mkOption {
        type = lib.types.package;
        default = defaultModel;
        defaultText = lib.literalMD "bge-small-en-v1.5, 8-bit GGUF, fetched by hash";
        description = ''
          A GGUF embedding model with a 512-token context. Changing it
          invalidates stored vectors: run `recall --purge` afterwards.
        '';
      };
      embedWeb = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Also embed page titles. Off by default: keyword search already
          covers a title, and history holds far more pages than there are
          documents. When off, vectors stored for pages are dropped on the
          next indexer run.
        '';
      };
      warmSeconds = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 180;
        description = ''
          How long the query-side embedder stays loaded after a query, so
          the next one skips the model load. On AC power only; 0 starts and
          stops it for every query.
        '';
      };
      threads = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Threads the embedder uses while indexing.";
      };
      maxChunksPerFile = lib.mkOption {
        type = lib.types.ints.positive;
        default = 16;
        description = "Chunks (about 1000 characters each) embedded from the start of a file. Keyword search still covers the whole kept text.";
      };
      maxDistance = lib.mkOption {
        type = lib.types.strMatching "0?\\.[0-9]+";
        default = "0.40";
        description = ''
          Furthest cosine distance at which the vector side counts an item
          as a match. With the default model, unrelated text sits at about
          0.43 and beyond, a clear match below 0.35.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      recall
      indexer
    ];

    # A plain oneshot on timers.target; it must never touch
    # graphical-session.target (the retired Jasper lane hit this).
    systemd.user.services.claudeos-recall-index = {
      description = "Index recently touched files, browser history and shell history for local recall";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe indexer;
        # Background work that should never be felt: lowest CPU and IO
        # priority, a hard CPU ceiling, and a wall-clock budget the script
        # enforces itself (the timeout is only the backstop).
        Nice = 19;
        CPUSchedulingPolicy = "idle";
        IOSchedulingClass = "idle";
        CPUQuota = cfg.cpuQuota;
        MemoryHigh = "1G";
        TimeoutStartSec = cfg.budgetSeconds + 120;
        # The mechanical half of "nothing leaves the machine".
        PrivateNetwork = true;
        SyslogIdentifier = "claudeos-recall";
      };
    };

    # No ConditionACPower on the service: the script decides. On battery it
    # collects within batteryBudgetSeconds and leaves the embedder for AC.
    systemd.user.timers.claudeos-recall-index = {
      description = "Refresh the local recall index";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/${toString cfg.intervalMinutes}";
        RandomizedDelaySec = "5min";
      };
    };
  };
}
