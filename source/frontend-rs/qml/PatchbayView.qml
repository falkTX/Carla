// SPDX-License-Identifier: GPL-2.0-or-later

import QtQuick
import QtCore
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

ColumnLayout {
    id: root
    required property var controller
    property var sceneData: ({ canvas_width: 3100, canvas_height: 2400, use_bezier: true, boxes: [], connections: [] })
    property var canvasMeters: ({ in_l: 0, in_r: 0, in_clip_l: false, in_clip_r: false, out_l: 0, out_r: 0, out_clip_l: false, out_clip_r: false })
    property var canvasNotes: []

    property real panX: 1550
    property real panY: 1200
    property real zoom: 1.0
    property bool showOverview: false
    property bool needsInitialFit: true
    Settings { id: viewports; category: "Patchbay" }
    property string viewportKey: ""
    function saveViewport() {
        if (viewportKey && !needsInitialFit)
            viewports.setValue(viewportKey, Qt.vector3d(panX, panY, zoom));
    }
    function switchViewport() {
        saveViewport();
        viewportKey = controller.project_path
            ? Qt.md5(controller.project_path) + (controller.external_patchbay ? "-system" : "-plugins") : "";
        const saved = viewportKey ? viewports.value(viewportKey) : null;
        needsInitialFit = !(saved && saved.z >= 0.2 && saved.z <= 3 && isFinite(saved.x) && isFinite(saved.y));
        if (!needsInitialFit) {
            panX = saved.x;
            panY = saved.y;
            zoom = saved.z;
        } else if (visible) parseScene();
    }
    readonly property real canvasViewportW: pbCanvas.width
    readonly property real canvasViewportH: pbCanvas.height

    onPanXChanged: if (pbCanvas) pbCanvas.requestPaint()
    onPanYChanged: if (pbCanvas) pbCanvas.requestPaint()
    onZoomChanged: if (pbCanvas) pbCanvas.requestPaint()

    // Interactive drag states
    property string dragMode: "" // "pan" | "boxes" | "port" | "rubberband" | "zoomrect" | "knife"
    property real dragStartSceneX: 0
    property real dragStartSceneY: 0
    property real dragCurSceneX: 0
    property real dragCurSceneY: 0
    property real dragStartScreenX: 0
    property real dragStartScreenY: 0
    property real panOriginX: 0
    property real panOriginY: 0
    property var boxOrigins: ({})
    property var dragSourcePort: null
    property var hoverPort: null

    // Quick node search (Ctrl+F)
    property bool searchOpen: false
    property string searchQuery: ""
    property var searchResults: []
    property int searchSelectedIdx: 0

    signal openAddPluginAt(real sceneX, real sceneY)
    signal openPluginEdit(int pluginId)
    signal openRenamePlugin(int pluginId, string currentName)
    signal openReplacePlugin(int pluginId)

    spacing: 0
    activeFocusOnTab: true
    Keys.onEscapePressed: {
        if (searchOpen) closeSearch();
        dragMode = "";
        dragSourcePort = null;
        pbCanvas.requestPaint();
    }

    function openSearch() {
        searchOpen = true;
        searchQuery = "";
        updateSearchResults();
        nodeSearchField.forceActiveFocus();
        nodeSearchField.selectAll();
    }

    function closeSearch() {
        root.forceActiveFocus();
        searchOpen = false;
        searchQuery = "";
        searchResults = [];
        searchSelectedIdx = 0;
    }

    function updateSearchResults() {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        var q = searchQuery.trim().toLowerCase();
        var terms = q.length > 0 ? q.split(/\s+/) : [];
        var matches = [];
        for (var i = 0; i < boxes.length; i++) {
            var b = boxes[i];
            var titleLower = (b.title || "").toLowerCase();
            var matchedPort = "";
            var allPorts = (b.in_ports || []).concat(b.out_ports || []);
            var hay = titleLower;
            for (var p = 0; p < allPorts.length; p++) {
                hay += " " + (allPorts[p].name || "").toLowerCase();
            }
            var ok = true;
            for (var t = 0; t < terms.length; t++) {
                if (hay.indexOf(terms[t]) < 0) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            if (terms.length > 0 && titleLower.indexOf(terms[0]) < 0) {
                for (var p2 = 0; p2 < allPorts.length; p2++) {
                    if ((allPorts[p2].name || "").toLowerCase().indexOf(terms[0]) >= 0) {
                        matchedPort = allPorts[p2].name;
                        break;
                    }
                }
            }
            var score = (q.length > 0 && titleLower.indexOf(q) === 0) ? 0
                : ((q.length > 0 && titleLower.indexOf(q) >= 0) ? 1 : 2);
            matches.push({
                box: b,
                title: b.title || "",
                matchedPort: matchedPort,
                score: score,
                splitSuffix: b.split ? (b.split_part === 1 ? " (In)" : " (Out)") : ""
            });
        }
        matches.sort(function(a, b) {
            if (a.score !== b.score) return a.score - b.score;
            return a.title.toLowerCase().localeCompare(b.title.toLowerCase());
        });
        searchResults = matches;
        searchSelectedIdx = matches.length > 0 ? 0 : -1;
    }

    function jumpToSearchMatch(idx) {
        if (idx < 0 || idx >= searchResults.length) return;
        var b = searchResults[idx].box;
        if (!b) return;
        controller.patchbay_select_boxes(b.group_id + ":" + b.split_part);
        if (zoom < 0.85) zoom = 0.95;
        panX = b.rect.x + b.rect.w * 0.5;
        panY = b.rect.y + b.rect.h * 0.5;
        pbCanvas.requestPaint();
    }

    function parseScene() {
        try {
            sceneData = JSON.parse(controller.patchbay_json);
            if (visible && needsInitialFit && sceneData.boxes && sceneData.boxes.length > 0 && pbCanvas.width > 50) {
                zoomFit();
                if (zoom < 0.7 && sceneData.boxes.length <= 4) {
                    const b = sceneData.boxes.find(b => b.selected || b.title.includes("Franca")) || sceneData.boxes[0];
                    zoom = 1.15;
                    panX = b.rect.x + b.rect.w / 2;
                    panY = b.rect.y + b.rect.h / 2;
                }
                needsInitialFit = false;
            }
            if (searchOpen) {
                updateSearchResults();
            }
            pbCanvas.requestPaint();
        } catch (e) {}
    }

    function arraysEqual(a, b) {
        if (!a || !b || a.length !== b.length) return false;
        for (var i = 0; i < a.length; i++) {
            if (a[i] !== b[i]) return false;
        }
        return true;
    }

    readonly property bool useFlatMeters: controller.meter_values !== undefined

    function parseMeters() {
        if (!root.visible || (!root.controller.show_meters && !root.controller.show_keyboard)) {
            return;
        }
        if (root.useFlatMeters) {
            if (root.controller.show_meters) {
                var mv = controller.meter_values;
                if (mv && mv.length >= 5) {
                    var fl = mv[4] | 0;
                    canvasMeters = {
                        in_l: mv[0],
                        in_r: mv[1],
                        out_l: mv[2],
                        out_r: mv[3],
                        in_clip_l: (fl & 1) !== 0,
                        in_clip_r: (fl & 2) !== 0,
                        out_clip_l: (fl & 4) !== 0,
                        out_clip_r: (fl & 8) !== 0
                    };
                }
            }
            if (root.controller.show_keyboard) {
                var nextList = controller.canvas_notes_list || [];
                if (!arraysEqual(canvasNotes, nextList)) {
                    canvasNotes = nextList;
                }
            }
            return;
        }
        try {
            var m = JSON.parse(controller.meters_json);
            if (root.controller.show_meters && m.canvas) {
                canvasMeters = m.canvas;
            }
            if (root.controller.show_keyboard) {
                var nextNotes = m.canvas_notes || [];
                if (!arraysEqual(canvasNotes, nextNotes)) {
                    canvasNotes = nextNotes;
                }
            }
        } catch (e) {}
    }

    onVisibleChanged: {
        if (visible) { parseMeters(); Qt.callLater(parseScene); }
    }

    function screenToScene(sx, sy) {
        return {
            x: panX + (sx - pbCanvas.width * 0.5) / zoom,
            y: panY + (sy - pbCanvas.height * 0.5) / zoom
        };
    }

    function sceneToScreen(px, py) {
        return {
            x: pbCanvas.width * 0.5 + (px - panX) * zoom,
            y: pbCanvas.height * 0.5 + (py - panY) * zoom
        };
    }

    function zoomFit() {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        if (boxes.length === 0) {
            panX = (sceneData ? sceneData.canvas_width : 3100) * 0.5;
            panY = (sceneData ? sceneData.canvas_height : 2400) * 0.5;
            zoom = 1.0;
            pbCanvas.requestPaint();
            return;
        }
        var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
        for (var i = 0; i < boxes.length; i++) {
            var r = boxes[i].rect;
            minX = Math.min(minX, r.x);
            minY = Math.min(minY, r.y);
            maxX = Math.max(maxX, r.x + r.w);
            maxY = Math.max(maxY, r.y + r.h);
        }
        var pad = 48;
        var bw = Math.max(1, (maxX - minX) + pad * 2);
        var bh = Math.max(1, (maxY - minY) + pad * 2);
        var vw = Math.max(200, pbCanvas.width);
        var vh = Math.max(200, pbCanvas.height);
        zoom = Math.max(0.2, Math.min(2.0, Math.min(vw / bw, vh / bh)));
        panX = (minX + maxX) * 0.5;
        panY = (minY + maxY) * 0.5;
        pbCanvas.requestPaint();
    }

    function zoomIn() { zoom = Math.min(3.0, zoom * 1.18); pbCanvas.requestPaint(); }
    function zoomOut() { zoom = Math.max(0.2, zoom / 1.18); pbCanvas.requestPaint(); }
    function zoomReset() { zoom = 1.0; pbCanvas.requestPaint(); }

    function selectAllBoxes() {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        var keys = [];
        for (var i = 0; i < boxes.length; i++) {
            keys.push(boxes[i].group_id + ":" + boxes[i].split_part);
        }
        controller.patchbay_select_boxes(keys.join(","));
    }

    function focusSelected() {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        var minX = 1e9, minY = 1e9, maxX = -1e9, maxY = -1e9;
        var found = false;
        for (var i = 0; i < boxes.length; i++) {
            if (boxes[i].selected) {
                var r = boxes[i].rect;
                minX = Math.min(minX, r.x);
                minY = Math.min(minY, r.y);
                maxX = Math.max(maxX, r.x + r.w);
                maxY = Math.max(maxY, r.y + r.h);
                found = true;
            }
        }
        if (found) {
            panX = (minX + maxX) * 0.5;
            panY = (minY + maxY) * 0.5;
            pbCanvas.requestPaint();
        }
    }

    function hitPort(sx, sy) {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        for (var i = boxes.length - 1; i >= 0; i--) {
            var b = boxes[i];
            var ins = b.in_ports || [];
            for (var j = 0; j < ins.length; j++) {
                var r = ins[j].rect;
                if (sx >= r.x - 3 && sx <= r.x + r.w + 3 && sy >= r.y - 3 && sy <= r.y + r.h + 3) {
                    return ins[j];
                }
            }
            var outs = b.out_ports || [];
            for (var k = 0; k < outs.length; k++) {
                var ro = outs[k].rect;
                if (sx >= ro.x - 3 && sx <= ro.x + ro.w + 3 && sy >= ro.y - 3 && sy <= ro.y + ro.h + 3) {
                    return outs[k];
                }
            }
        }
        return null;
    }

    function hitBox(sx, sy) {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        for (var i = boxes.length - 1; i >= 0; i--) {
            var r = boxes[i].rect;
            if (sx >= r.x && sx <= r.x + r.w && sy >= r.y && sy <= r.y + r.h) {
                return boxes[i];
            }
        }
        return null;
    }

    function portsCompatible(p1, p2) {
        if (!p1 || !p2 || p1.is_input === p2.is_input) return false;
        var mask = 0x02 | 0x04 | 0x08 | 0x10;
        var t1 = p1.hints & mask;
        var t2 = p2.hints & mask;
        if (t1 === t2) return true;
        var audioCv = ((p1.hints & 0x02) && (p2.hints & 0x04)) || ((p1.hints & 0x04) && (p2.hints & 0x02));
        return !!audioCv;
    }

    function samePort(a, b) {
        return !!a && !!b
            && a.group_id === b.group_id
            && a.port_id === b.port_id
            && a.is_input === b.is_input;
    }

    function findConnection(gOut, pOut, gIn, pIn) {
        var conns = sceneData ? (sceneData.connections || []) : [];
        for (var i = 0; i < conns.length; i++) {
            var c = conns[i];
            if (c.group_out === gOut && c.port_out === pOut && c.group_in === gIn && c.port_in === pIn) {
                return c.connection_id;
            }
        }
        return -1;
    }

    function getSelectedKeysArray() {
        var boxes = sceneData ? (sceneData.boxes || []) : [];
        var out = [];
        for (var i = 0; i < boxes.length; i++) {
            if (boxes[i].selected) out.push(boxes[i].group_id + ":" + boxes[i].split_part);
        }
        return out;
    }

    Component.onCompleted: {
        switchViewport();
        parseScene();
        parseMeters();
    }

    Connections {
        target: root.controller
        function onProject_pathChanged() { root.switchViewport(); }
        function onExternal_patchbayChanged() { root.switchViewport(); }
        function onPatchbay_jsonChanged() { root.parseScene(); }
        function onMeters_jsonChanged() { if (!root.useFlatMeters) root.parseMeters(); }
        function onMeter_valuesChanged() { if (root.visible && root.controller.show_meters) root.parseMeters(); }
        function onCanvas_notes_listChanged() { if (root.visible && root.controller.show_keyboard) root.parseMeters(); }
        function onShow_metersChanged() { if (root.controller.show_meters) root.parseMeters(); }
        function onShow_keyboardChanged() { if (root.controller.show_keyboard) root.parseMeters(); }
        function onFocus_patchbay_requested() { root.focusSelected(); }
    }

    // Native KDE Patchbay Toolbar
    Controls.ToolBar {
        id: routingTools
        readonly property bool compact: width < (root.controller.show_routing_mode_toggle ? 940 : 730)
        readonly property bool minimal: width < (root.controller.show_routing_mode_toggle ? 570 : 420)
        Layout.fillWidth: true
        clip: true
        RowLayout {
            anchors.fill: parent
            spacing: 2

            Controls.ToolButton {
                visible: root.controller.show_routing_mode_toggle
                text: routingTools.compact ? qsTr("Plugin") : qsTr("Plugin Routing")
                checkable: true
                checked: !root.controller.external_patchbay
                onClicked: {
                    root.controller.switch_external_patchbay(false);
                }
            }
            Controls.ToolButton {
                visible: root.controller.show_routing_mode_toggle
                text: routingTools.compact ? qsTr("System") : qsTr("System Routing")
                checkable: true
                checked: root.controller.external_patchbay
                onClicked: {
                    root.controller.switch_external_patchbay(true);
                }
            }
            Controls.ToolSeparator { visible: root.controller.show_routing_mode_toggle && !routingTools.minimal }

            Controls.ToolButton {
                display: routingTools.compact ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                visible: !routingTools.minimal
                text: qsTr("Refresh")
                icon.name: "view-refresh"
                enabled: root.controller.engine_running
                onClicked: root.controller.refresh_patchbay()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Refresh Patchbay (Ctrl+R)")
            }
            Controls.ToolButton {
                display: routingTools.compact ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                text: qsTr("Arrange")
                icon.name: "view-sort-ascending"
                enabled: root.controller.engine_running
                onClicked: {
                    root.controller.arrange_patchbay();
                    root.zoomFit();
                }
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Auto-arrange left-to-right grid (Ctrl+G)")
            }

            Controls.ToolSeparator { visible: !routingTools.minimal }

            Controls.ToolButton {
                display: routingTools.compact ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                text: qsTr("Auto-Fit")
                icon.name: "zoom-fit-best"
                onClicked: root.zoomFit()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Fit all nodes in view (Home)")
            }
            Controls.ToolButton {
                visible: !routingTools.minimal
                icon.name: "zoom-out"
                onClicked: root.zoomOut()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Zoom Out (Ctrl+-)")
            }
            Controls.Label {
                visible: !routingTools.minimal
                text: Math.round(root.zoom * 100) + "%"
                opacity: 0.75
                Layout.leftMargin: 4
                Layout.rightMargin: 4
            }
            Controls.ToolButton {
                visible: !routingTools.minimal
                icon.name: "zoom-in"
                onClicked: root.zoomIn()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Zoom In (Ctrl++)")
            }

            Item { Layout.fillWidth: true }

            Controls.ToolButton {
                display: routingTools.compact ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                text: qsTr("Hide Unused")
                icon.name: "view-filter"
                checkable: true
                checked: root.controller.hide_unused_ports
                onClicked: root.controller.apply_hide_unused_ports(!root.controller.hide_unused_ports)
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Hide unconnected ports on patchbay nodes")
            }

            Controls.ToolButton {
                display: routingTools.compact ? Controls.AbstractButton.IconOnly : Controls.AbstractButton.TextBesideIcon
                text: qsTr("Find")
                icon.name: "edit-find"
                checkable: true
                checked: root.searchOpen
                onClicked: root.searchOpen ? root.closeSearch() : root.openSearch()
                Controls.ToolTip.visible: hovered
                Controls.ToolTip.text: qsTr("Quick search nodes and ports (Ctrl+F)")
            }

        }
    }

    // Main Canvas + Optional Right Peak Meters
    RowLayout {
        Layout.fillWidth: true
        Layout.fillHeight: true
        spacing: 0

        Canvas {
            id: pbCanvas
            Layout.fillWidth: true
            Layout.fillHeight: true

            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()

            property var fittedTextCache: ({})
            property int fittedTextCacheSize: 0

            function drawCableCoords(ctx, x1, y1, x2, y2, useBezier, color, lineW, halfW, halfH, z, px, py) {
                var s1x = (x1 - px) * z + halfW;
                var s1y = (y1 - py) * z + halfH;
                var s2x = (x2 - px) * z + halfW;
                var s2y = (y2 - py) * z + halfH;
                ctx.beginPath();
                ctx.moveTo(s1x, s1y);
                if (useBezier) {
                    var dx = Math.abs(x2 - x1);
                    var off = Math.max(36, Math.min(240, dx * 0.5)) * z;
                    ctx.bezierCurveTo(s1x + off, s1y, s2x - off, s2y, s2x, s2y);
                } else {
                    ctx.lineTo(s2x, s2y);
                }
                ctx.strokeStyle = color;
                ctx.lineWidth = lineW;
                ctx.stroke();
            }

            function drawFittedText(ctx, text, x, y, maxW, align) {
                if (maxW <= 4) return;
                ctx.textAlign = align;
                ctx.textBaseline = "middle";
                var key = ctx.font + "|" + Math.round(maxW) + "|" + text;
                var cached = fittedTextCache[key];
                if (cached !== undefined) {
                    ctx.fillText(cached, x, y);
                    return;
                }
                var out = text;
                if (ctx.measureText(text).width > maxW) {
                    var lo = 0;
                    var hi = text.length;
                    while (lo < hi) {
                        var mid = (lo + hi + 1) >> 1;
                        if (ctx.measureText(text.slice(0, mid) + "…").width <= maxW) {
                            lo = mid;
                        } else {
                            hi = mid - 1;
                        }
                    }
                    out = text.slice(0, lo) + "…";
                }
                if (fittedTextCacheSize > 1024) {
                    fittedTextCache = {};
                    fittedTextCacheSize = 0;
                }
                fittedTextCache[key] = out;
                fittedTextCacheSize++;
                ctx.fillText(out, x, y);
            }

            onPaint: {
                var ctx = getContext("2d");
                var w = width;
                var h = height;
                ctx.clearRect(0, 0, w, h);

                // Background using KDE Kirigami theme
                ctx.fillStyle = Qt.darker(Kirigami.Theme.backgroundColor, 1.15);
                ctx.fillRect(0, 0, w, h);

                const z = root.zoom;
                const panX = root.panX;
                const panY = root.panY;
                const halfW = w * 0.5;
                const halfH = h * 0.5;
                const viewLeft = panX - halfW / z;
                const viewRight = panX + halfW / z;
                const viewTop = panY - halfH / z;
                const viewBottom = panY + halfH / z;

                // Subtle grid (zero per-line object allocations)
                var gridStep = 32 * z;
                if (gridStep >= 10) {
                    var gx0 = Math.floor(viewLeft / 32);
                    var gx1 = Math.ceil(viewRight / 32);
                    var gy0 = Math.floor(viewTop / 32);
                    var gy1 = Math.ceil(viewBottom / 32);
                    ctx.strokeStyle = Qt.alpha(Kirigami.Theme.textColor, 0.06);
                    ctx.lineWidth = 1;
                    ctx.beginPath();
                    for (var gx = gx0; gx <= gx1; gx++) {
                        var sx = (gx * 32 - panX) * z + halfW;
                        ctx.moveTo(sx, 0);
                        ctx.lineTo(sx, h);
                    }
                    for (var gy = gy0; gy <= gy1; gy++) {
                        var sy = (gy * 32 - panY) * z + halfH;
                        ctx.moveTo(0, sy);
                        ctx.lineTo(w, sy);
                    }
                    ctx.stroke();
                }

                var data = root.sceneData;
                if (!data) return;

                // Canvas boundary
                var c0x = (0 - panX) * z + halfW;
                var c0y = (0 - panY) * z + halfH;
                var c1x = ((data.canvas_width || 3100) - panX) * z + halfW;
                var c1y = ((data.canvas_height || 2400) - panY) * z + halfH;
                ctx.strokeStyle = Qt.alpha(Kirigami.Theme.textColor, 0.18);
                ctx.lineWidth = 1;
                ctx.strokeRect(c0x, c0y, c1x - c0x, c1y - c0y);

                // Draw boxes & ports in scene coordinate space so text scales identically with boxes at every zoom level
                var boxes = data.boxes || [];
                var tip = 6.0;
                var hdrH = 26.0;
                var hdrFont = "bold " + Math.min(16, Math.round(Kirigami.Units.gridUnit * 0.76)) + "px " + Kirigami.Theme.defaultFont.family;
                var portFont = Math.min(14, Math.round(Kirigami.Units.gridUnit * 0.68)) + "px " + Kirigami.Theme.defaultFont.family;
                var invZ = 1.0 / Math.max(0.05, z);

                ctx.save();
                ctx.translate(halfW, halfH);
                ctx.scale(z, z);
                ctx.translate(-panX, -panY);

                for (var i = 0; i < boxes.length; i++) {
                    var b = boxes[i];
                    var bx = b.rect.x;
                    var by = b.rect.y;
                    var bw = b.rect.w;
                    var bh = b.rect.h;
                    if (bx + bw < viewLeft || by + bh < viewTop || bx > viewRight || by > viewBottom) continue;

                    // Box body
                    ctx.fillStyle = Kirigami.Theme.backgroundColor;
                    ctx.fillRect(bx, by, bw, bh);

                    // Box header
                    ctx.fillStyle = Kirigami.Theme.alternateBackgroundColor;
                    ctx.fillRect(bx, by, bw, hdrH);

                    // Border
                    ctx.strokeStyle = b.selected ? Kirigami.Theme.highlightColor : Qt.alpha(Kirigami.Theme.textColor, 0.35);
                    ctx.lineWidth = (b.selected ? 2.0 : 1.0) * invZ;
                    ctx.strokeRect(bx, by, bw, bh);

                    // Header title
                    if (z >= 0.45) {
                        var prefix = b.icon === 2 ? "◈ " : (b.icon === 3 ? "◆ " : (b.icon === 1 ? "▪ " : ""));
                        var suffix = (b.hidden_port_count && b.hidden_port_count > 0)
                            ? (" (+" + b.hidden_port_count + ")")
                            : "";
                        ctx.fillStyle = Kirigami.Theme.textColor;
                        ctx.font = hdrFont;
                        drawFittedText(ctx, prefix + b.title + suffix, bx + bw * 0.5, by + hdrH * 0.5, bw - 12.0, "center");
                    }

                    // Input ports
                    var ins = b.in_ports || [];
                    for (var j = 0; j < ins.length; j++) {
                        var pi = ins[j];
                        var px = pi.rect.x;
                        var py = pi.rect.y;
                        var pw = pi.rect.w;
                        var ph = pi.rect.h;
                        var isInActive = root.dragMode === "port"
                            && (root.samePort(pi, root.dragSourcePort) || root.samePort(pi, root.hoverPort));
                        var isInHover = root.dragMode === "" && root.samePort(pi, root.hoverPort);
                        ctx.beginPath();
                        ctx.moveTo(px, py);
                        ctx.lineTo(px + pw - tip, py);
                        ctx.lineTo(px + pw, py + ph * 0.5);
                        ctx.lineTo(px + pw - tip, py + ph);
                        ctx.lineTo(px, py + ph);
                        ctx.closePath();
                        ctx.fillStyle = isInActive
                            ? Qt.lighter(pi.color || "#4E7AA8", 1.18)
                            : (pi.color || "#4E7AA8");
                        ctx.fill();
                        if (isInActive) {
                            ctx.strokeStyle = "#FFFFFF";
                            ctx.lineWidth = Math.max(1.8 * invZ, 2.0);
                        } else if (isInHover) {
                            ctx.strokeStyle = "rgba(255,255,255,0.7)";
                            ctx.lineWidth = Math.max(1.2 * invZ, 1.4);
                        } else {
                            ctx.strokeStyle = "rgba(0,0,0,0.35)";
                            ctx.lineWidth = 0.8 * invZ;
                        }
                        ctx.stroke();

                        if (z >= 0.65) {
                            ctx.fillStyle = "#F8FAFC";
                            ctx.font = portFont;
                            drawFittedText(ctx, pi.name, px + 5.0, py + ph * 0.5, pw - tip - 8.0, "left");
                        }
                    }

                    // Output ports
                    var outs = b.out_ports || [];
                    for (var k = 0; k < outs.length; k++) {
                        var po = outs[k];
                        var pox = po.rect.x;
                        var poy = po.rect.y;
                        var pow = po.rect.w;
                        var poh = po.rect.h;
                        var isOutActive = root.dragMode === "port"
                            && (root.samePort(po, root.dragSourcePort) || root.samePort(po, root.hoverPort));
                        var isOutHover = root.dragMode === "" && root.samePort(po, root.hoverPort);
                        ctx.beginPath();
                        ctx.moveTo(pox + tip, poy);
                        ctx.lineTo(pox + pow, poy);
                        ctx.lineTo(pox + pow, poy + poh);
                        ctx.lineTo(pox + tip, poy + poh);
                        ctx.lineTo(pox, poy + poh * 0.5);
                        ctx.closePath();
                        ctx.fillStyle = isOutActive
                            ? Qt.lighter(po.color || "#4E7AA8", 1.18)
                            : (po.color || "#4E7AA8");
                        ctx.fill();
                        if (isOutActive) {
                            ctx.strokeStyle = "#FFFFFF";
                            ctx.lineWidth = Math.max(1.8 * invZ, 2.0);
                        } else if (isOutHover) {
                            ctx.strokeStyle = "rgba(255,255,255,0.7)";
                            ctx.lineWidth = Math.max(1.2 * invZ, 1.4);
                        } else {
                            ctx.strokeStyle = "rgba(0,0,0,0.35)";
                            ctx.lineWidth = 0.8 * invZ;
                        }
                        ctx.stroke();

                        if (z >= 0.65) {
                            ctx.fillStyle = "#F8FAFC";
                            ctx.font = portFont;
                            drawFittedText(ctx, po.name, pox + pow - 5.0, poy + poh * 0.5, pow - tip - 8.0, "right");
                        }
                    }
                }

                ctx.restore();

                // Draw cables (viewport-culled, zero temporary object allocations)
                var conns = data.connections || [];
                var useBez = !!data.use_bezier;
                var cablePad = useBez ? 260 : 12;
                for (var cIdx = 0; cIdx < conns.length; cIdx++) {
                    var c = conns[cIdx];
                    var minX = Math.min(c.x1, c.x2) - cablePad;
                    var maxX = Math.max(c.x1, c.x2) + cablePad;
                    var minY = Math.min(c.y1, c.y2) - 12;
                    var maxY = Math.max(c.y1, c.y2) + 12;
                    if (maxX < viewLeft || minX > viewRight || maxY < viewTop || minY > viewBottom)
                        continue;
                    var lw = c.selected ? Math.max(1.8, Math.min(5, 2.8 * z)) : Math.max(1.2, Math.min(4, 2.0 * z));
                    var col = c.selected ? Qt.lighter(c.color || "#60A5FA", 1.2) : (c.color || "#60A5FA");
                    drawCableCoords(ctx, c.x1, c.y1, c.x2, c.y2, useBez, col, lw, halfW, halfH, z, panX, panY);
                }

                // Active port-drag cable preview
                if (root.dragMode === "port" && root.dragSourcePort) {
                    var sp = root.dragSourcePort;
                    var curX = root.hoverPort ? root.hoverPort.anchor_x : root.dragCurSceneX;
                    var curY = root.hoverPort ? root.hoverPort.anchor_y : root.dragCurSceneY;
                    if (sp.is_input) {
                        drawCableCoords(ctx, curX, curY, sp.anchor_x, sp.anchor_y, useBez, "#FACC15", 2.2, halfW, halfH, z, panX, panY);
                    } else {
                        drawCableCoords(ctx, sp.anchor_x, sp.anchor_y, curX, curY, useBez, "#FACC15", 2.2, halfW, halfH, z, panX, panY);
                    }
                }

                // Rubberband selection
                if (root.dragMode === "rubberband") {
                    var ra = root.sceneToScreen(root.dragStartSceneX, root.dragStartSceneY);
                    var rb = root.sceneToScreen(root.dragCurSceneX, root.dragCurSceneY);
                    ctx.fillStyle = Qt.alpha(Kirigami.Theme.highlightColor, 0.18);
                    ctx.fillRect(Math.min(ra.x, rb.x), Math.min(ra.y, rb.y), Math.abs(rb.x - ra.x), Math.abs(rb.y - ra.y));
                    ctx.strokeStyle = Kirigami.Theme.highlightColor;
                    ctx.lineWidth = 1;
                    ctx.strokeRect(Math.min(ra.x, rb.x), Math.min(ra.y, rb.y), Math.abs(rb.x - ra.x), Math.abs(rb.y - ra.y));
                }

                // Zoom rectangle
                if (root.dragMode === "zoomrect") {
                    var za = root.sceneToScreen(root.dragStartSceneX, root.dragStartSceneY);
                    var zb = root.sceneToScreen(root.dragCurSceneX, root.dragCurSceneY);
                    ctx.fillStyle = "rgba(250, 204, 21, 0.18)";
                    ctx.fillRect(Math.min(za.x, zb.x), Math.min(za.y, zb.y), Math.abs(zb.x - za.x), Math.abs(zb.y - za.y));
                    ctx.strokeStyle = "#FACC15";
                    ctx.lineWidth = 1.2;
                    ctx.strokeRect(Math.min(za.x, zb.x), Math.min(za.y, zb.y), Math.abs(zb.x - za.x), Math.abs(zb.y - za.y));
                }

                // Cable knife line
                if (root.dragMode === "knife") {
                    var ka = root.sceneToScreen(root.dragStartSceneX, root.dragStartSceneY);
                    var kb = root.sceneToScreen(root.dragCurSceneX, root.dragCurSceneY);
                    ctx.beginPath();
                    ctx.moveTo(ka.x, ka.y);
                    ctx.lineTo(kb.x, kb.y);
                    ctx.strokeStyle = "#EF4444";
                    ctx.lineWidth = 2;
                    ctx.stroke();
                }
            }

            MouseArea {
                id: pbMouse
                anchors.fill: parent
                acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
                hoverEnabled: true

                onWheel: function(wheel) {
                    root.forceActiveFocus();
                    var before = root.screenToScene(wheel.x, wheel.y);
                    var factor = wheel.angleDelta.y > 0 ? 1.12 : (1.0 / 1.12);
                    root.zoom = Math.max(0.2, Math.min(3.0, root.zoom * factor));
                    var after = root.screenToScene(wheel.x, wheel.y);
                    root.panX += before.x - after.x;
                    root.panY += before.y - after.y;
                    pbCanvas.requestPaint();
                }

                onPressed: function(mouse) {
                    root.forceActiveFocus();
                    var ctrl = (mouse.modifiers & Qt.ControlModifier) !== 0;
                    var shift = (mouse.modifiers & Qt.ShiftModifier) !== 0;
                    var sp = root.screenToScene(mouse.x, mouse.y);
                    root.dragStartSceneX = sp.x;
                    root.dragStartSceneY = sp.y;
                    root.dragCurSceneX = sp.x;
                    root.dragCurSceneY = sp.y;
                    root.dragStartScreenX = mouse.x;
                    root.dragStartScreenY = mouse.y;

                    if (mouse.button === Qt.MiddleButton) {
                        if (ctrl) {
                            root.dragMode = "knife";
                        } else {
                            root.dragMode = "pan";
                            root.panOriginX = root.panX;
                            root.panOriginY = root.panY;
                        }
                        pbCanvas.requestPaint();
                        return;
                    }

                    if (mouse.button === Qt.RightButton) {
                        if (ctrl) {
                            root.dragMode = "zoomrect";
                            pbCanvas.requestPaint();
                            return;
                        }
                        var hp = root.hitPort(sp.x, sp.y);
                        if (hp) {
                            portCtxMenu.openForPort(hp);
                            return;
                        }
                        var hb = root.hitBox(sp.x, sp.y);
                        if (hb) {
                            boxCtxMenu.openForBox(hb);
                            return;
                        }
                        canvasCtxMenu.openAt(sp.x, sp.y);
                        return;
                    }

                    // Left button
                    var port = root.hitPort(sp.x, sp.y);
                    if (port) {
                        root.dragMode = "port";
                        root.dragSourcePort = port;
                        root.hoverPort = null;
                        pbCanvas.requestPaint();
                        return;
                    }

                    var box = root.hitBox(sp.x, sp.y);
                    if (box) {
                        var bKey = box.group_id + ":" + box.split_part;
                        var selKeys = root.getSelectedKeysArray();
                        if (ctrl || shift) {
                            var idx = selKeys.indexOf(bKey);
                            if (idx >= 0) selKeys.splice(idx, 1); else selKeys.push(bKey);
                            root.controller.patchbay_select_boxes(selKeys.join(","));
                        } else if (!box.selected) {
                            selKeys = [bKey];
                            root.controller.patchbay_select_boxes(bKey);
                        }
                        var origins = {};
                        var boxes = root.sceneData.boxes || [];
                        for (var i = 0; i < boxes.length; i++) {
                            var k = boxes[i].group_id + ":" + boxes[i].split_part;
                            if (selKeys.indexOf(k) >= 0) {
                                origins[k] = {
                                    group_id: boxes[i].group_id,
                                    split_part: boxes[i].split_part,
                                    x: boxes[i].rect.x,
                                    y: boxes[i].rect.y
                                };
                            }
                        }
                        root.boxOrigins = origins;
                        root.dragMode = "boxes";
                        return;
                    }

                    if (!ctrl && !shift) {
                        root.controller.patchbay_select_boxes("");
                    }
                    root.dragMode = "rubberband";
                    pbCanvas.requestPaint();
                }

                onExited: {
                    if (root.dragMode === "" && root.hoverPort !== null) {
                        root.hoverPort = null;
                        pbCanvas.requestPaint();
                    }
                }

                onPositionChanged: function(mouse) {
                    var sp = root.screenToScene(mouse.x, mouse.y);
                    if (root.dragMode === "") {
                        var hp = root.hitPort(sp.x, sp.y);
                        if (!root.samePort(hp, root.hoverPort) && (hp !== null || root.hoverPort !== null)) {
                            root.hoverPort = hp;
                            pbCanvas.requestPaint();
                        }
                        return;
                    }
                    root.dragCurSceneX = sp.x;
                    root.dragCurSceneY = sp.y;

                    if (root.dragMode === "pan") {
                        root.panX = root.panOriginX - (mouse.x - root.dragStartScreenX) / root.zoom;
                        root.panY = root.panOriginY - (mouse.y - root.dragStartScreenY) / root.zoom;
                        pbCanvas.requestPaint();
                    } else if (root.dragMode === "boxes") {
                        var dx = sp.x - root.dragStartSceneX;
                        var dy = sp.y - root.dragStartSceneY;
                        // Mutate local sceneData directly during drag (0 FFI / 0 JSON round-trips per mouse move)
                        var sd = root.sceneData;
                        if (sd && sd.boxes) {
                            var movedAnchors = {};
                            for (var bi = 0; bi < sd.boxes.length; bi++) {
                                var bx = sd.boxes[bi];
                                var bkey = bx.group_id + ":" + bx.split_part;
                                var orig = root.boxOrigins[bkey];
                                if (!orig) continue;
                                var nx = orig.x + dx;
                                var ny = orig.y + dy;
                                var ddx = nx - bx.rect.x;
                                var ddy = ny - bx.rect.y;
                                if (ddx === 0 && ddy === 0) continue;
                                bx.rect.x = nx;
                                bx.rect.y = ny;
                                var ips = bx.in_ports || [];
                                for (var pi = 0; pi < ips.length; pi++) {
                                    ips[pi].rect.x += ddx;
                                    ips[pi].rect.y += ddy;
                                    ips[pi].anchor_x += ddx;
                                    ips[pi].anchor_y += ddy;
                                    movedAnchors[bx.group_id + ":" + ips[pi].port_id + ":1"] = ips[pi];
                                }
                                var ops = bx.out_ports || [];
                                for (var po = 0; po < ops.length; po++) {
                                    ops[po].rect.x += ddx;
                                    ops[po].rect.y += ddy;
                                    ops[po].anchor_x += ddx;
                                    ops[po].anchor_y += ddy;
                                    movedAnchors[bx.group_id + ":" + ops[po].port_id + ":0"] = ops[po];
                                }
                            }
                            var cns = sd.connections || [];
                            for (var ci = 0; ci < cns.length; ci++) {
                                var cn = cns[ci];
                                var outP = movedAnchors[cn.group_out + ":" + cn.port_out + ":0"];
                                if (outP) { cn.x1 = outP.anchor_x; cn.y1 = outP.anchor_y; }
                                var inP = movedAnchors[cn.group_in + ":" + cn.port_in + ":1"];
                                if (inP) { cn.x2 = inP.anchor_x; cn.y2 = inP.anchor_y; }
                            }
                        }
                        pbCanvas.requestPaint();
                    } else if (root.dragMode === "port") {
                        var cand = root.hitPort(sp.x, sp.y);
                        root.hoverPort = (cand && root.portsCompatible(root.dragSourcePort, cand)) ? cand : null;
                        pbCanvas.requestPaint();
                    } else {
                        pbCanvas.requestPaint();
                    }
                }

                onReleased: function(mouse) {
                    var mode = root.dragMode;
                    root.dragMode = "";
                    var sp = root.screenToScene(mouse.x, mouse.y);

                    if (mode === "boxes") {
                        var dx = sp.x - root.dragStartSceneX;
                        var dy = sp.y - root.dragStartSceneY;
                        var moves = [];
                        var committed = {};
                        for (var k in root.boxOrigins) {
                            var o = root.boxOrigins[k];
                            moves.push({
                                group_id: o.group_id,
                                split_part: o.split_part,
                                x: o.x + dx,
                                y: o.y + dy
                            });
                        }
                        if (moves.length > 0) {
                            root.controller.patchbay_move_boxes(JSON.stringify(moves));
                        }
                        for (var k2 in root.boxOrigins) {
                            var gid = root.boxOrigins[k2].group_id;
                            if (!committed[gid]) {
                                committed[gid] = true;
                                root.controller.patchbay_commit_group_pos(gid);
                            }
                        }
                    } else if (mode === "port" && root.dragSourcePort) {
                        var dst = root.hitPort(sp.x, sp.y);
                        if (dst && root.portsCompatible(root.dragSourcePort, dst)) {
                            var gOut = root.dragSourcePort.is_input ? dst.group_id : root.dragSourcePort.group_id;
                            var pOut = root.dragSourcePort.is_input ? dst.port_id : root.dragSourcePort.port_id;
                            var gIn = root.dragSourcePort.is_input ? root.dragSourcePort.group_id : dst.group_id;
                            var pIn = root.dragSourcePort.is_input ? root.dragSourcePort.port_id : dst.port_id;
                            var existing = root.findConnection(gOut, pOut, gIn, pIn);
                            if (existing >= 0) {
                                root.controller.patchbay_disconnect(existing);
                            } else {
                                root.controller.patchbay_connect(gOut, pOut, gIn, pIn);
                            }
                        }
                        root.dragSourcePort = null;
                        root.hoverPort = null;
                    } else if (mode === "rubberband") {
                        var x0 = Math.min(root.dragStartSceneX, sp.x);
                        var y0 = Math.min(root.dragStartSceneY, sp.y);
                        var x1 = Math.max(root.dragStartSceneX, sp.x);
                        var y1 = Math.max(root.dragStartSceneY, sp.y);
                        if ((x1 - x0) > 4 || (y1 - y0) > 4) {
                            var boxes = root.sceneData.boxes || [];
                            var sel = [];
                            for (var i = 0; i < boxes.length; i++) {
                                var r = boxes[i].rect;
                                if (r.x < x1 && (r.x + r.w) > x0 && r.y < y1 && (r.y + r.h) > y0) {
                                    sel.push(boxes[i].group_id + ":" + boxes[i].split_part);
                                }
                            }
                            root.controller.patchbay_select_boxes(sel.join(","));
                        }
                    } else if (mode === "zoomrect") {
                        var zx0 = Math.min(root.dragStartSceneX, sp.x);
                        var zy0 = Math.min(root.dragStartSceneY, sp.y);
                        var zx1 = Math.max(root.dragStartSceneX, sp.x);
                        var zy1 = Math.max(root.dragStartSceneY, sp.y);
                        if ((zx1 - zx0) > 20 && (zy1 - zy0) > 20) {
                            root.zoom = Math.max(0.2, Math.min(3.0, Math.min(pbCanvas.width / (zx1 - zx0), pbCanvas.height / (zy1 - zy0))));
                            root.panX = (zx0 + zx1) * 0.5;
                            root.panY = (zy0 + zy1) * 0.5;
                        }
                    } else if (mode === "knife") {
                        root.controller.patchbay_cut_line(root.dragStartSceneX, root.dragStartSceneY, sp.x, sp.y);
                    }
                    pbCanvas.requestPaint();
                }
            }

            Minimap {
                visible: root.showOverview && parent.width > 480 && parent.height > 300
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.margins: Kirigami.Units.largeSpacing
                width: Math.min(210, parent.width / 4)
                height: width * 0.6
                sceneData: root.sceneData
                panX: root.panX
                panY: root.panY
                zoom: root.zoom
                viewportW: parent.width
                viewportH: parent.height
                onPanRequested: (x, y) => { root.panX = x; root.panY = y; }
            }
            Controls.Label {
                anchors.bottom: parent.bottom
                anchors.horizontalCenter: parent.horizontalCenter
                visible: root.dragMode === "port" || root.dragMode === "knife"
                text: root.dragMode === "port" ? qsTr("Drag to connect · Esc to cancel") : qsTr("Cut cables · Esc to cancel")
                padding: Kirigami.Units.smallSpacing
                background: Rectangle { color: Kirigami.Theme.backgroundColor }
            }

            // Floating Quick Node Search Overlay (Ctrl+F)
            Rectangle {
                id: searchOverlay
                visible: root.searchOpen
                anchors.top: parent.top
                anchors.right: parent.right
                anchors.topMargin: 10
                anchors.rightMargin: 10
                width: Math.min(340, parent.width - 20)
                height: searchCol.implicitHeight + 16
                radius: 6
                z: 40
                color: Kirigami.Theme.backgroundColor
                border.width: 1
                border.color: Kirigami.Theme.highlightColor

                ColumnLayout {
                    id: searchCol
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.margins: 8
                    spacing: 6

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 4
                        Kirigami.SearchField {
                            id: nodeSearchField
                            focusSequence: ""
                            Component.onCompleted: if ("focusSequences" in nodeSearchField) nodeSearchField.focusSequences = []
                            Layout.fillWidth: true
                            placeholderText: qsTr("Find node or port…")
                            text: root.searchQuery
                            onTextChanged: {
                                root.searchQuery = text;
                                root.updateSearchResults();
                                if (root.searchSelectedIdx >= 0) {
                                    root.jumpToSearchMatch(root.searchSelectedIdx);
                                }
                            }
                            Keys.onEscapePressed: root.closeSearch()
                            Keys.onDownPressed: {
                                if (root.searchResults.length > 0) {
                                    root.searchSelectedIdx = (root.searchSelectedIdx + 1) % root.searchResults.length;
                                    root.jumpToSearchMatch(root.searchSelectedIdx);
                                }
                            }
                            Keys.onUpPressed: {
                                if (root.searchResults.length > 0) {
                                    root.searchSelectedIdx = (root.searchSelectedIdx - 1 + root.searchResults.length) % root.searchResults.length;
                                    root.jumpToSearchMatch(root.searchSelectedIdx);
                                }
                            }
                            Keys.onReturnPressed: {
                                if (root.searchSelectedIdx >= 0) {
                                    root.jumpToSearchMatch(root.searchSelectedIdx);
                                }
                                root.closeSearch();
                            }
                            Keys.onEnterPressed: {
                                if (root.searchSelectedIdx >= 0) {
                                    root.jumpToSearchMatch(root.searchSelectedIdx);
                                }
                                root.closeSearch();
                            }
                        }
                        Controls.ToolButton {
                            icon.name: "dialog-close"
                            onClicked: root.closeSearch()
                            Controls.ToolTip.visible: hovered
                            Controls.ToolTip.text: qsTr("Close (Esc)")
                        }
                    }

                    Controls.Label {
                        visible: root.searchResults.length === 0
                        text: qsTr("No matching nodes")
                        opacity: 0.65
                        font.pointSize: Kirigami.Theme.smallFont.pointSize
                    }

                    ListView {
                        visible: root.searchResults.length > 0
                        Layout.fillWidth: true
                        Layout.preferredHeight: Math.min(220, root.searchResults.length * 28)
                        clip: true
                        model: root.searchResults
                        currentIndex: root.searchSelectedIdx

                        delegate: Controls.ItemDelegate {
                            required property var modelData
                            required property int index
                            width: ListView.view.width
                            height: 28
                            highlighted: index === root.searchSelectedIdx
                            contentItem: RowLayout {
                                spacing: 6
                                Controls.Label {
                                    Layout.fillWidth: true
                                    elide: Text.ElideRight
                                    text: modelData.title + modelData.splitSuffix
                                }
                                Controls.Label {
                                    visible: modelData.matchedPort.length > 0
                                    text: modelData.matchedPort
                                    opacity: 0.65
                                    font.pointSize: Kirigami.Theme.smallFont.pointSize
                                }
                            }
                            onClicked: {
                                root.searchSelectedIdx = index;
                                root.jumpToSearchMatch(index);
                                root.closeSearch();
                            }
                        }
                    }
                }
            }
        }

        // Optional vertical Peak Meters panel (Settings -> Show Patchbay Peak Meters)
        Controls.Pane {
            visible: root.controller.show_meters
            Layout.fillHeight: true
            Layout.preferredWidth: 58
            padding: 6
            ColumnLayout {
                anchors.fill: parent
                spacing: 4
                Controls.Label {
                    Layout.alignment: Qt.AlignHCenter
                    text: qsTr("In / Out")
                    opacity: 0.75
                    font.pointSize: Kirigami.Theme.smallFont.pointSize
                }
                RowLayout {
                    Layout.fillHeight: true
                    Layout.alignment: Qt.AlignHCenter
                    spacing: 4
                    PeakMeter {
                        Layout.preferredWidth: 18
                        Layout.fillHeight: true
                        vertical: true
                        channels: 2
                        baseColor: "#4ADE80"
                        levelL: root.canvasMeters.in_l || 0
                        levelR: root.canvasMeters.in_r || 0
                        clipL: !!root.canvasMeters.in_clip_l
                        clipR: !!root.canvasMeters.in_clip_r
                        tooltipText: qsTr("Selected plugin input peak")
                    }
                    PeakMeter {
                        Layout.preferredWidth: 18
                        Layout.fillHeight: true
                        vertical: true
                        channels: 2
                        baseColor: "#38BDF8"
                        levelL: root.canvasMeters.out_l || 0
                        levelR: root.canvasMeters.out_r || 0
                        clipL: !!root.canvasMeters.out_clip_l
                        clipR: !!root.canvasMeters.out_clip_r
                        tooltipText: qsTr("Selected plugin output peak")
                    }
                }
            }
        }
    }

    // Optional bottom Piano Keyboard (Settings -> Show Patchbay Keyboard)
    Controls.Pane {
        visible: root.controller.show_keyboard
        Layout.fillWidth: true
        padding: 6
        PianoKeyboard {
            anchors.fill: parent
            activeEnabled: root.controller.selected_patchbay_plugin_id >= 0
            externalNotes: root.canvasNotes
            onNoteOn: function(ch, note, vel) { root.controller.send_canvas_midi_note(ch, note, vel); }
            onNoteOff: function(ch, note) { root.controller.send_canvas_midi_note(ch, note, 0); }
        }
    }

    // --- Context Menus ---

    Controls.Menu {
        id: canvasCtxMenu
        property real targetSceneX: 0
        property real targetSceneY: 0
        function openAt(sx, sy) {
            targetSceneX = sx;
            targetSceneY = sy;
            popup();
        }

        Controls.MenuItem {
            text: qsTr("Add Plugin…")
            icon.name: "list-add"
            enabled: root.controller.engine_running
            onTriggered: root.openAddPluginAt(canvasCtxMenu.targetSceneX, canvasCtxMenu.targetSceneY)
        }
        Controls.MenuSeparator {}
        Controls.MenuItem {
            text: qsTr("Arrange")
            icon.name: "view-sort-ascending"
            onTriggered: { root.controller.arrange_patchbay(); root.zoomFit(); }
        }
        Controls.MenuItem {
            text: qsTr("Refresh")
            icon.name: "view-refresh"
            onTriggered: root.controller.refresh_patchbay()
        }
        Controls.MenuSeparator {}
        Controls.MenuItem { text: qsTr("Auto-Fit"); icon.name: "zoom-fit-best"; onTriggered: root.zoomFit() }
        Controls.MenuItem { text: qsTr("Zoom 100%"); icon.name: "zoom-original"; onTriggered: root.zoomReset() }
    }

    Controls.Menu {
        id: boxCtxMenu
        property var targetBox: null
        property bool targetPluginActive: true
        function openForBox(b) {
            targetBox = b;
            targetPluginActive = (b && b.plugin_id >= 0) ? root.controller.is_plugin_active(b.plugin_id) : false;
            popup();
        }

        Controls.MenuItem {
            text: (boxCtxMenu.targetBox && boxCtxMenu.targetBox.split) ? qsTr("Join") : qsTr("Split")
            enabled: boxCtxMenu.targetBox && (boxCtxMenu.targetBox.split || boxCtxMenu.targetBox.can_split)
            onTriggered: {
                if (boxCtxMenu.targetBox.split) {
                    root.controller.patchbay_join_group(boxCtxMenu.targetBox.group_id);
                } else {
                    root.controller.patchbay_split_group(boxCtxMenu.targetBox.group_id);
                }
            }
        }
        Controls.MenuItem {
            text: (boxCtxMenu.targetBox && boxCtxMenu.targetBox.hide_unused_ports)
                ? qsTr("Show All Ports")
                : qsTr("Hide Unused Ports")
            enabled: boxCtxMenu.targetBox && !root.controller.hide_unused_ports
            onTriggered: root.controller.patchbay_toggle_group_hide_unused(boxCtxMenu.targetBox.group_id)
        }
        Controls.MenuItem {
            text: qsTr("Disconnect All")
            icon.name: "network-disconnect"
            onTriggered: root.controller.patchbay_disconnect_group(boxCtxMenu.targetBox.group_id)
        }
        Controls.MenuSeparator { visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0 }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Active")
            checkable: true
            checked: boxCtxMenu.targetPluginActive
            onTriggered: root.controller.set_plugin_active(boxCtxMenu.targetBox.plugin_id, !boxCtxMenu.targetPluginActive)
        }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Edit Parameters")
            icon.name: "view-media-equalizer"
            onTriggered: root.openPluginEdit(boxCtxMenu.targetBox.plugin_id)
        }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Show Custom UI")
            icon.name: "window-new"
            onTriggered: root.controller.toggle_custom_ui(boxCtxMenu.targetBox.plugin_id)
        }
        Controls.MenuSeparator { visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0 }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Clone")
            icon.name: "edit-copy"
            onTriggered: root.controller.clone_plugin(boxCtxMenu.targetBox.plugin_id)
        }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Rename…")
            icon.name: "edit-rename"
            onTriggered: root.openRenamePlugin(boxCtxMenu.targetBox.plugin_id, boxCtxMenu.targetBox.title)
        }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Replace…")
            onTriggered: root.openReplacePlugin(boxCtxMenu.targetBox.plugin_id)
        }
        Controls.MenuItem {
            visible: boxCtxMenu.targetBox && boxCtxMenu.targetBox.plugin_id >= 0
            text: qsTr("Remove")
            icon.name: "edit-delete"
            onTriggered: root.controller.remove_plugin(boxCtxMenu.targetBox.plugin_id)
        }
    }

    Controls.Menu {
        id: portCtxMenu
        property var targetPort: null
        property var connectCandidates: []
        property var disconnectCandidates: []

        function openForPort(p) {
            targetPort = p;
            var boxes = root.sceneData ? (root.sceneData.boxes || []) : [];
            var conns = root.sceneData ? (root.sceneData.connections || []) : [];
            var groupNames = {};
            var allPorts = [];
            for (var i = 0; i < boxes.length; i++) {
                groupNames[boxes[i].group_id] = boxes[i].title;
                var list = (boxes[i].in_ports || []).concat(boxes[i].out_ports || []);
                for (var j = 0; j < list.length; j++) allPorts.push(list[j]);
            }

            var dis = [];
            for (var ci = 0; ci < conns.length; ci++) {
                var c = conns[ci];
                if (!p.is_input && c.group_out === p.group_id && c.port_out === p.port_id) {
                    var targetName = (groupNames[c.group_in] || "?") + " : " + findPortName(allPorts, c.group_in, c.port_in);
                    dis.push({ connection_id: c.connection_id, label: targetName });
                } else if (p.is_input && c.group_in === p.group_id && c.port_in === p.port_id) {
                    var srcName = (groupNames[c.group_out] || "?") + " : " + findPortName(allPorts, c.group_out, c.port_out);
                    dis.push({ connection_id: c.connection_id, label: srcName });
                }
            }
            disconnectCandidates = dis;

            var cand = [];
            for (var pi = 0; pi < allPorts.length; pi++) {
                var other = allPorts[pi];
                if (other.group_id === p.group_id || !root.portsCompatible(p, other)) continue;
                var gOut = p.is_input ? other.group_id : p.group_id;
                var pOut = p.is_input ? other.port_id : p.port_id;
                var gIn = p.is_input ? p.group_id : other.group_id;
                var pIn = p.is_input ? p.port_id : other.port_id;
                if (root.findConnection(gOut, pOut, gIn, pIn) >= 0) continue;
                cand.push({
                    gOut: gOut, pOut: pOut, gIn: gIn, pIn: pIn,
                    label: (groupNames[other.group_id] || "?") + " : " + other.name
                });
            }
            connectCandidates = cand;
            popup();
        }

        function findPortName(allPorts, gid, pid) {
            for (var i = 0; i < allPorts.length; i++) {
                if (allPorts[i].group_id === gid && allPorts[i].port_id === pid) return allPorts[i].name;
            }
            return "?";
        }

        Controls.Menu {
            title: qsTr("Connect to")
            enabled: portCtxMenu.connectCandidates.length > 0
            Repeater {
                model: portCtxMenu.connectCandidates
                delegate: Controls.MenuItem {
                    required property var modelData
                    text: modelData.label
                    onTriggered: root.controller.patchbay_connect(modelData.gOut, modelData.pOut, modelData.gIn, modelData.pIn)
                }
            }
        }
        Controls.Menu {
            title: qsTr("Disconnect")
            enabled: portCtxMenu.disconnectCandidates.length > 0
            Repeater {
                model: portCtxMenu.disconnectCandidates
                delegate: Controls.MenuItem {
                    required property var modelData
                    text: modelData.label
                    onTriggered: root.controller.patchbay_disconnect(modelData.connection_id)
                }
            }
        }
        Controls.MenuItem {
            text: qsTr("Disconnect All")
            enabled: portCtxMenu.disconnectCandidates.length > 0
            onTriggered: root.controller.patchbay_disconnect_port(
                portCtxMenu.targetPort.group_id,
                portCtxMenu.targetPort.port_id,
                portCtxMenu.targetPort.is_input
            )
        }
    }
}
