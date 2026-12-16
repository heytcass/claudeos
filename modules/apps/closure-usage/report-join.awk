# report-join.awk — joins the explicitly installed packages against the exec
# counts (modules/apps/closure-usage.nix, `claudeos-closure-report`).
#
# Input: one tagged, tab-separated stream.
#   K <name>                                       never propose this package
#   E <day> <pname-version> <binary> <count>       one line of a day file
#   M <scope> <file> <name> <role> <store names>   one explicit package; store
#     names are comma-separated and cover the package's own outputs plus
#     whatever its bin/ entries link to
# Variable: cut — first day of the window (YYYY-MM-DD; dates compare as text).
#
# Output, one line per M line, in input order:
#   <runs in window> <last day run | never> <scope> <file> <name> <role>
# where role is the input role, or "kept" when a K line names the package.
#
# The join is on the package NAME, not name-version: a weekly lock bump
# renames ripgrep-14.1.0 to ripgrep-14.1.1, and a package that was run last
# month under its old version is not unused.

BEGIN {
  FS = "\t"
  OFS = "\t"
}

# "ripgrep-14.1.1" -> "ripgrep", "git-2.47.0-doc" -> "git"; a 32-character
# store hash in front is dropped first. The same cut as builtins.parseDrvName.
function pname(s) {
  if (s ~ /^[a-z0-9]{32}-/) s = substr(s, 34)
  if (match(s, /-[0-9]/)) s = substr(s, 1, RSTART - 1)
  return s
}

$1 == "K" { keep[$2] = 1; next }

$1 == "E" && NF == 5 && $5 ~ /^[0-9]+$/ {
  p = pname($3)
  if ($2 >= cut) runs[p] += $5
  if ($2 > last[p]) last[p] = $2
  next
}

$1 == "M" && NF == 6 {
  m++
  line[m] = $2 OFS $3 OFS $4
  name[m] = $4
  role[m] = $5
  keys[m] = $6
  next
}

END {
  for (i = 1; i <= m; i++) {
    n = split(keys[i], k, ",")
    total = 0
    seen = ""
    delete done
    for (j = 1; j <= n; j++) {
      p = pname(k[j])
      if (p == "" || (p in done)) continue
      done[p] = 1
      total += runs[p]
      if (last[p] > seen) seen = last[p]
    }
    print total, (seen == "" ? "never" : seen), line[i], ((name[i] in keep) ? "kept" : role[i])
  }
}
