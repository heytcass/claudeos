// DirWatch.qml — re-run a reader Process when a directory changes, instead of
// on a fast timer. Shared by Agent, Presence and Cards.
//
// A FileView pointed at the directory itself reports every file created,
// deleted or renamed into it. Quickshell also watches the parent, so a
// directory that doesn't exist yet is picked up when it appears. Verified on
// 0.3.2 with atomic renames, singly and in a burst of 20 (2026-12-19).
//
// What it cannot see is a file rewritten IN PLACE (same inode): that is why
// Sessions.qml still polls, and why `backup` exists. The backup tick also ages
// out stale markers and covers a watch that goes quiet.
import QtQuick
import Quickshell
import Quickshell.Io

Scope {
    id: root

    required property string path
    // The Process that re-reads the directory.
    required property Process reader
    // Re-read this often even with no event.
    property int backup: 60000

    // Starting a Process that is already running does nothing, so a change
    // landing mid-read would be lost. Remember it and read once more.
    property bool again: false
    function refresh() {
        if (root.reader.running)
            root.again = true;
        else
            root.reader.running = true;
    }

    Connections {
        target: root.reader
        function onExited() {
            if (!root.again)
                return;
            root.again = false;
            root.reader.running = true;
        }
    }

    FileView {
        path: root.path
        watchChanges: true
        preload: false
        printErrors: false
        // Not restart(): steady churn would keep pushing the read back.
        onFileChanged: if (!settle.running)
            settle.start()
    }
    // A create event fires before the writer has filled the file in, and one
    // write is several events. Wait a beat, then read once.
    Timer {
        id: settle
        interval: 60
        onTriggered: root.refresh()
    }

    Timer {
        interval: root.backup
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.refresh()
    }
}
