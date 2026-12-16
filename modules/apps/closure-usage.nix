# modules/apps/closure-usage.nix — use-driven closure: the installed set
# converges on what is used.
#
# Four parts, cheapest first:
#
#   claudeos-exec-counter (root service)   counts every exec of a store binary
#   the `,` wrapper                        logs which tool each comma run asked for
#   claudeos-closure-report (command)      joins the explicit package list
#                                          against both; no model call
#   claudeos-closure-review (weekly lane)  one sonnet call that turns the report
#                                          into a PR: drop what never ran, add
#                                          what keeps being run through comma
#
# Trust ladder rung 1 (docs/PHILOSOPHY.md, proactivity rule 4): the lane
# proposes and stops. The agent it calls can only read and edit; the lane
# script itself checks the diff against the protected paths, validates it,
# commits, pushes and opens the PR. Nothing here merges, lands or switches.
#
# PRIVACY: both logs hold names only. The exec counter keeps
# "<pname-version> <binary> <count>" per day and nothing else: no arguments,
# no working directory, no user, no path outside /nix/store. The comma log
# keeps "<date> <tool>". Neither leaves the machine except as the evidence
# table of a PR the lane opens, which names packages this public repo already
# names (removals) or tools the owner ran through comma (promotions).
#
# Cost: the counter is one tracepoint and an awk process; the lane makes at
# most one sonnet call a week, and none at all while there is nothing to
# propose, a previous proposal is still open, or fewer than `minDataDays`
# days of counts exist.
{
  config,
  lib,
  options,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.claude-os.closureUsage;
  claudeLib = import ../../lib/claude-script.nix { inherit pkgs lib; };

  execDir = "/var/lib/claudeos-exec";

  # ---- the explicit package list ------------------------------------------
  # "Explicitly installed" means: named in an environment.systemPackages or
  # home.packages list in one of this repo's own files. The module system
  # already knows which file every definition came from, so nothing is parsed:
  # definitions from nixpkgs or home-manager modules (everything a
  # `programs.x.enable` pulls in) are simply not ours and are left out.
  repoRoot = toString ../..;
  selfFile = toString ./closure-usage.nix;
  # The outputs that actually land in the profile. Their store paths are
  # already in the system closure, so naming them here adds nothing to it.
  installedOutputs =
    p: map (o: "${p.${o}}") (lib.filter (o: p ? ${o}) (p.meta.outputsToInstall or [ "out" ]));
  explicitFrom =
    scope: defs:
    lib.concatMap (
      def:
      let
        file = toString def.file;
      in
      # This module's own packages are skipped by file BEFORE their values are
      # looked at: the report script embeds this list, so listing the report
      # script would be a cycle.
      lib.optionals (lib.hasPrefix "${repoRoot}/" file && file != selfFile) (
        map (
          p:
          lib.concatStringsSep "\t" [
            scope
            (lib.removePrefix "${repoRoot}/" file)
            (lib.getName p)
            # A derivation with no version is one this repo builds itself (a
            # mkClaudeScriptBin command, a wrapper). Dropping one of those is a
            # feature decision, not a closure one.
            (if p ? version then "packaged" else "local")
            (lib.concatStringsSep "," (installedOutputs p))
          ]
        ) (lib.filter lib.isDerivation def.value)
      )
    ) defs;

  homeExplicit = lib.optionals (options ? home-manager) (
    lib.concatMap (u: config.home-manager.users.${u}.claudeos-closure.explicitPackages) (
      lib.attrNames config.home-manager.users
    )
  );
  manifestFile = pkgs.writeText "claudeos-closure-explicit.tsv" (
    lib.concatMapStrings (l: l + "\n") (
      explicitFrom "system" options.environment.systemPackages.definitionsWithLocations ++ homeExplicit
    )
  );
  keepFile = pkgs.writeText "claudeos-closure-keep" (lib.concatMapStrings (n: n + "\n") cfg.keep);

  # ---- 1. the exec counter -------------------------------------------------
  # sched_process_exec fires once per successful exec, after the kernel has
  # committed to the new image, with the path as it was asked for (a profile
  # symlink, a script with a shebang). The aggregator resolves that to a store
  # path.
  #
  # The tracepoint is read through tracefs, not bpftrace. bpftrace on the same
  # tracepoint works (it was the first build of this, and it attached inside
  # the unit's sandbox), but it is an LLVM-based compiler that stays resident:
  # 184 MB RSS in the VM test, forever, to print one string per exec, and it
  # needs CAP_BPF, CAP_PERFMON and the bpf() syscall. A private tracing
  # instance asks the kernel for the same event as text: the whole unit is
  # cat and gawk (a few MB), it holds no BPF capability at all, and the cost
  # in the kernel is one enabled tracepoint and a small per-CPU ring buffer.
  traceInstance = "/sys/kernel/tracing/instances/claudeos-exec";
  traceBufferKb = 256; # per CPU

  # Fails loudly and locally: if the reader or the aggregator ends for any
  # reason other than a stop request, the unit fails. On a stop request only
  # the reader is signaled, so the aggregator sees end-of-input and writes its
  # last counts before exiting (KillMode=mixed keeps systemd from killing it
  # first). The instance is removed on every way out.
  execCounter = pkgs.writeShellScript "claudeos-exec-counter" ''
    set -u
    instance=${traceInstance}
    die() {
      echo "exec counter: $1" >&2
      exit 1
    }

    # An instance has its own ring buffer and its own event list, so this
    # neither disturbs nor is disturbed by any other use of ftrace. One left
    # behind by a crash is simply reused.
    mkdir -p "$instance" || die "cannot create the tracing instance $instance"
    echo 0 >"$instance/tracing_on"
    echo ${toString traceBufferKb} >"$instance/buffer_size_kb"
    echo >"$instance/trace"
    echo sched:sched_process_exec >"$instance/set_event" || die "cannot enable sched:sched_process_exec"
    echo 1 >"$instance/tracing_on" || die "cannot turn tracing on"

    exec 3< <(exec cat "$instance/trace_pipe")
    reader=$!
    stopping=0
    trap 'stopping=1; kill -TERM "$reader" 2>/dev/null' TERM INT

    LC_ALL=C gawk -v dir="$STATE_DIRECTORY" \
      -f ${./closure-usage/exec-aggregate.awk} <&3 &
    aggregator=$!
    exec 3<&-

    agg_rc=0
    while :; do
      wait "$aggregator"
      agg_rc=$?
      kill -0 "$aggregator" 2>/dev/null || break
    done
    # The aggregator is gone: either the reader ended (a stop request, or it
    # died) or the aggregator failed with the reader still attached.
    kill -TERM "$reader" 2>/dev/null
    wait "$reader"
    reader_rc=$?

    echo 0 >"$instance/tracing_on"
    echo >"$instance/set_event"
    rmdir "$instance" 2>/dev/null

    (( stopping )) && exit 0
    die "ended on its own: trace reader status $reader_rc, aggregator status $agg_rc"
  '';

  # ---- 2. the comma log ----------------------------------------------------
  # The same package programs.nix-index-database.comma.enable installs
  # (modules/common/nix.nix), built from the same pkgs.
  commaReal = (import inputs.nix-index-database { inherit pkgs; }).comma-with-db;
  # Logs "<date>\t<tool>" and then becomes the real comma, arguments and
  # environment untouched. Only bash builtins run before the exec (plus one
  # mkdir the first time), and a failed write is silent: logging must never
  # change or slow what `, tool` does. `, man tool` reads a manpage and is not
  # logged; a tool name that is not a plain word is not logged either.
  commaScript = pkgs.writeShellScript "comma-logged" ''
    tool=""
    skip=0
    for arg in "$@"; do
      if (( skip )); then
        skip=0
        continue
      fi
      case "$arg" in
        -P | --picker | -F | --nixpkgs-flake | -c | --print-completions | --cache-level) skip=1 ;;
        -*) ;;
        *)
          tool="''${arg##*/}"
          break
          ;;
      esac
    done
    if [[ "$tool" != man && "$tool" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$ ]]; then
      dir="''${XDG_STATE_HOME:-$HOME/.local/state}/claudeos"
      {
        [[ -d "$dir" ]] || ${pkgs.coreutils}/bin/mkdir -p "$dir"
        printf '%(%Y-%m-%d)T\t%s\n' -1 "$tool" >>"$dir/comma.log"
      } 2>/dev/null
    fi
    exec ${commaReal}/bin/, "$@"
  '';
  commaLogged = pkgs.runCommandLocal "comma-logged" { } ''
    mkdir -p $out/bin
    ln -s ${commaScript} "$out/bin/,"
    ln -s ${commaScript} $out/bin/comma
  '';

  # ---- 3. the report -------------------------------------------------------
  reportBin = claudeLib.mkClaudeScriptBin {
    name = "claudeos-closure-report";
    runtimeInputs = [ pkgs.findutils ];
    text = ''
      # Reads three local things and calls no model: the explicit package list
      # baked in at build time (so it always describes the running system),
      # the exec counter's day files, and the comma log. The CLAUDEOS_* and
      # XDG_STATE_HOME overrides exist so the join can be run against sample
      # data.
      exec_dir="''${CLAUDEOS_EXEC_DIR:-${execDir}}"
      manifest="''${CLAUDEOS_CLOSURE_MANIFEST:-${manifestFile}}"
      keep_file=${keepFile}
      comma_log="$STATE_DIR/comma.log"
      profile_bins="''${CLAUDEOS_PROFILE_BINS:-/run/current-system/sw/bin:/etc/profiles/per-user/$USER/bin}"

      usage() {
        cat >&2 <<'EOF'
      usage: claudeos-closure-report [--days N] [--all] [--tsv]
        --days N  the window (default ${toString cfg.unusedDays})
        --all     also list the packages that did run, with their counts
        --tsv     machine-readable rows (the closure-review lane reads this)
      EOF
        exit 2
      }

      days=${toString cfg.unusedDays}
      all=0
      mode=text
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --days)
            [[ "''${2:-}" =~ ^[1-9][0-9]*$ ]] || usage
            days="$2"
            shift 2
            ;;
          --all)
            all=1
            shift
            ;;
          --tsv)
            mode=tsv
            shift
            ;;
          *) usage ;;
        esac
      done

      # The window is N days ending today; dates compare as text.
      cut=$(date -d "-$((days - 1)) days" +%F)

      mapfile -t day_files < <(find "$exec_dir" -maxdepth 1 -type f -name '20??-??-??.tsv' 2>/dev/null | sort)
      first_day=""
      covered=0
      for f in "''${day_files[@]}"; do
        d="''${f##*/}"
        d="''${d%.tsv}"
        [[ -z "$first_day" ]] && first_day="$d"
        [[ "$d" < "$cut" ]] || covered=$((covered + 1))
      done

      exec_lines() {
        [[ ''${#day_files[@]} -gt 0 ]] || return 0
        awk -F'\t' 'NF == 3 {
          d = FILENAME; sub(/.*\//, "", d); sub(/\.tsv$/, "", d)
          printf "E\t%s\t%s\t%s\t%s\n", d, $1, $2, $3
        }' "''${day_files[@]}"
      }

      # One M line per explicit package: what it is (role) and every store
      # name an exec of it could have been counted under. A package whose
      # bin/ entries are symlinks into another derivation (a symlinkJoin, a
      # wrapper env) is counted under that derivation's name, so those
      # targets are added as names too.
      #
      # The role is the mechanical half of the "zero execs does not mean
      # unused" rule. Only `cli` and `app` are ever offered for removal:
      #   local      built by this repo (no version): a feature, not a package
      #   no-binary  nothing to exec: a library, font, theme, plugin, data
      #   service    ships systemd units, autostart entries or udev rules
      #   app        has a .desktop entry
      #   cli        has binaries and none of the above
      #
      # any_exists takes an expanded glob: an unmatched one stays a literal
      # that does not exist. (compgen is not in the non-interactive bash
      # these scripts run under.)
      any_exists() {
        local m
        for m in "$@"; do
          [[ -e "$m" ]] && return 0
        done
        return 1
      }
      manifest_lines() {
        local scope file name kind paths p role has_bin svc app keys
        local -a plist
        while IFS=$'\t' read -r scope file name kind paths; do
          has_bin=0
          svc=0
          app=0
          keys=""
          IFS=, read -ra plist <<<"$paths"
          for p in "''${plist[@]}"; do
            keys+="''${p##*/},"
            if [[ -f "$p" && -x "$p" ]]; then
              has_bin=1
              continue
            fi
            if any_exists "$p"/bin/*; then
              has_bin=1
              keys+="$(realpath -- "$p"/bin/* 2>/dev/null | awk -F/ '$2 == "nix" && $3 == "store" && NF > 4 { print $4 }' | sort -u | paste -sd, -),"
            fi
            if [[ -d "$p/lib/systemd/system" || -d "$p/lib/systemd/user" || -d "$p/share/systemd/user" || -d "$p/etc/xdg/autostart" || -d "$p/lib/udev/rules.d" ]]; then
              svc=1
            fi
            if any_exists "$p"/share/applications/*.desktop; then
              app=1
            fi
          done
          if [[ "$kind" == local ]]; then
            role=local
          elif ((!has_bin)); then
            role=no-binary
          elif ((svc)); then
            role=service
          elif ((app)); then
            role=app
          else
            role=cli
          fi
          printf 'M\t%s\t%s\t%s\t%s\t%s\n' "$scope" "$file" "$name" "$role" "''${keys%,}"
        done <"$manifest"
      }

      # runs<TAB>last<TAB>scope<TAB>file<TAB>name<TAB>role, one per package.
      joined=$({
        awk 'NF { printf "K\t%s\n", $0 }' "$keep_file"
        exec_lines
        manifest_lines
      } | awk -v cut="$cut" -f ${./closure-usage/report-join.awk})

      # tool<TAB>runs<TAB>days<TAB>last<TAB>installed, most-run first.
      comma_rows() {
        local runs ndays last tool installed dir
        local -a bins
        [[ -r "$comma_log" ]] || return 0
        IFS=: read -ra bins <<<"$profile_bins"
        awk -F'\t' -v cut="$cut" '
          NF == 2 && $1 >= cut {
            n[$2]++
            if (!(($2, $1) in seen)) { seen[$2, $1] = 1; dn[$2]++ }
            if ($1 > last[$2]) last[$2] = $1
          }
          END { for (t in n) printf "%d\t%d\t%s\t%s\n", n[t], dn[t], last[t], t }' "$comma_log" |
          sort -t$'\t' -k1,1nr -k4,4 |
          while IFS=$'\t' read -r runs ndays last tool; do
            installed=no
            for dir in "''${bins[@]}"; do
              [[ -e "$dir/$tool" ]] && installed=yes
            done
            printf '%s\t%s\t%s\t%s\t%s\n' "$tool" "$runs" "$ndays" "$last" "$installed"
          done
      }
      comma=$(comma_rows)

      if [[ "$mode" == tsv ]]; then
        printf 'meta\thost\t%s\n' "$(hostname)"
        printf 'meta\tdays\t%s\n' "$days"
        printf 'meta\tsince\t%s\n' "$cut"
        printf 'meta\tcovered_days\t%s\n' "$covered"
        printf 'meta\tdata_days\t%s\n' "''${#day_files[@]}"
        printf 'meta\tfirst_day\t%s\n' "''${first_day:-none}"
        [[ -z "$joined" ]] || awk -F'\t' -v OFS='\t' -v all="$all" '
          $1 > 0 { if (all) print "used", $5, $6, $3, $4, $2, $1; next }
          $6 == "cli" || $6 == "app" { print "remove", $5, $6, $3, $4, $2; next }
          { print "skip", $5, $6, $3, $4, $2 }' <<<"$joined"
        [[ -z "$comma" ]] || awk -F'\t' -v OFS='\t' '{ print "promote", $0 }' <<<"$comma"
        exit 0
      fi

      printf 'Use-driven closure on %s: explicitly installed packages against what ran\n' "$(hostname)"
      printf 'Window: last %s days (since %s).\n' "$days" "$cut"
      if [[ ''${#day_files[@]} -eq 0 ]]; then
        printf 'Exec data: none readable in %s. Is claudeos-exec-counter running?\n' "$exec_dir"
        printf 'Without counts every package below reads as never run. That is the missing data, not a finding.\n'
      else
        printf 'Exec data: %s of those %s days have counts (first day ever counted: %s).\n' "$covered" "$days" "$first_day"
        if ((covered < days)); then
          printf '"Never run" below means never run on the %s days counted.\n' "$covered"
        fi
      fi

      never=$(awk -F'\t' '$1 == 0 && ($6 == "cli" || $6 == "app")' <<<"$joined")
      printf '\nNever run (%s):\n' "$(grep -c . <<<"$never")"
      if [[ -n "$never" ]]; then
        printf '  %-28s %-5s %-11s %s\n' PACKAGE KIND "LAST RUN" "DEFINED IN"
        sort -t$'\t' -k4,4 -k5,5 <<<"$never" |
          while IFS=$'\t' read -r _ last scope file name role; do
            printf '  %-28s %-5s %-11s %s (%s)\n' "$name" "$role" "$last" "$file" "$scope"
          done
      fi

      skipped=$(awk -F'\t' '$1 == 0 && $6 != "cli" && $6 != "app" { printf "%s%s (%s)", (n++ ? ", " : ""), $5, $6 }' <<<"$joined")
      if [[ -n "$skipped" ]]; then
        printf '\nNo execs, and not judged (nothing to exec, a service, built here, or kept):\n  %s\n' "$skipped"
      fi

      used=$(awk -F'\t' '$1 > 0' <<<"$joined")
      if ((all)) && [[ -n "$used" ]]; then
        printf '\nRan (%s):\n' "$(grep -c . <<<"$used")"
        printf '  %-8s %-28s %-11s %s\n' RUNS PACKAGE "LAST RUN" "DEFINED IN"
        sort -t$'\t' -k1,1nr -k5,5 <<<"$used" |
          while IFS=$'\t' read -r runs last scope file name _; do
            printf '  %-8s %-28s %-11s %s (%s)\n' "$runs" "$name" "$last" "$file" "$scope"
          done
      else
        printf '\nRan: %s packages (--all lists them).\n' "$(grep -c . <<<"$used")"
      fi

      printf '\nRun through comma (%s):\n' "$(grep -c . <<<"$comma")"
      if [[ -n "$comma" ]]; then
        printf '  %-6s %-5s %-11s %s\n' RUNS DAYS "LAST RUN" TOOL
        while IFS=$'\t' read -r tool runs ndays last installed; do
          [[ "$installed" == yes ]] && tool+="  (already installed)"
          printf '  %-6s %-5s %-11s %s\n' "$runs" "$ndays" "$last" "$tool"
        done <<<"$comma"
      fi
    '';
  };

  # ---- 4. the weekly lane --------------------------------------------------
  # A comma tool is worth installing once it has been run this often, on this
  # many separate days, inside the window. One afternoon of trying something
  # out is exactly what comma is for and should not turn into a PR.
  promoteMinRuns = 3;
  promoteMinDays = 2;
  # Keep a proposal reviewable.
  maxRemovals = 12;
  maxPromotions = 5;

  reviewScript = claudeLib.mkClaudeScript {
    name = "claudeos-closure-review";
    runtimeInputs = [
      pkgs.nix
      pkgs.gh
      pkgs.findutils
      pkgs.check-jsonschema # validator for the bar card (claudeos_lane_card)
    ];
    text = ''
      CLAUDEOS_LANE=closure-review
      state="$STATE_DIR/closure"
      mkdir -p "$state"

      [[ -x "$CLAUDE_BIN" ]] || exit 0
      [[ -d "$CLAUDEOS_DIR/.git" ]] || exit 0

      # Gate 1: enough history. A package is not "unused" on the strength of
      # a fortnight that happened not to need it.
      # (CLAUDEOS_EXEC_DIR is the report's own override, honored here so the
      # two can never disagree about where the counts are.)
      have=$(find "''${CLAUDEOS_EXEC_DIR:-${execDir}}" -maxdepth 1 -type f -name '20??-??-??.tsv' 2>/dev/null | wc -l)
      if ((have < ${toString cfg.minDataDays})); then
        echo "closure review: $have day(s) of exec counts, ${toString cfg.minDataDays} needed. Not acting yet."
        exit 0
      fi

      # Gate 2: something to propose. Still no model call, no network.
      report=$(${lib.getExe reportBin} --tsv) || {
        echo "closure review: the report failed" >&2
        exit 1
      }
      meta() { awk -F'\t' -v k="$1" '$1 == "meta" && $2 == k { print $3 }' <<<"$report"; }
      # kind<TAB>name<TAB>… rows: every removal, and the comma tools past
      # the promotion threshold that are not already installed.
      cands=$(awk -F'\t' '
        $1 == "remove"
        $1 == "promote" && $3 >= ${toString promoteMinRuns} && $4 >= ${toString promoteMinDays} && $6 == "no"' <<<"$report")
      if [[ -z "$cands" ]]; then
        echo "closure review: nothing to propose."
        exit 0
      fi

      claudeos_wait_for_network 120 || {
        echo "closure review: no network, trying again next run."
        exit 0
      }
      claudeos_export_gh_token
      if ! gh auth token >/dev/null 2>&1; then
        echo "closure review: no GitHub credential in this context, cannot open a PR."
        exit 0
      fi
      cd "$CLAUDEOS_DIR" || exit 1

      # snooze KIND<TAB>NAME… lines on stdin: do not offer these again for
      # ${toString cfg.snoozeDays} days.
      snooze() { awk -F'\t' -v d="$(date +%F)" 'NF >= 2 { printf "%s\t%s\t%s\n", d, $1, $2 }' >>"$state/snoozed.tsv"; }

      # Gate 3: the cooldown. A proposal that is still open suppresses a new
      # one. One that was closed unmerged was a "no": everything in it is
      # snoozed, so the lane does not ask the same question every week.
      if [[ -s "$state/open.url" ]]; then
        prev=$(<"$state/open.url")
        case "$(gh pr view "$prev" --json state -q .state 2>/dev/null)" in
          OPEN)
            echo "closure review: $prev is still open."
            exit 0
            ;;
          CLOSED)
            [[ -r "$state/open.items" ]] && snooze <"$state/open.items"
            rm -f "$state/open.url" "$state/open.items"
            ;;
          MERGED) rm -f "$state/open.url" "$state/open.items" ;;
          *)
            echo "closure review: cannot read the state of $prev, trying again next run."
            exit 0
            ;;
        esac
      fi
      # Belt and braces, for a proposal this state dir does not know about
      # (another host's, or one opened before a reinstall).
      open_heads=$(gh pr list --state open --limit 200 --json headRefName -q '.[].headRefName' 2>/dev/null) || {
        echo "closure review: cannot list open PRs, trying again next run."
        exit 0
      }
      if grep -q '^evolve/closure-' <<<"$open_heads"; then
        echo "closure review: an evolve/closure-* PR is already open."
        exit 0
      fi

      if [[ -s "$state/snoozed.tsv" ]]; then
        since=$(date -d "-${toString cfg.snoozeDays} days" +%F)
        cands=$(awk -F'\t' -v since="$since" '
          NR == FNR { if ($1 >= since) s[$2 "\t" $3] = 1; next }
          !(($1 "\t" $2) in s)' "$state/snoozed.tsv" - <<<"$cands")
      fi
      removals=$(awk -F'\t' '$1 == "remove"' <<<"$cands" | head -n ${toString maxRemovals})
      promotions=$(awk -F'\t' '$1 == "promote"' <<<"$cands" | head -n ${toString maxPromotions})
      if [[ -z "$removals$promotions" ]]; then
        echo "closure review: every candidate is snoozed."
        exit 0
      fi
      cands=$(printf '%s\n%s\n' "$removals" "$promotions" | grep .)

      # The evidence table: built here, mechanically, and carried verbatim
      # into both the prompt and the PR body.
      evidence="Host $(meta host). Window: the last $(meta days) days (since $(meta since)); the exec counter has counts for $(meta covered_days) of them, and its first day ever is $(meta first_day)."
      if [[ -n "$removals" ]]; then
        evidence+=$'\n\n'"**Never executed in the window** (explicitly installed, has something to execute, zero execs counted):"$'\n\n'
        evidence+="| Package | Kind | Defined in |"$'\n'"|---|---|---|"$'\n'
        evidence+=$(awk -F'\t' '{ printf "| `%s` | %s | `%s` (%s) |\n", $2, $3, $5, $4 }' <<<"$removals")
      fi
      if [[ -n "$promotions" ]]; then
        evidence+=$'\n\n'"**Run through comma** (not installed; at least ${toString promoteMinRuns} runs on at least ${toString promoteMinDays} days):"$'\n\n'
        evidence+="| Tool | Runs | Days |"$'\n'"|---|---|---|"$'\n'
        evidence+=$(awk -F'\t' '{ printf "| `%s` | %s | %s |\n", $2, $3, $4 }' <<<"$promotions")
      fi

      branch="evolve/closure-$(date +%F)"
      claudeos_agent_begin "reviewing what is installed"
      if ! claudeos_lane_worktree "$branch"; then
        claudeos_notify "Closure review" "Could not create a worktree for $branch. Nothing was changed."
        exit 1
      fi

      # Every way out after this point drops the worktree; only a delivered
      # or stuck proposal keeps its branch.
      abandon() {
        claudeos_lane_worktree_drop --delete-branch
        claudeos_agent_done "closure review: $1"
        echo "closure review: $1"
        [[ "''${2:-}" == quiet ]] || claudeos_notify "Closure review" "$1"
        exit 0
      }

      prompt="You are the ClaudeOS closure-review lane. This machine counts which /nix/store binaries actually execute, and which tools the owner runs ephemerally through comma (', tool'). Your job is to turn the evidence below into the SMALLEST edit of this repo's package lists that makes the installed set match what is used. You only edit files. The lane script that called you checks your diff, commits it, and opens the pull request; a human decides whether it merges.

      THE EVIDENCE:
      $evidence

      REMOVALS. For each package in the first table, find where it is listed (the 'Defined in' file, in an environment.systemPackages or home.packages list; a directory means its default.nix) and delete that one list entry, with its own trailing comment. Zero execs is evidence, not proof. LEAVE a package alone, and say why, when any of these hold:
      - It has a role that never shows up as an exec of its own binary: a library, plugin, font, icon or cursor theme, data files, a D-Bus or systemd service, a portal, a polkit agent, an input method, a kernel or firmware helper, a shell completion or integration. Obvious cases were already filtered out mechanically; you are the check for the rest.
      - Anything else in this repo refers to it: grep the whole repo for its attribute name and its binary names (keybinds, exec-once lines, scripts that call it by name through PATH, desktop entries, MCP servers, hooks, other modules' options).
      - It is there for a rare bad day rather than daily use: recovery, disk, firmware, network and hardware diagnostics. A rescue tool that was not needed for 90 days is working as intended.
      - It was added to the repo inside the window (check with: git log --format=%as -S'<name>' -- <file>), so the counter has not had a fair look at it.
      - Its entry carries a comment that says why it is there and that reason does not depend on running it.
      - You cannot find the entry, or removing it needs more than deleting one list entry.

      PROMOTIONS. For each tool in the second table, find the nixpkgs attribute that provides that binary and confirm it exists with the nixos MCP server (never from memory). Add it to the package list where its closest relatives already live (read home/shell/cli-tools.nix and modules/common/system.nix first), with a short trailing comment in the style of its neighbors. LEAVE it, and say why, if you cannot confirm the attribute, if it is unfree or insecure in a way the repo has not already accepted, or if the tool is plainly a one-project need rather than a standing one.

      RULES.
      1. Edit existing .nix files only. Create no files, delete no files.
      2. Never touch flake.nix, flake.lock, .sops.yaml, or anything under .github/, .claude/, secrets/ or modules/shared/. The lane discards the whole proposal if you do.
      3. Never commit, push, switch branches, or open a PR. You are in a worktree of your own on branch $branch; just leave your edits in place.
      4. Follow CLAUDE.md: American English, no hardcoded colors, no TODOs.
      5. Validate before you finish: nix fmt, then for each host: nix build .#nixosConfigurations.<host>.config.system.build.toplevel --dry-run (hosts: gti and transporter). If a removal breaks evaluation, something depended on it: restore it and report it as left alone.
      6. When in doubt, leave it. A missed removal costs a few megabytes until next week; a wrong one costs the owner a broken tool on the day they need it.

      YOUR FINAL OUTPUT is the 'What changed' section of the pull request, in exactly this shape and nothing else: one line per row of the evidence tables, each starting with one of
      APPLIED: remove <package> | <one-line reason it is safe>
      APPLIED: promote <tool> | <the attribute you added, and where>
      LEFT: remove <package> | <one-line reason>
      LEFT: promote <tool> | <one-line reason>"

      notes=$(claude_headless sonnet "$prompt" \
        --allowedTools 'Read,Grep,Glob,Edit,Bash(git status*),Bash(git diff*),Bash(git log*),Bash(nix build*--dry-run*),Bash(nix fmt*),Bash(hostname),mcp__nixos__*')
      if [[ -z "$notes" ]]; then
        abandon "the agent produced no result. Nothing was proposed."
      fi

      # What the agent judged and left alone stays left alone for a while.
      grep -oE '^LEFT: (remove|promote) [^ |]+' <<<"$notes" | awk '{ printf "%s\t%s\n", $2, $3 }' | snooze

      # ---- from here on the lane, not the agent, decides what ships ----
      nix fmt >/dev/null 2>&1 || true
      mapfile -t changed < <(git diff --name-only HEAD)
      untracked=$(git ls-files --others --exclude-standard)
      if [[ ''${#changed[@]} -eq 0 && -z "$untracked" ]]; then
        abandon "the agent reviewed the candidates and left them all in place." quiet
      fi
      if [[ -n "$untracked" ]]; then
        abandon "the agent created files ($(head -n 1 <<<"$untracked")). The proposal was discarded."
      fi
      for f in "''${changed[@]}"; do
        case "$f" in
          flake.nix | flake.lock | .sops.yaml | .github/* | .claude/* | secrets/* | modules/shared/*)
            abandon "the agent touched a protected path ($f). The proposal was discarded."
            ;;
          *.nix) ;;
          *)
            abandon "the agent touched a file that is not Nix ($f). The proposal was discarded."
            ;;
        esac
      done
      for host_dir in hosts/*/; do
        host="''${host_dir#hosts/}"
        host="''${host%/}"
        if ! nix build ".#nixosConfigurations.$host.config.system.build.toplevel" --dry-run >/dev/null 2>"$state/validate.err"; then
          abandon "the proposal does not evaluate for $host (see $state/validate.err). It was discarded."
        fi
      done

      body="$state/pr-body.md"
      {
        printf 'The closure-review lane proposes this from what actually ran on this machine. It is a proposal: the lane never merges, lands or switches anything.\n\n'
        printf '## Evidence\n\n%s\n\n' "$evidence"
        printf '## What changed\n\n'
        sed -n 's/^\(APPLIED\|LEFT\): /- **\1** /p' <<<"$notes"
        printf '\n## If something here should stay\n\n'
        printf -- '- Drop its hunk from this PR, or close the PR: everything in a closed proposal is left alone for %s days.\n' "${toString cfg.snoozeDays}"
        printf -- '- To keep a package for good, add its name to claude-os.closureUsage.keep.\n\n'
        printf 'Authored by the closure-review lane (modules/apps/closure-usage.nix). The exec counts and the comma log hold names only and stay on the machine.\n'
      } >"$body"

      git add -- "''${changed[@]}"
      if ! git commit -q -m "evolve: closure review $(date +%F)" \
        -m "Proposed by the closure-review lane from exec counts and the comma log; the evidence is in the pull request."; then
        abandon "could not commit the proposal. It was discarded."
      fi

      stuck() {
        claudeos_lane_worktree_drop
        claudeos_agent_done "closure review ready, not delivered: $1"
        claudeos_lane_card closure-review "Closure review ready, not delivered" "" normal \
          "Committed on $branch, but $1."$'\n\n'"Finish it: git push -u origin $branch && gh pr create --base main --head $branch --title 'evolve: closure review' --body-file $body"
        exit 0
      }
      git push -q -u origin "$branch" 2>"$state/push.err" || stuck "the push failed (see $state/push.err)"
      url=$(gh pr create --base main --head "$branch" \
        --title "evolve: closure review $(date +%F)" --body-file "$body" 2>"$state/push.err" | grep -oE 'https://[^ ]+' | tail -n 1)
      [[ -n "$url" ]] || stuck "the pull request could not be opened (see $state/push.err)"

      # Remember the proposal: while it is open it is the cooldown, and if it
      # is closed unmerged its contents are snoozed.
      printf '%s\n' "$url" >"$state/open.url"
      cut -f1,2 <<<"$cands" >"$state/open.items"

      claudeos_lane_worktree_drop
      summary="$(grep -c '^APPLIED: remove ' <<<"$notes") removal(s) and $(grep -c '^APPLIED: promote ' <<<"$notes") addition(s) proposed from what actually ran."
      claudeos_agent_done "closure review: $summary" "$url"
      claudeos_lane_card closure-review "Closure review" "" low "$summary" "$url" "Open the PR"
    '';
  };
in
{
  options.claude-os.closureUsage = {
    enable = lib.mkEnableOption "use-driven closure: count what executes, and propose removing what never does";

    keep = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "gparted" ];
      description = ''
        Package names (as `claudeos-closure-report` prints them) that are never
        offered for removal, however long they go without running.
      '';
    };

    unusedDays = lib.mkOption {
      type = lib.types.ints.between 1 120;
      default = 90;
      description = ''
        A package counts as unused when nothing has executed it in this many
        days. The exec counter keeps 120 days of history, so that is the ceiling.
      '';
    };

    minDataDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "The review lane does nothing until the exec counter has this many days of counts.";
    };

    snoozeDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      description = ''
        How long a candidate is left alone after the review agent judged it
        should stay, or after a proposal containing it was closed unmerged.
      '';
    };

    review.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether this host runs the weekly review lane. The counter, the comma
        log and the report stay on either way. The package lists are shared
        between hosts but the evidence is one host's: turn this off on a
        machine whose use does not represent the fleet (a testbed), or it
        will propose dropping whatever that one machine never ran.
      '';
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "Sun *-*-* 10:30:00";
      description = "systemd OnCalendar expression for the weekly review lane.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        systemd.services.claudeos-exec-counter = {
          description = "ClaudeOS exec counter (which store binaries actually run)";
          wantedBy = [ "multi-user.target" ];
          after = [ "sys-kernel-tracing.mount" ];
          path = [
            pkgs.gawk
            pkgs.coreutils
            pkgs.findutils
            pkgs.bash # `sh`, for the aggregator's path resolver and /proc scan
          ];
          # Three tries, then a dead unit that the health check reports. A
          # counter that silently stopped would make everything look unused.
          unitConfig = {
            StartLimitIntervalSec = 600;
            StartLimitBurst = 3;
          };
          serviceConfig = {
            ExecStart = execCounter;
            Restart = "on-failure";
            RestartSec = 30;
            KillMode = "mixed";
            TimeoutStopSec = 20;
            Nice = 10;

            # Day files are root-written and readable by local users (the
            # report runs as the user), not by the world.
            StateDirectory = "claudeos-exec";
            StateDirectoryMode = "0750";
            Group = "users";
            UMask = "0027";

            # Sandboxing. tracefs is plain root-owned files, so being root is
            # all the tracing needs: the one capability left is
            # CAP_SYS_PTRACE, which lets the aggregator read other users'
            # /proc/PID/exe for the running-process scan. The unit gets no
            # network, no devices, no home directories, and a read-only
            # system in which only its state directory and tracefs are
            # writable.
            CapabilityBoundingSet = [ "CAP_SYS_PTRACE" ];
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            # ProtectKernelTunables would do this in one line, but it makes
            # all of /sys read-only with no way to carve tracefs back out
            # (ReadWritePaths does not override it; the VM test hit exactly
            # that). So the same paths are listed by hand, minus tracefs.
            ReadOnlyPaths = [
              "/sys"
              "/proc/sys"
              "-/proc/sysrq-trigger"
              "-/proc/acpi"
              "-/proc/fs"
              "-/proc/irq"
            ];
            ReadWritePaths = [ "/sys/kernel/tracing" ];
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            PrivateNetwork = true;
            IPAddressDeny = "any";
            RestrictAddressFamilies = "none";
            ProtectClock = true;
            ProtectHostname = true;
            ProtectControlGroups = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            RestrictNamespaces = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            LockPersonality = true;
            SystemCallArchitectures = "native";
            SystemCallFilter = [ "@system-service" ];
          };
        };

        environment.systemPackages = [
          reportBin
        ]
        # Shadows the `,` and `comma` that programs.nix-index-database.comma
        # installs; everything else that package ships stays linked.
        ++ lib.optional (config.programs.nix-index-database.comma.enable or false) (lib.hiPrio commaLogged);
      }

      (lib.mkIf cfg.review.enable {
        systemd.user.services.claudeos-closure-review = {
          description = "ClaudeOS closure review (propose dropping what never ran)";
          unitConfig.ConditionACPower = true;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = reviewScript;
            TimeoutStartSec = "40min";
            SyslogIdentifier = "claudeos-closure-review";
          };
        };

        systemd.user.timers.claudeos-closure-review = {
          description = "Weekly ClaudeOS closure review";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = cfg.schedule;
            Persistent = true;
            RandomizedDelaySec = "15min";
          };
        };
      })

      # home.packages lives inside home-manager's own module evaluation, so
      # the same "which file defined this" question is asked there and the
      # answer handed out through an internal option.
      (lib.optionalAttrs (options ? home-manager) {
        home-manager.sharedModules = [
          (
            { options, ... }:
            {
              options.claudeos-closure.explicitPackages = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                internal = true;
                readOnly = true;
                default = explicitFrom "home" options.home.packages.definitionsWithLocations;
                description = "home.packages entries defined in this repo's own files (for claudeos-closure-report).";
              };
            }
          )
        ];
      })
    ]
  );
}
