# exec-aggregate.awk — turns a stream of exec'd paths into per-day counts of
# "which store package ran which binary" (modules/apps/closure-usage.nix).
#
# Input (stdin): the kernel's own text for the sched_process_exec tracepoint,
# as read from a tracefs trace_pipe:
#   <comm>-<pid> [cpu] flags time: sched_process_exec: filename=<path> pid=N old_pid=N
# Only <path> is used: the path as it was asked for at exec time (a profile
# symlink, a script with a shebang). Every other line and field is dropped.
#
# Output: DIR/YYYY-MM-DD.tsv, one line per (package, binary):
#   <pname-version>\t<binary basename>\t<count>
#
# PRIVACY: names only. A line is recorded only when the path resolves into
# /nix/store; the store hash is stripped, and nothing else about the exec
# (arguments, working directory, user, time of day) ever reaches this script.
# Paths outside the store and the profile directories that link into it are
# dropped before they are even resolved.
#
# Needs gawk (two-way pipes, strftime) and LC_ALL=C. Variables:
#   dir         where the day files live (required)
#   flush_secs  seconds between flushes to disk (default 300)
#   prune_days  day files older than this are deleted (default 120)
#   proc_scan   1 = at each flush also note every running store binary, so a
#               daemon started before the counter still counts as used (default 1)

BEGIN {
  if (dir == "") {
    print "exec-aggregate: no dir given" > "/dev/stderr"
    failed = 1
    exit 1
  }
  if (flush_secs == "") flush_secs = 300
  if (prune_days == "") prune_days = 120
  if (proc_scan == "") proc_scan = 1
  # One long-lived resolver instead of a shell per path: xargs hands each line
  # to the helper as one argument ($1), so no path is ever parsed by a shell.
  # A path that no longer exists answers with an empty line and is dropped.
  resolver = "xargs -d '\\n' -n 1 sh -c 'realpath -e -- \"$1\" 2>/dev/null || echo' _"
  day = strftime("%Y-%m-%d")
  last_flush = systime()
  prune()
}

{
  # Flush BEFORE counting this line: after an idle night the counts still in
  # memory belong to yesterday's file, and this exec to today's.
  if (systime() - last_flush >= flush_secs) flush()
  # A task's comm is at most 15 bytes, so the first occurrence of this
  # 30-byte marker is always the event's own.
  at = index($0, " sched_process_exec: filename=")
  if (!at) next
  path = substr($0, at + 30)
  sub(/ pid=[0-9]+ old_pid=[0-9]+$/, "", path)
  record(path, 1)
}

END {
  if (!failed) flush()
}

# Resolve PATH-style symlinks (/run/current-system/sw/bin/rg, a buildEnv's
# bin/) to the store path that really ran. Cached per flush interval: a
# rebuild repoints the profile links, so the cache must not live forever.
function resolve(path,    real) {
  if (path in cache) return cache[path]
  if (cached > 5000) {
    delete cache
    cached = 0
  }
  print path |& resolver
  fflush(resolver)
  if ((resolver |& getline real) <= 0) {
    print "exec-aggregate: path resolver died" > "/dev/stderr"
    failed = 1
    exit 1
  }
  cache[path] = real
  cached++
  return real
}

# record(path, resolve_it) — count one exec. Anything that is not plainly a
# store binary is dropped without a trace.
function record(path, resolve_it,    real, rest, pkg, bin, i) {
  if (path !~ /^\/(nix\/store|run\/current-system|etc\/profiles|nix\/var\/nix\/profiles)\//) return
  # Printable ASCII only: keeps tabs and newlines out of the TSV.
  if (path ~ /[^!-~]/) return
  real = resolve_it ? resolve(path) : path
  if (real !~ /^\/nix\/store\/[a-z0-9]+-[^\/]+(\/|$)/) return
  rest = substr(real, 12) # past "/nix/store/"
  i = index(rest, "/")
  pkg = (i > 0) ? substr(rest, 1, i - 1) : rest
  sub(/^[a-z0-9]+-/, "", pkg)
  # The binary is named as it was invoked (`ls`, not the multi-call
  # `coreutils` it links to); a bare store file is named by its own name.
  bin = path
  sub(/.*\//, "", bin)
  if (bin ~ /^[a-z0-9]{32}-/) bin = substr(bin, 34)
  if (pkg == "" || bin == "") return
  if (resolve_it) n[pkg "\t" bin]++
  else running[pkg "\t" bin] = 1
}

# Every process running right now, by its executable. The kernel has already
# resolved /proc/PID/exe, so no resolver round trip is needed.
function scan_running(    cmd, line) {
  cmd = "readlink /proc/[0-9]*/exe 2>/dev/null"
  while ((cmd | getline line) > 0) {
    sub(/ \(deleted\)$/, "", line)
    record(line, 0)
  }
  close(cmd)
}

# Merge the in-memory counts into today's file (read, add, write a temp file,
# rename), so a restart or a second run on the same day only ever adds.
function flush(    file, tmp, line, f, k, tot) {
  if (proc_scan) scan_running()
  file = dir "/" day ".tsv"
  while ((getline line < file) > 0) {
    if (split(line, f, "\t") == 3 && f[3] ~ /^[0-9]+$/) tot[f[1] "\t" f[2]] += f[3]
  }
  close(file)
  for (k in n) tot[k] += n[k]
  # Seen running but never seen starting today: count it once.
  for (k in running) if (!(k in tot)) tot[k] = 1
  tmp = file ".tmp"
  printf "" > tmp
  for (k in tot) printf "%s\t%d\n", k, tot[k] > tmp
  if (close(tmp) != 0 || system("mv -f -- '" tmp "' '" file "'") != 0) {
    print "exec-aggregate: cannot write " file > "/dev/stderr"
    failed = 1
    exit 1
  }
  delete n
  delete running
  delete cache
  cached = 0
  last_flush = systime()
  if (strftime("%Y-%m-%d") != day) {
    day = strftime("%Y-%m-%d")
    prune()
  }
}

function prune() {
  system("find '" dir "' -maxdepth 1 -type f -name '20*.tsv' -mtime +" int(prune_days) " -delete")
}
