pragma Singleton
// The pragma must stay on line 1, above every comment (see Contexts.qml).
// ClaudeLimits.qml — how much of the Claude subscription's budget is spent,
// one probe for the whole shell. ClaudeWidget (one per monitor's right pill)
// draws it as the usage ring and the Screensaver as a tile; before this the
// probe lived inside ClaudeWidget, so every monitor polled the API itself and
// nothing else could read the result (same move as Health.qml).
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: root

    // -1 = unknown/absent. `scoped` is the per-model weekly limit (e.g. a
    // preview model's allowance) — present only when the account has one.
    property int session: -1
    property int weekly: -1
    property int scoped: -1
    property string sessionReset: ""
    property string weeklyReset: ""
    property string scopedReset: ""

    // The probe rides on an OAuth access token we can only *read*
    // (~/.claude/.credentials.json) — Claude Code refreshes it, we do not. So
    // an expired token is a routine state, not an error, and it must not read
    // the same as "you have no usage data".
    property bool stale: false

    readonly property bool known: session >= 0 || weekly >= 0
    // The binding constraint — whichever limit runs out first.
    readonly property int maxPct: Math.max(session, weekly, scoped)

    function clear() {
        root.session = -1;
        root.weekly = -1;
        root.scoped = -1;
        root.stale = false;
    }

    Process {
        id: probe
        command: [
            "sh",
            "-c",
            "TOKEN=$(jq -r '.claudeAiOauth.accessToken // empty' \"$HOME/.claude/.credentials.json\" 2>/dev/null); " + "if [ -z \"$TOKEN\" ]; then echo @; exit 0; fi; " + "OUT=$(curl -sf -m 10 -H \"Authorization: Bearer $TOKEN\" -H 'anthropic-beta: oauth-2025-04-20' https://api.anthropic.com/api/oauth/usage 2>/dev/null | jq -c '{s: ([.limits[] | select(.kind==\"session\")][0].percent // -1), w: ([.limits[] | select(.kind==\"weekly_all\")][0].percent // -1), f: ([.limits[] | select(.kind==\"weekly_scoped\")][0].percent // -1), sr: ([.limits[] | select(.kind==\"session\")][0].resets_at // \"\"), wr: ([.limits[] | select(.kind==\"weekly_all\")][0].resets_at // \"\"), fr: ([.limits[] | select(.kind==\"weekly_scoped\")][0].resets_at // \"\")}' 2>/dev/null); " + "echo \"@$OUT\""
        ]
        stdout: SplitParser {
            onRead: line => {
                const t = line.trim();
                if (!t.startsWith("@"))
                    return;
                const body = t.slice(1).trim();
                // Bare sentinel: no token, an expired one, or an unreachable
                // API. Keep the last reading rather than wiping it — these are
                // 5-minute polls against multi-hour and weekly budgets, so the
                // previous numbers stay broadly true, and a dimmed stale ring
                // tells you more than an absent one. Wiping is what made an
                // expired token look identical to the pre-merge status widget.
                if (body === "") {
                    if (root.known)
                        root.stale = true;
                    else
                        root.clear();
                    return;
                }
                let d = null;
                try {
                    d = JSON.parse(body);
                } catch (e) {
                    root.clear();
                    return;
                }
                root.session = d.s;
                root.weekly = d.w;
                root.scoped = d.f;
                root.sessionReset = d.sr;
                root.weeklyReset = d.wr;
                root.scopedReset = d.fr;
                root.stale = false;
            }
        }
    }
    Timer {
        interval: 300000 // 5 min — one HTTPS request, nothing polls an LLM
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: probe.running = true
    }
}
