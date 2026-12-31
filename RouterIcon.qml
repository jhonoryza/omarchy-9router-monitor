import QtQuick
import QtQuick.Shapes
import qs.Commons
import qs.Commons as Commons

// Custom 9Router mark: a crisp four-point spark that reads well at the bar's
// 12px icon size. Drawn as a filled SVG path with MSAA so it stays sharp in
// the tiny slot instead of relying on a font glyph.
Item {
  id: root

  property real iconSize: Style.bar.iconSize
  property color color: Commons.Color.foreground

  width: iconSize
  height: iconSize
  implicitWidth: iconSize
  implicitHeight: iconSize

  Shape {
    width: 24
    height: 24
    scale: root.iconSize / 24
    transformOrigin: Item.TopLeft
    antialiasing: true
    layer.enabled: true
    layer.samples: 4

    ShapePath {
      fillColor: root.color
      strokeWidth: 0
      PathSvg {
        path: "M12 1.5 C12.7 7.6 16.4 11.3 22.5 12 C16.4 12.7 12.7 16.4 12 22.5 C11.3 16.4 7.6 12.7 1.5 12 C7.6 11.3 11.3 7.6 12 1.5 Z"
      }
    }
  }
}
