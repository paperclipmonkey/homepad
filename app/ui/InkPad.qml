// InkPad — handwriting area for AppLoad apps on the reMarkable 2.
//
// With the `inkpad` xovi extension installed, ink is drawn natively (the same fast pen refresh as
// notebooks); this item just tells the extension where it is and collects the finished strokes.
// Without the extension it falls back to slower QML drawing.
//
//   InkPad { id: ink; anchors.fill: parent; onStrokeAdded: ...; onIdle: ... }
//   ink.clear()              wipe the page
//   ink.exportImage(cb)      cb("data:image/png;base64,...") of the writing, cropped, white background
//   ink.isEmpty
import QtQuick 2.15

Item {
    id: pad
    property var strokes: []            // [{ pts: [x,y,...], pr: [p,...] }] in this item's coordinates
    property bool nativeInk: false
    property bool armed: false
    property int idleMs: 1600           // idle() fires this long after the last stroke
    property int ruleSpacing: 0         // > 0 draws faint writing lines
    readonly property bool isEmpty: strokes.length === 0
    signal strokeAdded()
    signal idle()

    readonly property string dir: "file:///tmp/inkpad/"
    property int seen: 0                // lines of the strokes file already taken
    property point origin: Qt.point(0, 0)

    function writeFile(name, txt) { var x = new XMLHttpRequest(); x.open("PUT", dir + name); x.send(txt); }

    // ---- arming: the extension draws only inside this rectangle (screen pixels) ----
    function screenRect() {
        var a = mapToItem(null, 0, 0), b = mapToItem(null, width, 0), c = mapToItem(null, 0, height), d = mapToItem(null, width, height);
        var x1 = Math.min(a.x, b.x, c.x, d.x), y1 = Math.min(a.y, b.y, c.y, d.y), x2 = Math.max(a.x, b.x, c.x, d.x), y2 = Math.max(a.y, b.y, c.y, d.y);
        return Qt.rect(Math.round(x1) + 2, Math.round(y1) + 2, Math.round(x2 - x1) - 4, Math.round(y2 - y1) - 4);
    }
    function arm() {
        if (!visible || width < 10 || height < 10) return;
        var r = screenRect();
        writeFile("region", r.x + " " + r.y + " " + r.width + " " + r.height);
        armed = true;
    }
    function disarm() { writeFile("region", "off"); armed = false; }
    Component.onDestruction: disarm()
    // when shown again, repaint our strokes first (the screen under us was redrawn while hidden), then re-arm
    onVisibleChanged: { if (visible) { view.requestFull(); armSoon.restart(); } else disarm(); }
    onWidthChanged: if (armed) armSoon.restart()
    onHeightChanged: if (armed) armSoon.restart()
    Timer { id: armSoon; interval: 450; onTriggered: pad.arm() }
    // keep the extension armed: it disarms if we stop checking in (e.g. the app closed or crashed)
    Timer { interval: 2000; repeat: true; running: pad.armed && pad.visible; onTriggered: pad.arm() }

    function clear() {
        strokes = []; seen = 0;
        writeFile("strokes", "");
        if (nativeInk) writeFile("clear", "1");   // the extension restores the blank page itself (fast, reliable)
        else view.requestFull();
    }

    // ---- is the extension running? ----
    Component.onCompleted: {
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            pad.nativeInk = x.responseText.indexOf("inkpad starting") >= 0;
            pad.writeFile("strokes", "");
            view.requestFull();                     // paint once now, then arm (keeps the first stroke native)
            armSoon.restart();
        };
        x.open("GET", dir + "log"); x.send();
    }

    // ---- collect strokes the extension finished ----
    Timer {
        interval: 250; repeat: true; running: pad.nativeInk && pad.visible
        onTriggered: {
            var x = new XMLHttpRequest();
            x.onreadystatechange = function () {
                if (x.readyState !== XMLHttpRequest.DONE || !x.responseText) return;
                var lines = x.responseText.split("\n").filter(function (l) { return l.length; });
                if (lines.length <= pad.seen) return;
                var a = pad.strokes.slice(), erased = false;
                for (var i = pad.seen; i < lines.length; i++) {
                    var t = lines[i].trim(), isEraser = t.indexOf("E ") === 0;
                    if (isEraser) t = t.substr(2);
                    var pts = t.split(" "), st = { pts: [], pr: [] };
                    for (var j = 0; j < pts.length; j++) {
                        var v = pts[j].split(","), p = pad.mapFromItem(null, Number(v[0]), Number(v[1]));
                        st.pts.push(p.x, p.y); st.pr.push(Number(v[2]) || 2000);
                    }
                    if (isEraser) { a = eraseAlong(a, st.pts, 16); erased = true; }
                    else a.push(st);
                }
                pad.seen = lines.length; pad.strokes = a;
                pad.strokeAdded(); idleTimer.restart();
            };
            x.open("GET", pad.dir + "strokes"); x.send();
        }
    }
    Timer { id: idleTimer; interval: pad.idleMs; onTriggered: if (!pad.isEmpty) pad.idle() }

    // remove the parts of strokes the eraser passed over (splitting them), like the screen shows
    function eraseAlong(list, path, radius) {
        var r2 = radius * radius, out = [];
        for (var i = 0; i < list.length; i++) {
            var s = list[i], cur = { pts: [], pr: [] };
            for (var k = 0; k < s.pts.length; k += 2) {
                var hit = false;
                for (var m = 0; m < path.length && !hit; m += 2) { var dx = s.pts[k] - path[m], dy = s.pts[k + 1] - path[m + 1]; hit = dx * dx + dy * dy <= r2; }
                if (hit) { if (cur.pts.length >= 4) out.push(cur); cur = { pts: [], pr: [] }; }
                else { cur.pts.push(s.pts[k], s.pts[k + 1]); cur.pr.push(s.pr[k / 2]); }
            }
            if (cur.pts.length >= 2) out.push(cur);
        }
        return out;
    }

    // ---- what's on screen when the app (not the extension) paints ----
    function widthFor(p) { return 2 * (0.8 + 2.6 * p / 4095) + 1; }
    function paintAll(ctx, w, h, offX, offY) {
        ctx.fillStyle = "white"; ctx.fillRect(0, 0, w, h);
        ctx.strokeStyle = "black"; ctx.lineCap = "round"; ctx.lineJoin = "round";
        for (var i = 0; i < strokes.length; i++) {
            var s = strokes[i];
            if (s.pts.length === 2) { ctx.beginPath(); ctx.arc(s.pts[0] - offX, s.pts[1] - offY, widthFor(s.pr[0]) / 2, 0, 2 * Math.PI); ctx.fillStyle = "black"; ctx.fill(); continue; }
            for (var j = 2; j < s.pts.length; j += 2) {
                ctx.lineWidth = widthFor(s.pr[j / 2]);
                ctx.beginPath(); ctx.moveTo(s.pts[j - 2] - offX, s.pts[j - 1] - offY); ctx.lineTo(s.pts[j] - offX, s.pts[j + 1] - offY); ctx.stroke();
            }
        }
    }
    Canvas {
        id: view
        anchors.fill: parent
        renderTarget: Canvas.Image
        renderStrategy: Canvas.Immediate
        property bool full: true
        property var pending: []        // fallback mode: new segments only
        function requestFull() { full = true; requestPaint(); }
        onPaint: {
            var ctx = getContext("2d");
            if (full) {
                full = false; pending = [];
                ctx.reset(); pad.paintAll(ctx, width, height, 0, 0);
                if (pad.ruleSpacing > 0) {
                    ctx.strokeStyle = "#d8d8d8"; ctx.lineWidth = 1;
                    for (var y = pad.ruleSpacing; y < height; y += pad.ruleSpacing) { ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(width, y); ctx.stroke(); }
                }
                return;
            }
            ctx.strokeStyle = "black"; ctx.lineCap = "round"; ctx.lineWidth = 4; ctx.beginPath();
            for (var k = 0; k < pending.length; k++) { var g = pending[k]; ctx.moveTo(g[0], g[1]); ctx.lineTo(g[2], g[3]); }
            ctx.stroke(); pending = [];
        }
    }

    // fallback drawing when the extension isn't installed
    MouseArea {
        anchors.fill: parent
        enabled: !pad.nativeInk
        property var cur: null
        onPressed: function (m) { cur = { pts: [m.x, m.y], pr: [2000] }; }
        onPositionChanged: function (m) {
            if (!cur) return;
            var n = cur.pts.length; view.pending.push([cur.pts[n - 2], cur.pts[n - 1], m.x, m.y]);
            cur.pts.push(m.x, m.y); cur.pr.push(2000);
            view.markDirty(Qt.rect(Math.min(cur.pts[n - 2], m.x) - 6, Math.min(cur.pts[n - 1], m.y) - 6, Math.abs(m.x - cur.pts[n - 2]) + 12, Math.abs(m.y - cur.pts[n - 1]) + 12));
        }
        onReleased: { if (cur) { var a = pad.strokes.slice(); a.push(cur); pad.strokes = a; cur = null; pad.strokeAdded(); idleTimer.restart(); } }
    }

    // ---- export (for Claude): cropped to the writing, on white ----
    Canvas {
        id: exporter
        visible: true; opacity: 0       // painted but never shown, so the screen isn't refreshed
        width: 8; height: 8
        renderTarget: Canvas.Image
        property var cb: null
        property real offX: 0
        property real offY: 0
        onPaint: {
            var ctx = getContext("2d"); ctx.reset();
            pad.paintAll(ctx, width, height, offX, offY);
            if (cb) { var f = cb; cb = null; f(toDataURL("image/png")); }
        }
    }
    function exportImage(cb) {
        if (isEmpty) { cb(""); return; }
        var x1 = 1e9, y1 = 1e9, x2 = -1e9, y2 = -1e9;
        for (var i = 0; i < strokes.length; i++) for (var k = 0; k < strokes[i].pts.length; k += 2) {
            x1 = Math.min(x1, strokes[i].pts[k]); y1 = Math.min(y1, strokes[i].pts[k + 1]);
            x2 = Math.max(x2, strokes[i].pts[k]); y2 = Math.max(y2, strokes[i].pts[k + 1]);
        }
        exporter.offX = x1 - 24; exporter.offY = y1 - 24;
        exporter.width = Math.ceil(x2 - x1 + 48); exporter.height = Math.ceil(y2 - y1 + 48);
        exporter.cb = cb; exporter.requestPaint();
    }
}
