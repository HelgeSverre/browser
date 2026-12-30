import CSS
import CoreGraphics
import Graphics
import simd

extension Box {
    /// True when this box's CSS transform properties require a group transform
    /// (anything other than a pure 2D translation already consumed by PaintSpace).
    var hasTransformEffect: Bool {
        // CSS Transforms 1 §3. An inline box is not transformable.
        if isInlineContainer { return false }
        if transformEffect != nil { return true }
        if preserves3D || hidesBackface { return true }
        guard style.hasTransformProperties else { return false }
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
        let offsetPath = self["offset-path"]
        if !offsetPath.isEmpty, offsetPath != "none" { return true }
        let transform = self["transform"]
        if !transform.isEmpty, transform != "none",
            lengths.translation(for: transform, size: frame.size) == nil
        {
            return true
        }
        return false
    }

    var preserves3D: Bool {
        guard transformStyleKind == .preserve3D, !isInlineContainer else { return false }
        // CSS Transforms 2 §5: grouping properties force the used value to flat.
        if clipsContents || hasClipPath || hasImageMask || blendMode != .normal || hasBackdropFilter {
            return false
        }
        let opacity = self["opacity"]
        if !opacity.isEmpty, opacity != "1", (normalizedComponent(opacity) ?? 1) < 1 { return false }
        let filter = self["filter"]
        if !filter.isEmpty, filter != "none", !(CSSColorFilter.parse(filter) ?? []).isEmpty { return false }
        if isolationKind == .isolate { return false }
        return true
    }

    var hidesBackface: Bool {
        backfaceVisibilityKind == .hidden && !isInlineContainer
    }

    /// CSS Transforms 2 §4.1: perspective applies to direct children about
    /// this box's perspective-origin in page coordinates.
    func childPerspective(in bounds: CGRect) -> Transform3D? {
        let raw = self["perspective"]
        guard !raw.isEmpty, raw.lowercased() != "none", !raw.contains("%"),
            let depth = lengths.resolve(raw, basis: 0).map({ nonNegative($0, from: raw) }), depth >= 0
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
            let parsed = TransformInterpolation.parseRotateProperty(rotateValue), !parsed.isNone
        {
            matrix =
                matrix * AbsoluteTransformList.Operation.rotate(parsed.axis, degrees: parsed.degrees).matrix
        }

        let scaleValue = self["scale"]
        if !scaleValue.isEmpty, scaleValue != "none",
            let factors = TransformInterpolation.parseScaleProperty(scaleValue)
        {
            matrix = matrix * AbsoluteTransformList.Operation.scale(factors).matrix
        }

        if let motion = motionPathMatrix(in: bounds) {
            matrix = matrix * motion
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

    /// The transform without animations, inside the perspective of the parent.
    func resolvedTransform(in bounds: CGRect, parentPerspective: Transform3D?) -> Transform3D {
        let own = hasTransformEffect ? resolvedTransform(in: bounds) : .identity
        guard let parentPerspective, !own.isIdentity || preserves3D else { return own }
        return parentPerspective.concatenating(own)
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
        guard let components = TransformInterpolation.parseTranslateProperty(value),
            let z = lengths.resolve(components.z, basis: 0)
        else { return false }
        return z != 0
    }

    private func depthTranslation(_ value: String, size: CGSize) -> SIMD3<Double>? {
        guard
            let offset = TransformInterpolation.resolveTranslateProperty(
                value,
                lengths: lengths,
                size: size
            ),
            offset.z != 0
        else { return nil }
        return offset
    }
}
