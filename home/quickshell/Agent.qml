pragma Singleton
// Agent.qml — "what is ClaudeOS doing to itself right now?" signal for the island.
// The protocol (writer helpers in lib/claude-script.nix: claudeos_agent_begin):
// automations drop a per-process file into $XDG_RUNTIME_DIR/claudeos-agent.d/
// whose first line is the activity phrase — "healing …", "preparing the morning
// desk" — and the island's agent face shows the newest one, prefixed
// "N lanes ·" when several run. Files older than 60 min are
// ignored (a killed -9 writer can't pulse forever). The legacy single marker
// file $XDG_RUNTIME_DIR/claudeos-agent still works for quick manual use, and
// rebuilds are detected by process as a fallback so plain `nixos-rebuild`/`nh`
// runs pulse too.
//
// Markers are event-driven (DirWatch). A process starting has no such event,
// so the rebuild check is what sets the 5 s backup tick, and it reads
// /proc/*/comm with one grep. It was four pgreps every 2.5 s, which with the
// rest of the old probe cost about 14% of a core all day (2026-12-19).
//
// Matched by process name (the full comm), not cmdline: a cmdline match
// would also fire on any shell command that merely mentions "nixos-rebuild"
// (e.g. a monitoring loop — or this probe itself), pinning the pulse on.
// NB: comm is kernel-truncated to 15 chars, and nixos-rebuild-ng's wrapper
// shows as ".nixos-rebuild-" — hence the regex, not a literal name.
//
// Interactive Claude Code sessions are NOT in here since 2026-11-08: their
// per-prompt marker hooks were retired and Sessions.qml reads the app's own
// ~/.claude/sessions/<pid>.json instead. This file is for headless lanes.
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: root

    // What the machine is doing, e.g. "rebuilding" / "healing" — "" when idle.
    property string activity: ""
    readonly property bool active: activity !== ""
    // WHO is working: one id per live agent (a marker file's name, or
    // "marker" / "rebuild"), sorted. Sonic diffs it so each session's turn
    // starts and finishes audibly even while others keep the machine busy.
    property var agents: []
    property var pending: []

    // One read prints, then QML picks (commit):
    //   #<mtime>\t<name>\t<phrase>   per live marker file
    //   =<phrase>                    the legacy single marker
    //   %                            a rebuild is running
    //   @                            end of read; commits the batch
    // The .json sidecars are Presence.qml's and are skipped here. They are
    // written just after the plain marker, so including them made the newest
    // "phrase" a line of raw JSON until the lane's first Claude call.
    Process {
        id: probe
        command: [
            "sh",
            "-c",
            `
            d="$XDG_RUNTIME_DIR/claudeos-agent.d"
            m="$XDG_RUNTIME_DIR/claudeos-agent"
            [ -d "$d" ] && find "$d" -maxdepth 1 -type f ! -name '*.json' -mmin -60 -printf '#%T@\\t%f\\t' -exec sh -c 'IFS= read -r a < "$1"; printf "%s\\n" "$a"' _ {} \\; 2>/dev/null
            [ -e "$m" ] && { IFS= read -r a < "$m"; printf '=%s\\n' "$a"; }
            grep -qsxE 'nh|[.]?nixos-rebuild.*' /proc/[0-9]*/comm && echo '%'
            echo '@'
            `
        ]
        stdout: SplitParser {
            onRead: line => {
                const t = line.trim();
                if (t === "@")
                    root.commit();
                else if (t !== "")
                    root.pending.push(t);
            }
        }
    }

    function commit() {
        const lines = root.pending;
        root.pending = [];
        const ids = [];
        let newest = -1;
        let phrase = "";
        let legacy = "";
        let rebuild = false;
        for (let i = 0; i < lines.length; i++) {
            const kind = lines[i].charAt(0);
            const rest = lines[i].slice(1);
            if (kind === "#") {
                const f = rest.split("\t");
                ids.push(f[1]);
                if (Number(f[0]) > newest) {
                    newest = Number(f[0]);
                    phrase = f.slice(2).join(" ") || "working";
                }
            } else if (kind === "=") {
                ids.push("marker");
                legacy = rest || "working";
            } else if (kind === "%") {
                ids.push("rebuild");
                rebuild = true;
            }
        }
        root.activity = phrase || legacy || (rebuild ? "rebuilding" : "");
        ids.sort();
        if (ids.join("\n") !== root.agents.join("\n"))
            root.agents = ids;
    }

    DirWatch {
        path: Quickshell.env("XDG_RUNTIME_DIR") + "/claudeos-agent.d"
        reader: probe
        backup: 5000
    }
}
