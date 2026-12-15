import Foundation
import Graphics
import ImageIO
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
        for layer in value.cssParts(separator:",").reversed() {
            if layer.hasPrefix("url(") {
                let src = String(layer.dropFirst(4).dropLast()).trimmingCharacters(in:CharacterSet(charactersIn:"\"' "))
                guard let tile = images[src] ?? dataImage(src) else { continue }
                let w = Double(tile.width), h = Double(tile.height)
                let start = CGPoint(x: rect.minX + floor((area.minX - rect.minX)/w)*w,
                                    y: rect.minY + floor((area.minY - rect.minY)/h)*h)
                let size = CGSize(width:ceil((area.maxX-start.x)/w)*w,height:ceil((area.maxY-start.y)/h)*h)
                let key = "\(src)@\(size)"
                if box["background-repeat"] == "no-repeat" {
                    commands.append(.image(tile,CGRect(origin:rect.origin,size:CGSize(width:w,height:h))))
                } else if let image = patterns[key] ?? tiled(tile,size:size) {
                    if patterns.count < 32 { patterns[key] = image }
                    commands.append(.image(image,CGRect(origin:start,size:size)))
                }
            } else if layer.contains("radial-gradient(") {
                let key = "\(layer)@\(rect.size)"
                if let image = patterns[key] ?? RadialGradient(layer,box:box,size:rect.size)?.raster() {
                    if patterns.count < 32 { patterns[key] = image }
                    commands.append(.image(image,rect))
                }
            }
        }
    }

    private func dataImage(_ src: String) -> CGImage? {
        if let image = patterns[src] { return image }
        guard src.hasPrefix("data:image/"), let comma = src.firstIndex(of:","),src[..<comma].hasSuffix(";base64"),
              let data = Data(base64Encoded:String(src[src.index(after:comma)...])),
              let source = CGImageSourceCreateWithData(data as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:2048
              ] as CFDictionary) else { return nil }
        if patterns.count < 32 { patterns[src] = image }
        return image
    }

    private func tiled(_ tile: CGImage, size: CGSize) -> CGImage? {
        guard size.width > 0, size.height > 0, size.width * size.height <= 16_777_216,
              let space = CGColorSpace(name:CGColorSpace.sRGB),
              let context = CGContext(data:nil,width:Int(size.width),height:Int(size.height),bitsPerComponent:8,
                bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .none
        context.draw(tile,in:CGRect(x:0,y:0,width:tile.width,height:tile.height),byTiling:true)
        return context.makeImage()
    }
}

/// Circular gradients. Stop distances are resolved along the positive x axis.
private struct RadialGradient {
    let size: CGSize
    let center: SIMD2<Double>
    let repeating: Bool
    var stops: [(Double,Color)] = []

    init?(_ layer: String, box: Box, size: CGSize) {
        guard let open = layer.firstIndex(of:"("),layer.last == ")", size.width > 0,size.height > 0,
              size.width.rounded(.up) * size.height.rounded(.up) <= 4_194_304 else { return nil }
        self.size = size
        repeating = layer.hasPrefix("repeating-")
        var parts = String(layer[layer.index(after:open)...].dropLast()).cssParts(separator:",")
        var x = size.width/2,y = size.height/2
        if let head = parts.first,head.hasPrefix("circle") || head.hasPrefix("at ") {
            let words = head.replacingOccurrences(of:"%",with:"% ").split(separator:" ").map(String.init)
            if let index = words.firstIndex(of:"at"), words.indices.contains(index+2) {
                x = box.length(words[index+1],size.width) ?? x
                y = box.length(words[index+2],size.height) ?? y
            }
            parts.removeFirst()
        }
        center = SIMD2(x,y)
        let extent = hypot(max(x,size.width-x),max(y,size.height-y))
        for (index,part) in parts.enumerated() {
            let tokens = part.cssParts(separator:" ")
            guard let name = tokens.first, var color = parseColor(name) else { return nil }
            color.x *= color.w
            color.y *= color.w
            color.z *= color.w
            let positions = tokens.dropFirst().compactMap { box.length($0,extent) }
            if positions.isEmpty { stops.append((extent * Double(index) / Double(max(1,parts.count-1)),color)) }
            for position in positions { stops.append((max(position,stops.last?.0 ?? 0),color)) }
        }
        guard stops.count >= 2,stops.count <= 64 else { return nil }
    }

    func raster() -> CGImage? {
        let w = max(1,Int(size.width.rounded())), h = max(1,Int(size.height.rounded()))
        let period = stops[stops.count-1].0 - stops[0].0
        var pixels = [SIMD4<UInt8>]()
        pixels.reserveCapacity(w*h)
        for y in 0..<h {
            for x in 0..<w {
                var distance = simd_distance(SIMD2(Double(x)+0.5,Double(y)+0.5),center)
                if repeating && period > 0 { distance = (distance - stops[0].0).truncatingRemainder(dividingBy:period) + stops[0].0 }
                var last = stops[0]
                var color = last.1
                for index in 1..<stops.count {
                    let next = stops[index]
                    if distance < next.0 {
                        let t = Float(max(0,(distance - last.0) / (next.0 - last.0)))
                        color = last.1 + (next.1 - last.1) * t
                        break
                    }
                    last = next
                    color = next.1
                }
                let channels = simd_clamp(color,Color.zero,Color(repeating:1)) * 255
                pixels.append(SIMD4<UInt8>(channels.rounded(.toNearestOrEven)))
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data:data as CFData),let space = CGColorSpace(name:CGColorSpace.sRGB) else { return nil }
        return CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:space,
                      bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                      provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
}
