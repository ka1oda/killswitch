import CoreGraphics
import CoreText
import Foundation

enum SwitchPosition: String {
    case checking = ""
    case on = "ON"
    case off = "OFF"
}

func drawSwitch(in context: CGContext, color: CGColor, position: SwitchPosition) {
    context.setStrokeColor(color)
    context.setFillColor(color)
    context.setLineJoin(.round)
    context.setLineCap(.round)
    context.setLineWidth(0.062)
    context.addPath(CGPath(roundedRect: CGRect(x: 0.15, y: 0.055, width: 0.70, height: 0.89),
                           cornerWidth: 0.09, cornerHeight: 0.09, transform: nil))
    context.strokePath()
    context.saveGState()
    context.translateBy(x: 0, y: -0.105)
    context.setLineWidth(0.05)
    context.addPath(CGPath(roundedRect: CGRect(x: 0.37, y: 0.37, width: 0.26, height: 0.29),
                           cornerWidth: 0.034, cornerHeight: 0.034, transform: nil))
    context.strokePath()
    if position == .off {
        context.translateBy(x: 0, y: 1.03)
        context.scaleBy(x: 1, y: -1)
    }
    context.move(to: CGPoint(x: 0.37, y: 0.51))
    context.addLine(to: CGPoint(x: 0.63, y: 0.51))
    context.addLine(to: CGPoint(x: 0.68, y: 0.40))
    context.addLine(to: CGPoint(x: 0.42, y: 0.40))
    context.closePath()
    context.fillPath()
    context.restoreGState()
    if position != .checking {
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, position == .off ? 0.22 : 0.25, nil)
        let label = NSAttributedString(string: position.rawValue, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ])
        let line = CTLineCreateWithAttributedString(label)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: (1 - width) / 2, y: 0.695)
        CTLineDraw(line, context)
    }
}
