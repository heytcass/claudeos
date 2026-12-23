# modules/apps/focus-watch.nix — focus time: which app has the keyboard, and
# for how long.
#
# Started 2026-12-23 as the evidence for the app-mix question ("is this the
# right set of apps, now that most of the day is spent in the Claude app?").
# The exec counter (closure-usage.nix) says what was launched and the friction
# collector says where new windows get put; neither says where the time goes
# or how the owner moves between apps. Two pieces:
#
#   claudeos-focus-watch    user service. Listens on Hyprland's event socket
#                           and writes one row per stretch of focus: start
#                           (epoch), seconds, window class. Class names only:
#                           the title in the event is dropped before anything
#                           is stored. Time under the lock screen and across a
#                           suspend is not counted.
#   claudeos-focus-report   time, share and visits per app, and the switches
#                           made most often. No model call.
#
# Local only, never in the repo: $XDG_STATE_HOME/claudeos/focus/spans.tsv,
# mode 700 directory, 60-day retention. Known limit: time between walking away
# and the lock screen starting is counted for the app left in focus.
{
  lib,
  config,
  pkgs,
  ...
}:

let
  cfg = config.claude-os.focusWatch;
  claudeLib = import ../../lib/claude-script.nix { inherit pkgs lib; };

  watchScript = claudeLib.mkClaudeScript {
    name = "claudeos-focus-watch";
    runtimeInputs = [
      pkgs.socat
      pkgs.jq
      pkgs.procps
    ];
    text = ''
      KEEP_DAYS=60
      # How often to look for the lock screen and for a suspend, when no
      # focus event arrives. A wall-clock jump of more than three beats
      # between two looks means the machine slept.
      BEAT_SECS=30

      log_dir="$STATE_DIR/focus"
      log="$log_dir/spans.tsv"

      # The session's own signature when the unit inherited it, else the
      # newest instance with a live event socket. No socket means no Hyprland
      # session: nothing to observe, and not a failure.
      rt="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      sig="''${HYPRLAND_INSTANCE_SIGNATURE:-}"
      if [[ -z "$sig" || ! -S "$rt/hypr/$sig/.socket2.sock" ]]; then
        newest=""
        for d in "$rt"/hypr/*/; do
          [[ -S "$d.socket2.sock" ]] || continue
          [[ -z "$newest" || "$d" -nt "$newest" ]] && newest="$d"
        done
        sig=$(basename "$newest" 2>/dev/null)
      fi
      sock="$rt/hypr/$sig/.socket2.sock"
      [[ -n "$sig" && -S "$sock" ]] || exit 0
      export HYPRLAND_INSTANCE_SIGNATURE="$sig"

      mkdir -p "$log_dir"
      chmod 700 "$log_dir"
      if [[ -s "$log" ]]; then
        awk -F'\t' -v cut="$(date -d "-$KEEP_DAYS days" +%s)" '$1 >= cut' "$log" >"$log.tmp" &&
          mv "$log.tmp" "$log"
      fi

      locked() { pgrep -x hyprlock >/dev/null 2>&1; }
      focused_class() {
        if locked; then
          echo ""
        else
          hyprctl activewindow -j 2>/dev/null | jq -r '.class // empty' 2>/dev/null || echo ""
        fi
      }

      cur=""
      start=0
      # Close the open stretch at epoch $1. Stretches under a second are
      # focus passing through a window, not use of it.
      flush() {
        if [[ -n "$cur" ]] && [ $(($1 - start)) -ge 1 ]; then
          printf '%s\t%s\t%s\n' "$start" "$(($1 - start))" "$cur" >>"$log"
        fi
        cur=""
      }
      trap 'flush "$(date +%s)"' EXIT

      last=$(date +%s)
      cur=$(focused_class)
      start=$last

      exec 3< <(socat -u "UNIX-CONNECT:$sock" - 2>/dev/null)
      while true; do
        rc=0
        IFS= read -r -t "$BEAT_SECS" line <&3 || rc=$?
        now=$(date +%s)

        # The machine slept between two looks: the stretch ended at the last
        # look, not now.
        if [ $((now - last)) -gt $((BEAT_SECS * 3)) ]; then
          flush "$last"
        fi
        last=$now

        if [ "$rc" -eq 0 ]; then
          case "$line" in
            # activewindow>>CLASS,TITLE — the title is never kept.
            "activewindow>>"*)
              cls="''${line#activewindow>>}"
              cls="''${cls%%,*}"
              line=""
              if locked; then cls=""; fi
              if [[ "$cls" != "$cur" ]]; then
                flush "$now"
                cur="$cls"
                start=$now
              fi
              ;;
          esac
          line=""
        elif [ "$rc" -gt 128 ]; then
          # No event for a beat: check the lock screen, and pick the focused
          # window back up after an unlock or a resume.
          if locked; then
            flush "$now"
          elif [[ -z "$cur" ]]; then
            cur=$(focused_class)
            start=$now
          fi
        else
          # The event socket closed: Hyprland is gone.
          break
        fi
      done
      exit 0
    '';
  };

  report = claudeLib.mkClaudeScriptBin {
    name = "claudeos-focus-report";
    runtimeInputs = [ pkgs.gawk ];
    text = ''
      days=7
      while [ $# -gt 0 ]; do
        case "$1" in
          --days)
            days="''${2:?--days needs a number}"
            shift 2
            ;;
          -h | --help)
            echo "usage: claudeos-focus-report [--days N]"
            echo "Time, share and visits per app, and the most frequent switches. Local data, no model call."
            exit 0
            ;;
          *)
            echo "claudeos-focus-report: unknown argument: $1" >&2
            exit 2
            ;;
        esac
      done

      log="$STATE_DIR/focus/spans.tsv"
      if [[ ! -s "$log" ]]; then
        echo "No focus data yet ($log). Is claudeos-focus-watch running?"
        exit 0
      fi

      gawk -F'\t' -v cut="$(date -d "-$days days" +%s)" -v days="$days" '
        function hm(s) { return sprintf("%d:%02d", s / 3600, (s % 3600) / 60) }
        $1 >= cut {
          secs[$3] += $2; visits[$3]++; total += $2
          day[strftime("%F", $1)] = 1
          # A switch: this stretch began within two seconds of the last ending.
          if (prev != "" && $1 - prev_end <= 2 && prev != $3) sw[prev " -> " $3]++
          prev = $3; prev_end = $1 + $2
        }
        END {
          if (total == 0) { print "No focus data in the last " days " days."; exit }
          n = 0; for (d in day) n++
          printf "Focus time, last %d days (%d with data, %s total)\n\n", days, n, hm(total)
          printf "%-8s %-6s %-7s %-8s %s\n", "TIME", "SHARE", "VISITS", "AVG", "APP"
          PROCINFO["sorted_in"] = "@val_num_desc"
          for (c in secs)
            printf "%-8s %-6s %-7d %-8s %s\n", hm(secs[c]), sprintf("%d%%", 100 * secs[c] / total), visits[c], sprintf("%ds", secs[c] / visits[c]), c
          print "\nMost frequent switches"
          i = 0
          for (k in sw) { printf "%-6d %s\n", sw[k], k; if (++i >= 12) break }
        }' "$log"
    '';
  };
in
{
  options.claude-os.focusWatch = {
    enable = lib.mkEnableOption "focus-time recording: which app has focus and for how long (class names only, local)";
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ report ];

    # Only where there is a Hyprland session to listen to.
    systemd.user.services.claudeos-focus-watch = lib.mkIf config.claude-os.hyprland.enable {
      description = "ClaudeOS focus watch: record which app has focus and for how long";
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        ExecStart = toString watchScript;
        Restart = "on-failure";
        RestartSec = 10;
        SyslogIdentifier = "claudeos-focus-watch";
      };
    };
  };
}
