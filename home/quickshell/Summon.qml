// Summon.qml — one key, one surface: launch an app or run a Claude action.
// SUPER+Space opens a centered capsule (Hyprland: lib/keybindings.nix binds
// `<Super>space` to the `quickshell:summon` global; `qs ipc call summon
// toggle` reaches it too).
//
//   opened empty → the Claude actions, most used in the last 30 days first
//                  (Usage.qml / claudeos-usage), else lib/keybindings.nix
//                  order (via the generated Keybinds.actions)
//   typing       → actions and apps filtered together into one ranked list
//
// It was once also a router: `$command`, `question?`, save/resume a context,
// a workspace jump and a free-text hand-off to Claude. Seventy days of counts
// showed two uses between them, and the Claude app does all of it better, so
// they went in the 2027-01 prune. What is left makes no model call at all.
//
// Up/Down, Tab/Shift+Tab or Ctrl+N/P move the selection; Enter runs it; Esc or
// click-away dismisses.
//
// Actions backed by a quickshell global call the owning surface's code path
// directly (runGlobal) instead of round-tripping through Hyprland. Actions
// marked `capture` close the summon and wait out its fade first, so the
// summon is never in the screenshot. Carries the island's agent-glow language
// (breathing accent, soft halo).
import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io

Scope {
    id: root
    property bool shown: false
    property int selected: 0
    // Last pointer position (window coords) that moved the selection.
    property point lastHover: Qt.point(-1, -1)

    // The region tool, which Point at it drives (wired in shell.qml).
    property var regionShot: null

    readonly property int maxRows: 7

    function open() {
        root.selected = 0;
        root.lastHover = Qt.point(-1, -1);
        input.text = "";
        root.shown = true;
        Usage.refresh();              // re-rank the empty state by recent use
    }

    GlobalShortcut {
        appid: "quickshell"
        name: "summon"
        description: "Summon — launch an app or run a Claude action"
        onPressed: root.shown ? root.reset() : root.open()
    }

    IpcHandler {
        target: "summon"
        function toggle(): void {
            root.shown ? root.reset() : root.open();
        }
    }

    // ---- the action registry (generated from lib/keybindings.nix) ----
    // `?? []` keeps a preview built on an older deployed Keybinds.qml loading:
    // the list is then apps only (qml-preview --build has the real one).
    readonly property var registry: Keybinds.actions ?? []

    // Point at it only means something while an agent has armed a pick.
    function available(a) {
        if (a.global === "quickshell:pick")
            return !!(root.regionShot && root.regionShot.pickArmed);
        return true;
    }
    readonly property var actions: registry.filter(a => available(a))
    // The empty state's order: most used over the last 30 days first
    // (claudeos-usage counts, read when the summon opens); ties and no data
    // keep registry order.
    readonly property var byUse: {
        const c = Usage.counts;
        return root.actions.map((a, i) => ({
                    a: a,
                    i: i,
                    n: c[a.id] || 0
                })).sort((x, y) => (y.n - x.n) || (x.i - y.i)).map(x => x.a);
    }

    // ---- deterministic classification (pure JS, no model call ever) ----

    readonly property string qt: input.text.trim()

    function words(s) {
        return (s || "").toLowerCase().split(/[\s._\-]+/).filter(Boolean);
    }

    // Desktop entries matching the text, ranked best-first:
    //   exact name/id  >  name prefix  >  name word prefix  >  id prefix / word
    //   >  keyword / generic-name word  >  loose substring
    // Interior words matter: "chrome" must find "Google Chrome", "code" →
    // "Visual Studio Code". Still deliberately conservative — every tier is
    // anchored at a WORD boundary (or a substring of a single token), so a
    // real multi-word sentence matches nothing here, which beats launching
    // something that merely shares letters.
    // The name you read outranks the id you don't: Chrome PWAs all get ids
    // like "chrome-<hash>-Default", which once let "chrome" launch a web app
    // (Home Assistant) ahead of Google Chrome itself.
    // Within a tier the shortest name is the most specific, so it comes first.
    // Returns [{e, tier}] with tier -1 (exact) … 4 (substring).
    function rankApps(text) {
        const q = text.trim().toLowerCase();
        if (q.length < 2)
            return [];
        const apps = DesktopEntries.applications.values;
        var out = [];
        for (var i = 0; i < apps.length; i++) {
            const e = apps[i];
            if (!e || e.noDisplay)
                continue;
            const n = (e.name || "").toLowerCase();
            const id = (e.id || "").toLowerCase();
            var tier = -2;
            if (n === q || id === q)
                tier = -1;                                 // exact
            else if (n.startsWith(q))
                tier = 0;
            else if (words(n).some(w => w.startsWith(q)))
                tier = 1;                                  // "chrome" → "Google Chrome"
            else if (id.startsWith(q) || words(id).some(w => w.startsWith(q)))
                tier = 2;                                  // "nautilus" → "Files"
            else if ((e.keywords || []).concat([e.genericName || ""]).some(k => words(k).some(w => w.startsWith(q))))
                tier = 3;                                  // "browser" → generic name
            else if (n.includes(q))
                tier = 4;
            if (tier > -2)
                out.push({
                    e: e,
                    tier: tier,
                    len: n.length
                });
        }
        return out.sort((a, b) => (a.tier - b.tier) || (a.len - b.len));
    }

    // Actions matching the text, on the same tier scale as apps so the two
    // lists merge honestly: exact name/keyword · name prefix · name word ·
    // keyword (prefix of it or of one of its words) · loose substring.
    function rankActions(text) {
        const q = text.trim().toLowerCase();
        if (q.length < 2)
            return [];
        var out = [];
        for (var i = 0; i < root.actions.length; i++) {
            const a = root.actions[i];
            const n = (a.name || "").toLowerCase();
            const kws = (a.keywords || []).map(k => k.toLowerCase());
            var tier = -2;
            if (n === q || kws.includes(q))
                tier = -1;
            else if (n.startsWith(q))
                tier = 0;
            else if (words(n).some(w => w.startsWith(q)))
                tier = 1;
            else if (kws.some(k => k.startsWith(q) || words(k).some(w => w.startsWith(q))))
                tier = 3;
            else if (n.includes(q))
                tier = 4;
            if (tier > -2)
                out.push({
                    a: a,
                    tier: tier,
                    order: i
                });
        }
        return out.sort((x, y) => (x.tier - y.tier) || (x.order - y.order));
    }

    // ---- rows ----
    // Every row: {kind: "action"|"app", title, sub, color, glyph, mono (glyph
    // is a Nerd Font icon), icon (app icon path), hint (a direct key, if the
    // action keeps one), plus the thing it runs.

    function actionRow(a) {
        const g = Icons[a.icon];
        return {
            kind: "action",
            action: a,
            title: a.name,
            // "Claude quick launch — …" under a "Claude quick launch" title:
            // drop the repeated lead-in
            sub: a.help.toLowerCase().startsWith(a.name.toLowerCase() + " — ") ? a.help.slice(a.name.length + 3) : a.help,
            color: Theme.base0E,          // the cheat sheet's Claude colour
            glyph: g ? g : "✳",
            mono: !!g,
            icon: "",
            hint: a.display || ""
        };
    }
    function appRow(e) {
        return {
            kind: "app",
            entry: e,
            title: e.name,
            sub: e.genericName || e.comment || "Application",
            color: Theme.accent,
            glyph: "→",
            mono: false,
            icon: Quickshell.iconPath(e.icon, true),
            hint: ""
        };
    }

    readonly property var rows: {
        const t = qt;
        if (t === "")
            return root.byUse.slice(0, root.maxRows).map(a => actionRow(a));

        // actions and apps, merged by tier; on a tie an action beats an app
        // (each list is already sorted)
        const acts = rankActions(t);
        const apps = rankApps(t);
        var merged = [];
        var ai = 0, pi = 0;
        while ((ai < acts.length || pi < apps.length) && merged.length < root.maxRows) {
            const at = ai < acts.length ? acts[ai].tier : 99;
            const pt = pi < apps.length ? apps[pi].tier : 99;
            if (at <= pt)
                merged.push(actionRow(acts[ai++].a));
            else
                merged.push(appRow(apps[pi++].e));
        }
        return merged;
    }

    readonly property int sel: Math.max(0, Math.min(root.selected, rows.length - 1))
    readonly property var current: rows.length ? rows[sel] : null
    readonly property color tint: current ? current.color : Theme.accent

    function move(d) {
        if (rows.length === 0)
            return;
        root.selected = (sel + d + rows.length) % rows.length;
    }

    // ---- commit & dismiss ----

    function reset() {
        root.shown = false;
        root.selected = 0;
        input.text = "";
    }

    // Usage logging (Usage.qml → claudeos-usage): an action by its registry
    // id, an app as just "app". Never the typed text or which app.
    function activate(row) {
        if (!row)
            return;
        if (row.kind === "app") {
            row.entry.execute();          // launch detached; deterministic, instant
            Usage.log("app", "summon");
            reset();
        } else {
            runAction(row.action);
        }
    }

    function runAction(a) {
        // Calls the surface directly, not through its GlobalShortcut, so a
        // summon-launched pick is counted once, here, as "summon".
        Usage.log(a.id, "summon");
        // Close first. A capture waits out the summon's fade (the layer's
        // layersOut is Motion.quick) so it is never in the frame; anything
        // else just yields a tick so the next surface gets keyboard focus.
        reset();
        launch.action = a;
        launch.interval = a.capture ? Motion.quick + Motion.instant : 0;
        launch.restart();
    }
    Timer {
        id: launch
        property var action: null
        onTriggered: root.execAction(action)
    }
    function execAction(a) {
        if (!a)
            return;
        if (a.global)
            runGlobal(a.global);
        else if (a.command)
            Quickshell.execDetached(["sh", "-c", a.command]);
    }
    // The same code paths the GlobalShortcuts run — no Hyprland round trip.
    function runGlobal(g) {
        if (g === "quickshell:pick" && root.regionShot)
            root.regionShot.startPick("");
        else
            // Unknown global: fire it through the compositor (Lua form).
            Hyprland.dispatch("hl.dsp.global(" + JSON.stringify(g) + ")");
    }

    PanelWindow {
        id: win
        visible: root.shown
        color: "transparent"
        exclusiveZone: 0
        focusable: true
        anchors {
            top: true
            bottom: true
            left: true
            right: true
        }
        onVisibleChanged: if (visible)
            input.forceActiveFocus()

        // dim backdrop — click anywhere to dismiss
        Rectangle {
            anchors.fill: parent
            color: Qt.rgba(Theme.base00.r, Theme.base00.g, Theme.base00.b, 0.55)
            MouseArea {
                anchors.fill: parent
                onClicked: root.reset()
            }
        }

        // The capsule, breathing like the island does while an agent works; its
        // accent follows the selected row's colour, so its kind is legible
        // from the border alone. Top-anchored (not centred) so the input stays
        // put while the list below it grows and shrinks.
        Rectangle {
            id: card
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.top: parent.top
            anchors.topMargin: win.height * 0.24
            width: 600
            height: col.implicitHeight + 40
            radius: 20
            color: Theme.bgGlass
            border.width: 2
            border.color: Qt.rgba(root.tint.r, root.tint.g, root.tint.b, 0.4 + 0.45 * glow)

            Behavior on border.color {
                ColorAnimation {
                    duration: Motion.quick
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Motion.curveStandard
                }
            }
            Behavior on height {
                NumberAnimation {
                    duration: Motion.quick
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Motion.curveStandard
                }
            }

            property real glow: 0
            SequentialAnimation on glow {
                running: root.shown
                loops: Animation.Infinite
                NumberAnimation {
                    to: 1
                    duration: Motion.breathe
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Motion.curveBreathe
                }
                NumberAnimation {
                    to: 0
                    duration: Motion.breathe
                    easing.type: Easing.BezierSpline
                    easing.bezierCurve: Motion.curveBreathe
                }
            }

            // Clicks on the capsule itself must not fall through to the
            // backdrop (which dismisses).
            MouseArea {
                anchors.fill: parent
                onClicked: input.forceActiveFocus()
            }

            // halo layers, painted below the capsule, tinted by the selection
            Repeater {
                model: [
                    {
                        pad: 16,
                        alpha: 0.13
                    },
                    {
                        pad: 34,
                        alpha: 0.05
                    }
                ]
                delegate: Rectangle {
                    required property var modelData
                    z: -1
                    anchors.centerIn: parent
                    width: card.width + modelData.pad + 10 * card.glow
                    height: card.height + modelData.pad + 10 * card.glow
                    radius: 30
                    color: Qt.rgba(root.tint.r, root.tint.g, root.tint.b, modelData.alpha * (0.4 + 0.6 * card.glow))
                }
            }

            Column {
                id: col
                anchors.top: parent.top
                anchors.topMargin: 20
                anchors.horizontalCenter: parent.horizontalCenter
                width: card.width - 40
                spacing: 10

                // the input capsule
                Rectangle {
                    width: parent.width
                    height: 46
                    radius: 12
                    color: Theme.surface
                    border.width: 1
                    border.color: Qt.rgba(Theme.muted.r, Theme.muted.g, Theme.muted.b, 0.4)

                    TextInput {
                        id: input
                        anchors.fill: parent
                        anchors.leftMargin: 16
                        anchors.rightMargin: 16
                        verticalAlignment: TextInput.AlignVCenter
                        color: Theme.text
                        font.family: Theme.fontSans
                        font.pixelSize: Theme.fontSize + 3
                        clip: true

                        // typing re-predicts: the top row is the best guess again
                        onTextChanged: root.selected = 0
                        onAccepted: root.activate(root.current)
                        Keys.onPressed: function (event) {
                            const ctrl = (event.modifiers & Qt.ControlModifier) !== 0;
                            if (event.key === Qt.Key_Escape) {
                                root.reset();
                                event.accepted = true;
                            } else if (event.key === Qt.Key_Down || event.key === Qt.Key_Tab || (ctrl && event.key === Qt.Key_N)) {
                                root.move(1);
                                event.accepted = true;
                            } else if (event.key === Qt.Key_Up || event.key === Qt.Key_Backtab || (ctrl && event.key === Qt.Key_P)) {
                                root.move(-1);
                                event.accepted = true;
                            }
                        }

                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            visible: input.text === ""
                            text: "an app or a Claude action"
                            color: Theme.subtext
                            font.family: Theme.fontSans
                            font.pixelSize: Theme.fontSize + 3
                        }
                    }
                }

                // the list — every row is something Enter can do, the selected
                // one is what it WILL do
                Column {
                    width: parent.width
                    spacing: 2

                    Repeater {
                        model: root.rows
                        delegate: Rectangle {
                            id: rowItem
                            required property var modelData
                            required property int index
                            readonly property bool active: index === root.sel
                            width: parent.width
                            height: 46
                            radius: 10
                            color: active ? Qt.rgba(modelData.color.r, modelData.color.g, modelData.color.b, 0.14) : "transparent"
                            border.width: active ? 1 : 0
                            border.color: Qt.rgba(modelData.color.r, modelData.color.g, modelData.color.b, 0.45)

                            Behavior on color {
                                ColorAnimation {
                                    duration: Motion.instant
                                }
                            }

                            // Hover selects only when the pointer really moved:
                            // rows re-render under a resting cursor as you
                            // type, and a synthetic hover there must not steal
                            // the selection Enter is about to run.
                            MouseArea {
                                anchors.fill: parent
                                hoverEnabled: true
                                onPositionChanged: mouse => {
                                    const p = mapToItem(null, mouse.x, mouse.y);
                                    const last = root.lastHover;
                                    root.lastHover = Qt.point(p.x, p.y);
                                    // the first event after opening only
                                    // records where the pointer rests
                                    if (last.x < 0 || (p.x === last.x && p.y === last.y))
                                        return;
                                    root.selected = rowItem.index;
                                }
                                onClicked: root.activate(rowItem.modelData)
                            }

                            // leading icon: the app's own, else the glyph
                            Item {
                                id: lead
                                anchors.left: parent.left
                                anchors.leftMargin: 10
                                anchors.verticalCenter: parent.verticalCenter
                                width: 26
                                height: 26

                                Image {
                                    anchors.fill: parent
                                    visible: rowItem.modelData.icon !== ""
                                    source: rowItem.modelData.icon
                                    sourceSize.width: 26
                                    sourceSize.height: 26
                                    // Synchronous on purpose: image://icon/
                                    // must load on the main thread (see the
                                    // note in Workspaces.qml).
                                }
                                Text {
                                    anchors.centerIn: parent
                                    visible: rowItem.modelData.icon === ""
                                    text: rowItem.modelData.glyph
                                    color: rowItem.modelData.color
                                    font.family: rowItem.modelData.mono ? Theme.fontMono : Theme.fontSans
                                    font.pixelSize: Theme.fontSize + 5
                                }
                            }

                            Column {
                                anchors.left: lead.right
                                anchors.leftMargin: 12
                                anchors.right: hintText.left
                                anchors.rightMargin: 10
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 1
                                Text {
                                    width: parent.width
                                    text: rowItem.modelData.title
                                    color: Theme.text
                                    elide: Text.ElideRight
                                    font.family: Theme.fontSans
                                    font.pixelSize: Theme.fontSize + 1
                                }
                                Text {
                                    width: parent.width
                                    text: rowItem.modelData.sub
                                    color: Theme.subtext
                                    elide: Text.ElideRight
                                    font.family: Theme.fontSans
                                    font.pixelSize: Theme.fontSize - 2
                                }
                            }

                            // right edge: the action's own key, so the summon
                            // teaches the three that have one; else Enter on
                            // the selected row
                            Text {
                                id: hintText
                                anchors.right: parent.right
                                anchors.rightMargin: 12
                                anchors.verticalCenter: parent.verticalCenter
                                text: rowItem.modelData.hint !== "" ? rowItem.modelData.hint : (rowItem.active ? "↵" : "")
                                color: Theme.muted
                                font.family: Theme.fontMono
                                font.pixelSize: Theme.fontSize - 2
                            }
                        }
                    }
                }

                // footer hint — the verb tracks the selection, so Enter never surprises
                Text {
                    text: {
                        if (root.rows.length === 0)
                            return "nothing matches  ·  Esc to dismiss";
                        const more = (root.qt === "" && root.actions.length > root.maxRows) ? (root.actions.length - root.maxRows) + " more — type to find  ·  " : "";
                        return more + "↑↓ select  ·  Enter to " + (root.current.kind === "app" ? "launch" : "run") + "  ·  Esc to dismiss";
                    }
                    color: Theme.subtext
                    font.family: Theme.fontSans
                    font.pixelSize: Theme.fontSize - 2
                }
            }
        }
    }
}
