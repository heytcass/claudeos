# modules/apps/friction/windows.awk — aggregates the window-placement log
# written by the claudeos-friction-windows collector (modules/apps/friction.nix).
#
# Input: DATE<TAB>CLASS<TAB>ACTION<TAB>TARGET, one line per observation. Every
# window that lived through the observation period gets one `open` line, plus
# one line per thing the user did to it (workspace N, float, tile, maximize,
# fullscreen, region COL-ROW:WxH).
#
# Output: win<TAB>COUNT<TAB>OPENS<TAB>CLASS ACTION [TARGET] for every action done
# to the same class at least min_count times AND in at least min_share percent
# of that class's opens. The share is what separates a habit ("it always goes
# to workspace 3") from a busy app that is moved now and then.
#
# Variables (-v): min_count (5), min_share (60, percent), since (YYYY-MM-DD).

BEGIN {
  FS = "\t"
  if (min_count == "") min_count = 5
  if (min_share == "") min_share = 60
}

NF != 4 || $1 < since { next }
$2 !~ /^[A-Za-z0-9._-]+$/ || $3 !~ /^[a-z]+$/ || $4 !~ /^[A-Za-z0-9:x-]+$/ { next }

$3 == "open" {
  opens[$2]++
  next
}

{ n[$2 "\t" $3 "\t" $4]++ }

END {
  for (k in n) {
    split(k, f, "\t")
    o = opens[f[1]]
    if (n[k] < min_count || o < 1 || n[k] * 100 < min_share * o)
      continue
    printf "win\t%d\t%d\t%s %s%s\n", n[k], o, f[1], f[2], (f[3] == "-" ? "" : " " f[3])
  }
}
