// Screensaver.qml — what the screens show once nobody has touched the seat
// for a few minutes: the time, the weather, and what Claude is doing.
//
// It is a screensaver, not a lock. hypridle still locks at 5 minutes and
// blanks at 10 (home/hyprland.nix), and hyprlock then covers this. But the
// bar's Caffeine hold blocks both for as long as a Claude session or a lane
// is working, which is exactly when you have stepped back and want to see
// from across the room whether anything is still moving or waiting on you.
// So in practice this stays up for the length of the work and gives way to
// the lock once everything has finished.
//
// Layout: the monitor that had focus when it appeared shows the whole
// dashboard (clock and weather left, sessions right, a row of tiles below).
// Every other monitor shows only the clock, so the session list is not
// repeated around the desk.
//
// Nothing here animates continuously. Away.qml exists because ambient motion
// with nobody watching cost ~42% of a core; this surface is only ever shown
// to an empty seat, so it redraws when its data changes and otherwise once a
// minute (the clock, plus a few pixels of drift so no pixel holds one image
// for hours).
//
// It stays out of the way of anything you are watching: it does not appear
// over a fullscreen window, while another app holds an idle inhibitor (mpv),
// or while the manual caffeine hold (SUPER+I) is on.
//
// `qs ipc call screensaver open` raises it now (any key or click dismisses),
// which is also how to look at it while changing it.
import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.UPower

Scope {
    id: root

    // Raised by hand (IPC) rather than by idleness.
    property bool forced: false
    // Set by a key or click that lands before the idle monitor notices the
    // input, so the surface goes at once instead of a frame later.
    property bool dismissed: false

    readonly property bool blocked: Caffeine.manual || Caffeine.appHolders.length > 0 || Notifications.fullscreenActive
    readonly property bool shown: forced || (monitor.isIdle && !blocked && !dismissed)

    // The monitor that gets the full dashboard; latched as the surface appears.
    property string primary: ""

    // Sessions idle for longer than this drop off the list.
    readonly property int idleKeep: 30 * 60000
    readonly property int maxRows: 6

    // Like Away.qml it ignores idle inhibitors: Caffeine holds one for every
    // busy session, which is the very case this surface is for. Longer than
    // Away's 120 s, so the scenery has already stopped when this appears.
    IdleMonitor {
        id: monitor
        enabled: true
        timeout: 180
        respectInhibitors: false
        onIsIdleChanged: if (!isIdle) {
            root.dismissed = false;
            root.forced = false;
        }
    }

    IpcHandler {
        target: "screensaver"
        function open(): void {
            root.forced = true;
        }
        function close(): void {
            root.forced = false;
        }
    }

    function wake() {
        root.forced = false;
        // Only while idle: the monitor's resume edge clears it again. Set
        // outside that window it would stick and suppress the next showing.
        if (monitor.isIdle)
            root.dismissed = true;
    }

    onShownChanged: {
        if (!shown)
            return;
        root.primary = Hyprland.focusedMonitor?.name ?? "";
        root.step = 0;
        HomeAssistant.refresh(300000);
        root.recompute();
    }

    SystemClock {
        id: clock
        precision: SystemClock.Minutes
        enabled: root.shown
        onDateChanged: {
            root.recompute();
            root.step = (root.step + 1) % root.drift.length;
        }
    }

    // "8:34": the island's 12-hour clock without its AM/PM, which at this size
    // would be the second-largest thing on the screen and says nothing the
    // room's daylight does not.
    readonly property string timeText: Qt.formatDateTime(clock.date, "h:mm AP").split(" ")[0]

    // Drift: where the content sits this minute, in design pixels.
    property int step: 0
    readonly property var drift: [[0, 0], [6, 3], [3, 7], [-4, 5], [-7, -2], [-2, -6], [5, -4]]

    // --- the session list ---------------------------------------------------
    // Sessions.live is replaced wholesale every 2.5 s. Binding a Repeater to
    // it would rebuild every row (and repaint the screen) at that rate, so
    // the rows are rebuilt here as plain display strings and only assigned
    // when the text actually differs.
    property var rows: []
    property int more: 0
    property string summary: ""
    property string _rowsKey: ""

    function age(since) {
        const m = Math.floor(Math.max(0, Date.now() - since) / 60000);
        if (m < 1)
            return "now";
        if (m < 60)
            return m + "m";
        return Math.floor(m / 60) + "h " + (m % 60) + "m";
    }

    function rank(status) {
        return status === "waiting" ? 0 : status === "busy" ? 1 : 2;
    }

    // The project a session is in: its folder's name, or for a session in a
    // worktree (<repo>/.claude/worktrees/<name>) the repo's, since the
    // worktree name only repeats the session title.
    function where(cwd) {
        const path = (cwd ?? "").split("/.claude/worktrees/")[0];
        const parts = path.split("/").filter(p => p !== "");
        return parts.length > 0 ? parts[parts.length - 1] : "";
    }

    function describe(s) {
        const place = root.where(s.cwd);
        if (s.status === "waiting")
            return s.waitingFor !== "" ? "Waiting: " + s.waitingFor : "Waiting on you";
        const what = s.status === "busy" ? "Working" : "Idle";
        return place !== "" ? what + " · " + place : what;
    }

    function recompute() {
        if (!root.shown)
            return;
        const now = Date.now();
        const keep = Sessions.live.filter(s => s.status !== "idle" || now - s.since < root.idleKeep);
        // Needs you first, then working (longest-running first), then idle
        // (most recently finished first).
        keep.sort((a, b) => {
            const ra = root.rank(a.status);
            const rb = root.rank(b.status);
            if (ra !== rb)
                return ra - rb;
            return ra === 2 ? b.since - a.since : a.since - b.since;
        });
        const list = keep.slice(0, root.maxRows).map(s => ({
                    name: s.name,
                    sub: root.describe(s),
                    age: root.age(s.since),
                    status: s.status
                }));
        const key = JSON.stringify(list);
        if (key !== root._rowsKey) {
            root._rowsKey = key;
            root.rows = list;
        }
        root.more = Math.max(0, keep.length - root.maxRows);
        const busy = keep.filter(s => s.status === "busy").length;
        const waiting = keep.filter(s => s.status === "waiting").length;
        const bits = [];
        if (busy > 0)
            bits.push(busy + " working");
        if (waiting > 0)
            bits.push(waiting + (waiting === 1 ? " needs you" : " need you"));
        root.summary = bits.length > 0 ? bits.join(" · ") : "Nothing running";
    }

    Connections {
        target: Sessions
        function onLiveChanged() {
            root.recompute();
        }
    }

    // --- weather and home, as display strings --------------------------------
    function deg(v) {
        return v === null || v === undefined ? "" : Math.round(v) + "°";
    }

    readonly property bool hasWeather: HomeAssistant.ok && HomeAssistant.temperature !== null
    readonly property string todayLine: {
        const f = HomeAssistant.forecast;
        if (f.length < 1 || typeof f[0].hi !== "number")
            return "";
        return typeof f[0].lo === "number" ? "High " + root.deg(f[0].hi) + " · low " + root.deg(f[0].lo) : "High " + root.deg(f[0].hi);
    }
    readonly property string tomorrowLine: {
        const f = HomeAssistant.forecast;
        if (f.length < 2)
            return "";
        const words = HomeAssistant.conditionText(f[1].c);
        const hi = typeof f[1].hi === "number" ? root.deg(f[1].hi) : "";
        return "Tomorrow: " + [words.toLowerCase(), hi].filter(x => x !== "").join(", ");
    }

    readonly property bool hasHome: HomeAssistant.ok && HomeAssistant.inside !== null
    readonly property string homeNote: {
        const bits = [];
        const h = HomeAssistant.hvac;
        if (h === "heating" || h === "cooling")
            bits.push(h === "heating" ? "Heating" : "Cooling");
        if (HomeAssistant.locks > 0)
            bits.push(HomeAssistant.unlocked > 0 ? HomeAssistant.unlocked + " unlocked" : "Locked");
        bits.push(HomeAssistant.lightsOn === 0 ? "Lights off" : HomeAssistant.lightsOn + (HomeAssistant.lightsOn === 1 ? " light on" : " lights on"));
        return bits.join(" · ");
    }

    readonly property string usageNote: {
        if (!ClaudeLimits.known)
            return "No reading";
        if (ClaudeLimits.stale)
            return "Last known";
        const top = ClaudeLimits.maxPct;
        return top === ClaudeLimits.session ? "This session" : top === ClaudeLimits.weekly ? "This week" : "Model limit, this week";
    }

    readonly property var battery: UPower.displayDevice

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: win

            required property var modelData
            screen: modelData

            readonly property bool full: root.primary === "" || modelData.name === root.primary
            // Everything is laid out for a 1280 × 720 screen and scaled to
            // this one, so a 4K monitor and the laptop panel read the same.
            readonly property real s: Math.min(width / 1280, height / 720)
            function px(n) {
                return Math.round(n * win.s);
            }

            visible: root.shown
            anchors {
                top: true
                bottom: true
                left: true
                right: true
            }
            exclusionMode: ExclusionMode.Ignore
            WlrLayershell.layer: WlrLayer.Overlay
            // Not `quickshell`: the shell-glass layer rule would blur behind it.
            WlrLayershell.namespace: "claudeos-screensaver"
            // Swallow the key that wakes the screen, so it does not also land
            // in whatever window has focus underneath.
            WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
            color: Theme.base00

            // The pointer is resting on this surface when it appears, and a
            // fresh surface gets an enter/motion event for it. Ignore input
            // until that has passed, and only count real movement after.
            property bool armed: false
            property real px0: -1
            property real py0: -1
            onVisibleChanged: {
                armed = false;
                px0 = -1;
                if (visible)
                    arm.restart();
            }
            Timer {
                id: arm
                interval: 700
                onTriggered: win.armed = true
            }

            Item {
                anchors.fill: parent
                focus: true
                Keys.onPressed: event => {
                    event.accepted = true;
                    root.wake();
                }
            }
            MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                acceptedButtons: Qt.AllButtons
                cursorShape: Qt.BlankCursor
                onPressed: root.wake()
                onWheel: root.wake()
                onPositionChanged: mouse => {
                    if (!win.armed)
                        return;
                    if (win.px0 < 0) {
                        win.px0 = mouse.x;
                        win.py0 = mouse.y;
                        return;
                    }
                    if (Math.abs(mouse.x - win.px0) + Math.abs(mouse.y - win.py0) > 24)
                        root.wake();
                }
            }

            // --- the other monitors: only the time ---------------------------
            Column {
                visible: !win.full
                anchors.centerIn: parent
                anchors.horizontalCenterOffset: win.px(root.drift[root.step][0])
                anchors.verticalCenterOffset: win.px(root.drift[root.step][1])
                spacing: win.px(10)
                Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: root.timeText
                    color: Theme.text
                    font.family: Theme.fontSans
                    font.weight: Font.Medium
                    font.pixelSize: win.px(150)
                }
                Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: Qt.formatDateTime(clock.date, "dddd, MMMM d")
                    color: Theme.subtext
                    font.family: Theme.fontSans
                    font.pixelSize: win.px(24)
                }
            }

            // --- the dashboard ------------------------------------------------
            ColumnLayout {
                visible: win.full
                anchors.fill: parent
                anchors.leftMargin: win.px(72 + root.drift[root.step][0])
                anchors.rightMargin: win.px(72 - root.drift[root.step][0])
                anchors.topMargin: win.px(56 + root.drift[root.step][1])
                anchors.bottomMargin: win.px(48 - root.drift[root.step][1])
                spacing: win.px(32)

                RowLayout {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    spacing: win.px(56)

                    // Left: time, date, weather.
                    ColumnLayout {
                        Layout.preferredWidth: win.px(440)
                        Layout.maximumWidth: win.px(440)
                        Layout.alignment: Qt.AlignVCenter
                        spacing: 0

                        Text {
                            text: root.timeText
                            color: Theme.text
                            font.family: Theme.fontSans
                            font.weight: Font.Medium
                            font.pixelSize: win.px(132)
                            // Trim the font's own headroom so the block
                            // centres on the digits, not on the line box.
                            lineHeight: 0.92
                        }
                        Text {
                            Layout.topMargin: win.px(6)
                            text: Qt.formatDateTime(clock.date, "dddd, MMMM d")
                            color: Theme.subtext
                            font.family: Theme.fontSans
                            font.pixelSize: win.px(26)
                        }

                        RowLayout {
                            visible: root.hasWeather
                            Layout.topMargin: win.px(36)
                            spacing: win.px(20)

                            Text {
                                text: root.deg(HomeAssistant.temperature)
                                color: Theme.text
                                font.family: Theme.fontSans
                                font.weight: Font.Medium
                                font.pixelSize: win.px(52)
                            }
                            Rectangle {
                                implicitHeight: win.px(64)
                                implicitWidth: Math.max(1, win.px(1))
                                color: Theme.surface
                            }
                            ColumnLayout {
                                spacing: win.px(3)
                                Text {
                                    text: HomeAssistant.conditionText(HomeAssistant.condition)
                                    visible: text !== ""
                                    color: Theme.text
                                    font.family: Theme.fontSans
                                    font.pixelSize: win.px(20)
                                }
                                Text {
                                    text: root.todayLine
                                    visible: text !== ""
                                    color: Theme.subtext
                                    font.family: Theme.fontSans
                                    font.pixelSize: win.px(17)
                                }
                                Text {
                                    text: root.tomorrowLine
                                    visible: text !== ""
                                    color: Theme.muted
                                    font.family: Theme.fontSans
                                    font.pixelSize: win.px(17)
                                }
                            }
                        }
                    }

                    // Right: the sessions.
                    ColumnLayout {
                        Layout.fillWidth: true
                        Layout.alignment: Qt.AlignVCenter
                        spacing: win.px(8)

                        RowLayout {
                            Layout.fillWidth: true
                            Layout.bottomMargin: win.px(6)
                            Text {
                                text: "Claude sessions"
                                color: Theme.text
                                font.family: Theme.fontSans
                                font.weight: Font.Medium
                                font.pixelSize: win.px(20)
                            }
                            Item {
                                Layout.fillWidth: true
                            }
                            Text {
                                text: root.summary
                                color: Theme.muted
                                font.family: Theme.fontSans
                                font.pixelSize: win.px(17)
                            }
                        }

                        Repeater {
                            model: root.rows
                            delegate: Rectangle {
                                id: row
                                required property var modelData
                                readonly property bool waiting: modelData.status === "waiting"
                                readonly property bool busy: modelData.status === "busy"

                                Layout.fillWidth: true
                                implicitHeight: win.px(58)
                                radius: win.px(10)
                                color: waiting ? Theme.surface : busy ? Theme.bg : "transparent"
                                border.width: waiting ? Math.max(1, win.px(1.5)) : 0
                                border.color: Theme.warn

                                RowLayout {
                                    anchors.fill: parent
                                    anchors.leftMargin: win.px(18)
                                    anchors.rightMargin: win.px(18)
                                    spacing: win.px(16)

                                    // Filled = working, gold = needs you,
                                    // hollow = idle. Shape and fill carry the
                                    // state, not colour alone.
                                    Rectangle {
                                        implicitWidth: win.px(12)
                                        implicitHeight: win.px(12)
                                        radius: row.waiting ? win.px(3) : width / 2
                                        color: row.waiting ? Theme.warn : row.busy ? Theme.accent : "transparent"
                                        border.width: row.waiting || row.busy ? 0 : Math.max(1, win.px(1.5))
                                        border.color: Theme.muted
                                    }
                                    ColumnLayout {
                                        Layout.fillWidth: true
                                        spacing: 0
                                        Text {
                                            Layout.fillWidth: true
                                            text: row.modelData.name
                                            elide: Text.ElideRight
                                            color: row.waiting || row.busy ? Theme.text : Theme.muted
                                            font.family: Theme.fontSans
                                            font.pixelSize: win.px(19)
                                        }
                                        Text {
                                            Layout.fillWidth: true
                                            text: row.modelData.sub
                                            elide: Text.ElideRight
                                            color: row.waiting ? Theme.warn : Theme.muted
                                            font.family: Theme.fontSans
                                            font.pixelSize: win.px(15)
                                        }
                                    }
                                    Text {
                                        text: row.modelData.age
                                        color: row.waiting ? Theme.warn : row.busy ? Theme.subtext : Theme.muted
                                        font.family: Theme.fontMono
                                        font.pixelSize: win.px(16)
                                    }
                                }
                            }
                        }

                        Text {
                            visible: root.rows.length === 0
                            text: "No sessions open."
                            color: Theme.muted
                            font.family: Theme.fontSans
                            font.pixelSize: win.px(19)
                        }
                        Text {
                            visible: root.more > 0
                            Layout.leftMargin: win.px(18)
                            text: "+" + root.more + " more"
                            color: Theme.muted
                            font.family: Theme.fontSans
                            font.pixelSize: win.px(15)
                        }
                    }
                }

                // Bottom: the tiles.
                RowLayout {
                    Layout.fillWidth: true
                    spacing: win.px(14)

                    ScreensaverTile {
                        visible: root.hasHome
                        unit: win.s
                        label: "Home"
                        value: root.deg(HomeAssistant.inside) + " inside"
                        note: root.homeNote
                    }
                    ScreensaverTile {
                        unit: win.s
                        label: "Background lanes"
                        value: Presence.laneCount > 0 ? Presence.laneCount + " running" : "Quiet"
                        quiet: Presence.laneCount === 0
                        note: Presence.laneCount > 0 ? (Presence.live[0].phrase ?? Presence.live[0].lane ?? "") : "Nothing running"
                    }
                    ScreensaverTile {
                        unit: win.s
                        label: "Pull requests"
                        value: Presence.waiting.length > 0 ? Presence.waiting.length + " to review" : "None waiting"
                        quiet: Presence.waiting.length === 0
                        note: Presence.waiting.length > 0 ? (Presence.waiting[0].title ?? "") : "Nothing to review"
                    }
                    ScreensaverTile {
                        unit: win.s
                        label: "Claude usage"
                        value: ClaudeLimits.known ? ClaudeLimits.maxPct + "%" : "Unknown"
                        quiet: !ClaudeLimits.known || ClaudeLimits.stale
                        note: root.usageNote
                        meter: ClaudeLimits.known ? ClaudeLimits.maxPct / 100 : -1
                        meterColor: ClaudeLimits.maxPct >= 90 ? Theme.warn : Theme.accent
                    }
                    ScreensaverTile {
                        unit: win.s
                        label: "System"
                        value: Health.failedList.length > 0 ? Health.failedList.length + " failed" : "Healthy"
                        valueColor: Health.failedList.length > 0 ? Theme.urgent : Theme.good
                        note: Health.failedList.length > 0 ? Health.failedList[0] : UPower.onBattery ? "On battery" + (root.battery ? " · " + Math.round(root.battery.percentage * 100) + "%" : "") : "On AC power"
                    }
                }
            }
        }
    }
}
