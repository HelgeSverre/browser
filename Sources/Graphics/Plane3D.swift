import CoreGraphics
import simd

/// One flat layer of a 3D rendering context: commands in their own page
/// coordinates and the accumulated transform that places them.
package struct Plane3D: Sendable {
    package let transform: Transform3D
    package let commands: [DrawCommand]
    /// Opacity, filters, mask and backface handling. The transform is identity.
    package let effects: GroupEffects
    package let bounds: CGRect

    /// CSS Transforms 2 §5. A group that preserves 3D lifts each child group
    /// into the same context with its accumulated transform. The group's own
    /// commands become planes between them, so content keeps its tree order
    /// wherever planes share a depth. Other groups flatten into one plane.
    package static func collect(from commands: [DrawCommand], effects: GroupEffects) -> [Plane3D] {
        var planes: [Plane3D] = []
        func flat(_ effects: GroupEffects) -> GroupEffects {
            var result = effects
            result.transform = .identity
            result.preserves3D = false
            return result
        }
        func append(_ commands: [DrawCommand], _ transform: Transform3D, _ effects: GroupEffects) {
            guard var bounds = DrawCommand.paintBounds(of: commands), !bounds.isEmpty else { return }
            bounds = effects.filterOutputBounds(for: bounds)
            planes.append(Plane3D(transform: transform, commands: commands, effects: effects, bounds: bounds))
        }
        func visit(_ commands: [DrawCommand], transform: Transform3D, effects: GroupEffects) {
            guard effects.preserves3D else {
                append(commands, transform, flat(effects))
                return
            }
            let segment = flat(effects)
            var own: [DrawCommand] = []
            var open: [DrawCommand] = []
            for command in commands {
                switch command {
                case .group(_, let child, let children):
                    // Close the clips around this segment and reopen them after the child.
                    append(own + open.map { _ in .restore }, transform, segment)
                    own = open
                    visit(children, transform: transform.concatenating(child.transform), effects: child)
                case .clip, .clipOut:
                    open.append(command)
                    own.append(command)
                case .restore:
                    _ = open.popLast()
                    own.append(command)
                default:
                    own.append(command)
                }
            }
            append(own, transform, segment)
        }
        visit(commands, transform: effects.transform, effects: effects)
        return planes
    }

    /// Bounds of every plane in the parent's space, or nil if any plane
    /// reaches behind the viewer.
    package static func projectedBounds(of planes: [Plane3D]) -> CGRect? {
        var result: CGRect?
        for plane in planes {
            guard let bounds = plane.transform.projectedBounds(of: plane.bounds) else { return nil }
            result = result.map { $0.union(bounds) } ?? bounds
        }
        return result ?? .null
    }

    /// Order planes back to front. Where two planes cover the same point of
    /// the parent space, the farther one paints first. Planes without such an
    /// ordering, or caught in a cycle of intersecting planes, keep tree order.
    package static func depthSorted(_ planes: [Plane3D]) -> [Plane3D] {
        guard planes.count > 1 else { return planes }
        return depthSortedOrder(planes, transform: \.transform, bounds: \.bounds).map { planes[$0] }
    }

    private struct SortProjection {
        let bounds: CGRect
        let inverse: simd_double3x3
    }

    /// Returns indices ordered back to front using the same overlap sampling
    /// and topological sort used when painting `preserve-3d` contexts.
    package static func depthSortedOrder<T>(
        _ items: [T],
        transform: (T) -> Transform3D,
        bounds: (T) -> CGRect
    ) -> [Int] {
        guard items.count > 1 else { return Array(items.indices) }
        let projections: [SortProjection?] = items.map { item in
            let itemTransform = transform(item)
            let h = itemTransform.homography
            guard abs(h.determinant) > 1e-12,
                let projected = itemTransform.projectedBounds(of: bounds(item))
            else {
                return nil
            }
            return SortProjection(bounds: projected, inverse: h.inverse)
        }
        func local(_ point: CGPoint, in index: Int) -> CGPoint? {
            guard let projection = projections[index] else { return nil }
            let mapped = projection.inverse * SIMD3(point.x, point.y, 1)
            guard abs(mapped.z) > 1e-12 else { return nil }
            let result = CGPoint(x: mapped.x / mapped.z, y: mapped.y / mapped.z)
            let expanded = bounds(items[index]).insetBy(dx: -0.01, dy: -0.01)
            return expanded.contains(result) ? result : nil
        }
        // Edges run from the farther plane to the nearer one.
        var after = Array(repeating: [Int](), count: items.count)
        var pending = Array(repeating: 0, count: items.count)
        let samples = 4
        for a in items.indices {
            guard let first = projections[a] else { continue }
            for b in items.indices where b > a {
                guard let second = projections[b] else { continue }
                let overlap = first.bounds.intersection(second.bounds)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
                search: for row in 0..<samples {
                    for column in 0..<samples {
                        let point = CGPoint(
                            x: overlap.minX + overlap.width * (Double(column) + 0.5) / Double(samples),
                            y: overlap.minY + overlap.height * (Double(row) + 0.5) / Double(samples)
                        )
                        guard let pa = local(point, in: a), let pb = local(point, in: b) else { continue }
                        let da = transform(items[a]).depth(of: pa)
                        let db = transform(items[b]).depth(of: pb)
                        let tolerance = 1e-3 * max(1, abs(da), abs(db))
                        if abs(da - db) <= tolerance { break search }
                        let (far, near) = da < db ? (a, b) : (b, a)
                        after[far].append(near)
                        pending[near] += 1
                        break search
                    }
                }
            }
        }
        var result: [Int] = []
        result.reserveCapacity(items.count)
        var done = Array(repeating: false, count: items.count)
        for _ in items.indices {
            let next =
                items.indices.first { !done[$0] && pending[$0] == 0 }
                ?? items.indices.first { !done[$0] }!
            done[next] = true
            result.append(next)
            for near in after[next] { pending[near] -= 1 }
        }
        return result
    }
}
