// NetworkWidget.qml — drawn signal-strength bars (wifi) or a plug glyph
// (ethernet), tinted by strength. The SSID/percent
// stay out of the strip — the bars say "connected + how strong" at a glance;
// hover for the name. For wifi the lit-bar count and colour both track signal.
//
// What the strip shows comes from `Quickshell.Networking`, which follows
// NetworkManager over D-Bus, so nothing runs while the popup is closed. It was
// four nmcli calls every 5 s on every monitor until 2026-12-19; the service
// gained signal strength and security by 0.3.2. The popup still scans, joins
// and toggles the radio through nmcli: that only runs when you ask, and the
// rfkill handling in setRadio is tied to modules/common/networking.nix.
//
// Click for the popup: tap the header to toggle the radio, tap a network to
// join it (secured networks you have never joined reveal a passphrase field),
// and the footer rescans or opens nm-connection-editor for the awkward cases.
//
// The widget deliberately stays visible with nothing connected. It used to
// hide on `conName === ""`, which meant it vanished at exactly the moment it
// was needed — 2026-08-07 that left no way at all to pick a network after an
// undock, and the only reachable tool (nm-connection-editor) cannot scan.
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Networking

Rectangle {
    id: root
    // Holds the right pill open while the popup is up (Bar.qml).
    readonly property bool popupOpen: popup.visible

    // The connected network to show; wired wins when both are up. null = offline.
    readonly property var link: root.activeLink()
    function activeLink() {
        let wifi = null;
        const devs = Networking.devices.values;
        for (let i = 0; i < devs.length; i++) {
            const nets = devs[i].networks.values;
            for (let j = 0; j < nets.length; j++) {
                if (!nets[j].connected)
                    continue;
                if (devs[i].type === DeviceType.Wired)
                    return nets[j];
                wifi = wifi ?? nets[j];
            }
        }
        return wifi;
    }
    readonly property string conType: !link ? "" : link.device.type === DeviceType.Wired ? "ethernet" : "wifi"
    // A wired network's own name is just the interface; its saved profile has
    // the readable one.
    readonly property string conName: !link ? "" : conType === "ethernet" ? (link.nmSettings[0]?.id || link.name) : link.name
    // 0 means the access point isn't known yet, not a dead link.
    readonly property int signal: conType === "wifi" && link.signalStrength > 0 ? Math.round(link.signalStrength * 100) : -1
    // NM's WirelessEnabled, the property `nmcli radio wifi` reads: an
    // externally-set soft block shows up here as off too.
    readonly property bool radioOn: Networking.wifiEnabled

    // Scan results: [{ ssid, signal, security, inUse }], strongest per SSID.
    property var networks: []
    // SSIDs we already hold a saved profile for — those need no passphrase.
    property var savedSsids: []
    property bool scanning: false
    // Non-empty while a secured, unknown SSID is waiting on its passphrase.
    property string pendingSsid: ""
    property string status: ""

    implicitWidth: content.width + 12
    implicitHeight: Theme.barHeight - 8
    radius: Theme.radius
    color: "transparent"

    readonly property bool online: link !== null
    // NetworkManager's connectivity verdict. Reading it makes no network
    // traffic of its own. Unknown (checking disabled, or not yet checked) is
    // not news.
    readonly property bool portal: Networking.connectivity === NetworkConnectivity.Portal
    readonly property bool limited: Networking.connectivity === NetworkConnectivity.Limited
    // Associated, but the internet isn't through: a sign-in page wants you,
    // or the uplink is limited. The right pill surfaces the widget for this.
    readonly property bool captive: online && (portal || limited)
    // Strength → semantic colour; a captive link reads warn whatever the bars.
    readonly property color strength: captive ? Theme.warn : signal >= 70 ? Theme.good : (signal >= 40 ? Theme.warn : Theme.urgent)

    // nmcli -t escapes ':' as '\:' and '\' as '\\'. Split on unescaped colons
    // only — SSIDs legitimately contain colons, and a naive split() silently
    // truncates those names.
    function parseFields(line) {
        const out = [];
        let cur = "";
        for (let i = 0; i < line.length; i++) {
            const c = line[i];
            if (c === "\\" && i + 1 < line.length) {
                cur += line[i + 1];
                i++;
            } else if (c === ":") {
                out.push(cur);
                cur = "";
            } else {
                cur += c;
            }
        }
        out.push(cur);
        return out;
    }

    // force = ask the card for a fresh sweep rather than NM's cache.
    function scan(force) {
        if (!root.radioOn)
            return;
        root.scanning = true;
        scanProc.command = ["sh", "-c", "nmcli -t -f IN-USE,SIGNAL,SECURITY,SSID device wifi list" + (force ? " --rescan yes" : "")];
        scanProc.running = true;
    }

    // On = clear the soft block first, then enable: a block set outside NM
    // (see modules/common/networking.nix) survives `radio wifi on` alone.
    // Off is user-initiated here, so the persisted block it leaves behind is
    // intended — wifi-undock-reconcile will lift it on the next undock/boot.
    function setRadio(on) {
        if (on) {
            Quickshell.execDetached(["rfkill", "unblock", "wlan"]);
            Quickshell.execDetached(["nmcli", "radio", "wifi", "on"]);
        } else {
            Quickshell.execDetached(["nmcli", "radio", "wifi", "off"]);
        }
        root.networks = [];
        radioTick.restart();
    }

    function join(ssid, security) {
        if (security !== "" && root.savedSsids.indexOf(ssid) < 0) {
            root.status = "";
            root.pendingSsid = ssid;
            return;
        }
        root.doConnect(ssid, "");
    }

    function doConnect(ssid, pw) {
        root.status = "connecting to " + ssid + "…";
        connProc.command = pw === "" ? ["nmcli", "device", "wifi", "connect", ssid] : ["nmcli", "device", "wifi", "connect", ssid, "password", pw];
        connProc.running = true;
    }

    Item {
        id: content
        anchors.centerIn: parent
        width: root.conType === "ethernet" ? eth.implicitWidth : (root.online ? bars.width : off.implicitWidth)
        height: parent.height

        // ---- wifi: four rising bars, lit up to signal ----
        Row {
            id: bars
            anchors.verticalCenter: parent.verticalCenter
            visible: root.online && root.conType !== "ethernet"
            spacing: 2
            // thresholds each bar lights at
            readonly property var cut: [12, 38, 62, 82]
            Repeater {
                model: 4
                delegate: Rectangle {
                    required property int index
                    width: 3
                    height: 4 + index * 3
                    radius: 1.5
                    anchors.bottom: parent.bottom
                    readonly property bool lit: root.signal >= bars.cut[index]
                    color: lit ? root.strength : Qt.rgba(Theme.muted.r, Theme.muted.g, Theme.muted.b, 0.35)
                    Behavior on color {
                        ColorAnimation {
                            duration: Motion.standard
                            easing.type: Easing.BezierSpline
                            easing.bezierCurve: Motion.curveStandard
                        }
                    }
                }
            }
        }

        // ---- ethernet: plug glyph ----
        Text {
            id: eth
            anchors.centerIn: parent
            visible: root.online && root.conType === "ethernet"
            text: Icons.ethernet
            font.family: Theme.fontMono
            font.pixelSize: Theme.iconSize
            color: root.captive ? Theme.warn : Theme.good
        }

        // ---- nothing connected: muted wifi glyph, still clickable ----
        Text {
            id: off
            anchors.centerIn: parent
            visible: !root.online
            text: Icons.wifi
            font.family: Theme.fontMono
            font.pixelSize: Theme.iconSize
            color: Theme.muted
        }
    }

    HoverHandler {
        id: hover
    }
    TapHandler {
        onTapped: {
            popup.visible = !popup.visible;
            if (popup.visible) {
                root.status = "";
                root.pendingSsid = "";
                savedProc.running = true;
                root.scan(true);
            }
        }
    }

    // Hover reveals the connection name (+ signal for wifi) — suppressed once
    // the popup is open, which already says everything the tooltip would.
    PopupWindow {
        anchor.item: root
        anchor.edges: Edges.Bottom
        anchor.gravity: Edges.Bottom
        anchor.margins.top: 6
        implicitWidth: nameText.implicitWidth + 20
        implicitHeight: 30
        visible: hover.hovered && !popup.visible
        color: "transparent"
        Rectangle {
            anchors.fill: parent
            color: Theme.bgGlass
            radius: 8
            border.color: Theme.surface
            border.width: 1
            Text {
                id: nameText
                anchors.centerIn: parent
                color: Theme.text
                font.family: Theme.fontSans
                font.pixelSize: 12
                text: !root.online ? (root.radioOn ? "offline — tap to pick a network" : "wifi off — tap to turn on") : (root.conType === "wifi" && root.signal >= 0 ? root.conName + "  ·  " + root.signal + "%" : root.conName) + (root.portal ? "  ·  sign-in needed" : root.limited ? "  ·  no internet" : "")
            }
        }
    }

    // ---- the picker ----
    PopupWindow {
        id: popup
        anchor.item: root
        anchor.edges: Edges.Bottom | Edges.Right
        anchor.gravity: Edges.Bottom | Edges.Left
        anchor.margins.top: 6
        implicitWidth: 300
        implicitHeight: col.implicitHeight + 22
        visible: false
        grabFocus: true
        color: "transparent"

        Rectangle {
            anchors.fill: parent
            color: Theme.bgGlass
            radius: 10
            border.color: Theme.surface
            border.width: 1

            Column {
                id: col
                anchors.centerIn: parent
                width: parent.width - 28
                spacing: 6

                // header: radio state + toggle
                Row {
                    spacing: 8
                    Text {
                        text: Icons.wifi
                        font.family: Theme.fontMono
                        font.pixelSize: Theme.fontSize
                        color: root.radioOn ? Theme.accent : Theme.muted
                    }
                    Text {
                        text: root.radioOn ? "on — tap to turn off" : "off — tap to turn on"
                        color: Theme.text
                        font.family: Theme.fontSans
                        font.pixelSize: Theme.fontSize - 1
                    }
                    TapHandler {
                        onTapped: root.setRadio(!root.radioOn)
                    }
                }

                Rectangle {
                    width: col.width
                    height: 1
                    color: Theme.surface
                }

                // scanned networks: tap to join
                Repeater {
                    model: root.networks
                    delegate: Item {
                        required property var modelData
                        width: col.width
                        height: 22

                        Rectangle {
                            anchors.verticalCenter: parent.verticalCenter
                            width: 7
                            height: 7
                            radius: 3.5
                            color: modelData.inUse ? Theme.good : modelData.signal >= 70 ? Theme.text : modelData.signal >= 40 ? Theme.subtext : Theme.muted
                        }
                        Text {
                            anchors.left: parent.left
                            anchors.leftMargin: 15
                            anchors.right: meta.left
                            anchors.rightMargin: 6
                            anchors.verticalCenter: parent.verticalCenter
                            elide: Text.ElideRight
                            text: modelData.ssid
                            color: modelData.inUse ? Theme.text : Theme.subtext
                            font.family: Theme.fontSans
                            font.pixelSize: Theme.fontSize - 1
                        }
                        Row {
                            id: meta
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 5
                            Text {
                                visible: modelData.security !== ""
                                text: Icons.lock
                                font.family: Theme.fontMono
                                font.pixelSize: Theme.fontSize - 3
                                color: root.savedSsids.indexOf(modelData.ssid) >= 0 ? Theme.subtext : Theme.muted
                            }
                            Text {
                                text: modelData.signal + "%"
                                color: Theme.muted
                                font.family: Theme.fontMono
                                font.pixelSize: Theme.fontSize - 3
                            }
                        }
                        TapHandler {
                            onTapped: root.join(modelData.ssid, modelData.security)
                        }
                    }
                }

                Text {
                    visible: root.networks.length === 0
                    text: !root.radioOn ? "radio off" : root.scanning ? "scanning…" : "no networks found"
                    color: Theme.muted
                    font.family: Theme.fontSans
                    font.pixelSize: Theme.fontSize - 2
                }

                // passphrase entry for a secured network we have never joined
                Rectangle {
                    visible: root.pendingSsid !== ""
                    width: col.width
                    height: 26
                    radius: 6
                    color: Theme.surface
                    onVisibleChanged: if (visible)
                        pwInput.forceActiveFocus()

                    Text {
                        anchors.fill: parent
                        anchors.leftMargin: 8
                        verticalAlignment: Text.AlignVCenter
                        visible: pwInput.text === ""
                        text: "passphrase for " + root.pendingSsid + " — Enter to join"
                        elide: Text.ElideRight
                        color: Theme.muted
                        font.family: Theme.fontSans
                        font.pixelSize: Theme.fontSize - 2
                    }
                    TextInput {
                        id: pwInput
                        anchors.fill: parent
                        anchors.leftMargin: 8
                        anchors.rightMargin: 8
                        verticalAlignment: TextInput.AlignVCenter
                        echoMode: TextInput.Password
                        color: Theme.text
                        font.family: Theme.fontSans
                        font.pixelSize: Theme.fontSize - 1
                        onAccepted: {
                            root.doConnect(root.pendingSsid, text);
                            text = "";
                        }
                        Keys.onEscapePressed: {
                            text = "";
                            root.pendingSsid = "";
                        }
                    }
                }

                Text {
                    visible: root.status !== ""
                    width: col.width
                    wrapMode: Text.WordWrap
                    text: root.status
                    color: Theme.warn
                    font.family: Theme.fontSans
                    font.pixelSize: Theme.fontSize - 2
                }

                Rectangle {
                    width: col.width
                    height: 1
                    color: Theme.surface
                }

                // footer: rescan, and the escape hatch for static IPs / 802.1X
                Row {
                    spacing: 12
                    Text {
                        text: root.scanning ? "scanning…" : "rescan"
                        color: Theme.subtext
                        font.family: Theme.fontSans
                        font.pixelSize: Theme.fontSize - 2
                        TapHandler {
                            onTapped: root.scan(true)
                        }
                    }
                    Text {
                        text: "advanced…"
                        color: Theme.subtext
                        font.family: Theme.fontSans
                        font.pixelSize: Theme.fontSize - 2
                        TapHandler {
                            onTapped: {
                                popup.visible = false;
                                Quickshell.execDetached(["nm-connection-editor"]);
                            }
                        }
                    }
                }
            }
        }
    }

    // Saved profiles → which SSIDs can join without a passphrase prompt.
    // Re-read each time the popup opens.
    Process {
        id: savedProc
        command: ["sh", "-c", "nmcli -t -f NAME,TYPE connection show | grep ':802-11-wireless$' | sed 's/:802-11-wireless$//'"]
        running: true
        stdout: StdioCollector {
            onStreamFinished: {
                const out = [];
                for (const line of this.text.trim().split("\n")) {
                    if (line !== "")
                        out.push(root.parseFields(line)[0]);
                }
                root.savedSsids = out;
            }
        }
    }

    Process {
        id: scanProc
        stdout: StdioCollector {
            onStreamFinished: {
                // Strongest BSS wins per SSID; hidden APs report an empty SSID
                // and are unjoinable by name, so drop them.
                const best = {};
                for (const line of this.text.trim().split("\n")) {
                    if (line === "")
                        continue;
                    const f = root.parseFields(line);
                    const ssid = f[3] ?? "";
                    if (ssid === "")
                        continue;
                    const entry = {
                        ssid: ssid,
                        signal: parseInt(f[1] ?? "0") || 0,
                        security: (f[2] ?? "").trim(),
                        inUse: (f[0] ?? "") === "*"
                    };
                    if (!best[ssid] || entry.signal > best[ssid].signal)
                        best[ssid] = entry;
                }
                const list = Object.values(best).sort((a, b) => b.signal - a.signal);
                root.networks = list.slice(0, 8);
                root.scanning = false;
            }
        }
    }

    Process {
        id: connProc
        stderr: StdioCollector {
            id: connErr
        }
        onExited: exitCode => {
            root.pendingSsid = "";
            if (exitCode === 0) {
                root.status = "";
                popup.visible = false;
            } else {
                const lines = connErr.text.trim().split("\n");
                root.status = lines[lines.length - 1] || "connection failed";
            }
        }
    }

    // Radio toggles take a beat to settle before a scan finds anything.
    Timer {
        id: radioTick
        interval: 800
        onTriggered: root.scan(true)
    }

    // Keep the list current only while the user is actually looking at it.
    Timer {
        interval: 5000
        running: popup.visible
        repeat: true
        onTriggered: root.scan(false)
    }
}
