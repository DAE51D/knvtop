import QtQuick
import QtQuick.Layouts

// Reusable card for one LLM process (llama.cpp / Ollama / vLLM / SGLang / TGI entry).
// Extracted from 3x near-identical Rectangle+ColumnLayout blocks in
// main.qml's fullRepresentation.
Rectangle {
    id: card

    property string title
    property color titleColor: "#4d9fff"
    property string subtitle: ""
    property string cmdline: ""
    // pid > 0 → show the kill button; 0/undefined → hide it.
    property int pid: 0
    // Only true when this process is killable by the current user: either
    // we have passwordless sudo (can kill any user's process), or the
    // process is owned by the same user as the knvtop service.
    property bool killable: false
    // Emitted after the two-click confirm; main.qml owns the D-Bus call so
    // the card doesn't need to know about it.
    signal killRequested(int pid)
    // True when the process lives in a systemd service we're allowed to
    // restart; `unit` is that service's name (shown in the tooltip).
    property bool restartable: false
    property string unit: ""
    signal restartRequested(int pid)
    // Live per-process stats row, shown between the title and subtitle
    // when any of them is available (all null → row hidden). null renders
    // as N/A -- e.g. GPU%/VRAM read /proc/<pid>/fdinfo, which the kernel
    // restricts to same-uid-or-root, so a process owned by a different
    // user than this poller (a real, current case: llama.cpp running
    // under its own service account) always shows N/A for those two.
    // "NPU" for NPU-backed processes; stays "GPU" everywhere else.
    property string device: "GPU"
    property var gpuPct: null
    property var vramKb: null
    property var cpuPct: null
    property var hostMemKb: null
    // The daemon-parsed task.flags dict (canonical keys like ctx-size /
    // parallel / n-gpu-layers plus each other flag's literal argv spelling).
    // The client renders it directly -- no argv re-parsing (the daemon owns
    // flag canonicalization). A valueless flag (--flash-attn) carries null.
    property var flags: ({})

    function fmtPct(v) { return (v === null || v === undefined) ? "N/A" : v.toFixed(0) + "%" }
    function fmtMiB(kb) { return (kb === null || kb === undefined) ? "N/A" : (kb / 1024).toFixed(0) + " MiB" }
    // Raw argv is no longer parsed here (the daemon owns flag canonicalization
    // via task.flags); it is kept only to decide the cmdline fallback: show the
    // flag table when the daemon supplied flags, else the raw cmdline text.
    property var argv: []

    // The daemon-parsed task.flags dict as a sorted [{key, value}] list for the
    // Repeater. Sorted here for stable display only -- the daemon decides the
    // canonical keys and which flags exist; the client only orders them.
    readonly property var flagList: {
        var out = []
        var f = card.flags || {}
        for (var k in f) out.push({ key: k, value: f[k] })
        out.sort(function(a, b) { return a.key.localeCompare(b.key) })
        return out
    }
    readonly property int flagCount: flagList.length

    Layout.fillWidth: true
    color: "#1a1f25"
    radius: 3
    // ColumnLayout sizes children from Layout.preferredHeight/implicitHeight,
    // not a plain height: binding — a raw `height:` here never reaches the
    // outer layout, so a card with wrapped multi-line cmdline text just
    // overflows its own Rectangle and paints over whatever comes next.
    implicitHeight: col.implicitHeight + 16

    ColumnLayout {
        id: col
        anchors.fill: parent
        anchors.margins: 8
        spacing: 3

        RowLayout {
            Layout.fillWidth: true
            spacing: 4

            Text {
                Layout.fillWidth: true
                text: card.title
                color: card.titleColor
                font.bold: true
                font.pointSize: 9
                wrapMode: Text.Wrap
            }

            // Restart the systemd service that owns this process (e.g. to
            // reload llama.cpp config). Hidden when there isn't one.
            ConfirmButton {
                visible: card.restartable && card.pid > 0
                idleIcon: "view-refresh"
                armedText: "Restart? Click"
                tip: "Restart service " + card.unit
                onConfirmed: card.restartRequested(card.pid)
            }

            ConfirmButton {
                visible: card.killable && card.pid > 0
                idleIcon: "application-exit"
                armedText: "Kill? Click"
                tip: "Kill process " + card.pid
                onConfirmed: card.killRequested(card.pid)
            }
        }
        Text {
            Layout.fillWidth: true
            visible: card.gpuPct !== null || card.vramKb !== null
                  || card.cpuPct !== null || card.hostMemKb !== null
            text: card.device + " (proc): " + card.fmtPct(card.gpuPct)
                + "   " + card.device + " MEM (proc): " + card.fmtMiB(card.vramKb)
                + "   CPU: " + card.fmtPct(card.cpuPct)
                + "   RSS: " + card.fmtMiB(card.hostMemKb)
            color: "#aeb4bb"
            font.pointSize: 8
            // NOT wrapped, deliberately: this line's numbers change every
            // poll tick, and a digit-count crossing a width threshold
            // (e.g. "9%" -> "10%") would make it intermittently wrap to
            // two lines and back, changing this card's height and hopping
            // the scroll position under the user every second. It always
            // comfortably fits the card width unwrapped; NoWrap trades an
            // impossible-in-practice overflow for a guaranteed-stable
            // height instead.
            wrapMode: Text.NoWrap
        }
        Text {
            Layout.fillWidth: true
            visible: card.subtitle.length > 0
            text: card.subtitle
            color: "#aeb4bb"
            font.pointSize: 8
            wrapMode: Text.Wrap
        }
        // CLI flags as a wrapping key/value table, rendered straight from the
        // daemon-parsed task.flags dict (sorted here for stable display only;
        // the daemon owns canonicalization). A valueless flag carries null and
        // renders "on". Falls back to the raw cmdline text when there are no
        // flags (e.g. the trivial "ollama serve").
        Flow {
            Layout.fillWidth: true
            Layout.topMargin: 2
            visible: flagCount > 0
            spacing: 5

            Repeater {
                model: card.flagList
                delegate: Row {
                    spacing: 4
                    Text {
                        text: modelData.key + ":"
                        color: "#8a9199"
                        font.pointSize: 7
                        font.family: "monospace"
                    }
                    Text {
                        // Only a valueless flag (daemon emits null) renders "on".
                        // An explicit empty value (--chat-template=) is preserved
                        // by the daemon as "" and is a real, distinct configuration,
                        // so it renders as an empty value, not "on".
                        text: (modelData.value === null || modelData.value === undefined)
                              ? "on" : modelData.value
                        color: "#c8ccd2"
                        font.pointSize: 7
                        font.family: "monospace"
                    }
                }
            }
        }

        Text {
            Layout.fillWidth: true
            visible: card.cmdline.length > 0 && flagCount === 0
            text: card.cmdline
            color: "#6a7078"
            font.pointSize: 7
            font.family: "monospace"
            wrapMode: Text.Wrap
        }
    }
}
