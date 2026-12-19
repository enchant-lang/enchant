// Enchant Paper — XOVI QML Dual-Layer DisplayMethodArea Bridge (reMarkable 2).
//
// Stacks two hardware EPD refresh areas inside AppLoad/xochitl so Enchant Paper
// achieves true xochitl-grade visual fidelity AND 12ms stylus responsiveness:
//   1. Base Layer:   16-level anti-aliased grayscale (`Content` / GL16 waveform)
//                    for serif typography, Bullet Journal rows, and PDF pages.
//   2. Active Ink:   UFast (DU) 1-bit overlay for zero-lag live stylus strokes
//                    while the nib is touching glass, settled cleanly onto the
//                    grayscale base layer once the pen lifts.
//
// Install under xovi `qt-resource-rebuilder` when running inside AppLoad.
// Note: when running Enchant Paper directly on `mxcfb` or `rm2fb-server`
// (`EC_RM_BACKEND=rm2fb` / `EC_RM_BACKEND=mxcfb`), per-rectangle hardware
// waveforms are already sent natively by `ec.rm/present` without needing QML.

import QtQuick 2.15
import com.remarkable.display 1.0

Item {
    id: enchantDualLayer
    anchors.fill: parent

    // Base 16-level grayscale surface for archival book typography & BuJo UI
    DisplayMethodArea {
        id: baseGrayscaleArea
        anchors.fill: parent
        displayMethod: DisplayMethod.Content
        z: 1
    }

    // Tightly clipped UFast ink overlay active only during stylus contact
    DisplayMethodArea {
        id: liveInkArea
        x: 0
        y: 0
        width: 0
        height: 0
        visible: width > 0 && height > 0
        displayMethod: DisplayMethod.UFast
        z: 2
    }

    function beginStrokeRect(rx, ry, rw, rh) {
        liveInkArea.x = rx;
        liveInkArea.y = ry;
        liveInkArea.width = rw;
        liveInkArea.height = rh;
    }

    function settleStrokeRect() {
        liveInkArea.width = 0;
        liveInkArea.height = 0;
    }
}
