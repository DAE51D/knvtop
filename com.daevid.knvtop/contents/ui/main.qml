import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.components as PlasmaComponents
import org.kde.kirigami as Kirigami
import org.kde.plasma.plasmoid
import org.kde.plasma.workspace.dbus as PlasmaDBus

PlasmoidItem {
    id: root

    readonly property bool inPanel: [
        PlasmaCore.Types.TopEdge,
        PlasmaCore.Types.RightEdge,
        PlasmaCore.Types.BottomEdge,
        PlasmaCore.Types.LeftEdge,
    ].includes(Plasmoid.location)

    Plasmoid.backgroundHints: PlasmaCore.Types.DefaultBackground

    property var gpu: ({ util: null, mem_used: null, mem_total: null,
                          temp: null, power_w: null, power_cap_w: null })
    property var sys: ({ ram_used: 0, ram_total: 0, swap_used: 0, swap_total: 0,
                          load1: 0, load5: 0, load15: 0, cpu: null })
    // NPU: null on hosts without one, so every NPU element below stays hidden.
    // Present but unreadable keeps the ring and legend and shows N/A.
    property var npu: null
    readonly property bool hasNpu: !!(npu && npu.present)
    readonly property bool npuReadable: hasNpu && !!npu.readable
    property var llama: []
    property var ollama: []
    property var vllm: []
    property var sglang: []
    property var tgi: []
    property var flm: []
    property var lemonade: []
    property var other: []
    // Engine keys this widget does not know yet (a future daemon adding one):
    // key -> entry list. Rendered as grey generic cards, never dropped.
    property var extraEngines: ({})
    property var ollamaModels: []
    property var gpuProcs: []
    property string currentUser: ""
    property bool canKillAll: false

    function matchesFilters(entry) {
        var user = Plasmoid.configuration.filterUser
        if (user && user !== "All Users" && entry.user !== user) return false
        // Type filter: with every box checked (the default) nothing is filtered.
        // Otherwise an entry must match at least one checked type. Without an NPU
        // the NPU box doesn't exist, so it counts as checked.
        var wantGraphic = Plasmoid.configuration.filterGraphic
        var wantCompute = Plasmoid.configuration.filterCompute
        var wantNpu = Plasmoid.configuration.filterNpu || !root.hasNpu
        if (!(wantGraphic && wantCompute && wantNpu)) {
            var t = entry.type || []
            var ok = (wantGraphic && t.indexOf("graphic") !== -1)
                  || (wantCompute && t.indexOf("compute") !== -1)
                  || (wantNpu && root.hasNpu && t.indexOf("npu") !== -1)
            if (!ok) return false
        }
        return true
    }

    // ONE process list, not two separate views: every GPU-touching process
    // (gpuProcs) merged by pid with the recognized-by-name LLM entries
    // (llama/ollama/vllm/SGLang/TGI), which may not even show up in gpuProcs at all
    // (e.g. a pure HTTP router in front of the real GPU workers has no
    // open DRM fd of its own). "AI/LLM processes only" narrows this one
    // list down to entries with a recognized kind; it does not switch to
    // a different, disjoint list.
    readonly property var unifiedProcs: {
        var byPid = {}
        for (var i = 0; i < root.gpuProcs.length; i++) {
            var g = root.gpuProcs[i]
            byPid[g.pid] = Object.assign({ kind: null }, g)
        }
        function layer(list, kind) {
            for (var j = 0; j < list.length; j++) {
                var e = list[j]
                byPid[e.pid] = Object.assign({}, byPid[e.pid] || {}, e, { kind: kind })
            }
        }
        layer(root.llama.filter(function(l) { return l.model }), "llama")
        layer(root.ollama, "ollama")
        layer(root.vllm.filter(function(v) { return v.model }), "vllm")
        layer(root.sglang.filter(function(s) { return s.model }), "sglang")
        layer(root.tgi.filter(function(t) { return t.model }), "tgi")
        layer(root.flm.filter(function(f) { return f.model }), "flm")
        // Lemonade: the lemond gateway card and its backend children carry a
        // backend name instead of a model file, so no model filter here.
        layer(root.lemonade, "lemonade")
        layer(root.other.filter(function(o) { return o.model }), "other")
        // Unknown engine keys pass through with the raw key as their kind.
        var extraKinds = Object.keys(root.extraEngines)
        for (var x = 0; x < extraKinds.length; x++) {
            layer(root.extraEngines[extraKinds[x]], extraKinds[x])
        }
        var out = []
        for (var pid in byPid) out.push(byPid[pid])
        return out
    }

    readonly property var visibleProcs: {
        var list = root.unifiedProcs
        if (Plasmoid.configuration.llmOnly)
            list = list.filter(function(p) { return p.kind !== null })
        list = list.filter(root.matchesFilters)
        // Stable order is what keeps cards from shuffling under a scroll:
        // this list is rebuilt from scratch every poll tick (a fresh
        // /proc scan, JS object key order isn't a reliable proxy for
        // "same as last tick"), so without an explicit sort the Repeater
        // sees a different-looking array each second even when the same
        // processes are still running.
        list.sort(function(a, b) { return a.pid - b.pid })
        return list
    }

    readonly property int windowSize: 21
    property var histUtil: []
    property var histMem: []
    property var histTemp: []
    property var histPower: []
    property var histCpu: []
    property var histNpu: []
    // arrival time (ms) of each history point, for smooth time-based scrolling
    property var histTimes: []
    property int revision: 0

    property bool pollerAlive: false
    property int failedPollCount: 0
    // A few consecutive failures (not one) before showing the setup panel
    // -- avoids a flash of "not installed" during normal plasmashell
    // startup while the very first D-Bus call is still in flight.
    readonly property bool needsSetup: failedPollCount >= 3

    readonly property int tempMax: 100
    readonly property double tempFloor: 30

    // Muted secondary text: theme-aware (unlike the compact widget/graph/
    // cards, which sit on their own fixed dark Rectangle and use fixed
    // colors on purpose) since the ring row and stats row sit directly on
    // Plasma's own popup background, which follows the system color scheme.
    readonly property color mutedTextColor: Qt.rgba(
        Kirigami.Theme.textColor.r, Kirigami.Theme.textColor.g,
        Kirigami.Theme.textColor.b, 0.65)

    // line visibility toggles — persisted via config/main.xml (Plasmoid.configuration)
    // so a toggle sticks across sessions, not just plain local properties

    function fmt(v, suffix, digits) {
        if (v === null || v === undefined) return "N/A";
        return Number(v).toFixed(digits === undefined ? 0 : digits) + (suffix || "");
    }

    // "   device: NPU|GPU", only on hosts that have an NPU (otherwise nothing,
    // so GPU-only setups stay uncluttered).
    function deviceTag(entry) {
        if (!root.hasNpu) return "";
        var onNpu = entry.kind === "flm" || (entry.type && entry.type.indexOf("npu") !== -1);
        return "   device: " + (onNpu ? "NPU" : "GPU");
    }

    function mb(v) {
        if (v === null || v === undefined) return "N/A";
        return (v / 1024).toFixed(1) + " GiB";
    }

    function bytes(v) {
        if (v === null || v === undefined) return "N/A";
        return (v / 1073741824).toFixed(1) + " GiB";
    }

    function pctNorm(v, floor, max) {
        if (v === null || v === undefined) return 0;
        var p = (v - floor) * 100 / (max - floor);
        return Math.max(0, Math.min(100, p));
    }

    function latest(arr) {
        if (!arr || arr.length === 0) return 0;
        var v = arr[arr.length - 1];
        return v === null || v === undefined ? 0 : Number(v);
    }

    function pushSample(s) {
        if (s.gpu) gpu = s.gpu;
        if (s.sys) sys = s.sys;
        npu = s.npu || null;
        if (s.llm) {
            llama = s.llm.llama || [];
            ollama = s.llm.ollama || [];
            vllm = s.llm.vllm || [];
            sglang = s.llm.sglang || [];
            tgi = s.llm.tgi || [];
            flm = s.llm.flm || [];
            lemonade = s.llm.lemonade || [];
            other = s.llm.other || [];
            ollamaModels = s.llm.ollama_models || [];
            // Collect engine keys this widget does not know yet instead of
            // dropping them (they render as grey cards via unifiedProcs).
            var known = ["llama", "ollama", "vllm", "sglang", "tgi", "flm",
                         "lemonade", "other", "ollama_models"];
            var extra = {};
            for (var key in s.llm) {
                if (known.indexOf(key) === -1 && Array.isArray(s.llm[key]))
                    extra[key] = s.llm[key];
            }
            extraEngines = extra;
        }
        gpuProcs = s.gpu_procs || [];
        if (s.current_user) currentUser = s.current_user;
        if (s.can_kill_all !== undefined) canKillAll = s.can_kill_all;
        function push(arr, v) {
            arr.push(v === null || v === undefined ? null : Number(v));
            // a few points beyond the visible window stay in the buffer so the
            // line keeps running off the left edge instead of snapping
            while (arr.length > windowSize + 4) arr.shift();
        }
        push(histUtil, gpu.util);
        push(histMem, (gpu.mem_used !== null && gpu.mem_total)
                      ? gpu.mem_used * 100 / gpu.mem_total : null);
        push(histTemp, gpu.temp);
        var pwrMax = gpu.power_cap_w || 100;
        push(histPower, (gpu.power_w !== null)
                         ? Math.min(100, gpu.power_w * 100 / pwrMax) : null);
        push(histCpu, sys.cpu);
        push(histNpu, npuReadable ? npu.util : null);
        push(histTimes, Date.now());
        revision++;
    }

    function restartPoller() {
        pollerAlive = false;
        var msg = new PlasmaDBus.dbusMessage({
            service: "com.daevid.nvstats",
            path: "/com/daevid/nvstats",
            iface: "com.daevid.nvstats.Status",
            member: "Restart",
            arguments: []
        });
        PlasmaDBus.SessionBus.asyncCall(msg, () => {}, () => {});
    }

    // verb is "kill" or "restart"; the service exposes Kill()/Restart() on
    // /com/daevid/nvstats/<verb>/<pid>.
    function procAction(verb, pid) {
        pid = Math.floor(Number(pid));
        if (!(pid > 1)) return;
        // The PID rides in the object path, not as an argument: this
        // Plasma's QML dbusMessage never delivers method arguments (the
        // callee sees none, however they're typed), so these methods take
        // none and the service reads the PID off the path.
        var msg = new PlasmaDBus.dbusMessage({
            service: "com.daevid.nvstats",
            path: "/com/daevid/nvstats/" + verb + "/" + pid,
            iface: "com.daevid.nvstats.Process",
            member: verb === "kill" ? "Kill" : "Restart",
            arguments: []
        });
        PlasmaDBus.SessionBus.asyncCall(msg, (reply) => {
            if (reply.isError) {
                console.warn("knvtop: " + verb + " " + pid + " failed:", reply.error.message);
            } else if (reply.values && reply.values.length >= 2 && !reply.values[0]) {
                // the string half of the (b, s) reply arrives wrapped as {value}
                var why = reply.values[1];
                console.warn("knvtop: " + verb + " " + pid + " failed:",
                             (why && why.value !== undefined) ? why.value : why);
            }
            root.poll();
        }, (error) => {
            console.warn("knvtop: " + verb + " " + pid + " D-Bus call failed:", error);
            root.poll();
        });
    }

    function killProcess(pid) { procAction("kill", pid) }
    function restartProcess(pid) { procAction("restart", pid) }

    function poll() {
        var msg = new PlasmaDBus.dbusMessage({
            service: "com.daevid.nvstats",
            path: "/com/daevid/nvstats",
            iface: "com.daevid.nvstats.Sample",
            member: "Get",
            arguments: []
        });
        PlasmaDBus.SessionBus.asyncCall(msg, (reply) => {
            try {
                if (!reply.isError && reply.values && reply.values.length > 0) {
                    var s = JSON.parse(reply.values[0]);
                    pushSample(s);
                    pollerAlive = true;
                    failedPollCount = 0;
                } else {
                    pollerAlive = false;
                    failedPollCount++;
                }
            } catch (e) {
                pollerAlive = false;
                failedPollCount++;
            }
        }, () => {
            pollerAlive = false;
            failedPollCount++;
        });
    }

    Timer {
        interval: 1000
        repeat: true
        running: true
        onTriggered: root.poll()
    }

    // ---- compact: overlaid graph + clickable legend -------------------
    compactRepresentation: Item {
        Layout.fillWidth: inPanel
        Layout.fillHeight: inPanel
        Layout.minimumWidth: inPanel ? 160 : 280
        Layout.minimumHeight: inPanel ? 50 : 120
        Layout.preferredWidth: inPanel ? 220 : 360
        Layout.preferredHeight: inPanel ? 70 : 160
        width: inPanel ? 220 : 360
        height: inPanel ? 70 : 160

        Rectangle {
            anchors.fill: parent
            anchors.margins: 2
            color: "#101418"
            radius: 3

            Item {
                id: graphArea
                anchors.fill: parent
                anchors.bottomMargin: 12

                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showGpu
                    values: root.histUtil; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#4d9fff"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showMem
                    values: root.histMem; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#e8c33a"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showTemp
                    values: root.histTemp; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: root.tempMax
                    lineColor: "#b07fe8"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showPower
                    values: root.histPower; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#3ddc84"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: Plasmoid.configuration.showCpu
                    values: root.histCpu; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#ff8c42"
                    capacity: root.windowSize
                }
                Sparkline {
                    anchors.fill: parent
                    visible: root.npuReadable && Plasmoid.configuration.showNpu
                    values: root.histNpu; times: root.histTimes; windowSec: root.windowSize - 1
                    revision: root.revision
                    maximum: 100
                    lineColor: "#ec60a0"
                    capacity: root.windowSize
                }

                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.expanded = !root.expanded
                }
            }

            // clickable legend
            Row {
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.leftMargin: 4
                spacing: 4

                Repeater {
                    model: [
                        { label: "GPU", color: "#4d9fff", prop: "showGpu" },
                        { label: "GTT", color: "#e8c33a", prop: "showMem" },
                        { label: "TMP", color: "#b07fe8", prop: "showTemp" },
                        { label: "PWR", color: "#3ddc84", prop: "showPower" },
                        { label: "CPU", color: "#ff8c42", prop: "showCpu" },
                    ].concat(root.hasNpu ? [{ label: root.npuReadable ? "NPU" : "NPU N/A", color: "#ec60a0", prop: "showNpu" }] : [])
                    delegate: Item {
                        width: modelData.label.length > 3 ? 52 : 28
                        height: 10
                        Row {
                            anchors.fill: parent
                            spacing: 1
                            Rectangle {
                                width: 6; height: 2
                                anchors.verticalCenter: parent.verticalCenter
                                color: modelData.color
                                opacity: Plasmoid.configuration[modelData.prop] ? 1 : 0.3
                            }
                            Label {
                                anchors.verticalCenter: parent.verticalCenter
                                text: modelData.label
                                font.pointSize: 7.5
                                color: Plasmoid.configuration[modelData.prop] ? "#8a9199" : "#4a4f55"
                                opacity: Plasmoid.configuration[modelData.prop] ? 1 : 0.4
                            }
                        }
                        MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: Plasmoid.configuration[modelData.prop] = !Plasmoid.configuration[modelData.prop]
                        }
                    }
                }
            }
        }
    }

    // ---- full representation: detail panel ---------------------------
    // Plasma sizes the popup dialog from Layout.preferred/minimumWidth/Height
    // hints on this root item, not from a raw width/height assignment — an
    // Item wrapper carrying those hints (matching corestrip's FullView.qml)
    // is what keeps the dialog from ending up wider than the ScrollView
    // actually filling it.
    fullRepresentation: Item {
        Layout.minimumWidth: inPanel ? 420 : 440
        Layout.preferredWidth: inPanel ? 480 : 520
        Layout.minimumHeight: 320
        Layout.preferredHeight: inPanel ? 440 : 540

        ScrollView {
            id: scrollView
            anchors.fill: parent
            // No explicit background here on purpose: the ring row and
            // stats row are meant to sit on Plasma's own popup background,
            // which follows the system light/dark color scheme (the graph
            // and cards below have their own fixed dark Rectangle, by
            // design, like nvtop's terminal panels). Ring.qml's text and
            // the stats Row's text use PlasmaCore.Theme colors so they stay
            // legible against either.
            // ColumnLayout { width: parent.width } inside a ScrollView is a
            // classic trap: "parent" here is the ScrollView's internal
            // Flickable, whose own width can settle smaller than the
            // ScrollView's actual width depending on how contentWidth gets
            // established, leaving content narrower than the popup with a
            // permanent gap on the right. ScrollView.availableWidth is
            // derived directly from the control's own (non-circular) width
            // and is the documented way to size content to fill it exactly.
            contentWidth: availableWidth

            ColumnLayout {
                width: scrollView.availableWidth
                spacing: 8

                // title top-left; configure + pin top-right (pin rightmost),
                // same button pattern as e.g. org.kde.desktopcontainment's
                // FolderViewLayer.qml
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 2

                    Text {
                        text: "knvtop"
                        color: Kirigami.Theme.textColor
                        font.bold: true
                        font.pointSize: 10
                    }

                    Item { Layout.fillWidth: true }

                    PlasmaComponents.ToolButton {
                        icon.name: "configure"
                        onClicked: Plasmoid.internalAction("configure").trigger()
                        PlasmaComponents.ToolTip { text: "Configure…" }
                    }
                    PlasmaComponents.ToolButton {
                        checkable: true
                        icon.name: "window-pin"
                        onCheckedChanged: root.hideOnWindowDeactivate = !checked
                        PlasmaComponents.ToolTip { text: "Keep open" }
                    }
                }

                // Shown instead of the normal content when the shared
                // nvstats-service daemon isn't reachable. Installing the
                // plasmoid alone doesn't install/start that user service.
                ColumnLayout {
                    Layout.fillWidth: true
                    visible: root.needsSetup
                    spacing: 6

                    Text {
                        Layout.fillWidth: true
                        text: "nvstats-service not running"
                        color: Kirigami.Theme.negativeTextColor
                        font.bold: true
                        font.pointSize: 10
                    }
                    Text {
                        Layout.fillWidth: true
                        text: "The shared telemetry daemon isn't reachable. Install it once; both knvtop and onvtop use it:"
                        color: Kirigami.Theme.textColor
                        font.pointSize: 8
                        wrapMode: Text.Wrap
                    }
                    Rectangle {
                        Layout.fillWidth: true
                        Layout.topMargin: 4
                        color: "#101418"
                        radius: 3
                        implicitHeight: setupCmds.implicitHeight + 16
                        Text {
                            id: setupCmds
                            anchors.fill: parent
                            anchors.margins: 8
                            text: "git clone https://github.com/DAE51D/nvstats-service.git\n"
                                + "cd nvstats-service\n"
                                + "./install.sh"
                            color: "#c8ccd2"
                            font.pointSize: 8
                            font.family: "monospace"
                            wrapMode: Text.Wrap
                        }
                    }
                    Text {
                        Layout.fillWidth: true
                        Layout.topMargin: 4
                        text: "See the project README for the full setup, including the note on cross-user GPU stats (CAP_SYS_PTRACE)."
                        color: root.mutedTextColor
                        font.pointSize: 8
                        wrapMode: Text.Wrap
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    visible: !root.needsSetup
                    spacing: 8

                // 5 ring gauges in widget order: GPU MEM TMP PWR CPU (click to toggle line).
                // Not Layout.fillWidth: the row is only as wide as its 5 fixed-size
                // rings need — Qt.AlignHCenter centers that within the popup instead
                // of leaving it left-anchored with dead space to the right.
                // fillWidth + side margins: the rings flex between 44 and 72 px so the
                // row never touches the popup edges, however many gauges there are
                // (an NPU adds a sixth).
                RowLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: 14
                    Layout.rightMargin: 14
                    Layout.bottomMargin: 4
                    spacing: 6

                    Repeater {
                        model: [
                            { key: "showGpu", label: "GPU SYS", color: "#4d9fff",
                              ratio: (root.gpu.util || 0) / 100,
                              text: root.fmt(root.gpu.util, "%") },
                            { key: "showMem", label: "GTT SYS", color: "#e8c33a",
                              ratio: (root.gpu.mem_used !== null && root.gpu.mem_total)
                                     ? Math.min(1, root.gpu.mem_used / root.gpu.mem_total) : 0,
                              text: (root.gpu.mem_used !== null && root.gpu.mem_total)
                                    ? root.fmt(root.gpu.mem_used * 100 / root.gpu.mem_total, "%") : "N/A" },
                            { key: "showTemp", label: "TMP", color: "#b07fe8",
                              ratio: Math.min(1, (root.gpu.temp || 0) / root.tempMax),
                              text: root.fmt(root.gpu.temp, "°") },
                            { key: "showPower", label: "PWR", color: "#3ddc84",
                              ratio: Math.min(1, (root.gpu.power_w || 0) / (root.gpu.power_cap_w || 100)),
                              text: root.fmt(root.gpu.power_w, "W") },
                            { key: "showCpu", label: "CPU", color: "#ff8c42",
                              ratio: (root.sys.cpu || 0) / 100,
                              text: root.fmt(root.sys.cpu, "%") },
                        ].concat(root.hasNpu ? [
                            { key: "showNpu", label: "NPU", color: "#ec60a0",
                              ratio: root.npuReadable ? (root.npu.util || 0) / 100 : 0,
                              text: root.npuReadable ? root.fmt(root.npu.util, "%") : "N/A" },
                        ] : [])
                        delegate: Item {
                            Layout.fillWidth: true
                            Layout.minimumWidth: 44
                            Layout.preferredWidth: 64
                            Layout.maximumWidth: 72
                            Layout.preferredHeight: 64
                            Ring {
                                anchors.fill: parent
                                ratio: modelData.ratio
                                ringColor: modelData.color
                                valueText: modelData.text
                                label: modelData.label
                                active: Plasmoid.configuration[modelData.key]
                            }
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: Plasmoid.configuration[modelData.key] = !Plasmoid.configuration[modelData.key]
                            }
                        }
                    }
                }

                // stats chips, centered like the ring row above. Row, not
                // Flow: Flow needs a width to decide when to wrap, and
                // without one explicitly set (same trap as the ScrollView
                // width issue above) it wrapped unpredictably even though
                // these 3 short chips comfortably fit on one line. Row's
                // implicitWidth is just the sum of its children, so it
                // doesn't have that problem.
                Row {
                    Layout.alignment: Qt.AlignHCenter
                    Layout.topMargin: 2
                    spacing: 12

                    // Bold only the number that actually changes tick to
                    // tick (used/load); the total (78.0 GiB, 92.0 GiB) is
                    // fixed for this machine and stays normal weight so the
                    // live value is what pops out.
                    Text {
                        textFormat: Text.StyledText
                        text: "GTT " + (root.gpu.mem_used !== null && root.gpu.mem_total
                              ? "<b>" + (root.gpu.mem_used / 1024).toFixed(3) + "</b> GiB/"
                                + (root.gpu.mem_total / 1024).toFixed(1) + " GiB"
                              : "N/A")
                        color: root.mutedTextColor; font.pointSize: 8
                    }
                    Text {
                        textFormat: Text.StyledText
                        text: "sys <b>" + (root.sys.ram_used / 1073741824).toFixed(1) + "</b> GiB/"
                            + (root.sys.ram_total / 1073741824).toFixed(1) + " GiB"
                        color: root.mutedTextColor; font.pointSize: 8
                    }
                    Text {
                        textFormat: Text.StyledText
                        text: "load <b>" + root.sys.load1.toFixed(2) + "</b>"
                        color: root.mutedTextColor; font.pointSize: 8
                    }
                }

                // graph section

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 96
                    color: "#101418"
                    radius: 3
                    Item {
                        anchors.fill: parent
                        anchors.margins: 2
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showGpu; values: root.histUtil; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#4d9fff"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showMem; values: root.histMem; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#e8c33a"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showTemp; values: root.histTemp; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: root.tempMax; lineColor: "#b07fe8"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showPower; values: root.histPower; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#3ddc84"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: Plasmoid.configuration.showCpu; values: root.histCpu; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#ff8c42"; capacity: root.windowSize }
                        Sparkline { anchors.fill: parent; visible: root.npuReadable && Plasmoid.configuration.showNpu; values: root.histNpu; times: root.histTimes; windowSec: root.windowSize - 1; revision: root.revision; maximum: 100; lineColor: "#ec60a0"; capacity: root.windowSize }
                    }
                }

                // One process list. "AI/LLM processes only" narrows it to
                // entries with a recognized kind (see root.visibleProcs);
                // it doesn't switch to a separate, disjoint view -- with it
                // off you get everything, LLM entries included.
                Repeater {
                    model: root.visibleProcs
                    delegate: LlmCard {
                        titleColor: modelData.kind === "llama" ? "#4d9fff"
                                  : modelData.kind === "ollama" ? "#e8c33a"
                                  : modelData.kind === "vllm" ? "#b07fe8"
                                  : modelData.kind === "sglang" ? "#3ddc84"
                                  : modelData.kind === "tgi" ? "#ff8c42"
                                  : modelData.kind === "flm" ? "#ec60a0"
                                  : modelData.kind === "lemonade" ? "#d8e34b"
                                  // Every other engine kind (other, and any
                                  // unknown key from a future daemon) is grey;
                                  // only plain GPU processes (kind null) keep
                                  // the theme color.
                                  : modelData.kind === null ? Kirigami.Theme.positiveTextColor
                                  : "#9aa0a6"
                        // pid/port/model filename are already in the gray
                        // cmdline/flags text below for llama/vllm, so
                        // they're dropped from the bold title there; pid
                        // moves into the subtitle instead, de-emphasized
                        title: modelData.kind === "llama"
                                   ? "llama.cpp" + (modelData.alias ? "  [" + modelData.alias + "]" : "")
                             : modelData.kind === "ollama"
                                   ? "ollama" + (modelData.subcmd ? "  " + modelData.subcmd : "")
                              : modelData.kind === "vllm"
                                    ? "vllm" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "sglang"
                                    ? "SGLang" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "tgi"
                                    ? "Hugging Face TGI" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "flm"
                                    ? "FastFlowLM" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.kind === "lemonade"
                                    ? "Lemonade" + (modelData.backend || modelData.model || modelData.name
                                        ? "  [" + (modelData.backend || modelData.model || modelData.name) + "]"
                                        : "")
                              : modelData.kind === "other"
                                    ? "Other AI" + (modelData.model ? "  [" + modelData.model + "]" : "")
                              : modelData.name || modelData.kind
                        pid: modelData.pid
                        // Show the kill button if we have passwordless sudo
                        // (can kill any user's process), or if this process
                        // is owned by the same user as the knvtop service.
                        killable: root.canKillAll || modelData.user === root.currentUser
                        onKillRequested: (p) => root.killProcess(p)
                        // Restart = `systemctl restart` on the service that
                        // owns this pid (modelData.unit, "system:x.service"
                        // or "user:x.service"; null when it isn't in one).
                        // System units need the service's passwordless sudo.
                        unit: modelData.unit ? modelData.unit.split(":")[1] : ""
                        restartable: !!modelData.unit
                                     && (modelData.unit.indexOf("user:") === 0 || root.canKillAll)
                        onRestartRequested: (p) => root.restartProcess(p)
                        device: (root.hasNpu && (modelData.kind === "flm" || (modelData.type && modelData.type.indexOf("npu") !== -1))) ? "NPU" : "GPU"
                        gpuPct: modelData.gpu_pct
                        vramKb: modelData.vram_kb
                        cpuPct: modelData.cpu_pct
                        hostMemKb: modelData.rss_kb
                        subtitle: modelData.kind === "llama"
                                      ? "user: " + (modelData.user || "N/A")
                                        + root.deviceTag(modelData)
                                        + "   ngl: " + (modelData.ngl || "N/A")
                                        + "   ctx: " + (modelData.ctx || "N/A")
                                        + "   parallel: " + (modelData.parallel || "N/A")
                                        + "   threads: " + (modelData.threads || "N/A")
                                        + "   pid: " + modelData.pid
                                   : modelData.kind === "ollama" || modelData.kind === "vllm"
                                      || modelData.kind === "sglang" || modelData.kind === "tgi" || modelData.kind === "flm"
                                      || modelData.kind === "lemonade" || modelData.kind === "other"
                                      ? "user: " + (modelData.user || "N/A")
                                        + root.deviceTag(modelData)
                                        + "   pid: " + modelData.pid
                                  : "user: " + modelData.user
                                    + "   type: " + (modelData.type && modelData.type.length ? modelData.type.join("+") : "N/A")
                                    + root.deviceTag(modelData)
                                    + "   pid: " + modelData.pid
                        cmdline: modelData.kind === "ollama" ? modelData.cmdline : ""
                        argv: modelData.argv || []
                    }
                }

                // ollama — one card per loaded model, same treatment as
                // llama.cpp/vllm (ollama doesn't expose CLI flags per model,
                // so the subtitle carries the equivalent info instead).
                // Not a "process" (no PID), so it sits outside unifiedProcs
                // and isn't affected by the checkbox or User/Type filters
                // -- always shown alongside whichever process view is up.
                Repeater {
                    model: root.ollamaModels
                    delegate: LlmCard {
                        titleColor: "#e8c33a"
                        title: "ollama  [" + modelData.name + "]"
                        subtitle: "params: " + (modelData.parameter_size || "N/A")
                             + "   quant: " + (modelData.quantization || "N/A")
                             + "   vram: " + (modelData.size_vram ? (modelData.size_vram / 1073741824).toFixed(1) + " GiB" : "N/A")
                    }
                }
                }
            }
        }
    }

    // ---- hover tooltip: custom QML view --------------------------------
    toolTipItem: ToolTipView {
        gpu: root.gpu
        sys: root.sys
        npu: root.npu
        flm: root.flm
        llama: root.llama
        ollamaModels: root.ollamaModels
    }

    Plasmoid.contextualActions: [
        PlasmaCore.Action {
            text: i18n("Restart poller")
            icon.name: "view-refresh"
            onTriggered: root.restartPoller()
        }
    ]
}
