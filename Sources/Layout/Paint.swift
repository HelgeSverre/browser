import CSS
import DOM
import CoreText
import Foundation
import Graphics

extension Engine {
    func paint(_ root: Box, scroll: Double, scale: Double, candidates: [Node]) -> LayoutResult {
        let canvas = CGRect(origin: .zero, size: viewport)
        var result = LayoutResult(displayList: DisplayList(size: viewport), frames: [:],
                                  contentHeight: root.frame.height, links: [])
        var commands: [DrawCommand] = []
        var interactions = InteractionGeometry()
        let html = root.children.first { $0.node.tag == "html" }
        let canvasSource = html?.hasBackground != true
            ? html?.children.first { $0.node.tag == "body" } : html
        func visit(_ box: Box, at point: CGPoint) {
            let translate = splitWhitespace(box["translate"])
            var dx = translate.first.flatMap { box.length($0,box.frame.width) } ?? 0
            var dy = translate.dropFirst().first.flatMap { box.length($0,box.frame.height) } ?? 0
            if box["position"] == "relative" {
                let size = box.node.parent.flatMap { result.frames[ObjectIdentifier($0)]?.size } ?? viewport
                dx += box.value("left",size.width) ?? -(box.value("right",size.width) ?? 0)
                dy += box.value("top",size.height) ?? -(box.value("bottom",size.height) ?? 0)
            }
            let rect = box.frame.offsetBy(dx: point.x + dx, dy: point.y + dy)
            result.frames[ObjectIdentifier(box.node)] = rect
            if ["hidden", "collapse"].contains(box["visibility"]) { return }
            interactions.record(box.node, bounds: rect)
            let start = commands.count
            // Transparent boxes retain their hit regions and focusability.
            defer {
                if Double(box["opacity"]) == 0 { commands.removeSubrange(start...) }
            }
            let radius = min(min(rect.width,rect.height)/2,
                             box.value("border-radius", rect.width) ?? 0)
            if !rect.isEmpty {
                let bounds = rect.snapped(to: scale)
                let shadows = box.shadows(in: bounds, radius: radius)
                for shadow in shadows where !shadow.inset {
                    let margin = shadow.blur * 1.5
                    if shadow.silhouette.insetBy(dx: -margin, dy: -margin).intersects(canvas) {
                        commands.append(.shadow(shadow))
                    }
                }
                if bounds.intersects(canvas) {
                    if box !== canvasSource {
                        paintBackground(box, rect: rect, radius: radius, commands: &commands)
                    }
                    for shadow in shadows where shadow.inset { commands.append(.shadow(shadow)) }
                    box.paintBorder(in: bounds, radius: radius, commands: &commands)
                }
            }
            let origin = CGPoint(x: rect.minX + box.border.left + box.padding.left,
                                 y: rect.minY + box.border.top + box.padding.top)
            for (fragment, target) in box.interactionFragments {
                interactions.record(target, fragment: fragment.offsetBy(dx: origin.x, dy: origin.y))
            }
            let clip = ["hidden","clip","scroll","auto"].contains(box["overflow"]) || box.isReplaced && radius > 0
            if clip { commands.append(.clip(rect.snapped(to: scale), radius:radius)) }
            if box.node.tag == "svg", rect.intersects(canvas) {
                let size = CGSize(width: ceil((rect.width - box.extras.width) * scale),
                                  height: ceil((rect.height - box.extras.height) * scale))
                if box.image.map({ CGSize(width: $0.width, height: $0.height) }) != size {
                    box.image = SVGImage.rasterize(box.node, size: size, currentColor: box.color, sheet: sheet)
                }
            }
            if let image = box.image, rect.intersects(canvas) {
                let size = CGSize(width:max(0,rect.width - box.extras.width),height:max(0,rect.height - box.extras.height))
                let target = CGRect(origin:origin,size:size)
                var area = target
                if ["cover","contain"].contains(box["object-fit"]) {
                    let sx = size.width / Double(image.width), sy = size.height / Double(image.height)
                    let scale = box["object-fit"] == "cover" ? max(sx,sy) : min(sx,sy)
                    area.size = CGSize(width:Double(image.width)*scale,height:Double(image.height)*scale)
                    let position = box["object-position"]
                    area.origin.x += (size.width - area.width) * (position.contains("left") ? 0 : position.contains("right") ? 1 : 0.5)
                    area.origin.y += (size.height - area.height) * (position.contains("top") ? 0 : position.contains("bottom") ? 1 : 0.5)
                }
                commands.append(.clip(target.snapped(to: scale),radius:0))
                commands.append(.image(image,area.snapped(to: scale)))
                commands.append(.restore)
            }
            for command in box.lines {
                if case let .text(text, font, _, point, _) = command {
                    let outset = CTFontGetSize(font) * 2
                    let y = point.y + origin.y
                    if y < -outset || y > canvas.height + outset ||
                       point.x + origin.x > canvas.width + outset || text == " " { continue }
                }
                commands.append(command.offset(origin))
            }
            let ordered = box.children.sorted { ($0.paintOrder) < ($1.paintOrder) }
            for item in ordered {
                visit(item, at: item["position"] == "fixed" ? .zero : origin)
            }
            if clip { commands.append(.restore) }
        }
        commands.append(.fill(canvas,Color(repeating:1),radius:0))
        if let source = canvasSource, let html {
            // The propagated body background uses the root's positioning box.
            let rootRect = html.frame.offsetBy(dx: 0, dy: -scroll)
            paintBackground(source, rect: rootRect, radius: 0, root: html, commands: &commands)
        }
        visit(root, at: CGPoint(x:0, y: -scroll))
        interactions.apply(to: &result, candidates: candidates)
        result.displayList.commands = commands
        return result
    }
}

private extension Box {
    var paintOrder: Int {
        Int(self["z-index"]) ?? (outOfFlow ? 1 : 0)
    }

    func shadows(in rect: CGRect, radius: Double) -> [BoxShadow] {
        let value = self["box-shadow"]
        guard !value.isEmpty, value != "none" else { return [] }
        return splitTopLevel(value, separator: ",").reversed().compactMap { entry in
            let tokens = splitWhitespace(entry)
            let inset = tokens.contains("inset")
            let sizes = tokens.compactMap { length($0, rect.width) }
            guard (2...4).contains(sizes.count), sizes.count == 2 || sizes[2] >= 0 else { return nil }
            let ink = tokens.compactMap(parseColor).first ?? color
            let box = inset ? CGRect(
                x: rect.minX + border.left, y: rect.minY + border.top,
                width: max(0, rect.width - border.horizontal), height: max(0, rect.height - border.vertical)
            ) : rect
            return BoxShadow(
                box, color: ink, radius: inset ? radius - max(border.top, border.left) : radius,
                blur: sizes.count > 2 ? sizes[2] : 0, offset: CGSize(width: sizes[0], height: sizes[1]),
                spread: sizes.count > 3 ? sizes[3] : 0, inset: inset)
        }
    }

    func paintBorder(in rect: CGRect, radius: Double, commands: inout [DrawCommand]) {
        guard border.horizontal + border.vertical > 0 else { return }
        func ink(_ edge: String) -> Color {
            parseColor(self["border-\(edge)-color"]) ?? parseColor(self["border-color"]) ?? color
        }
        let b = border
        if b.left == b.top && b.top == b.right && b.top == b.bottom && ink("left") == ink("right")
            && ink("left") == ink("top") && ink("left") == ink("bottom") {
            commands.append(.stroke(rect,ink("top"),width:b.top,radius:radius))
            return
        }
        let edges = [
            ("top",CGRect(x:rect.minX,y:rect.minY,width:rect.width,height:b.top)),
            ("right",CGRect(x:rect.maxX-b.right,y:rect.minY,width:b.right,height:rect.height)),
            ("bottom",CGRect(x:rect.minX,y:rect.maxY-b.bottom,width:rect.width,height:b.bottom)),
            ("left",CGRect(x:rect.minX,y:rect.minY,width:b.left,height:rect.height))
        ]
        for (name,edge) in edges where !edge.isEmpty {
            commands.append(.fill(edge,ink(name),radius:0))
        }
    }
}

extension DrawCommand {
    func offset(_ p: CGPoint) -> DrawCommand {
        func move(_ r: CGRect) -> CGRect { r.offsetBy(dx:p.x,dy:p.y) }
        switch self {
        case let .fill(r,c,radius): return .fill(move(r),c,radius:radius)
        case let .stroke(r,c,w,radius): return .stroke(move(r),c,width:w,radius:radius)
        case let .clip(r,radius): return .clip(move(r),radius:radius)
        case .shadow(var shadow):
            shadow.box = move(shadow.box)
            return .shadow(shadow)
        case let .image(i,r): return .image(i,move(r))
        case let .tile(image, rect, pattern): return .tile(image, move(rect), pattern: pattern)
        case let .gradient(g,r): return .gradient(g,move(r))
        case let .text(t,f,c,o,s): return .text(t,f,c,origin:CGPoint(x:o.x+p.x,y:o.y+p.y),spacing:s)
        case .restore: return .restore
        }
    }
}

extension CGRect {
    func snapped(to scale: Double) -> CGRect {
        let x = minX.snapped(to: scale), y = minY.snapped(to: scale)
        return CGRect(x: x, y: y, width: maxX.snapped(to: scale) - x, height: maxY.snapped(to: scale) - y)
    }
}
