import CoreGraphics

/// Filter Effects 2 §2.1. A backdrop filter reads everything behind its element up to the nearest
/// Backdrop Root. Transforms and 3D rendering contexts are not among them, so the filter looks through
/// such groups at the surface below.
extension GroupEffects {
    /// Whether the group is a Backdrop Root.
    fileprivate var isBackdropRoot: Bool {
        limitsBackdrop || opacity < 1 || opacityEffect != nil || !filters.isEmpty || mask != nil
            || clipShape != nil || blendMode != .normal || backdrop != nil
    }

    /// Whether a group with these effects and commands filters pixels behind it.
    package func readsBackdrop(under commands: [DrawCommand]) -> Bool {
        backdrop != nil || !isBackdropRoot && commands.contains(where: \.readsBackdrop)
    }

    /// Stop filtering the backdrop, to paint only the content.
    package mutating func removeBackdrop() {
        backdrop = nil
        readsBackdrop = false
    }
}

extension DrawCommand {
    package var readsBackdrop: Bool {
        guard case .group(_, let effects, _) = self else { return false }
        return effects.readsBackdrop
    }

    fileprivate var mixesWithBackdrop: Bool {
        guard case .group(_, let effects, _) = self else { return false }
        return effects.blendMode != .normal
    }

    /// Splits the groups that a backdrop filter looks through, so that the filter paints straight onto the
    /// target of the commands. The parts keep their order, their clips and their place.
    package static func exposingBackdrops(in commands: [DrawCommand]) -> [DrawCommand] {
        func isSplit(_ command: DrawCommand) -> Bool {
            guard case .group(_, let effects, _) = command else { return false }
            return effects.readsBackdrop && effects.backdrop == nil
        }
        guard commands.contains(where: isSplit) else { return commands }
        var result: [DrawCommand] = []
        for command in commands {
            if case .group(let bounds, let effects, let contents) = command, isSplit(command) {
                var split = BackdropSplit(limit: bounds)
                split.place(contents, effects: effects, in: .identity, clip: nil)
                result += split.parts
            } else {
                result.append(command)
            }
        }
        return result
    }
}

private struct BackdropSplit {
    /// The visible bounds of the group on the target.
    let limit: CGRect
    var parts: [DrawCommand] = []

    /// Adds a group whose parent has the given transform. The clip is in the coordinates of the parent.
    mutating func place(
        _ commands: [DrawCommand],
        effects: GroupEffects,
        in parent: Transform3D,
        clip: CGPath?
    ) {
        guard effects.backdrop == nil, effects.readsBackdrop(under: commands) else {
            append(commands, effects: effects, in: parent, clip: clip)
            return
        }
        if effects.preserves3D {
            placePlanes(of: commands, effects: effects, in: parent, clip: clip)
            return
        }
        guard !commands.contains(where: \.mixesWithBackdrop) else {
            // A blended element mixes only with the content of its group, which needs a surface.
            append(commands, effects: effects, in: parent, clip: clip)
            return
        }
        var effects = effects
        guard effects.facesViewer else { return }
        effects.hidesBackface = false
        let transform = parent.concatenating(flattened: effects.transform)
        let clip = clip.flatMap { effects.transform.preimage(of: $0) }
        var own: [DrawCommand] = []
        var open: [(command: DrawCommand, clip: CGPath?)] = []
        for command in commands {
            switch command {
            case .group(_, let child, let contents) where child.readsBackdrop:
                // Close the clips around this part and reopen them after the child.
                append(
                    own + open.map { _ in .restore },
                    effects: effects,
                    in: parent,
                    clip: clip,
                    isLocal: true
                )
                own = open.map(\.command)
                place(contents, effects: child, in: transform, clip: open.last?.clip ?? clip)
            case .clip(let rect, let radii):
                let path = radii.path(in: rect)
                open.append((command, (open.last?.clip ?? clip)?.intersection(path) ?? path))
                own.append(command)
            case .clipOut:
                open.append((command, open.last?.clip ?? clip))
                own.append(command)
            case .restore:
                _ = open.popLast()
                own.append(command)
            default:
                own.append(command)
            }
        }
        append(own, effects: effects, in: parent, clip: clip, isLocal: true)
    }

    private mutating func placePlanes(
        of commands: [DrawCommand],
        effects: GroupEffects,
        in parent: Transform3D,
        clip: CGPath?
    ) {
        let planes = Plane3D.depthSorted(Plane3D.collect(from: commands, effects: effects))
        func place(in parent: Transform3D, clip: CGPath?, into split: inout Self) {
            for plane in planes {
                var effects = plane.effects
                effects.transform = plane.transform
                split.place(plane.commands, effects: effects, in: parent, clip: clip)
            }
        }
        guard planes.contains(where: { $0.effects.blendMode != .normal }) else {
            place(in: parent, clip: clip, into: &self)
            return
        }
        // A blended plane mixes only with the planes behind it in this context.
        var context = Self(limit: .infinite)
        place(in: .identity, clip: nil, into: &context)
        append(context.parts, effects: GroupEffects(opacity: 1), in: parent, clip: clip)
    }

    /// The clip is in the coordinates of the parent, or in those of the commands if it is local.
    private mutating func append(
        _ commands: [DrawCommand],
        effects: GroupEffects,
        in parent: Transform3D,
        clip: CGPath?,
        isLocal: Bool = false
    ) {
        var effects = effects
        guard effects.facesViewer, let paint = effects.paintBounds(of: commands) else { return }
        effects.hidesBackface = false
        var bounds = effects.covered(effects.filterOutputBounds(for: paint))
        if let clip = isLocal ? clip : clip.flatMap({ effects.transform.preimage(of: $0) }) {
            var rect = CGRect.null
            if !clip.isRect(&rect) || !rect.contains(bounds) {
                let path = effects.clipShape.map { clip.intersection($0.path, using: $0.rule) } ?? clip
                effects.clipShape = ClipShape(path: path, evenOdd: false)
                bounds = effects.covered(bounds)
            }
        }
        effects.transform = parent.concatenating(flattened: effects.transform)
        effects.preserves3D = false
        effects.readsBackdrop = effects.backdrop != nil
        guard !bounds.isNull, !bounds.isEmpty else { return }
        let visible = (effects.transform.projectedBounds(of: bounds) ?? limit).intersection(limit)
        guard !visible.isNull, !visible.isEmpty else { return }
        parts.append(.group(bounds: visible, effects: effects, commands: commands))
    }
}

extension GroupEffects {
    /// Whether the side that the viewer sees paints. The parent flattens the group, so only the group's own
    /// transform counts.
    fileprivate var facesViewer: Bool { !hidesBackface || !transform.facesBackward }
}

extension Transform3D {
    /// The part of the plane that shows inside a shape in the parent space, or nil if a part of the shape
    /// is out of view.
    fileprivate func preimage(of path: CGPath) -> CGPath? {
        if isIdentity { return path }
        if let affine {
            guard !isSingular else { return nil }
            var inverse = affine.inverted()
            return path.copy(using: &inverse)
        }
        // A projective map keeps straight lines, but not the curves of a path.
        let result = CGMutablePath()
        var isInView = true
        path.flattened(threshold: 0.1).applyWithBlock { element in
            guard element.pointee.type != .closeSubpath else {
                result.closeSubpath()
                return
            }
            guard let point = unproject(element.pointee.points[0]) else {
                isInView = false
                return
            }
            if element.pointee.type == .moveToPoint || result.isEmpty {
                result.move(to: point)
            } else {
                result.addLine(to: point)
            }
        }
        return isInView ? result : nil
    }
}
