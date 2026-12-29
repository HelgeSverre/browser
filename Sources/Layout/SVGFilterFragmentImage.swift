import CSS
import CoreGraphics
import DOM
import Graphics

extension Engine {
    /// Filter Effects 1 §9.16. A same-document reference paints as a use element
    /// in primitive units. A standalone bitmap instead fits into the subregion.
    func attachFilterFragments(to graph: inout SVGFilterGraph, for box: Box, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let region = graph.resolvedRegion(for: CGRect(origin: .zero, size: size), userOrigin: .zero, scale: 1)
        let unit = graph.primitiveUnits == .objectBoundingBox ? size : CGSize(width: 1, height: 1)
        lazy var scope = SVGBounds(box, size: size, in: nil, engine: self)
        for index in graph.steps.indices {
            guard case .image(let source, _, let area, let result) = graph.steps[index].primitive,
                source.first == "#", let target = svgFragmentElement(source, tag: nil, from: box.node),
                target.namespace == .svg
            else { continue }

            let width = area?.width.map { $0 * unit.width } ?? region.width
            let height = area?.height.map { $0 * unit.height } ?? region.height
            guard width.isFinite, height.isFinite, width > 0, height > 0 else { continue }
            let originX = area?.x.map { $0 * unit.width }
            let originY = area?.y.map { $0 * unit.height }
            let requested = CGRect(
                x: originX ?? region.minX,
                y: originY ?? region.minY,
                width: width,
                height: height
            )
            let clip = requested.intersection(region)
            guard !clip.isEmpty else { continue }
            // Explicit x/y move the instance along with the clip. Omitted sides
            // leave the user origin unchanged, including a negative filter margin.
            let x = (clip.minX - (originX ?? 0)) / unit.width
            let y = (clip.minY - (originY ?? 0)) / unit.height
            let w = clip.width / unit.width
            let h = clip.height / unit.height
            let viewBox = "\(x) \(y) \(w) \(h)"
            let root = Node(
                tag: "svg",
                namespace: .svg,
                attributes: ["viewBox": viewBox, "preserveAspectRatio": "none"]
            )
            root.append(Node(tag: "use", namespace: .svg, attributes: ["href": source]))
            // Share the original reference scope. The SVG instance stack rejects recursive uses.
            let fragment = SVGBounds(root, style: [:], size: clip.size, in: scope)
            guard let raster = SVGRenderer.rasterize(fragment, scale: scale, currentColor: box.textFill)
            else { continue }

            // Multiple primitives may paint one target in different coordinate systems.
            let key = "\u{0}fragment-\(index)"
            graph.resolvedImages[key] = .init(bitmap: raster.bitmap, naturalSize: clip.size)
            graph.steps[index].primitive = .image(
                source: key,
                preserveAspectRatio: "none",
                subregion: .init(x: clip.minX / unit.width, y: clip.minY / unit.height, width: w, height: h),
                result: result
            )
        }
    }
}
