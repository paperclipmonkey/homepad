// A drawn check mark (the tablet's font has no ✓ glyph).
import QtQuick 2.15
Canvas {
    property color tint: "white"
    property real weight: 0.16
    onTintChanged: requestPaint()
    onPaint: {
        var c = getContext("2d"); c.reset();
        c.strokeStyle = tint; c.lineWidth = Math.max(3, width * weight); c.lineCap = "round"; c.lineJoin = "round";
        c.beginPath(); c.moveTo(width * 0.18, height * 0.55); c.lineTo(width * 0.42, height * 0.78); c.lineTo(width * 0.84, height * 0.24); c.stroke();
    }
}
