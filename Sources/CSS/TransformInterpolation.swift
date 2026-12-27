import CoreGraphics
import Foundation
import simd

/// CSS Transforms 1 §10–§12 and CSS Transforms 2 §9 transform list matching,
/// 2D/3D matrix decomposition & recomposition, and individual transform properties
/// (`translate`, `rotate`, `scale`).
package enum TransformInterpolation {
    package struct Result: Sendable, Equatable {
        package let matrix: simd_double4x4
        package let is2D: Bool
        package var usedDiscreteFallback: Bool = false

        package init(matrix: simd_double4x4, is2D: Bool, usedDiscreteFallback: Bool = false) {
            self.matrix = matrix
            self.is2D = is2D
            self.usedDiscreteFallback = usedDiscreteFallback
        }

        package var cssText: String {
            TransformInterpolation.matrixString(for: matrix, is2D: is2D)
        }
    }

    private enum Function: Equatable {
        case translate(SIMD3<Double>, is3D: Bool)
        case scale(SIMD3<Double>, is3D: Bool)
        case rotate(axis: SIMD3<Double>, degrees: Double, is3D: Bool)
        case skew(x: Double, y: Double)
        case skewX(Double)
        case skewY(Double)
        case perspective(Double)  // stored as -1/depth (0 for perspective(none))
        case matrix(simd_double4x4, is3D: Bool)

        var is3D: Bool {
            switch self {
            case .translate(_, let d3), .scale(_, let d3), .rotate(_, _, let d3), .matrix(_, let d3):
                return d3
            case .perspective:
                return true
            case .skew, .skewX, .skewY:
                return false
            }
        }

        var identity: Function {
            switch self {
            case .translate(_, let d3): return .translate(.zero, is3D: d3)
            case .scale(_, let d3): return .scale(SIMD3(1, 1, 1), is3D: d3)
            case .rotate(let axis, _, let d3): return .rotate(axis: axis, degrees: 0, is3D: d3)
            case .skew: return .skew(x: 0, y: 0)
            case .skewX: return .skewX(0)
            case .skewY: return .skewY(0)
            case .perspective: return .perspective(0)
            case .matrix(_, let d3): return .matrix(matrix_identity_double4x4, is3D: d3)
            }
        }

        var matrix: simd_double4x4 {
            var result = matrix_identity_double4x4
            switch self {
            case .translate(let v, _):
                result[3] = SIMD4(v, 1)
            case .scale(let s, _):
                result = simd_double4x4(diagonal: SIMD4(s, 1))
            case .rotate(let axis, let degrees, _):
                guard axis != .zero, degrees != 0 else { break }
                let radians = degrees * (.pi / 180)
                if axis.x == 0 && axis.y == 0 {
                    let angle = axis.z < 0 ? -radians : radians
                    result[0] = SIMD4(cos(angle), sin(angle), 0, 0)
                    result[1] = SIMD4(-sin(angle), cos(angle), 0, 0)
                } else {
                    result = simd_double4x4(simd_quatd(angle: radians, axis: simd_normalize(axis)))
                }
            case .skew(let x, let y):
                result[1][0] = tan(x * (.pi / 180))
                result[0][1] = tan(y * (.pi / 180))
            case .skewX(let x):
                result[1][0] = tan(x * (.pi / 180))
            case .skewY(let y):
                result[0][1] = tan(y * (.pi / 180))
            case .perspective(let invDepth):
                result[2][3] = invDepth
            case .matrix(let m, _):
                result = m
            }
            return result
        }

        func matchesPrimitive(_ other: Function) -> Bool {
            switch (self, other) {
            case (.translate, .translate),
                (.scale, .scale),
                (.rotate, .rotate),
                (.skew, .skew),
                (.skewX, .skewX),
                (.skewY, .skewY),
                (.perspective, .perspective):
                return true
            default:
                return false
            }
        }

        var cssText: String {
            let f = CSSInterpolation.formatNumber
            switch self {
            case .translate(let v, let is3D):
                if is3D || abs(v.z) > 1e-12 {
                    return "translate3d(\(f(v.x))px, \(f(v.y))px, \(f(v.z))px)"
                }
                return "translate(\(f(v.x))px, \(f(v.y))px)"
            case .scale(let s, let is3D):
                if is3D || abs(s.z - 1) > 1e-12 {
                    return "scale3d(\(f(s.x)), \(f(s.y)), \(f(s.z)))"
                }
                return "scale(\(f(s.x)), \(f(s.y)))"
            case .rotate(let axis, let degrees, let is3D):
                if !is3D && abs(axis.x) < 1e-12 && abs(axis.y) < 1e-12 {
                    return "rotate(\(f(axis.z < 0 ? -degrees : degrees))deg)"
                }
                return "rotate3d(\(f(axis.x)), \(f(axis.y)), \(f(axis.z)), \(f(degrees))deg)"
            case .skew(let x, let y):
                return "skew(\(f(x))deg, \(f(y))deg)"
            case .skewX(let x):
                return "skewX(\(f(x))deg)"
            case .skewY(let y):
                return "skewY(\(f(y))deg)"
            case .perspective(let invDepth):
                return abs(invDepth) < 1e-12 ? "perspective(none)" : "perspective(\(f(-1 / invDepth))px)"
            case .matrix(let m, let is3D):
                return TransformInterpolation.matrixString(for: m, is2D: !is3D)
            }
        }

        func accumulated(with other: Function) -> Function? {
            switch (self, other) {
            case (.translate(let va, let d3a), .translate(let vb, let d3b)):
                return .translate(va + vb, is3D: d3a || d3b)
            case (.scale(let sa, let d3a), .scale(let sb, let d3b)):
                return .scale(sa + sb - SIMD3(1, 1, 1), is3D: d3a || d3b)
            case (.rotate(let axA, let degA, let d3a), .rotate(let axB, let degB, let d3b)):
                let lenA = simd_length(axA)
                let lenB = simd_length(axB)
                if lenA == 0 && lenB == 0 { return .rotate(axis: SIMD3(0, 0, 1), degrees: 0, is3D: false) }
                if lenA == 0 { return .rotate(axis: axB, degrees: degB, is3D: d3a || d3b) }
                if lenB == 0 { return .rotate(axis: axA, degrees: degA, is3D: d3a || d3b) }
                let na = axA / lenA
                let nb = axB / lenB
                if simd_dot(na, nb) >= 1 - 1e-9 {
                    return .rotate(axis: na, degrees: degA + degB, is3D: d3a || d3b)
                }
                if simd_dot(na, nb) <= -1 + 1e-9 {
                    return .rotate(axis: na, degrees: degA - degB, is3D: d3a || d3b)
                }
                return nil
            case (.skew(let xa, let ya), .skew(let xb, let yb)):
                return .skew(x: xa + xb, y: ya + yb)
            case (.skewX(let xa), .skewX(let xb)):
                return .skewX(xa + xb)
            case (.skewY(let ya), .skewY(let yb)):
                return .skewY(ya + yb)
            case (.perspective(let pa), .perspective(let pb)):
                return .perspective(min(0, pa + pb))
            default:
                return nil
            }
        }
    }

    /// Interpolates two CSS `transform` values into a list of typed functions when possible,
    /// preserving primitive structure for downstream `add` / `accumulate` composition.
    private static func interpolateFunctions(
        from: String,
        to: String,
        progress: Double,
        context: CSSInterpolationContext
    ) -> (functions: [Function], usedDiscreteFallback: Bool)? {
        guard let fromList = parseList(from, context: context),
            let toList = parseList(to, context: context)
        else { return nil }
        if fromList.isEmpty && toList.isEmpty { return nil }

        let effectiveFrom = fromList.isEmpty ? toList.map(\.identity) : fromList
        let effectiveTo = toList.isEmpty ? fromList.map(\.identity) : toList

        var prefixCount = 0
        let minCount = min(effectiveFrom.count, effectiveTo.count)
        while prefixCount < minCount && effectiveFrom[prefixCount].matchesPrimitive(effectiveTo[prefixCount])
        {
            prefixCount += 1
        }

        var result: [Function] = []
        result.reserveCapacity(prefixCount + 1)
        for i in 0..<prefixCount {
            result.append(interpolatePrimitive(effectiveFrom[i], effectiveTo[i], progress: progress))
        }

        var usedDiscreteFallback = false
        let fromTail = effectiveFrom[prefixCount...]
        let toTail = effectiveTo[prefixCount...]
        if !fromTail.isEmpty || !toTail.isEmpty {
            let tailA = fromTail.reduce(matrix_identity_double4x4) { $0 * $1.matrix }
            let tailB = toTail.reduce(matrix_identity_double4x4) { $0 * $1.matrix }
            let both2D =
                !fromTail.contains(where: \.is3D) && !toTail.contains(where: \.is3D)
                && is2DMatrix(tailA) && is2DMatrix(tailB)
            let tailMatrix: simd_double4x4
            if both2D, let m = interpolateMatrix2D(tailA, tailB, progress: progress) {
                tailMatrix = m
            } else if !both2D, let m = interpolateMatrix3D(tailA, tailB, progress: progress) {
                tailMatrix = m
            } else {
                usedDiscreteFallback = true
                tailMatrix = progress < 0.5 ? tailA : tailB
            }
            result.append(.matrix(sanitizeMatrix(tailMatrix), is3D: !is2DMatrix(tailMatrix)))
        }
        return (result, usedDiscreteFallback)
    }

    private static func compositeFunctions(
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        context: CSSInterpolationContext
    ) -> [Function]? {
        guard let baseList = parseList(underlying, context: context),
            let effectList = parseList(effect, context: context)
        else { return nil }
        switch operation {
        case .replace:
            return effectList
        case .add:
            return baseList + effectList
        case .accumulate:
            if baseList.isEmpty { return effectList }
            if effectList.isEmpty { return baseList }
            if baseList.count == effectList.count {
                var merged: [Function] = []
                merged.reserveCapacity(baseList.count)
                var allMatched = true
                for (lhs, rhs) in zip(baseList, effectList) {
                    guard let combined = lhs.accumulated(with: rhs) else {
                        allMatched = false
                        break
                    }
                    merged.append(combined)
                }
                if allMatched { return merged }
            }
            return baseList + effectList
        }
    }

    package static func interpolateCSSText(
        from: String,
        to: String,
        progress: Double,
        context: CSSInterpolationContext = .init()
    ) -> String? {
        guard
            let interpolated = interpolateFunctions(from: from, to: to, progress: progress, context: context)
        else { return nil }
        return interpolated.functions.isEmpty
            ? "none" : interpolated.functions.map(\.cssText).joined(separator: " ")
    }

    package static func compositeCSSText(
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        context: CSSInterpolationContext = .init()
    ) -> String? {
        guard
            let list = compositeFunctions(
                underlying: underlying,
                effect: effect,
                operation: operation,
                context: context
            )
        else { return nil }
        return list.isEmpty ? "none" : list.map(\.cssText).joined(separator: " ")
    }

    package static func composite(
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        context: CSSInterpolationContext = .init()
    ) -> Result? {
        guard
            let list = compositeFunctions(
                underlying: underlying,
                effect: effect,
                operation: operation,
                context: context
            )
        else { return nil }
        if list.isEmpty { return nil }
        let matrix = sanitizeMatrix(list.reduce(matrix_identity_double4x4) { $0 * $1.matrix })
        return Result(matrix: matrix, is2D: is2DMatrix(matrix))
    }

    package static func compositeTranslate(
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        context: CSSInterpolationContext = .init()
    ) -> String? {
        guard operation != .replace else { return effect }
        let baseText = underlying.trimmingCharacters(in: .cssWhitespace)
        let effectText = effect.trimmingCharacters(in: .cssWhitespace)
        if effectText.lowercased() == "none" { return baseText.isEmpty ? "none" : baseText }
        if baseText.isEmpty || baseText.lowercased() == "none" { return effectText }
        guard let a = parseTranslateProperty(baseText), let b = parseTranslateProperty(effectText),
            let x = CSSInterpolation.addLengthPercent(a.x, b.x, context: context),
            let y = CSSInterpolation.addLengthPercent(a.y, b.y, context: context),
            let z = CSSInterpolation.addLengthPercent(a.z, b.z, context: context)
        else { return effect }
        if z != "0px" && z != "0%" { return "\(x) \(y) \(z)" }
        if y != "0px" && y != "0%" { return "\(x) \(y)" }
        return x
    }

    package static func compositeRotate(
        underlying: String,
        effect: String,
        operation: AnimationComposition
    ) -> String? {
        guard operation != .replace else { return effect }
        guard let a = parseRotateProperty(underlying), let b = parseRotateProperty(effect) else {
            return effect
        }
        if b.isNone { return underlying }
        if a.isNone { return effect }
        let na = simd_normalize(a.axis)
        let nb = simd_normalize(b.axis)
        let degrees: Double
        if simd_dot(na, nb) >= 1 - 1e-9 {
            degrees = a.degrees + b.degrees
        } else if simd_dot(na, nb) <= -1 + 1e-9 {
            degrees = a.degrees - b.degrees
        } else {
            return effect
        }
        let f = CSSInterpolation.formatNumber
        if abs(na.x) < 1e-12 && abs(na.y) < 1e-12 {
            return "\(f(na.z < 0 ? -degrees : degrees))deg"
        }
        if abs(na.x - 1) < 1e-12 && abs(na.y) < 1e-12 && abs(na.z) < 1e-12 { return "x \(f(degrees))deg" }
        if abs(na.y - 1) < 1e-12 && abs(na.x) < 1e-12 && abs(na.z) < 1e-12 { return "y \(f(degrees))deg" }
        return "\(f(na.x)) \(f(na.y)) \(f(na.z)) \(f(degrees))deg"
    }

    package static func compositeScale(
        underlying: String,
        effect: String,
        operation: AnimationComposition
    ) -> String? {
        guard operation != .replace else { return effect }
        guard let a = parseScaleProperty(underlying), let b = parseScaleProperty(effect) else {
            return effect
        }
        let s = operation == .add ? (a * b) : (a + b - SIMD3(1, 1, 1))
        let f = CSSInterpolation.formatNumber
        if abs(s.z - 1) > 1e-9 { return "\(f(s.x)) \(f(s.y)) \(f(s.z))" }
        if abs(s.x - s.y) > 1e-9 { return "\(f(s.x)) \(f(s.y))" }
        return f(s.x)
    }

    /// Interpolates two CSS `transform` values at eased progress `progress`.
    /// Returns `nil` when both inputs are `none` (or when either fails to parse).
    package static func interpolate(
        from: String,
        to: String,
        progress: Double,
        context: CSSInterpolationContext = .init()
    ) -> Result? {
        guard
            let interpolated = interpolateFunctions(
                from: from,
                to: to,
                progress: progress,
                context: context
            )
        else { return nil }
        let combined = interpolated.functions.reduce(matrix_identity_double4x4) { $0 * $1.matrix }
        let clean = sanitizeMatrix(combined)
        return Result(
            matrix: clean,
            is2D: is2DMatrix(clean),
            usedDiscreteFallback: interpolated.usedDiscreteFallback
        )
    }

    /// Semantic equality check for two CSS `transform` lists without baking them
    /// into matrices (preserving unnormalized angles such as `0deg` vs `360deg` and
    /// keeping percentages distinct from pixel lengths).
    package static func listsEqual(
        _ a: String,
        _ b: String,
        context: CSSInterpolationContext = .init()
    ) -> Bool {
        if let listA = parseComparableList(a, context: context),
            let listB = parseComparableList(b, context: context)
        {
            guard listA.count == listB.count else { return false }
            return zip(listA, listB).allSatisfy { $0.equals($1) }
        }
        return normalizedTransformFallback(a) == normalizedTransformFallback(b)
    }

    /// Formats a 4x4 column-major matrix as CSS `matrix(...)` or `matrix3d(...)`.
    package static func matrixString(for matrix: simd_double4x4, is2D: Bool) -> String {
        let m = sanitizeMatrix(matrix)
        if is2D && is2DMatrix(m) {
            let values = [m[0][0], m[0][1], m[1][0], m[1][1], m[3][0], m[3][1]]
            return "matrix(" + values.map(CSSInterpolation.formatNumber).joined(separator: ", ") + ")"
        }
        var values: [Double] = []
        values.reserveCapacity(16)
        for col in 0..<4 {
            for row in 0..<4 {
                values.append(m[col][row])
            }
        }
        return "matrix3d(" + values.map(CSSInterpolation.formatNumber).joined(separator: ", ") + ")"
    }

    // MARK: - Individual Transform Properties (CSS Transforms 2 §3)

    package static func interpolateTranslate(
        from: String,
        to: String,
        progress: Double,
        context: CSSInterpolationContext = .init()
    ) -> String? {
        let fLower = from.trimmingCharacters(in: .cssWhitespace).lowercased()
        let tLower = to.trimmingCharacters(in: .cssWhitespace).lowercased()
        if fLower == "none" && tLower == "none" { return "none" }
        guard let a = parseTranslateProperty(from), let b = parseTranslateProperty(to) else {
            return nil
        }
        let x = CSSInterpolation.interpolateLengthPercent(
            from: a.x,
            to: b.x,
            progress: progress,
            nonNegative: false,
            context: context
        )
        let y = CSSInterpolation.interpolateLengthPercent(
            from: a.y,
            to: b.y,
            progress: progress,
            nonNegative: false,
            context: context
        )
        let z = CSSInterpolation.interpolateLengthPercent(
            from: a.z,
            to: b.z,
            progress: progress,
            nonNegative: false,
            context: context
        )
        guard let x, let y, let z else { return nil }
        if !isZeroLengthText(z) { return "\(x) \(y) \(z)" }
        if !isZeroLengthText(y) { return "\(x) \(y)" }
        return x
    }

    package static func interpolateRotate(
        from: String,
        to: String,
        progress: Double
    ) -> String? {
        let fLower = from.trimmingCharacters(in: .cssWhitespace).lowercased()
        let tLower = to.trimmingCharacters(in: .cssWhitespace).lowercased()
        if fLower == "none" && tLower == "none" { return "none" }
        guard let a = parseRotateProperty(from), let b = parseRotateProperty(to) else { return nil }

        let axisA = a.isNone ? b.axis : a.axis
        let angleA = a.isNone ? 0 : a.degrees
        let axisB = b.isNone ? a.axis : b.axis
        let angleB = b.isNone ? 0 : b.degrees

        let lenA = simd_length(axisA)
        let lenB = simd_length(axisB)
        if lenA == 0 && lenB == 0 { return "0deg" }
        if lenA == 0 {
            return formatRotate(axis: simd_normalize(axisB), degrees: angleB * progress)
        }
        if lenB == 0 {
            return formatRotate(axis: simd_normalize(axisA), degrees: angleA * (1 - progress))
        }
        let na = axisA / lenA
        let nb = axisB / lenB
        if simd_dot(na, nb) >= 1 - 1e-9 {
            return formatRotate(axis: na, degrees: angleA + (angleB - angleA) * progress)
        }
        let qa = quaternion(axis: na, degrees: angleA)
        let qb = quaternion(axis: nb, degrees: angleB)
        var q = slerp(qa, qb, progress)
        if q.real < 0 { q = -q }
        let imagLen = simd_length(q.imag)
        guard imagLen.isFinite, q.real.isFinite, imagLen >= 1e-9 else {
            return "0deg"
        }
        let angleRad = 2 * atan2(imagLen, q.real)
        guard angleRad.isFinite, abs(angleRad) >= 1e-9 else {
            return "0deg"
        }
        let angle = angleRad * (180 / .pi)
        let axis = q.imag / imagLen
        return formatRotate(axis: axis, degrees: angle)
    }

    package static func interpolateScale(
        from: String,
        to: String,
        progress: Double
    ) -> String? {
        let fLower = from.trimmingCharacters(in: .cssWhitespace).lowercased()
        let tLower = to.trimmingCharacters(in: .cssWhitespace).lowercased()
        if fLower == "none" && tLower == "none" { return "none" }
        guard let a = parseScaleProperty(from), let b = parseScaleProperty(to) else { return nil }
        let s = a + (b - a) * progress
        let sx = CSSInterpolation.formatNumber(s.x)
        let sy = CSSInterpolation.formatNumber(s.y)
        let sz = CSSInterpolation.formatNumber(s.z)
        if abs(s.z - 1) > 1e-9 { return "\(sx) \(sy) \(sz)" }
        if abs(s.x - s.y) > 1e-9 { return "\(sx) \(sy)" }
        return sx
    }

    /// Composes `translate`, `rotate`, `scale`, and `transform` in CSS Transforms 2 §7 order.
    package static func composeMatrix(
        translate: String?,
        rotate: String?,
        scale: String?,
        transform: String?,
        context: CSSInterpolationContext = .init()
    ) -> (matrix: simd_double4x4, is2D: Bool) {
        var matrix = matrix_identity_double4x4
        if let translate, !translate.isEmpty, translate.lowercased() != "none",
            let offset = resolveTranslateProperty(
                translate,
                lengths: context.cssLength,
                size: context.referenceBox
            )
        {
            matrix = matrix * Function.translate(offset, is3D: offset.z != 0).matrix
        }
        if let rotate, !rotate.isEmpty, rotate.lowercased() != "none",
            let parsed = parseRotateProperty(rotate), !parsed.isNone
        {
            matrix = matrix * Function.rotate(axis: parsed.axis, degrees: parsed.degrees, is3D: false).matrix
        }
        if let scale, !scale.isEmpty, scale.lowercased() != "none",
            let factors = parseScaleProperty(scale)
        {
            matrix = matrix * Function.scale(factors, is3D: factors.z != 1).matrix
        }
        if let transform, !transform.isEmpty, transform.lowercased() != "none",
            let list = parseList(transform, context: context)
        {
            for fn in list {
                matrix = matrix * fn.matrix
            }
        }
        let clean = sanitizeMatrix(matrix)
        return (clean, is2DMatrix(clean))
    }

    // MARK: - Parsing

    private static func parseList(_ source: String, context: CSSInterpolationContext) -> [Function]? {
        let input = CSSComponentScanner.strippingComments(source).trimmingCSSWhitespace()
        if input.isEmpty || input.lowercased() == "none" { return [] }
        let lengths = context.cssLength
        let box = context.referenceBox

        func resolveLength(_ text: String, axis: AbsoluteTransformList.Axis) -> Double? {
            switch axis {
            case .x: return lengths.resolve(text, basis: box.width)
            case .y: return lengths.resolve(text, basis: box.height)
            case .z: return text.contains("%") ? nil : lengths.resolve(text, basis: 0)
            }
        }

        func number(_ text: String) -> Double? {
            guard case .number(let value) = CSSLength.absoluteValue(text) else { return nil }
            return value
        }

        func scaleValue(_ text: String) -> Double? {
            if text.hasSuffix("%") { return cssNumber(String(text.dropLast())).map { $0 / 100 } }
            return number(text)
        }

        var result: [Function] = []
        let valid = CSSPropertyValue.visitTransforms(input) { name, body in
            let args = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
                .map { $0.trimmingCSSWhitespace() }
            switch (name, args.count) {
            case ("matrix", 6):
                let v = args.compactMap(number)
                guard v.count == 6 else { return false }
                var m = matrix_identity_double4x4
                m[0] = SIMD4(v[0], v[1], 0, 0)
                m[1] = SIMD4(v[2], v[3], 0, 0)
                m[3] = SIMD4(v[4], v[5], 0, 1)
                result.append(.matrix(m, is3D: false))
            case ("matrix3d", 16):
                let v = args.compactMap(number)
                guard v.count == 16 else { return false }
                var m = matrix_identity_double4x4
                for col in 0..<4 {
                    m[col] = SIMD4(v[col * 4], v[col * 4 + 1], v[col * 4 + 2], v[col * 4 + 3])
                }
                result.append(.matrix(m, is3D: true))
            case ("translate", 1...2):
                guard let x = resolveLength(args[0], axis: .x),
                    let y = args.count > 1 ? resolveLength(args[1], axis: .y) : 0
                else { return false }
                result.append(.translate(SIMD3(x, y, 0), is3D: false))
            case ("translate3d", 3):
                guard let x = resolveLength(args[0], axis: .x),
                    let y = resolveLength(args[1], axis: .y),
                    let z = resolveLength(args[2], axis: .z)
                else { return false }
                result.append(.translate(SIMD3(x, y, z), is3D: true))
            case ("translatex", 1):
                guard let x = resolveLength(args[0], axis: .x) else { return false }
                result.append(.translate(SIMD3(x, 0, 0), is3D: false))
            case ("translatey", 1):
                guard let y = resolveLength(args[0], axis: .y) else { return false }
                result.append(.translate(SIMD3(0, y, 0), is3D: false))
            case ("translatez", 1):
                guard let z = resolveLength(args[0], axis: .z) else { return false }
                result.append(.translate(SIMD3(0, 0, z), is3D: true))
            case ("scale", 1...2):
                guard let x = scaleValue(args[0]),
                    let y = args.count > 1 ? scaleValue(args[1]) : x
                else { return false }
                result.append(.scale(SIMD3(x, y, 1), is3D: false))
            case ("scale3d", 3):
                guard let x = scaleValue(args[0]), let y = scaleValue(args[1]), let z = scaleValue(args[2])
                else { return false }
                result.append(.scale(SIMD3(x, y, z), is3D: true))
            case ("scalex", 1):
                guard let x = scaleValue(args[0]) else { return false }
                result.append(.scale(SIMD3(x, 1, 1), is3D: false))
            case ("scaley", 1):
                guard let y = scaleValue(args[0]) else { return false }
                result.append(.scale(SIMD3(1, y, 1), is3D: false))
            case ("scalez", 1):
                guard let z = scaleValue(args[0]) else { return false }
                result.append(.scale(SIMD3(1, 1, z), is3D: true))
            case ("rotate", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotate(axis: SIMD3(0, 0, 1), degrees: angle, is3D: false))
            case ("rotatez", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotate(axis: SIMD3(0, 0, 1), degrees: angle, is3D: true))
            case ("rotatex", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotate(axis: SIMD3(1, 0, 0), degrees: angle, is3D: true))
            case ("rotatey", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotate(axis: SIMD3(0, 1, 0), degrees: angle, is3D: true))
            case ("rotate3d", 4):
                guard let x = number(args[0]), let y = number(args[1]), let z = number(args[2]),
                    let angle = cssRawAngle(args[3])
                else { return false }
                result.append(.rotate(axis: SIMD3(x, y, z), degrees: angle, is3D: true))
            case ("skew", 1...2):
                guard let x = cssRawAngle(args[0]),
                    let y = args.count > 1 ? cssRawAngle(args[1]) : 0
                else { return false }
                result.append(.skew(x: x, y: y))
            case ("skewx", 1):
                guard let x = cssRawAngle(args[0]) else { return false }
                result.append(.skewX(x))
            case ("skewy", 1):
                guard let y = cssRawAngle(args[0]) else { return false }
                result.append(.skewY(y))
            case ("perspective", 1):
                if args[0].lowercased() == "none" {
                    result.append(.perspective(0))
                } else {
                    guard let depth = resolveLength(args[0], axis: .z), depth >= 0 else { return false }
                    result.append(.perspective(-1 / max(1, depth)))
                }
            default:
                return false
            }
            return true
        }
        return valid ? result : nil
    }

    private enum ComparableFunction {
        case matrix([Double])
        case matrix3d([Double])
        case translate(CSSInterpolation.LinearLengthPercent, CSSInterpolation.LinearLengthPercent)
        case translate3d(CSSInterpolation.LinearLengthPercent, CSSInterpolation.LinearLengthPercent, Double)
        case translateX(CSSInterpolation.LinearLengthPercent)
        case translateY(CSSInterpolation.LinearLengthPercent)
        case translateZ(Double)
        case scale(Double, Double)
        case scale3d(Double, Double, Double)
        case scaleX(Double)
        case scaleY(Double)
        case scaleZ(Double)
        case rotate(Double)
        case rotateX(Double)
        case rotateY(Double)
        case rotateZ(Double)
        case rotate3d(Double, Double, Double, Double)
        case skew(Double, Double)
        case skewX(Double)
        case skewY(Double)
        case perspective(Double?)

        private static func approxEqual(_ a: Double, _ b: Double) -> Bool {
            a.isFinite && b.isFinite && abs(a - b) < 1e-9
        }

        private static func approxEqual(
            _ a: CSSInterpolation.LinearLengthPercent,
            _ b: CSSInterpolation.LinearLengthPercent
        ) -> Bool {
            approxEqual(a.px, b.px) && approxEqual(a.percent, b.percent)
        }

        private static func arrayEqual(_ a: [Double], _ b: [Double]) -> Bool {
            a.count == b.count && zip(a, b).allSatisfy(approxEqual)
        }

        func equals(_ other: ComparableFunction) -> Bool {
            switch (self, other) {
            case (.matrix(let a), .matrix(let b)):
                return Self.arrayEqual(a, b)
            case (.matrix3d(let a), .matrix3d(let b)):
                return Self.arrayEqual(a, b)
            case (.translate(let ax, let ay), .translate(let bx, let by)):
                return Self.approxEqual(ax, bx) && Self.approxEqual(ay, by)
            case (.translate3d(let ax, let ay, let az), .translate3d(let bx, let by, let bz)):
                return Self.approxEqual(ax, bx) && Self.approxEqual(ay, by) && Self.approxEqual(az, bz)
            case (.translateX(let a), .translateX(let b)):
                return Self.approxEqual(a, b)
            case (.translateY(let a), .translateY(let b)):
                return Self.approxEqual(a, b)
            case (.translateZ(let a), .translateZ(let b)):
                return Self.approxEqual(a, b)
            case (.scale(let ax, let ay), .scale(let bx, let by)):
                return Self.approxEqual(ax, bx) && Self.approxEqual(ay, by)
            case (.scale3d(let ax, let ay, let az), .scale3d(let bx, let by, let bz)):
                return Self.approxEqual(ax, bx) && Self.approxEqual(ay, by) && Self.approxEqual(az, bz)
            case (.scaleX(let a), .scaleX(let b)):
                return Self.approxEqual(a, b)
            case (.scaleY(let a), .scaleY(let b)):
                return Self.approxEqual(a, b)
            case (.scaleZ(let a), .scaleZ(let b)):
                return Self.approxEqual(a, b)
            case (.rotate(let a), .rotate(let b)):
                return Self.approxEqual(a, b)
            case (.rotateX(let a), .rotateX(let b)):
                return Self.approxEqual(a, b)
            case (.rotateY(let a), .rotateY(let b)):
                return Self.approxEqual(a, b)
            case (.rotateZ(let a), .rotateZ(let b)):
                return Self.approxEqual(a, b)
            case (.rotate3d(let ax, let ay, let az, let ad), .rotate3d(let bx, let by, let bz, let bd)):
                return Self.approxEqual(ax, bx) && Self.approxEqual(ay, by)
                    && Self.approxEqual(az, bz) && Self.approxEqual(ad, bd)
            case (.skew(let ax, let ay), .skew(let bx, let by)):
                return Self.approxEqual(ax, bx) && Self.approxEqual(ay, by)
            case (.skewX(let a), .skewX(let b)):
                return Self.approxEqual(a, b)
            case (.skewY(let a), .skewY(let b)):
                return Self.approxEqual(a, b)
            case (.perspective(let a), .perspective(let b)):
                switch (a, b) {
                case (.none, .none): return true
                case (.some(let va), .some(let vb)): return Self.approxEqual(va, vb)
                default: return false
                }
            default:
                return false
            }
        }
    }

    private static func parseComparableList(
        _ source: String,
        context: CSSInterpolationContext
    ) -> [ComparableFunction]? {
        let input = CSSComponentScanner.strippingComments(source).trimmingCSSWhitespace()
        if input.isEmpty { return nil }
        if input.lowercased() == "none" { return [] }
        let lengths = context.cssLength

        func lengthPercent(_ text: String) -> CSSInterpolation.LinearLengthPercent? {
            CSSInterpolation.parseLinearLengthPercent(text, context: context, allowsPercent: true)
        }

        func zLength(_ text: String) -> Double? {
            guard !text.contains("%"), let v = lengths.resolve(text, basis: 0), v.isFinite else { return nil }
            return v
        }

        func number(_ text: String) -> Double? {
            guard case .number(let value) = CSSLength.absoluteValue(text), value.isFinite else { return nil }
            return value
        }

        func scaleValue(_ text: String) -> Double? {
            if text.hasSuffix("%") {
                return cssNumber(String(text.dropLast())).flatMap { $0.isFinite ? $0 / 100 : nil }
            }
            return number(text)
        }

        var result: [ComparableFunction] = []
        let valid = CSSPropertyValue.visitTransforms(input) { name, body in
            let args = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
                .map { $0.trimmingCSSWhitespace() }
            switch (name, args.count) {
            case ("matrix", 6):
                let v = args.compactMap(number)
                guard v.count == 6 else { return false }
                result.append(.matrix(v))
            case ("matrix3d", 16):
                let v = args.compactMap(number)
                guard v.count == 16 else { return false }
                result.append(.matrix3d(v))
            case ("translate", 1...2):
                guard let x = lengthPercent(args[0]),
                    let y =
                        args.count > 1
                        ? lengthPercent(args[1]) : CSSInterpolation.LinearLengthPercent(px: 0, percent: 0)
                else { return false }
                result.append(.translate(x, y))
            case ("translate3d", 3):
                guard let x = lengthPercent(args[0]),
                    let y = lengthPercent(args[1]),
                    let z = zLength(args[2])
                else { return false }
                result.append(.translate3d(x, y, z))
            case ("translatex", 1):
                guard let x = lengthPercent(args[0]) else { return false }
                result.append(.translateX(x))
            case ("translatey", 1):
                guard let y = lengthPercent(args[0]) else { return false }
                result.append(.translateY(y))
            case ("translatez", 1):
                guard let z = zLength(args[0]) else { return false }
                result.append(.translateZ(z))
            case ("scale", 1...2):
                guard let x = scaleValue(args[0]),
                    let y = args.count > 1 ? scaleValue(args[1]) : x
                else { return false }
                result.append(.scale(x, y))
            case ("scale3d", 3):
                guard let x = scaleValue(args[0]), let y = scaleValue(args[1]), let z = scaleValue(args[2])
                else { return false }
                result.append(.scale3d(x, y, z))
            case ("scalex", 1):
                guard let x = scaleValue(args[0]) else { return false }
                result.append(.scaleX(x))
            case ("scaley", 1):
                guard let y = scaleValue(args[0]) else { return false }
                result.append(.scaleY(y))
            case ("scalez", 1):
                guard let z = scaleValue(args[0]) else { return false }
                result.append(.scaleZ(z))
            case ("rotate", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotate(angle))
            case ("rotatez", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotateZ(angle))
            case ("rotatex", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotateX(angle))
            case ("rotatey", 1):
                guard let angle = cssRawAngle(args[0]) else { return false }
                result.append(.rotateY(angle))
            case ("rotate3d", 4):
                guard let x = number(args[0]), let y = number(args[1]), let z = number(args[2]),
                    let angle = cssRawAngle(args[3])
                else { return false }
                result.append(.rotate3d(x, y, z, angle))
            case ("skew", 1...2):
                guard let x = cssRawAngle(args[0]),
                    let y = args.count > 1 ? cssRawAngle(args[1]) : 0
                else { return false }
                result.append(.skew(x, y))
            case ("skewx", 1):
                guard let x = cssRawAngle(args[0]) else { return false }
                result.append(.skewX(x))
            case ("skewy", 1):
                guard let y = cssRawAngle(args[0]) else { return false }
                result.append(.skewY(y))
            case ("perspective", 1):
                if args[0].lowercased() == "none" {
                    result.append(.perspective(nil))
                } else {
                    guard let depth = zLength(args[0]), depth >= 0 else { return false }
                    result.append(.perspective(depth))
                }
            default:
                return false
            }
            return true
        }
        return valid && !result.isEmpty ? result : nil
    }

    private static func normalizedTransformFallback(_ source: String) -> String {
        CSSComponentScanner.strippingComments(source)
            .trimmingCSSWhitespace()
            .lowercased()
            .split(whereSeparator: isCSSWhitespace)
            .joined(separator: " ")
    }

    package static func parseTranslateProperty(_ value: String) -> (x: String, y: String, z: String)? {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        if trimmed.isEmpty || trimmed.lowercased() == "none" { return ("0px", "0px", "0px") }
        let tokens = splitWhitespace(trimmed)
        guard (1...3).contains(tokens.count) else { return nil }
        guard CSSLength.accepts(tokens[0]) else { return nil }
        let y = tokens.count > 1 ? tokens[1] : "0px"
        guard tokens.count <= 1 || CSSLength.accepts(y) else { return nil }
        let z = tokens.count > 2 ? tokens[2] : "0px"
        guard tokens.count <= 2 || (!z.contains("%") && CSSLength.accepts(z)) else { return nil }
        return (tokens[0], y, z)
    }

    package static func resolveTranslateProperty(
        _ value: String,
        lengths: CSSLength,
        size: CGSize
    ) -> SIMD3<Double>? {
        guard let comps = parseTranslateProperty(value) else { return nil }
        guard let x = lengths.resolve(comps.x, basis: size.width),
            let y = lengths.resolve(comps.y, basis: size.height),
            let z = lengths.resolve(comps.z, basis: 0)
        else { return nil }
        return SIMD3(x, y, z)
    }

    package static func parseRotateProperty(
        _ value: String
    ) -> (axis: SIMD3<Double>, degrees: Double, isNone: Bool)? {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        if trimmed.isEmpty || trimmed.lowercased() == "none" {
            return (SIMD3(0, 0, 1), 0, true)
        }
        let tokens = splitWhitespace(trimmed)
        switch tokens.count {
        case 1:
            guard let angle = cssRawAngle(tokens[0]) else { return nil }
            return (SIMD3(0, 0, 1), angle, false)
        case 2:
            if let angle = cssRawAngle(tokens[1]) {
                switch tokens[0].lowercased() {
                case "x": return (SIMD3(1, 0, 0), angle, false)
                case "y": return (SIMD3(0, 1, 0), angle, false)
                case "z": return (SIMD3(0, 0, 1), angle, false)
                default: return nil
                }
            }
            if let angle = cssRawAngle(tokens[0]) {
                switch tokens[1].lowercased() {
                case "x": return (SIMD3(1, 0, 0), angle, false)
                case "y": return (SIMD3(0, 1, 0), angle, false)
                case "z": return (SIMD3(0, 0, 1), angle, false)
                default: return nil
                }
            }
            return nil
        case 4:
            if let x = cssNumber(tokens[0]), let y = cssNumber(tokens[1]),
                let z = cssNumber(tokens[2]), let angle = cssRawAngle(tokens[3])
            {
                return (SIMD3(x, y, z), angle, false)
            }
            if let angle = cssRawAngle(tokens[0]), let x = cssNumber(tokens[1]),
                let y = cssNumber(tokens[2]), let z = cssNumber(tokens[3])
            {
                return (SIMD3(x, y, z), angle, false)
            }
            return nil
        default:
            return nil
        }
    }

    package static func parseScaleProperty(_ value: String) -> SIMD3<Double>? {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        if trimmed.isEmpty || trimmed.lowercased() == "none" { return SIMD3(1, 1, 1) }
        func component(_ text: String) -> Double? {
            if text.hasSuffix("%") { return cssNumber(String(text.dropLast())).map { $0 / 100 } }
            return cssNumber(text)
        }
        let tokens = splitWhitespace(trimmed)
        guard (1...3).contains(tokens.count) else { return nil }
        let values = tokens.compactMap(component)
        guard values.count == tokens.count else { return nil }
        let x = values[0]
        let y = values.count > 1 ? values[1] : x
        let z = values.count > 2 ? values[2] : 1
        return SIMD3(x, y, z)
    }

    // MARK: - Primitive Interpolation

    private static func interpolatePrimitive(
        _ a: Function,
        _ b: Function,
        progress: Double
    ) -> Function {
        switch (a, b) {
        case (.translate(let va, let d3a), .translate(let vb, let d3b)):
            return .translate(va + (vb - va) * progress, is3D: d3a || d3b)
        case (.scale(let sa, let d3a), .scale(let sb, let d3b)):
            return .scale(sa + (sb - sa) * progress, is3D: d3a || d3b)
        case (.rotate(let axA, let degA, let d3a), .rotate(let axB, let degB, let d3b)):
            let lenA = simd_length(axA)
            let lenB = simd_length(axB)
            if lenA == 0 && lenB == 0 {
                return .rotate(axis: SIMD3(0, 0, 1), degrees: 0, is3D: false)
            }
            if lenA == 0 {
                return .rotate(axis: axB, degrees: degB * progress, is3D: d3a || d3b)
            }
            if lenB == 0 {
                return .rotate(axis: axA, degrees: degA * (1 - progress), is3D: d3a || d3b)
            }
            let na = axA / lenA
            let nb = axB / lenB
            if simd_dot(na, nb) >= 1 - 1e-9 {
                let degrees = degA + (degB - degA) * progress
                return .rotate(axis: na, degrees: degrees, is3D: d3a || d3b)
            }
            let qa = quaternion(axis: na, degrees: degA)
            let qb = quaternion(axis: nb, degrees: degB)
            let matrix = sanitizeMatrix(simd_double4x4(slerp(qa, qb, progress)))
            return .matrix(matrix, is3D: !is2DMatrix(matrix))
        case (.skew(let xa, let ya), .skew(let xb, let yb)):
            return .skew(x: xa + (xb - xa) * progress, y: ya + (yb - ya) * progress)
        case (.skewX(let xa), .skewX(let xb)):
            return .skewX(xa + (xb - xa) * progress)
        case (.skewY(let ya), .skewY(let yb)):
            return .skewY(ya + (yb - ya) * progress)
        case (.perspective(let pa), .perspective(let pb)):
            return .perspective(min(0, pa + (pb - pa) * progress))
        default:
            return progress < 0.5 ? a : b
        }
    }

    // MARK: - 2D Matrix Decomposition & Recomposition (CSS Transforms 1 §10.2)

    private struct Decomposed2D {
        var translate: SIMD2<Double>
        var scale: SIMD2<Double>
        var skew: Double
        var angle: Double  // radians
    }

    private static func decompose2D(_ m: simd_double4x4) -> Decomposed2D? {
        guard isFiniteMatrix(m) else { return nil }
        var row0 = SIMD2(m[0][0], m[0][1])
        var row1 = SIMD2(m[1][0], m[1][1])

        let det = row0.x * row1.y - row0.y * row1.x
        guard det.isFinite, abs(det) >= 1e-12 else { return nil }

        let translate = SIMD2(m[3][0], m[3][1])
        var scaleX = hypot(row0.x, row0.y)
        guard scaleX.isFinite, scaleX > 1e-12 else { return nil }
        row0 /= scaleX

        var skew = row0.x * row1.x + row0.y * row1.y
        guard skew.isFinite else { return nil }
        row1 -= skew * row0

        var scaleY = hypot(row1.x, row1.y)
        guard scaleY.isFinite, scaleY > 1e-12 else { return nil }
        row1 /= scaleY
        skew /= scaleY
        guard skew.isFinite, row0.x.isFinite, row0.y.isFinite, row1.x.isFinite, row1.y.isFinite else {
            return nil
        }

        if row0.x * row1.y - row0.y * row1.x < 0 {
            if m[0][0] < m[1][1] {
                scaleX = -scaleX
                row0 = -row0
                skew = -skew
            } else {
                scaleY = -scaleY
                row1 = -row1
                skew = -skew
            }
        }

        let angle = atan2(row0.y, row0.x)
        guard angle.isFinite else { return nil }
        return Decomposed2D(
            translate: translate,
            scale: SIMD2(scaleX, scaleY),
            skew: skew,
            angle: angle
        )
    }

    private static func interpolateMatrix2D(
        _ a: simd_double4x4,
        _ b: simd_double4x4,
        progress: Double
    ) -> simd_double4x4? {
        guard var da = decompose2D(a), var db = decompose2D(b) else { return nil }

        // CSS Transforms 1 §10.2.2: avoid flipping both scales through zero when a 180deg rotation matches.
        if (da.scale.x < 0 && db.scale.y < 0) || (da.scale.y < 0 && db.scale.x < 0) {
            da.scale.x = -da.scale.x
            da.scale.y = -da.scale.y
            da.angle += da.angle < 0 ? .pi : -.pi
        }

        // Shortest-arc angle interpolation.
        let diff = db.angle - da.angle
        if diff > .pi {
            da.angle += 2 * .pi
        } else if diff < -.pi {
            db.angle += 2 * .pi
        }

        let translate = da.translate + (db.translate - da.translate) * progress
        let scale = da.scale + (db.scale - da.scale) * progress
        let skew = da.skew + (db.skew - da.skew) * progress
        let angle = da.angle + (db.angle - da.angle) * progress

        // CSS Transforms 1 §10.2.3: T(translate) * R(angle) * SkewX(skew) * S(scale)
        var translateMatrix = matrix_identity_double4x4
        translateMatrix[3] = SIMD4(translate.x, translate.y, 0, 1)

        var rotateMatrix = matrix_identity_double4x4
        rotateMatrix[0] = SIMD4(cos(angle), sin(angle), 0, 0)
        rotateMatrix[1] = SIMD4(-sin(angle), cos(angle), 0, 0)

        var skewMatrix = matrix_identity_double4x4
        skewMatrix[1][0] = skew

        let scaleMatrix = simd_double4x4(diagonal: SIMD4(scale.x, scale.y, 1, 1))
        let result = translateMatrix * rotateMatrix * skewMatrix * scaleMatrix
        return isFiniteMatrix(result) ? result : nil
    }

    // MARK: - 3D Matrix Decomposition & Recomposition (CSS Transforms 2 §9)

    private struct Decomposed3D {
        var translate: SIMD3<Double>
        var scale: SIMD3<Double>
        var skew: SIMD3<Double>  // (xy, xz, yz)
        var perspective: SIMD4<Double>
        var quaternion: simd_quatd
    }

    private static func decompose3D(_ input: simd_double4x4) -> Decomposed3D? {
        guard isFiniteMatrix(input), abs(input[3][3]) > 1e-12 else { return nil }
        var m = input
        let invW = 1 / m[3][3]
        guard invW.isFinite else { return nil }
        for col in 0..<4 { m[col] *= invW }
        guard isFiniteMatrix(m) else { return nil }

        var perspectiveMatrix = m
        perspectiveMatrix[0][3] = 0
        perspectiveMatrix[1][3] = 0
        perspectiveMatrix[2][3] = 0
        perspectiveMatrix[3][3] = 1

        let det = simd_determinant(perspectiveMatrix)
        guard det.isFinite, abs(det) > 1e-12 else { return nil }

        let perspective: SIMD4<Double>
        if m[0][3] != 0 || m[1][3] != 0 || m[2][3] != 0 {
            let invPerspective = perspectiveMatrix.inverse
            guard isFiniteMatrix(invPerspective) else { return nil }
            let rhs = SIMD4(m[0][3], m[1][3], m[2][3], m[3][3])
            perspective = invPerspective.transpose * rhs
            guard perspective.x.isFinite, perspective.y.isFinite, perspective.z.isFinite,
                perspective.w.isFinite
            else { return nil }
        } else {
            perspective = SIMD4(0, 0, 0, 1)
        }

        let translate = SIMD3(m[3][0], m[3][1], m[3][2])

        var row0 = SIMD3(m[0][0], m[0][1], m[0][2])
        var row1 = SIMD3(m[1][0], m[1][1], m[1][2])
        var row2 = SIMD3(m[2][0], m[2][1], m[2][2])

        var scale = SIMD3<Double>.zero
        var skew = SIMD3<Double>.zero

        scale.x = simd_length(row0)
        guard scale.x.isFinite, scale.x > 1e-12 else { return nil }
        row0 /= scale.x

        skew.x = simd_dot(row0, row1)
        guard skew.x.isFinite else { return nil }
        row1 -= skew.x * row0

        scale.y = simd_length(row1)
        guard scale.y.isFinite, scale.y > 1e-12 else { return nil }
        row1 /= scale.y
        skew.x /= scale.y
        guard skew.x.isFinite else { return nil }

        skew.y = simd_dot(row0, row2)
        guard skew.y.isFinite else { return nil }
        row2 -= skew.y * row0
        skew.z = simd_dot(row1, row2)
        guard skew.z.isFinite else { return nil }
        row2 -= skew.z * row1

        scale.z = simd_length(row2)
        guard scale.z.isFinite, scale.z > 1e-12 else { return nil }
        row2 /= scale.z
        skew.y /= scale.z
        skew.z /= scale.z
        guard skew.y.isFinite, skew.z.isFinite else { return nil }

        if simd_dot(row0, simd_cross(row1, row2)) < 0 {
            scale = -scale
            row0 = -row0
            row1 = -row1
            row2 = -row2
        }

        let rotation = simd_double3x3(columns: (row0, row1, row2))
        let quat = simd_normalize(simd_quatd(rotation))
        guard quat.vector.x.isFinite, quat.vector.y.isFinite, quat.vector.z.isFinite, quat.vector.w.isFinite
        else { return nil }
        return Decomposed3D(
            translate: translate,
            scale: scale,
            skew: skew,
            perspective: perspective,
            quaternion: quat
        )
    }

    private static func interpolateMatrix3D(
        _ a: simd_double4x4,
        _ b: simd_double4x4,
        progress: Double
    ) -> simd_double4x4? {
        guard let da = decompose3D(a), let db = decompose3D(b) else { return nil }

        let translate = da.translate + (db.translate - da.translate) * progress
        let scale = da.scale + (db.scale - da.scale) * progress
        let skew = da.skew + (db.skew - da.skew) * progress
        let perspective = da.perspective + (db.perspective - da.perspective) * progress
        let quat = slerp(da.quaternion, db.quaternion, progress)

        var result = matrix_identity_double4x4
        result[0][3] = perspective.x
        result[1][3] = perspective.y
        result[2][3] = perspective.z
        result[3][3] = perspective.w

        result[3] = result[0] * translate.x + result[1] * translate.y + result[2] * translate.z + result[3]
        result = result * simd_double4x4(quat)

        if skew.z != 0 {
            var s = matrix_identity_double4x4
            s[2][1] = skew.z
            result = result * s
        }
        if skew.y != 0 {
            var s = matrix_identity_double4x4
            s[2][0] = skew.y
            result = result * s
        }
        if skew.x != 0 {
            var s = matrix_identity_double4x4
            s[1][0] = skew.x
            result = result * s
        }

        result[0] *= scale.x
        result[1] *= scale.y
        result[2] *= scale.z
        return isFiniteMatrix(result) ? result : nil
    }

    // MARK: - Quaternion & Formatting Helpers

    private static func quaternion(axis: SIMD3<Double>, degrees: Double) -> simd_quatd {
        let radians = degrees * (.pi / 180)
        return simd_normalize(simd_quatd(angle: radians, axis: simd_normalize(axis)))
    }

    private static func slerp(_ qa: simd_quatd, _ qb: simd_quatd, _ t: Double) -> simd_quatd {
        var dot = simd_dot(qa, qb)
        var target = qb
        if dot < 0 {
            target = -target
            dot = -dot
        }
        dot = min(1, max(-1, dot))
        if dot > 1 - 1e-9 {
            let linear = simd_quatd(vector: qa.vector + (target.vector - qa.vector) * t)
            return simd_normalize(linear)
        }
        let theta = acos(dot)
        let sinTheta = sin(theta)
        let wa = sin((1 - t) * theta) / sinTheta
        let wb = sin(t * theta) / sinTheta
        return simd_normalize(simd_quatd(vector: qa.vector * wa + target.vector * wb))
    }

    static func is2DMatrix(_ m: simd_double4x4) -> Bool {
        let eps = 1e-12
        return abs(m[0][2]) <= eps && abs(m[0][3]) <= eps
            && abs(m[1][2]) <= eps && abs(m[1][3]) <= eps
            && abs(m[2][0]) <= eps && abs(m[2][1]) <= eps
            && abs(m[2][2] - 1) <= eps && abs(m[2][3]) <= eps
            && abs(m[3][2]) <= eps && abs(m[3][3] - 1) <= eps
    }

    private static func isFiniteMatrix(_ m: simd_double4x4) -> Bool {
        for col in 0..<4 {
            for row in 0..<4 where !m[col][row].isFinite {
                return false
            }
        }
        return true
    }

    private static func sanitizeMatrix(_ input: simd_double4x4) -> simd_double4x4 {
        var m = input
        for col in 0..<4 {
            for row in 0..<4 {
                let v = m[col][row]
                if !v.isFinite {
                    return matrix_identity_double4x4
                }
                if abs(v) < 1e-12 {
                    m[col][row] = 0
                } else if abs(v - 1) < 1e-12 {
                    m[col][row] = 1
                } else if abs(v + 1) < 1e-12 {
                    m[col][row] = -1
                }
            }
        }
        return m
    }

    private static func formatRotate(axis: SIMD3<Double>, degrees: Double) -> String {
        let cleanDeg = abs(degrees) < 1e-12 ? 0 : degrees
        let degStr = CSSInterpolation.formatNumber(cleanDeg) + "deg"
        if abs(axis.x) < 1e-9 && abs(axis.y) < 1e-9 && axis.z > 0 {
            return degStr
        }
        if abs(axis.x - 1) < 1e-9 && abs(axis.y) < 1e-9 && abs(axis.z) < 1e-9 {
            return "x " + degStr
        }
        if abs(axis.x) < 1e-9 && abs(axis.y - 1) < 1e-9 && abs(axis.z) < 1e-9 {
            return "y " + degStr
        }
        return
            "\(CSSInterpolation.formatNumber(axis.x)) \(CSSInterpolation.formatNumber(axis.y)) \(CSSInterpolation.formatNumber(axis.z)) \(degStr)"
    }

    private static func isZeroLengthText(_ text: String) -> Bool {
        text == "0px" || text == "0%" || text == "0"
    }
}
