// Simple drawn icons for the Cinema tab (the tablet's fonts have no media symbols).
// kind: playpause | play | pause | rewind | forward | back | voldown | volup | mute | power | refresh
import QtQuick 2.5

Canvas {
    id: c
    property string kind: "play"
    property color ink: "black"
    width: 64; height: 64
    onKindChanged: requestPaint()
    onInkChanged: requestPaint()
    onPaint: {
        var g = getContext("2d"), w = width, h = height;
        g.reset();
        g.fillStyle = ink; g.strokeStyle = ink; g.lineWidth = Math.max(3, w / 14); g.lineCap = "round"; g.lineJoin = "round";
        function tri(x, y, s, left) {          // filled triangle, s = height
            g.beginPath();
            if (left) { g.moveTo(x + s * 0.8, y); g.lineTo(x, y + s / 2); g.lineTo(x + s * 0.8, y + s); }
            else { g.moveTo(x, y); g.lineTo(x + s * 0.8, y + s / 2); g.lineTo(x, y + s); }
            g.closePath(); g.fill();
        }
        function bars(x, y, s) { g.fillRect(x, y, s * 0.22, s); g.fillRect(x + s * 0.42, y, s * 0.22, s); }
        function speaker() {
            g.beginPath(); g.moveTo(w * 0.08, h * 0.38); g.lineTo(w * 0.26, h * 0.38); g.lineTo(w * 0.48, h * 0.18);
            g.lineTo(w * 0.48, h * 0.82); g.lineTo(w * 0.26, h * 0.62); g.lineTo(w * 0.08, h * 0.62); g.closePath(); g.fill();
        }
        var s = h * 0.6, y = h * 0.2;
        switch (kind) {
        case "play": tri(w * 0.3, y, s, false); break;
        case "pause": bars(w * 0.3, y, s); break;
        case "playpause": tri(w * 0.08, y, s * 0.9, false); bars(w * 0.6, y, s * 0.9); break;
        case "rewind": tri(w * 0.04, y, s, true); tri(w * 0.46, y, s, true); break;
        case "forward": tri(w * 0.06, y, s, false); tri(w * 0.48, y, s, false); break;
        case "back":
            g.beginPath(); g.moveTo(w * 0.3, h * 0.3); g.lineTo(w * 0.65, h * 0.3);
            g.arc(w * 0.65, h * 0.52, h * 0.22, -Math.PI / 2, Math.PI / 2, false); g.lineTo(w * 0.3, h * 0.74); g.stroke();
            g.beginPath(); g.moveTo(w * 0.42, h * 0.14); g.lineTo(w * 0.24, h * 0.3); g.lineTo(w * 0.42, h * 0.46); g.stroke();
            break;
        case "voldown": speaker(); g.beginPath(); g.moveTo(w * 0.62, h * 0.5); g.lineTo(w * 0.92, h * 0.5); g.stroke(); break;
        case "volup": speaker(); g.beginPath(); g.moveTo(w * 0.62, h * 0.5); g.lineTo(w * 0.92, h * 0.5);
                      g.moveTo(w * 0.77, h * 0.35); g.lineTo(w * 0.77, h * 0.65); g.stroke(); break;
        case "mute": speaker(); g.beginPath(); g.moveTo(w * 0.62, h * 0.36); g.lineTo(w * 0.9, h * 0.64);
                     g.moveTo(w * 0.9, h * 0.36); g.lineTo(w * 0.62, h * 0.64); g.stroke(); break;
        case "power":
            g.beginPath(); g.arc(w / 2, h * 0.55, w * 0.32, -Math.PI / 2 + 0.7, -Math.PI / 2 - 0.7 + 2 * Math.PI, false); g.stroke();
            g.beginPath(); g.moveTo(w / 2, h * 0.1); g.lineTo(w / 2, h * 0.5); g.stroke();
            break;
        case "up": case "down": case "left": case "right":
            var a = { up: -Math.PI / 2, down: Math.PI / 2, left: Math.PI, right: 0 }[kind];
            g.save(); g.translate(w / 2, h / 2); g.rotate(a);
            g.beginPath(); g.moveTo(-w * 0.14, -h * 0.28); g.lineTo(w * 0.16, 0); g.lineTo(-w * 0.14, h * 0.28); g.stroke();
            g.restore();
            break;
        case "home":
            g.beginPath(); g.moveTo(w * 0.14, h * 0.5); g.lineTo(w * 0.5, h * 0.16); g.lineTo(w * 0.86, h * 0.5); g.stroke();
            g.beginPath(); g.moveTo(w * 0.26, h * 0.42); g.lineTo(w * 0.26, h * 0.84); g.lineTo(w * 0.74, h * 0.84); g.lineTo(w * 0.74, h * 0.42); g.stroke();
            break;
        case "refresh":
            g.beginPath(); g.arc(w / 2, h / 2, w * 0.3, 0.3, 2 * Math.PI - 0.6, false); g.stroke();
            g.beginPath(); g.moveTo(w * 0.8, h * 0.18); g.lineTo(w * 0.8, h * 0.42); g.lineTo(w * 0.56, h * 0.42); g.stroke();
            break;
        }
    }
}
