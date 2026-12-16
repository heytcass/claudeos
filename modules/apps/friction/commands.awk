# modules/apps/friction/commands.awk — the command-sequence miner behind
# `claudeos-friction-report` (modules/apps/friction.nix). gawk only.
#
# Reads a fish history file (`- cmd: …` / `  when: <epoch>` records) and
# prints the repeated manual work in it as TSV:
#
#   cmd<TAB>COUNT<TAB>DAYS<TAB>PATTERN            a long command typed often
#   seq<TAB>COUNT<TAB>DAYS<TAB>A -> B [-> C]      commands run back to back
#
# PRIVACY. History is the most personal file on the machine, so the order of
# operations here is the design:
#   1. A command that looks like it carries a secret is DROPPED WHOLE, before
#      anything is counted (is_secret). Over-matching is the intent: a lost
#      finding costs nothing, a leaked token does.
#   2. What survives is NORMALIZED: quoted strings, paths, file names, URLs,
#      addresses, numbers and hashes become placeholders, so no commit
#      message, file name or host path is ever part of a pattern.
#   3. Only patterns over the thresholds are printed. A thing typed once or
#      twice never leaves this program.
#
# Variables (-v): min_count (8), min_days (3), min_len (20), gap (120 s between
# consecutive commands of a sequence), since (epoch; 0 = all), known (a TSV of
# `abbr|alias<TAB>NAME<TAB>EXPANSION` and `func<TAB>NAME` lines — what the shell
# already shortens, so it is not proposed again).

function ltrim_all(s) {
  gsub(/^[ \t]+|[ \t]+$/, "", s)
  return s
}

# 1 when the raw command must not be mined at all.
function is_secret(raw,    l, first, parts, n, i, p) {
  l = tolower(raw)
  if (l ~ /passw|passphrase|secret|token|api[_-]?key|key=|authorization|bearer|credential|private[_-]?key|--header|\.pem|\.env|id_rsa|id_ed25519|keyring|mnemonic|totp/)
    return 1
  # user:password@host in a URL
  if (raw ~ /:\/\/[^\/ @]+:[^\/ @]+@/)
    return 1
  # well-known token prefixes
  if (raw ~ /gh[pousr]_[A-Za-z0-9]|github_pat_|(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{8,}|xox[abprs]-|AKIA[0-9A-Z]{8,}|AIza[0-9A-Za-z_-]{8,}|eyJ[A-Za-z0-9_-]{8,}|glpat-|-----BEGIN/)
    return 1
  # tools whose arguments are secrets by nature
  first = l
  sub(/^[ \t]*(sudo[ \t]+)?/, "", first)
  sub(/[ \t].*$/, "", first)
  if (first ~ /^(pass|gopass|gpg|gpg2|age|sops|openssl|ssh-keygen|ssh-add|bw|rbw|op|secret-tool|vault|htpasswd|mysql|psql|mongosh|redis-cli)$/)
    return 1
  # long base64-looking runs (mixed case and a digit, 32+)
  n = split(raw, parts, /[^A-Za-z0-9+\/_=-]+/)
  for (i = 1; i <= n; i++) {
    p = parts[i]
    if (length(p) >= 32 && p ~ /[0-9]/ && p ~ /[a-z]/ && p ~ /[A-Z]/)
      return 1
  }
  # long hex, and long opaque alphanumerics
  n = split(raw, parts, /[^A-Za-z0-9]+/)
  for (i = 1; i <= n; i++) {
    p = parts[i]
    if (length(p) >= 20 && p ~ /^[0-9a-fA-F]+$/ && p ~ /[0-9]/)
      return 1
    if (length(p) >= 24 && p ~ /[0-9]/ && p ~ /[A-Za-z]/)
      return 1
  }
  return 0
}

# One argument → itself, or the placeholder for its kind.
function norm_tok(t) {
  if (t == "" || t == "<str>")
    return t
  if (t ~ /^[a-z][a-z0-9+.-]*:\/\//)
    return "<url>"
  if (t ~ /^-/)
    return t
  if (t ~ /^[0-9]+([.,:][0-9]+)*[A-Za-z%]{0,2}$/)
    return "<n>"
  if (t ~ /^[0-9a-f]{7,}$/ && t ~ /[0-9]/)
    return "<hash>"
  if (t ~ /^[^@ ]+@[^@ ]+$/)
    return "<addr>"
  if (t ~ /\// || t == "." || t == ".." || t ~ /^~/)
    return "<path>"
  if (t ~ /^[A-Za-z0-9_.-]+\.[A-Za-z][A-Za-z0-9]{0,4}$/)
    return "<file>"
  return t
}

# A whole command → its pattern, or "" when it cannot be normalized safely.
function normalize(cmd,    n, i, t, toks, out, eq) {
  cmd = ltrim_all(cmd)
  gsub(/"([^"\\]|\\.)*"/, "<str>", cmd)
  gsub(/'[^']*'/, "<str>", cmd)
  # A quote left over means the quoting was not understood: a string could
  # still be in there, so the command is not used.
  if (cmd ~ /["']/)
    return ""
  n = split(cmd, toks, /[ \t]+/)
  out = ""
  for (i = 1; i <= n; i++) {
    t = toks[i]
    if (t == "")
      continue
    eq = index(t, "=")
    if (eq > 1 && substr(t, 1, eq - 1) ~ /^(--?[A-Za-z0-9][A-Za-z0-9_-]*|[A-Za-z_][A-Za-z0-9_]*)$/) {
      # --flag=value and VAR=value: keep the name, normalize the value. A bare
      # word as an env value is replaced too (it is data, not a subcommand).
      if (t ~ /^-/)
        t = substr(t, 1, eq) norm_tok(substr(t, eq + 1))
      else
        t = substr(t, 1, eq) "<val>"
    } else if (out == "") {
      # the command word itself: only a path to a program is replaced
      if (t ~ /\//)
        t = "<path>"
    } else {
      t = norm_tok(t)
    }
    out = (out == "" ? t : out " " t)
  }
  if (length(out) > 200)
    return ""
  return out
}

function first_word(s) {
  sub(/ .*$/, "", s)
  return s
}

function is_trivial(s) {
  return first_word(s) ~ /^(ls|ll|la|l|cd|z|clear|pwd|exit|fg|bg)$/
}

# Already shortened by the shell config: the pattern IS an abbreviation's
# expansion, an abbreviation already types most of it, or it starts with a
# function/alias name.
function is_covered(pat,    e) {
  if (first_word(pat) in names)
    return 1
  if (pat in expansions)
    return 1
  for (e in expansions)
    if (index(pat, e " ") == 1 && length(e) * 2 >= length(pat))
      return 1
  return 0
}

function count(kind, pat, day,    k) {
  k = kind SUBSEP pat
  total[k]++
  if (!((k, day) in seen)) {
    seen[k, day] = 1
    ndays[k]++
  }
}

function reset_chain() {
  p1 = ""
  p2 = ""
}

function flush(    raw, pat, day) {
  if (!have)
    return
  have = 0
  raw = cmd
  # fish stores a newline as \n and a backslash as \\. Multi-line commands
  # are scripts, not habits: skip them and break the sequence.
  gsub(/\\\\/, "\001", raw)
  if (raw ~ /\\n/) {
    reset_chain()
    return
  }
  gsub(/\001/, "\\", raw)
  if (when < since) {
    reset_chain()
    return
  }
  if (is_secret(raw)) {
    reset_chain()
    return
  }
  pat = normalize(raw)
  if (pat == "") {
    reset_chain()
    return
  }
  day = strftime("%Y-%m-%d", when)

  if (length(pat) >= min_len && pat ~ / /)
    count("cmd", pat, day)

  if (p1 != "" && pat == p1) {
    # the same command again: one step of the sequence, not a new one
    t1 = when
    return
  }
  if (p1 != "" && when - t1 >= 0 && when - t1 <= gap) {
    count("seq", p1 SEP pat, day)
    if (p2 != "" && t1 - t2 >= 0 && t1 - t2 <= gap && p2 != pat)
      count("seq", p2 SEP p1 SEP pat, day)
  }
  p2 = p1
  t2 = t1
  p1 = pat
  t1 = when
}

BEGIN {
  SEP = " -> "
  if (min_count == "") min_count = 8
  if (min_days == "") min_days = 3
  if (min_len == "") min_len = 20
  if (gap == "") gap = 120
  since += 0
  if (known != "") {
    while ((getline line < known) > 0) {
      nf = split(line, f, "\t")
      if (nf >= 2 && f[2] != "")
        names[f[2]] = 1
      if (nf >= 3 && (f[1] == "abbr" || f[1] == "alias")) {
        e = normalize(f[3])
        if (e != "")
          expansions[e] = 1
      }
    }
    close(known)
  }
}

/^- cmd: / {
  flush()
  cmd = substr($0, 8)
  when = 0
  have = 1
  next
}

/^  when: / {
  when = substr($0, 9) + 0
  next
}

END {
  flush()

  # A triple over the thresholds speaks for the pairs inside it.
  for (k in total) {
    split(k, kp, SUBSEP)
    if (kp[1] != "seq" || total[k] < min_count || ndays[k] < min_days)
      continue
    n = split(kp[2], parts, SEP)
    if (n == 3) {
      subsumed[parts[1] SEP parts[2]] = 1
      subsumed[parts[2] SEP parts[3]] = 1
    }
  }

  for (k in total) {
    if (total[k] < min_count || ndays[k] < min_days)
      continue
    split(k, kp, SUBSEP)
    if (kp[1] == "cmd") {
      if (is_covered(kp[2]))
        continue
    } else {
      if (kp[2] in subsumed)
        continue
      n = split(kp[2], parts, SEP)
      trivial = 1
      for (i = 1; i <= n; i++)
        if (!is_trivial(parts[i]))
          trivial = 0
      if (trivial)
        continue
    }
    printf "%s\t%d\t%d\t%s\n", kp[1], total[k], ndays[k], kp[2]
  }
}
