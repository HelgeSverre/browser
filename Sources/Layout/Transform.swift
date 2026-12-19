import CSS
import CoreGraphics
import Graphics
import simd

extension Box {
    /// True when this box's CSS transform properties require a group transform
    /// (anything other than a pure 2D translation already consumed by PaintSpace).
    var hasTransformEffect: Bool {
        if !isInlineContainer, transformEffect != nil { return true }
        if preserves3D || hidesBackface { return true }
        let translate = self["translate"]
        if !translate.isEmpty, translate != "none",
            hasDepthTranslation(translate)
        {
            return true
        }
        let rotate = self["rotate"]
        if !rotate.isEmpty, rotate != "none" { return true }
        let scale = self["scale"]
        if !scale.isEmpty, scale != "none" { return true }
        let transform = self["transform"]
        if !transform.isEmpty, transform != "none",
            lengths.translation(for: transform, size: frame.size) == nil
        {
            return true
        }
        return false
    }

    var preserves3D: Bool {
        guard self["transform-style"].lowercased() == "preserve-3d" else { return false }
        // CSS Transforms 2 §5: grouping properties force the used value to flat.
        if clipsContents || insetClipPath != nil || hasImageMask { return false }
        let opacity = self["opacity"]
        if !opacity.isEmpty, opacity != "1", (normalizedComponent(opacity) ?? 1) < 1 { return false }
        let filter = self["filter"]
        if !filter.isEmpty, filter != "none", !(CSSColorFilter.parse(filter) ?? []).isEmpty { return false }
        if self["isolation"].lowercased() == "isolate" { return false }
        return true
    }

    var hidesBackface: Bool {
        self["backface-visibility"].lowercased() == "hidden"
    }

    /// CSS Transforms 2 §4.1: perspective applies to direct children about
    /// this box's perspective-origin in page coordinates.
    func childPerspective(in bounds: CGRect) -> Transform3D? {
        let raw = self["perspective"]
        guard !raw.isEmpty, raw.lowercased() != "none", !raw.contains("%"),
            let depth = lengths.resolve(raw, basis: 0), depth >= 0
        else { return nil }
        let origin = position(splitWhitespace(self["perspective-origin"]), in: bounds.size)
        var matrix = matrix_identity_double4x4
        matrix[2][3] = -1 / max(1, depth)
        return Transform3D.about(CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), matrix)
    }

    /// Resolve the box's transform matrix about its transform-origin in page
    /// coordinates. Pure 2D translations already consumed by PaintSpace are
    /// omitted here so they are not applied twice.
    func resolvedTransform(in bounds: CGRect) -> Transform3D {
        var matrix = matrix_identity_double4x4

        // CSS Transforms 2 §7: translate, then rotate, then scale, then transform.
        let translateValue = self["translate"]
        if !translateValue.isEmpty, translateValue != "none",
            let offset = depthTranslation(translateValue, size: bounds.size)
        {
            matrix = matrix * AbsoluteTransformList.Operation.translate(offset).matrix
        }

        let rotateValue = self["rotate"]
        if !rotateValue.isEmpty, rotateValue != "none",
            let op = parseRotateProperty(rotateValue)
        {
            matrix = matrix * op.matrix
        }

        let scaleValue = self["scale"]
        if !scaleValue.isEmpty, scaleValue != "none",
            let op = parseScaleProperty(scaleValue)
        {
            matrix = matrix * op.matrix
        }

        let transformValue = self["transform"]
        if !transformValue.isEmpty, transformValue != "none",
            lengths.translation(for: transformValue, size: frame.size) == nil,
            let list = AbsoluteTransformList(
                transformValue,
                length: { text, axis in
                    switch axis {
                    case .x: lengths.resolve(text, basis: bounds.size.width)
                    case .y: lengths.resolve(text, basis: bounds.size.height)
                    case .z: text.contains("%") ? nil : lengths.resolve(text, basis: 0)
                    }
                }
            )
        {
            matrix = matrix * list.matrix
        }

        guard matrix != matrix_identity_double4x4 else { return .identity }
        let origin = transformOrigin(in: bounds)
        return Transform3D.translation(origin.x, origin.y, origin.z)
            .concatenating(Transform3D(matrix))
            .concatenating(.translation(-origin.x, -origin.y, -origin.z))
    }

    /// Resolve the box's transform-origin in page coordinates.
    func transformOrigin(in bounds: CGRect) -> SIMD3<Double> {
        let originTokens = splitWhitespace(self["transform-origin"])
        let originXY = position(Array(originTokens.prefix(2)), in: bounds.size)
        let originZ =
            originTokens.count >= 3 && !originTokens[2].contains("%")
            ? (lengths.resolve(originTokens[2], basis: 0) ?? 0) : 0
        return SIMD3(bounds.minX + originXY.x, bounds.minY + originXY.y, originZ)
    }

    /// Wrap this box's live box-local transform effect about its transform-origin
    /// in page coordinates, composing any enclosing parent perspective.
    func resolvedTransformEffect(
        in bounds: CGRect,
        parentPerspective: Transform3D?
    ) -> (sample: TransformEffect, release: ContinuousClock.Instant?)? {
        guard !isInlineContainer, let effect = transformEffect else { return nil }
        let size = bounds.size
        let origin = transformOrigin(in: bounds)
        let toOrigin = Transform3D.translation(origin.x, origin.y, origin.z)
        let fromOrigin = Transform3D.translation(-origin.x, -origin.y, -origin.z)
        let preserves3D = self.preserves3D
        let sample = effect.sample
        let wrapped: TransformEffect = { time in
            let frame = sample(time, size)
            let own =
                frame.transform.isIdentity
                ? Transform3D.identity
                : toOrigin.concatenating(frame.transform).concatenating(fromOrigin)
            let page: Transform3D
            if let parentPerspective, !own.isIdentity || preserves3D {
                page = parentPerspective.concatenating(own)
            } else {
                page = own
            }
            return TransformFrame(transform: page, needsFrame: frame.needsFrame, wake: frame.wake)
        }
        return (wrapped, effect.release)
    }

    func hasDepthTranslation(_ value: String) -> Bool {
        let components = splitWhitespace(value)
        guard components.count == 3, !components[2].contains("%"),
            let z = lengths.resolve(components[2], basis: 0)
        else { return false }
        return z != 0
    }

    private func depthTranslation(_ value: String, size: CGSize) -> SIMD3<Double>? {
        let components = splitWhitespace(value)
        guard components.count == 3, !components[2].contains("%"),
            let x = lengths.resolve(components[0], basis: size.width),
            let y = lengths.resolve(components[1], basis: size.height),
            let z = lengths.resolve(components[2], basis: 0),
            z != 0
        else { return nil }
        return SIMD3(x, y, z)
    }

    private func parseRotateProperty(_ value: String) -> AbsoluteTransformList.Operation? {
        let tokens = splitWhitespace(value)
        switch tokens.count {
        case 1:
            guard let angle = cssAngle(tokens[0]) else { return nil }
            return .rotate(SIMD3(0, 0, 1), degrees: angle)
        case 2:
            guard let angle = cssAngle(tokens[1]) else { return nil }
            switch tokens[0].lowercased() {
            case "x": return .rotate(SIMD3(1, 0, 0), degrees: angle)
            case "y": return .rotate(SIMD3(0, 1, 0), degrees: angle)
            case "z": return .rotate(SIMD3(0, 0, 1), degrees: angle)
            default: return nil
            }
        case 4:
            guard let x = cssNumber(tokens[0]), let y = cssNumber(tokens[1]),
                let z = cssNumber(tokens[2]), let angle = cssAngle(tokens[3])
            else { return nil }
            return .rotate(SIMD3(x, y, z), degrees: angle)
        default:
            return nil
        }
    }

    private func parseScaleProperty(_ value: String) -> AbsoluteTransformList.Operation? {
        func component(_ text: String) -> Double? {
            if text.hasSuffix("%") { return cssNumber(String(text.dropLast())).map { $0 / 100 } }
            return cssNumber(text)
        }
        let tokens = splitWhitespace(value)
        guard (1...3).contains(tokens.count) else { return nil }
        let values = tokens.compactMap(component)
        guard values.count == tokens.count else { return nil }
        let x = values[0]
        let y = values.count > 1 ? values[1] : x
        let z = values.count > 2 ? values[2] : 1
        return .scale(SIMD3(x, y, z))
    }
}
