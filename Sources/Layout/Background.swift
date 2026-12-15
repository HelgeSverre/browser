import CSS
import Foundation
import Graphics
import simd

extension Engine {
    func paintBackground(_ box: Box, rect: CGRect, radius: Double, commands: inout [DrawCommand]) {
        let value = box["background-image"]
        guard !value.isEmpty, value != "none" else { return }
        let viewportRect = CGRect(origin:.zero,size:viewport)
        let area = rect.intersection(viewportRect)
        guard !area.isEmpty else { return }
        commands.append(.clip(rect,radius:radius))
        defer { commands.append(.restore) }
        for layer in splitTopLevel(value, separator: ",").reversed() {
            if layer.lowercased().hasPrefix("url(") {
                guard let source = cssResourceURLs(in: layer).first, let tile = images[source.value] else { continue }
                let w = Double(tile.width), h = Double(tile.height)
                let start = CGPoint(x: rect.minX + floor((area.minX - rect.minX)/w)*w,
                                    y: rect.minY + floor((area.minY - rect.minY)/h)*h)
                let size = CGSize(width:ceil((area.maxX-start.x)/w)*w,height:ceil((area.maxY-start.y)/h)*h)
                if box["background-repeat"] == "no-repeat" {
                    commands.append(.image(tile,CGRect(origin:rect.origin,size:CGSize(width:w,height:h))))
                } else {
                    commands.append(.tile(tile,CGRect(origin:start,size:size),size:CGSize(width:w,height:h)))
                }
            } else if layer.contains("gradient("), let gradient = Gradient(layer,box:box,size:rect.size) {
                commands.append(.gradient(gradient,rect))
            }
        }
    }
}

private extension Gradient {
    init?(_ layer: String, box: Box, size: CGSize) {
        guard let open = layer.firstIndex(of: "("), layer.last == ")", size.width > 0, size.height > 0 else { return nil }
        var parts = splitTopLevel(String(layer[layer.index(after: open)...].dropLast()), separator: ",")
        var origin = SIMD2<Double>(size.width / 2, size.height / 2)
        var direction: SIMD2<Double>?
        let extent: Double
        if layer.contains("radial-gradient(") {
            if let head = parts.first, head.hasPrefix("circle") || head.hasPrefix("at ") {
                let words = head.replacingOccurrences(of:"%",with:"% ").split(separator:" ").map(String.init)
                if let index = words.firstIndex(of:"at"), words.indices.contains(index+2) {
                    origin.x = box.length(words[index+1],size.width) ?? origin.x
                    origin.y = box.length(words[index+2],size.height) ?? origin.y
                }
                parts.removeFirst()
            }
            extent = hypot(max(origin.x, size.width-origin.x), max(origin.y, size.height-origin.y))
        } else if layer.contains("linear-gradient(") {
            var axis = SIMD2<Double>(0, 1)
            if let head = parts.first, head.hasSuffix("deg"), let degrees = Double(head.dropLast(3)), degrees.isFinite {
                let angle = degrees.truncatingRemainder(dividingBy: 360) * .pi / 180
                axis = SIMD2(sin(angle), -cos(angle))
                parts.removeFirst()
            } else if let head = parts.first, head.hasPrefix("to ") {
                let x: Double = head.contains("right") ? 1 : head.contains("left") ? -1 : 0
                let y: Double = head.contains("bottom") ? 1 : head.contains("top") ? -1 : 0
                guard x != 0 || y != 0 else { return nil }
                axis = simd_normalize(SIMD2(x * size.height, y * size.width))
                parts.removeFirst()
            }
            extent = abs(axis.x * size.width) + abs(axis.y * size.height)
            origin -= axis * (extent / 2)
            direction = axis
        } else { return nil }

        var raw: [(Double?, Color)] = []
        for part in parts {
            let tokens = splitWhitespace(part)
            guard let name = tokens.first, var color = name.lowercased() == "currentcolor" ? box.color : parseColor(name) else { return nil }
            color *= SIMD4(color.w, color.w, color.w, 1)
            let positions = tokens.dropFirst().compactMap { box.length($0, extent) }
            if positions.isEmpty { raw.append((nil, color)) }
            for position in positions { raw.append((position, color)) }
        }
        guard (2...64).contains(raw.count) else { return nil }
        // Distribute unpositioned color stops between adjacent positioned stops.
        let first = raw[0].0 ?? 0
        var stops = [(first, raw[0].1)]
        var last = first
        for i in 1..<raw.count {
            guard let next = raw[i].0 ?? (i == raw.count - 1 ? extent : nil) else { continue }
            let end = max(last, next)
            let start = stops.count
            for j in start...i {
                let fraction = Double(j + 1 - start) / Double(i + 1 - start)
                stops.append((last + (end - last) * fraction, raw[j].1))
            }
            last = end
        }
        self.init(origin: origin, direction: direction, repeating: layer.hasPrefix("repeating-"), stops: stops)
    }
}
