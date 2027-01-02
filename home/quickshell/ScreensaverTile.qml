// ScreensaverTile.qml — one tile in the Screensaver's bottom row: a small
// label, one headline value, one line of detail, and optionally a meter.
// Sizes are in the Screensaver's design pixels; `unit` is its scale factor.
import QtQuick
import QtQuick.Layouts

Rectangle {
    id: root

    property real unit: 1
    property string label: ""
    property string value: ""
    property string note: ""
    // A tile with nothing to report recedes: its value drops to the muted tone.
    property bool quiet: false
    property color valueColor: Theme.text
    // 0..1 draws a meter in place of nothing; below 0 hides it.
    property real meter: -1
    property color meterColor: Theme.accent

    function px(n) {
        return Math.round(n * root.unit);
    }

    Layout.fillWidth: true
    // Equal widths whatever the text: without this each tile takes its own
    // implicit width and the row goes ragged.
    Layout.preferredWidth: 1
    implicitHeight: px(104)
    radius: px(10)
    color: Theme.bg

    ColumnLayout {
        anchors.fill: parent
        anchors.leftMargin: root.px(18)
        anchors.rightMargin: root.px(18)
        anchors.topMargin: root.px(14)
        anchors.bottomMargin: root.px(14)
        spacing: root.px(2)

        Text {
            Layout.fillWidth: true
            text: root.label
            elide: Text.ElideRight
            color: Theme.muted
            font.family: Theme.fontSans
            font.pixelSize: root.px(15)
        }
        Text {
            Layout.fillWidth: true
            text: root.value
            elide: Text.ElideRight
            color: root.quiet ? Theme.subtext : root.valueColor
            font.family: Theme.fontSans
            font.weight: Font.Medium
            font.pixelSize: root.px(24)
        }
        Item {
            Layout.fillHeight: true
        }
        Rectangle {
            visible: root.meter >= 0
            Layout.fillWidth: true
            Layout.bottomMargin: root.px(4)
            implicitHeight: root.px(5)
            radius: height / 2
            color: Theme.surface
            Rectangle {
                width: parent.width * Math.min(1, Math.max(0, root.meter))
                height: parent.height
                radius: height / 2
                color: root.meterColor
            }
        }
        Text {
            Layout.fillWidth: true
            text: root.note
            elide: Text.ElideRight
            color: Theme.muted
            font.family: Theme.fontSans
            font.pixelSize: root.px(15)
        }
    }
}
