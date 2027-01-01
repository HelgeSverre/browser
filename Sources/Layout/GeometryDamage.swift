import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

extension Engine {
    /// Additional paint-only properties that never alter ClientBox geometry,
    /// even when they are baked into inline DrawCommands and therefore still
    /// require a rebuild before the next visual paint.
    private static let geometryExtraPaintOnlyProperties: Set<String> = [
        "color", "column-rule-color", "outline-color", "scrollbar-color",
        "text-decoration-color", "text-emphasis-color", "text-shadow",
        "-webkit-text-fill-color", "-webkit-text-stroke-color",
    ]

    private static let outOfFlowInsetProperties: Set<String> = [
        "left", "right", "top", "bottom",
    ]

    private static let borderStyleKeys = [
        "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
    ]

    private static func borderSide(forWidthProperty property: String) -> Int? {
        switch property {
        case "border-top-width": return 0
        case "border-right-width": return 1
        case "border-bottom-width": return 2
        case "border-left-width": return 3
        default: return nil
        }
    }

    private static func isHiddenBorderStyle(in style: ComputedStyle, side: Int) -> Bool {
        if let typed = style.borderStyleAndWidth(side: side).style {
            return !typed.drawsBorder
        }
        guard let raw = style[borderStyleKeys[side]], !raw.isEmpty else { return true }
        let lower = raw.lowercased()
        return lower == "none" || lower == "hidden"
    }

    /// Changing `border-<side>-width` while `border-<side>-style` stays `none`
    /// or `hidden` (and without `border-image-source`) leaves the used border
    /// width at 0, affecting neither layout nor paint.
    private static func isNoOpBorderWidthChange(
        _ property: String,
        from box: Box,
        updated: ComputedStyle
    ) -> Bool {
        guard let side = borderSide(forWidthProperty: property) else { return false }
        let sourceKey = "border-image-source"
        if let src = box.style[sourceKey], !src.isEmpty, src != "none" { return false }
        if let src = box.cascadedStyle[sourceKey], !src.isEmpty, src != "none" { return false }
        if let src = updated[sourceKey], !src.isEmpty, src != "none" { return false }
        return isHiddenBorderStyle(in: box.style, side: side)
            && isHiddenBorderStyle(in: box.cascadedStyle, side: side)
            && isHiddenBorderStyle(in: updated, side: side)
    }

    private static let unsupportedDefiniteTags: Set<String> = [
        "table", "thead", "tbody", "tfoot", "tr", "td", "th", "caption", "colgroup", "col",
        "img", "svg", "canvas", "video", "iframe", "frame", "frameset", "object", "embed",
        "input", "textarea", "select", "button", "fieldset", "legend", "details", "summary",
        "dialog", "br", "wbr", "ruby", "rt", "rp", "hr",
    ]

    struct GeometryStyleResult {
        let update: LayoutEngine.GeometryStyleUpdate
        let requiresPaintRebuild: Bool
        let invalidatesScrollGeometry: Bool
        let effectsChanged: Bool
        /// The isolated fixed leaf whose transform was refreshed in place.
        /// Keeping this lets CSSOM geometry refresh its one cached client box
        /// without treating cached paint hit regions as valid.
        var updatedViewportFixedBox: Box?
        /// True only when the target's ancestors cannot alter its fixed hit clip.
        var updatedViewportFixedHitRegionIsUnclipped = false
        /// A single untransformed, out-of-flow leaf that only changed origin.
        /// Client geometry can translate its cached border rect without walking
        /// the rest of the box tree.
        var updatedOutOfFlowClientBox: (box: Box, oldOrigin: CGPoint)?
        /// True when `update == .reflow` already applied the style diff in place
        /// and only needs `layoutDocument(root)` without rebuilding boxes.
        var relayoutInPlace = false
    }

    private struct GeometryRollbackEntry {
        let box: Box
        let style: ComputedStyle
        let cascaded: ComputedStyle
        let animatedBase: [String: String?]
        let inheritedAnimatedBase: [String: String?]
        let color: Color
        let styleGeneration: UInt64
        let origin: CGPoint
        let margin: Edges
        let preparedState: (width: Double, scale: Double, generation: UInt64)?
    }

    private struct AncestorFrame {
        let box: Box
        let contentSize: CGSize
    }

    /// Re-cascades an existing box tree for geometry reads after isolated
    /// style/attribute mutations. Returns `.unchanged` or `.paintOnly` when no
    /// layout geometry changed, `.repositionedOutOfFlow` when only provably
    /// overflow- and size-invariant out-of-flow boxes moved or a fixed box
    /// needs fresh transformed client rects, `.reflow` for isolated block sizing,
    /// or `.rebuild` when the original tree must be replaced.
    func updateGeometryStyles(
        _ root: Box,
        inlineStyleTarget: ObjectIdentifier?,
        retainingOtherMatches: Bool,
        classPath: (target: ObjectIdentifier, ancestors: Set<ObjectIdentifier>)?,
        inlineStyleTargets: Set<ObjectIdentifier>?
    ) -> GeometryStyleResult {
        discardOtherContainerContents()

        var rollback: [GeometryRollbackEntry] = []
        var canvasImages: [(Box, CGImage?)] = []
        var changedBoxes: [(box: Box, parent: Box?)] = []
        var reflow = false
        var relayoutInPlace = false
        var paintChanged = false
        var repositioned = false
        var transformedFixedBox = false
        var requiresPaintRebuild = false
        var invalidatesScrollGeometry = false
        var effectsChanged = false
        var updatedOutOfFlowClientBox: (box: Box, oldOrigin: CGPoint)?
        var hasMultipleOutOfFlowClientBoxUpdates = false

        func restoreAll() {
            for entry in rollback.reversed() {
                entry.box.style = entry.style
                entry.box.cascadedStyle = entry.cascaded
                entry.box.animatedBaseStyle = entry.animatedBase
                entry.box.inheritedAnimatedBaseStyle = entry.inheritedAnimatedBase
                entry.box.color = entry.color
                entry.box.styleGeneration = entry.styleGeneration
                entry.box.frame.origin = entry.origin
                entry.box.margin = entry.margin
                entry.box.preparedState = entry.preparedState
            }
        }

        func recordRollback(_ box: Box) {
            rollback.append(
                GeometryRollbackEntry(
                    box: box,
                    style: box.style,
                    cascaded: box.cascadedStyle,
                    animatedBase: box.animatedBaseStyle,
                    inheritedAnimatedBase: box.inheritedAnimatedBaseStyle,
                    color: box.color,
                    styleGeneration: box.styleGeneration,
                    origin: box.frame.origin,
                    margin: box.margin,
                    preparedState: box.preparedState
                )
            )
        }

        func applyStyleDiff(
            to box: Box,
            parent: Box?,
            updated: ComputedStyle,
            changed: Set<String>
        ) {
            box.cascadedStyle = updated
            if !changed.isDisjoint(with: ComputedStyle.stackingProperties) { hasPositionedBoxes = true }
            if updated.hasViewportNumbers { box.hasViewportTypography = true }
            box.style.fontSizeBasis = updated.fontSizeBasis
            for property in changed {
                if box.animatedBaseStyle[property] != nil {
                    box.animatedBaseStyle.updateValue(updated[property], forKey: property)
                } else if let parent, Box.isInheritedAnimatedProperty(property),
                    parent.animatedBaseStyle[property] != nil
                        || parent.inheritedAnimatedBaseStyle[property] != nil,
                    box.inheritsAnimatedProperty(property, from: parent, sheet: sheet)
                {
                    box.inheritedAnimatedBaseStyle.updateValue(updated[property], forKey: property)
                    box.style[property] = box.inheritedValue(of: property, from: parent)
                } else {
                    box.inheritedAnimatedBaseStyle.removeValue(forKey: property)
                    box.style[property] = updated[property]
                }
            }
            box.color = parseColor(box.style["color"] ?? "") ?? parent?.color ?? Color(0, 0, 0, 1)
            box.styleGeneration &+= 1
        }

        func isPaintOnlyForGeometry(
            _ property: String,
            on box: Box,
            needsPaintRebuild: inout Bool
        ) -> Bool {
            if property == "background-image" || property == "filter" || property == "backdrop-filter" {
                return false
            }
            if Self.paintOnlyProperties.contains(property) {
                if box.isInlineContainer || box.node.tag == "#text" {
                    if property == "visibility" || property == "pointer-events" {
                        return false
                    }
                    if property == "opacity" || property == "mix-blend-mode"
                        || property.hasPrefix("background-") || property.hasPrefix("border-")
                    {
                        needsPaintRebuild = true
                    }
                }
                return true
            }
            if Self.geometryExtraPaintOnlyProperties.contains(property) {
                needsPaintRebuild = true
                return true
            }
            // Transform properties on a viewport-fixed subtree change paint
            // and CSSOM client rects, but not document layout or its scroll
            // range. Fixed descendants could acquire a new containing block,
            // so keep this path to subtrees without any out-of-flow descendants.
            if ["transform", "translate", "rotate", "scale"].contains(property) {
                guard box.isViewportFixed, !hasOutOfFlowDescendant(box) else { return false }
                transformedFixedBox = true
                return true
            }
            return false
        }

        func hasViewportFixedOrAnchorDescendant(_ box: Box) -> Bool {
            var stack = box.children
            while let current = stack.popLast() {
                if current.isViewportFixed || current.isTopLayer { return true }
                if let name = current.style["anchor-name"], !name.isEmpty, name != "none" { return true }
                stack.append(contentsOf: current.children)
            }
            return false
        }

        func hasOutOfFlowDescendant(_ box: Box) -> Bool {
            var stack = box.children
            while let current = stack.popLast() {
                if current.outOfFlow { return true }
                stack.append(contentsOf: current.children)
            }
            return false
        }

        /// Find the box targeted by a direct inline style write. This scan only
        /// compares node identity and avoids recascading unrelated siblings.
        func box(forInlineStyleTarget target: ObjectIdentifier) -> (
            box: Box,
            parent: Box?,
            hasPotentialHitClipAncestor: Bool
        )? {
            guard !sheet.attributeSelectorNames.contains("style"), !generatedAttributes.contains("style"),
                timeline?.animatedTargets.isEmpty != false, timeline?.needsBoxSync != true
            else { return nil }
            var pending: [(box: Box, parent: Box?, hasPotentialHitClipAncestor: Bool)] = [(root, nil, false)]
            while let current = pending.popLast() {
                let box = current.box
                if !box.isGenerated, ObjectIdentifier(box.node) == target { return current }
                let childParent =
                    box.isAnonymousBox && box.pseudoElement == nil
                    ? current.parent : box
                let hasPotentialHitClipAncestor =
                    current.hasPotentialHitClipAncestor
                    || (!box.styleChildren.isEmpty
                        && (box.clipsContents || box.clipsCollapsedSpan
                            || box.hasClipPath || box.hasImageMask
                            || box.hasTransformEffect || box.preserves3D || box.hidesBackface))
                for child in box.styleChildren.reversed() {
                    pending.append((child, childParent, hasPotentialHitClipAncestor))
                }
            }
            return nil
        }

        func hasDefiniteOutOfFlowDimension(_ box: Box, axis: String, basis: Double) -> Bool {
            let raw = box[axis]
            guard !raw.isEmpty, raw != "auto", IntrinsicSizeKeyword(raw) == nil else { return false }
            return box.value(axis, basis) != nil
        }

        func isOverflowInvariant(
            oldOrigin: CGPoint,
            newOrigin: CGPoint,
            box: Box,
            ancestors: [AncestorFrame]
        ) -> Bool {
            // Descendants can paint past the border box. Include their full trailing
            // overflow at both positions so no ancestor's scroll range can change.
            let size = CGSize(
                width: box.frame.width + box.overflowExtent.width,
                height: box.frame.height + box.overflowExtent.height
            )
            var oldRect = CGRect(origin: oldOrigin, size: size)
            var newRect = CGRect(origin: newOrigin, size: size)
            for ancestor in ancestors.reversed() {
                let used = ancestor.contentSize
                guard oldRect.minX >= 0, oldRect.minY >= 0,
                    oldRect.maxX <= used.width, oldRect.maxY <= used.height,
                    newRect.minX >= 0, newRect.minY >= 0,
                    newRect.maxX <= used.width, newRect.maxY <= used.height
                else {
                    return false
                }
                let anc = ancestor.box
                if anc.node.tag != "#document",
                    anc.overflow.clipsX, anc.overflow.clipsY, !anc.propagatesOverflowToViewport
                {
                    return true
                }
                let dx = anc.frame.minX + anc.border.left + anc.padding.left
                let dy = anc.frame.minY + anc.border.top + anc.padding.top + anc.flowOffsetY
                oldRect = oldRect.offsetBy(dx: dx, dy: dy)
                newRect = newRect.offsetBy(dx: dx, dy: dy)
            }
            return true
        }

        // Follow the style tree rather than DOM parents. A target and all of its
        // descendants need fresh inheritance. Hidden children have no box, and a
        // canvas elsewhere in the tree may have new pixels in the same frame.
        var inlinePaths: [ObjectIdentifier: [Box]] = [:]
        if let inlineStyleTargets {
            func collect(_ box: Box) -> Bool {
                if box.canvasSize != nil || inlineStyleTargets.contains(ObjectIdentifier(box.node)) {
                    return true
                }
                let branches = box.styleChildren.filter(collect)
                guard
                    !branches.isEmpty
                        || box.hiddenChildren.contains(where: {
                            inlineStyleTargets.contains(ObjectIdentifier($0))
                        })
                else { return false }
                inlinePaths[ObjectIdentifier(box)] = branches
                return true
            }
            _ = collect(root)
        }

        let initialViewportRect = CGRect(origin: .zero, size: viewport)

        func visit(
            _ box: Box,
            styleParent: Box?,
            formattingParent: Box?,
            parentContent: CGRect,
            absoluteArea: CGRect,
            fixedArea: CGRect,
            fixedIsViewport: Bool,
            ancestors: [AncestorFrame]
        ) -> Bool {
            let children: [Box]
            if let branches = inlinePaths[ObjectIdentifier(box)] {
                children = branches
            } else if let classPath, classPath.ancestors.contains(ObjectIdentifier(box.node)) {
                children = box.styleChildren.filter { child in
                    let id = ObjectIdentifier(child.node)
                    return id == classPath.target || classPath.ancestors.contains(id)
                }
            } else {
                children = box.styleChildren
            }
            if box.isAnonymousBox && box.pseudoElement == nil {
                for child in children {
                    if !visit(
                        child,
                        styleParent: styleParent,
                        formattingParent: formattingParent,
                        parentContent: parentContent,
                        absoluteArea: absoluteArea,
                        fixedArea: fixedArea,
                        fixedIsViewport: fixedIsViewport,
                        ancestors: ancestors
                    ) {
                        return false
                    }
                }
                return true
            }

            // A whole-tree update can include drawing alongside style changes.
            // Keep the size established by layout, but take the new pixels.
            if let size = box.canvasSize {
                guard let canvas = canvasProvider?(box.node), canvas.size == size else { return false }
                canvasImages.append((box, canvas.bitmap))
            }
            let cascaded = cascadedStyle(for: box.node, parent: styleParent, pseudoElement: box.pseudoElement)
            if !box.hasViewportTypography, hasViewportTypography(cascaded) { return false }
            let updated = resolvedFontSize(in: cascaded, parent: styleParent)
            if box.overflow.allowsWheelX || box.overflow.allowsWheelY,
                ScrollbarParts(box: box, style: updated, sheet: sheet) != box.scrollbarState?.parts
            {
                return false
            }

            // A document-wide selector or animation can rule out direct lookup.
            // Continue checking the whole cascade, including hidden children and
            // generated content, before accepting an isolated sizing change.
            let styleChanged = updated != box.cascadedStyle
            let changedNames = styleChanged ? updated.changedNames(from: box.cascadedStyle) : []
            if styleChanged, ObjectIdentifier(box.node) == inlineStyleTarget,
                !changedNames.allSatisfy({ Self.isNoOpBorderWidthChange($0, from: box, updated: updated) }),
                canReflowBlock(
                    box,
                    parent: styleParent,
                    updated: updated,
                    changed: changedNames
                )
            {
                guard !reflow, rollback.isEmpty else { return false }
                reflow = true
            } else if styleChanged {
                guard !reflow else { return false }
                let changed = changedNames
                // Standard properties already reflect resolved `var(...)` values, so a
                // custom-property-only diff cannot alter this box's own geometry or paint.
                // Descendants are still visited below after `applyStyleDiff` updates
                // inheritance.
                let onlyCustomProperties =
                    !sheet.hasRegisteredProperties && !changed.isEmpty
                    && changed.allSatisfy { $0.hasPrefix("--") }
                if !onlyCustomProperties
                    && (box.node.namespace != .html || box.isTable || box.displayKind.isTablePart
                        || box.select != nil || box.node.tag == "details" || box.node.isHTMLDialog
                        || box.backdrop != nil)
                {
                    return false
                }
                var insetChanges = Set<String>()
                var gridTrackChanged = false
                var localPaintRebuild = false
                var hasPaintChange = false
                if !onlyCustomProperties {
                    let allowGridTrackRelayout = canRelayoutGridTracksInPlace(box, updated: updated)
                    for property in changed {
                        // Inset clips are resolved against the painted box on every frame.
                        // Keep the stacking context and the clipping boundary in place.
                        if property == "clip-path", !box.isInlineContainer,
                            case .inset? = box.style[property].flatMap(CSSClipPath.init)?.shape,
                            case .inset? = updated[property].flatMap(CSSClipPath.init)?.shape
                        {
                            hasPaintChange = true
                            continue
                        }
                        if isPaintOnlyForGeometry(property, on: box, needsPaintRebuild: &localPaintRebuild) {
                            hasPaintChange = true
                            continue
                        }
                        if Self.isNoOpBorderWidthChange(property, from: box, updated: updated) {
                            continue
                        }
                        if property.hasPrefix("--"), !sheet.hasRegisteredProperties {
                            continue
                        }
                        if allowGridTrackRelayout,
                            property == "grid-template-columns" || property == "grid-template-rows"
                        {
                            gridTrackChanged = true
                            continue
                        }
                        if Self.outOfFlowInsetProperties.contains(property) {
                            insetChanges.insert(property)
                            continue
                        }
                        return false
                    }
                }
                if gridTrackChanged, !insetChanges.isEmpty { return false }

                if !insetChanges.isEmpty {
                    // Out-of-flow Place-only repositioning fast path.
                    guard box.outOfFlow, !box.isOutsideMarker, !box.isTopLayer,
                        !box.isGenerated, box.pseudoElement == nil, !box.isQueryContainer,
                        !box.isReplaced,
                        let parent = formattingParent, parent === styleParent, !parent.isGrid,
                        sheet.positionTryRules.isEmpty,
                        !hasStickyBoxes, !hasAutoContentVisibility,
                        box.bypassedScrollers.isEmpty,
                        box.startOverflow == 0, !box.isViewportFixed || box.overflowExtent == .zero,
                        !Self.hasAnchorDependence(box.cascadedStyle), !Self.hasAnchorDependence(updated),
                        !hasViewportFixedOrAnchorDescendant(box)
                    else {
                        return false
                    }

                    let usesViewport = box.positioning == .fixed && fixedIsViewport
                    let pageArea =
                        usesViewport
                        ? initialViewportRect : (box.positioning == .fixed ? fixedArea : absoluteArea)
                    let localArea =
                        usesViewport
                        ? pageArea
                        : pageArea.offsetBy(dx: -parentContent.minX, dy: -parentContent.minY)

                    let oldOrigin = box.frame.origin
                    recordRollback(box)
                    applyStyleDiff(to: box, parent: styleParent, updated: updated, changed: changed)

                    let horizontalMoved = insetChanges.contains("left") || insetChanges.contains("right")
                    let verticalMoved = insetChanges.contains("top") || insetChanges.contains("bottom")
                    // An isolated insertion can skip the line layout that
                    // records a static position. A later auto inset may need it.
                    if box.staticPosition == nil, !parent.isFlex {
                        if horizontalMoved, box.value("left", localArea.width) == nil,
                            box.value("right", localArea.width) == nil
                        {
                            return false
                        }
                        if verticalMoved, box.value("top", localArea.height) == nil,
                            box.value("bottom", localArea.height) == nil
                        {
                            return false
                        }
                    }
                    if horizontalMoved {
                        guard hasDefiniteOutOfFlowDimension(box, axis: "width", basis: localArea.width),
                            box.preferredRatio == nil
                                || hasDefiniteOutOfFlowDimension(
                                    box,
                                    axis: "height",
                                    basis: localArea.height
                                )
                        else {
                            return false
                        }
                    }
                    if verticalMoved {
                        guard hasDefiniteOutOfFlowDimension(box, axis: "height", basis: localArea.height),
                            box.preferredRatio == nil
                                || hasDefiniteOutOfFlowDimension(
                                    box,
                                    axis: "width",
                                    basis: localArea.width
                                )
                        else {
                            return false
                        }
                    }

                    let placed = repositionOutOfFlowOrigin(
                        box,
                        in: localArea,
                        parent: parent,
                        content: parentContent
                    )
                    if !box.isViewportFixed,
                        !isOverflowInvariant(
                            oldOrigin: oldOrigin,
                            newOrigin: placed.origin,
                            box: box,
                            ancestors: ancestors
                        )
                    {
                        return false
                    }
                    box.frame.origin = placed.origin
                    box.margin = placed.margin
                    box.preparedState = nil
                    repositioned = true
                    let canRefreshClientBox =
                        box.node.isElement && !box.isGenerated && box.pseudoElement == nil
                        && box.children.isEmpty && box.styleChildren.isEmpty
                        && !box.isInlineContainer && !box.hasTransformEffect
                        && !box.preserves3D && !box.hidesBackface
                        && ancestors.allSatisfy {
                            !$0.box.hasTransformEffect && !$0.box.preserves3D
                                && !$0.box.hidesBackface
                        }
                    if canRefreshClientBox, !hasMultipleOutOfFlowClientBoxUpdates {
                        if updatedOutOfFlowClientBox == nil {
                            updatedOutOfFlowClientBox = (box, oldOrigin)
                        } else {
                            updatedOutOfFlowClientBox = nil
                            hasMultipleOutOfFlowClientBoxUpdates = true
                        }
                    } else {
                        updatedOutOfFlowClientBox = nil
                        hasMultipleOutOfFlowClientBoxUpdates = true
                    }
                    if localPaintRebuild { requiresPaintRebuild = true }
                    invalidatesScrollGeometry = true
                    if box.isGenerated || box.pseudoElement != nil || box.node.isElement {
                        changedBoxes.append((box, styleParent))
                    }
                } else {
                    if gridTrackChanged {
                        relayoutInPlace = true
                        invalidatesScrollGeometry = true
                    } else if !invalidatesScrollGeometry,
                        changed.contains(where: { Self.scrollGeometryInvalidatingProperties.contains($0) }
                        )
                    {
                        invalidatesScrollGeometry = true
                    }
                    recordRollback(box)
                    applyStyleDiff(to: box, parent: styleParent, updated: updated, changed: changed)
                    if hasPaintChange { paintChanged = true }
                    if localPaintRebuild { requiresPaintRebuild = true }
                    if hasPaintChange || onlyCustomProperties || gridTrackChanged,
                        box.isGenerated || box.pseudoElement != nil || box.node.isElement
                    {
                        changedBoxes.append((box, styleParent))
                    }
                }
            } else if box.node.showsTextPlaceholder {
                changedBoxes.append((box, styleParent))
            } else if box.isGenerated || box.pseudoElement != nil || box.node.isElement,
                let animName = box.cascadedStyle["animation-name"],
                !animName.isEmpty, animName.lowercased() != "none"
            {
                changedBoxes.append((box, styleParent))
            }

            for child in box.hiddenChildren
            where cascadedStyle(for: child, parent: box).displayKind != .none {
                return false
            }

            if !box.node.tag.hasPrefix("#"), !box.isReplaced || !box.generatedContent.isEmpty,
                box.select == nil, !box.usesTextControl, !box.hidesElementChildren,
                !generatedContentMatches(box)
            {
                return false
            }

            guard !children.isEmpty else { return true }

            if box.displayKind == .contents {
                for child in children {
                    if !visit(
                        child,
                        styleParent: box,
                        formattingParent: formattingParent,
                        parentContent: parentContent,
                        absoluteArea: absoluteArea,
                        fixedArea: fixedArea,
                        fixedIsViewport: fixedIsViewport,
                        ancestors: ancestors
                    ) {
                        return false
                    }
                }
                return true
            }

            let boxPageFrame: CGRect
            if formattingParent == nil {
                boxPageFrame = box.frame
            } else if box.isTopLayer || box.isViewportFixed {
                boxPageFrame = box.frame
            } else {
                boxPageFrame = box.positionedFrame(
                    at: parentContent.origin,
                    containingBlockSize: parentContent.size
                )
            }
            let boxContent = box.formattingContent(in: boxPageFrame)
            var nextAbsolute = absoluteArea
            var nextFixed = fixedArea
            var nextFixedIsViewport = fixedIsViewport
            let establishesFixed = box.establishesFixedContainingBlock
            if box.positioning != .static || establishesFixed {
                nextAbsolute = box.containingPaddingBox(in: boxPageFrame)
            }
            if establishesFixed {
                nextFixed = nextAbsolute
                nextFixedIsViewport = false
            }
            if box.isTopLayer {
                nextAbsolute = initialViewportRect
                nextFixed = initialViewportRect
                nextFixedIsViewport = true
            }
            let contentSize =
                box.node.tag == "#document" ? viewport : box.contentBox(in: box.frame).size
            var nextAncestors = ancestors
            nextAncestors.append(AncestorFrame(box: box, contentSize: contentSize))

            for child in children {
                if !visit(
                    child,
                    styleParent: box,
                    formattingParent: box,
                    parentContent: boxContent,
                    absoluteArea: nextAbsolute,
                    fixedArea: nextFixed,
                    fixedIsViewport: nextFixedIsViewport,
                    ancestors: nextAncestors
                ) {
                    return false
                }
            }
            return true
        }

        let blockReflow = GeometryStyleResult(
            update: .reflow,
            requiresPaintRebuild: false,
            invalidatesScrollGeometry: true,
            effectsChanged: false
        )
        let inlineChange = inlineStyleTarget.flatMap(box(forInlineStyleTarget:))
        let updatedInlineTransform: Bool
        if let inlineChange {
            let box = inlineChange.box
            let updated = resolvedFontSize(
                in: cascadedStyle(
                    for: box.node,
                    parent: inlineChange.parent,
                    pseudoElement: box.pseudoElement
                ),
                parent: inlineChange.parent
            )
            let changed = updated.changedNames(from: box.cascadedStyle)
            // Removing an isolated positioned box needs a structural update.
            // Let the owner remove it before walking unrelated siblings.
            if retainingOtherMatches, box.positioning == .absolute, updated.displayKind == .none {
                return GeometryStyleResult(
                    update: .rebuild,
                    requiresPaintRebuild: false,
                    invalidatesScrollGeometry: true,
                    effectsChanged: false
                )
            }
            if !changed.isEmpty,
                !changed.allSatisfy({ Self.isNoOpBorderWidthChange($0, from: box, updated: updated) }),
                canReflowBlock(box, parent: inlineChange.parent, updated: updated, changed: changed)
            {
                return blockReflow
            }
            let transformProperties: Set<String> = ["transform", "translate", "rotate", "scale"]
            if !changed.isSubset(of: transformProperties) || changed.isEmpty
                || box.node.namespace != .html || box.isTable || box.displayKind.isTablePart
                || box.select != nil || box.node.tag == "details" || box.node.isHTMLDialog
                || box.backdrop != nil || box.hasViewportTypography || hasViewportTypography(updated)
                || !box.children.isEmpty || !box.styleChildren.isEmpty
                || !box.isViewportFixed
            {
                updatedInlineTransform = false
            } else {
                recordRollback(box)
                applyStyleDiff(to: box, parent: inlineChange.parent, updated: updated, changed: changed)
                transformedFixedBox = true
                if box.node.isElement { changedBoxes.append((box, inlineChange.parent)) }
                updatedInlineTransform = true
            }
        } else {
            updatedInlineTransform = false
        }

        // A direct target probe may populate selector caches without visiting
        // its contextual ancestors. Reset before falling back to the normal
        // top-down pass.
        if inlineChange != nil, !updatedInlineTransform, !retainingOtherMatches { clearMatches() }

        guard
            updatedInlineTransform
                || visit(
                    root,
                    styleParent: nil,
                    formattingParent: nil,
                    parentContent: initialViewportRect,
                    absoluteArea: initialViewportRect,
                    fixedArea: initialViewportRect,
                    fixedIsViewport: true,
                    ancestors: []
                )
        else {
            restoreAll()
            if !retainingOtherMatches { clearMatches() }
            return GeometryStyleResult(
                update: .rebuild,
                requiresPaintRebuild: false,
                invalidatesScrollGeometry: false,
                effectsChanged: false,
                updatedViewportFixedBox: nil,
                updatedOutOfFlowClientBox: nil
            )
        }

        for (box, bitmap) in canvasImages {
            box.image = bitmap.map(DecodedImage.init)
        }
        // layoutDocument updates the timeline after rebuilding the subtree.
        if reflow { return blockReflow }
        if relayoutInPlace {
            return GeometryStyleResult(
                update: .reflow,
                requiresPaintRebuild: requiresPaintRebuild,
                invalidatesScrollGeometry: true,
                effectsChanged: false,
                relayoutInPlace: true
            )
        }

        if let timeline {
            switch timeline.updateChanged(changedBoxes, sheet: sheet, viewport: viewport, fonts: fonts) {
            case .rebuild:
                restoreAll()
                clearMatches()
                return GeometryStyleResult(
                    update: .rebuild,
                    requiresPaintRebuild: false,
                    invalidatesScrollGeometry: false,
                    effectsChanged: false,
                    updatedViewportFixedBox: nil,
                    updatedOutOfFlowClientBox: nil
                )
            case .paint:
                effectsChanged = true
            case .unchanged:
                break
            }
        }

        if repositioned || transformedFixedBox {
            scrollGeometry = nil
            timeline?.updateReferenceBoxes(root)
            if hasStackingLevels { positionedOrder = PositionedOrder(root: root) }
            return GeometryStyleResult(
                update: .repositionedOutOfFlow,
                requiresPaintRebuild: requiresPaintRebuild,
                invalidatesScrollGeometry: repositioned || invalidatesScrollGeometry,
                effectsChanged: effectsChanged,
                updatedViewportFixedBox: updatedInlineTransform ? inlineChange?.box : nil,
                updatedViewportFixedHitRegionIsUnclipped: updatedInlineTransform
                    && inlineChange?.hasPotentialHitClipAncestor == false,
                updatedOutOfFlowClientBox: transformedFixedBox
                    ? nil : updatedOutOfFlowClientBox
            )
        }
        if paintChanged || effectsChanged {
            if invalidatesScrollGeometry || effectsChanged {
                scrollGeometry = nil
                if hasStackingLevels { positionedOrder = PositionedOrder(root: root) }
            }
            return GeometryStyleResult(
                update: .paintOnly,
                requiresPaintRebuild: requiresPaintRebuild,
                invalidatesScrollGeometry: invalidatesScrollGeometry,
                effectsChanged: effectsChanged,
                updatedViewportFixedBox: nil,
                updatedOutOfFlowClientBox: nil
            )
        }
        return GeometryStyleResult(
            update: .unchanged,
            requiresPaintRebuild: false,
            invalidatesScrollGeometry: false,
            effectsChanged: false,
            updatedViewportFixedBox: nil,
            updatedOutOfFlowClientBox: nil
        )
    }

    /// Rebuild the changed subtree and rerun flow so later boxes move and
    /// overflow is recomputed. The caller must exclude style changes elsewhere.
    private func canReflowBlock(
        _ box: Box,
        parent: Box?,
        updated: ComputedStyle,
        changed: Set<String>
    ) -> Bool {
        guard !changed.isEmpty, box.displayKind == .block || box.displayKind == .flex,
            parent?.displayKind == .block,
            box.positioning == .static, !box.floatSideKind.isFloating, !box.isTopLayer,
            !box.isReplaced, box.node.namespace == .html, box.node.isElement,
            box.node.tag != "body", box.node.tag != "html", box.node.shadowRoot == nil,
            !Self.unsupportedDefiniteTags.contains(box.node.tag),
            !sheet.hasContainerQueries, !hasQueryContainers, !hasAutoContentVisibility,
            updated["transition-duration"] == nil, updated["transition-delay"] == nil,
            !generatedAttributes.contains("style"), timeline?.needsBoxSync != true,
            box.inheritedAnimatedBaseStyle.isEmpty
        else { return false }

        if let targets = timeline?.animatedTargets, !targets.isEmpty {
            let animated = Set(targets.map(\.element))
            guard !animated.contains(ObjectIdentifier(box.node)),
                !box.node.flatTreeDescendants.contains(where: { animated.contains(ObjectIdentifier($0)) })
            else { return false }
        }

        return changed.allSatisfy { property in
            let dimension: CSSDimension?
            switch property {
            case "height", "min-height", "max-height":
                // The rebuilt subtree resolves the expression against the current containing block.
                if property == "max-height", updated[property]?.hasPrefix("calc(") == true { return true }
                dimension = updated.sizingDimension(property)
            case "margin-top", "margin-right", "margin-bottom", "margin-left":
                dimension = updated.spacingDimension(property)
            case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width":
                guard let side = Self.borderSide(forWidthProperty: property) else { return false }
                if Self.isHiddenBorderStyle(in: updated, side: side) { return true }
                dimension = updated.borderStyleAndWidth(side: side).width
            default: return false
            }
            switch dimension {
            case .zero: return true
            case .px(let value): return value.isFinite
            default: return false
            }
        }
    }

    /// Grid track changes can be laid out on the existing box tree once `visit`
    /// confirms no descendant changed resolved standard properties or structure.
    private func canRelayoutGridTracksInPlace(_ box: Box, updated: ComputedStyle) -> Bool {
        guard box.isGrid, updated.displayKind == box.displayKind,
            box.node.namespace == .html, box.node.isElement,
            !box.isReplaced, !box.isTable, !box.displayKind.isTablePart,
            box.select == nil, box.node.tag != "details", !box.node.isHTMLDialog,
            box.backdrop == nil,
            !sheet.hasContainerQueries, !hasQueryContainers, !hasAutoContentVisibility,
            !box.hasViewportTypography, !hasViewportTypography(updated),
            updated["transition-duration"] == nil, updated["transition-delay"] == nil,
            timeline?.needsBoxSync != true, box.inheritedAnimatedBaseStyle.isEmpty
        else { return false }
        if let targets = timeline?.animatedTargets, !targets.isEmpty {
            let animated = Set(targets.map(\.element))
            if animated.contains(ObjectIdentifier(box.node)) { return false }
        }
        return true
    }

    /// Computes a provably independent `offsetWidth`/`offsetHeight`/`clientWidth`/`clientHeight`
    /// for `node` without laying out unrelated parts of the document. Returns `nil` whenever
    /// container queries, intrinsic sizing, flex/grid stretch, animations, or ancestor dependence
    /// could influence the result.
    static func definiteDimension(
        for node: Node,
        isClient: Bool,
        isHorizontal: Bool,
        sheet: StyleSheet,
        environment: LayoutViewport,
        timeline: DocumentTimeline?
    ) -> Double? {
        let viewport = environment.size
        let scale = validScale(environment.scale)
        let scrollbarStyle = environment.scrollbarStyle
        guard node.namespace == .html, node.isElement, node.shadowRoot == nil,
            !sheet.hasContainerQueries,
            !Self.unsupportedDefiniteTags.contains(node.tag),
            !node.isModalDialog, !node.isFullscreenElement, !node.isPopoverOpen,
            let document = node.nodeDocument,
            let rootElement = document.firstElementChild,
            node !== rootElement, node.tag != "body"
        else { return nil }

        // Build top-down chain from `html` to `node`, rejecting shadow-slotted trees.
        var chain: [Node] = []
        var cursor: Node? = node
        while let current = cursor {
            if current === document { break }
            guard current.isElement, current.flatTreeParent === current.parent else { return nil }
            chain.append(current)
            cursor = current.parent
        }
        guard chain.last === rootElement, chain.count >= 2 else { return nil }
        chain.reverse()

        func usesUnsupportedUnit(_ raw: String) -> Bool {
            let lower = raw.lowercased()
            if lower.contains("anchor(") || lower.contains("anchor-size(") { return true }
            // Reject container-query and font-metric-dependent units so we never
            // guess font metrics or container sizes without full layout.
            let tokens = [
                "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax",
                "ch", "ex", "cap", "ic", "lh", "rlh",
                "rcap", "rch", "rex", "ric",
            ]
            for unit in tokens where lower.contains(unit) {
                return true
            }
            return false
        }

        func borderPixels(_ style: ComputedStyle, styleKey: String, widthKey: String, lengths: CSSLength)
            -> Double?
        {
            guard let rawStyle = style[styleKey], !rawStyle.isEmpty,
                rawStyle != "none", rawStyle != "hidden"
            else { return 0 }
            let borderStyle = rawStyle.lowercased()
            guard borderStyle != "none", borderStyle != "hidden" else { return 0 }
            let value = style[widthKey] ?? ""
            if value.contains("%") || usesUnsupportedUnit(value) { return nil }
            let width: Double
            switch value {
            case "", "medium": width = 3
            case "thin": width = 1
            case "thick": width = 5
            default:
                switch value.lowercased() {
                case "thin": width = 1
                case "medium": width = 3
                case "thick": width = 5
                default:
                    guard let resolved = lengths.resolve(value, basis: 0) else { return nil }
                    width = resolved
                }
            }
            return width > 0 ? max(1, floor(width * scale)) / scale : 0
        }

        // Before layout the timeline may not have seen newly matched declarations.
        func requiresLayout(_ style: ComputedStyle) -> Bool {
            if let name = style["animation-name"], name != "none" { return true }
            return DocumentTimeline.hasActiveTransitionDeclaration(style)
                || (style["container-type"] ?? "normal") != "normal"
        }

        var parentStyle: ComputedStyle = [:]
        var parentFontSize = 16.0
        var rootFontSize = 16.0
        var hasDependentAncestor = false
        var anyAncestorEstablishesFixedCB = false

        for index in 0..<(chain.count - 1) {
            let el = chain[index]
            if timeline?.activeAnimations(for: el, subtree: false).isEmpty == false { return nil }
            let rules = sheet.match(el)
            var style = sheet.style(
                for: rules,
                inheriting: parentStyle,
                containers: [],
                rootFontSize: rootFontSize
            )
            if requiresLayout(style) || el.tag == "details" || el.shadowRoot != nil { return nil }
            let rawFont = style["font-size"] ?? ""
            if usesUnsupportedUnit(rawFont) { return nil }
            let fontSize: Double
            if rawFont.isEmpty {
                fontSize = parentFontSize
            } else {
                guard
                    let resolved = CSSLength(
                        fontSize: parentFontSize,
                        viewport: viewport,
                        rootFontSize: rootFontSize
                    ).resolve(rawFont, basis: parentFontSize)
                else { return nil }
                fontSize = max(0, resolved)
                style["font-size"] = "\(fontSize)px"
            }
            if index == 0 { rootFontSize = fontSize }
            if LegacyFlexbox(style) != nil { return nil }
            let (displayName, _) = Box.usedDisplay(LegacyFlexbox.usedDisplay(style))
            let displayKind = Display(displayName)
            if displayKind == .none { return 0 }
            if ContentVisibility(style["content-visibility"]) != .visible { return nil }
            if style.writingModeKind != .horizontalTB { return nil }

            // Flex sizing applies to the item, not its independently sized descendants.
            // Require a block parent. Boxless wrappers (display: contents) remain
            // unsupported because they can expose the target as a direct flex item.
            let outerFlex = displayKind.isFlex && index < chain.count - 2
            let independentAncestor =
                (displayKind == .block || displayKind == .flowRoot || displayKind == .listItem || outerFlex)
                && !Self.unsupportedDefiniteTags.contains(el.tag)
                && (style["column-count"] == nil || style["column-count"] == "auto")
                && (style["column-width"] == nil || style["column-width"] == "auto")
            if !independentAncestor { hasDependentAncestor = true }

            if Self.establishesFixedContainingBlock(
                style: style,
                isInline: displayKind == .inline,
                isRoot: index == 0
            ) {
                anyAncestorEstablishesFixedCB = true
            }
            parentStyle = style
            parentFontSize = fontSize
        }

        if timeline?.activeAnimations(for: node, subtree: false).isEmpty == false { return nil }
        let nodeRules = sheet.match(node)
        var nodeStyle = sheet.style(
            for: nodeRules,
            inheriting: parentStyle,
            containers: [],
            rootFontSize: rootFontSize
        )
        if requiresLayout(nodeStyle) { return nil }
        let rawNodeFont = nodeStyle["font-size"] ?? ""
        if usesUnsupportedUnit(rawNodeFont) { return nil }
        let nodeFontSize: Double
        if rawNodeFont.isEmpty {
            nodeFontSize = parentFontSize
        } else {
            guard
                let resolved = CSSLength(
                    fontSize: parentFontSize,
                    viewport: viewport,
                    rootFontSize: rootFontSize
                ).resolve(rawNodeFont, basis: parentFontSize)
            else { return nil }
            nodeFontSize = max(0, resolved)
            nodeStyle["font-size"] = "\(nodeFontSize)px"
        }
        if LegacyFlexbox(nodeStyle) != nil { return nil }
        let (nodeDisplayName, _) = Box.usedDisplay(LegacyFlexbox.usedDisplay(nodeStyle))
        let displayKind = Display(nodeDisplayName)
        if displayKind == .none || displayKind == .contents { return 0 }
        if ContentVisibility(nodeStyle["content-visibility"]) != .visible { return nil }
        if nodeStyle.writingModeKind != .horizontalTB { return nil }
        if let content = nodeStyle["content"], !content.isEmpty,
            content.lowercased() != "normal", content.lowercased() != "none"
        {
            return nil
        }
        if let ratio = nodeStyle["aspect-ratio"], !ratio.isEmpty, ratio.lowercased() != "auto" {
            return nil
        }
        if Self.hasAnchorDependence(nodeStyle) { return nil }

        let position = nodeStyle["position"] ?? "static"
        let isFixedViewport = position == "fixed" && !anyAncestorEstablishesFixedCB
        let isOutOfFlow = position == "absolute" || position == "fixed"

        if isOutOfFlow {
            if displayKind.isTablePart || displayKind == .table || displayKind == .inlineTable {
                return nil
            }
        } else {
            if hasDependentAncestor { return nil }
            if let floatVal = nodeStyle["float"], !floatVal.isEmpty, floatVal != "none" { return nil }
            guard
                displayKind == .block || displayKind == .flowRoot || displayKind == .flex
                    || displayKind == .grid || displayKind == .listItem
            else { return nil }
            if let cc = nodeStyle["column-count"], !cc.isEmpty, cc != "auto" { return nil }
            if let cw = nodeStyle["column-width"], !cw.isEmpty, cw != "auto" { return nil }
        }

        if isClient, scrollbarStyle == .classic || sheet.hasPseudoElementRules("-webkit-scrollbar"),
            Overflow(style: nodeStyle, node: node).scrollable
        {
            return nil
        }

        let lengths = CSSLength(
            fontSize: nodeFontSize,
            viewport: viewport,
            rootFontSize: rootFontSize
        )

        let paddingBasis: Double? = isFixedViewport ? viewport.width : nil
        func resolvePadding(_ side: String) -> Double? {
            let raw = nodeStyle[side] ?? nodeStyle["padding"] ?? ""
            if raw.isEmpty { return 0 }
            if usesUnsupportedUnit(raw) { return nil }
            if raw.contains("%") {
                guard let paddingBasis else { return nil }
                return lengths.resolve(raw, basis: paddingBasis).map { max(0, $0.layoutUnit()) }
            }
            return lengths.resolve(raw, basis: 0).map { max(0, $0.layoutUnit()) }
        }

        let borderAxis: Double
        let paddingAxis: Double
        if isHorizontal {
            guard
                let bl = borderPixels(
                    nodeStyle,
                    styleKey: "border-left-style",
                    widthKey: "border-left-width",
                    lengths: lengths
                ),
                let br = borderPixels(
                    nodeStyle,
                    styleKey: "border-right-style",
                    widthKey: "border-right-width",
                    lengths: lengths
                ),
                let pl = resolvePadding("padding-left"),
                let pr = resolvePadding("padding-right")
            else { return nil }
            borderAxis = bl + br
            paddingAxis = pl + pr
        } else {
            guard
                let bt = borderPixels(
                    nodeStyle,
                    styleKey: "border-top-style",
                    widthKey: "border-top-width",
                    lengths: lengths
                ),
                let bb = borderPixels(
                    nodeStyle,
                    styleKey: "border-bottom-style",
                    widthKey: "border-bottom-width",
                    lengths: lengths
                ),
                let pt = resolvePadding("padding-top"),
                let pb = resolvePadding("padding-bottom")
            else { return nil }
            borderAxis = bt + bb
            paddingAxis = pt + pb
        }
        let extrasAxis = borderAxis + paddingAxis
        let isBorderBox = nodeStyle.boxSizingKind.isBorderBox
        let axisBasis: Double? = isFixedViewport ? (isHorizontal ? viewport.width : viewport.height) : nil

        enum AxisLength {
            case unset
            case value(Double)
            case unsupported
        }

        func resolveAxisLength(_ property: String, isMax: Bool = false) -> AxisLength {
            let raw = nodeStyle[property] ?? ""
            if raw.isEmpty || raw == "auto" || (isMax && raw == "none") { return .unset }
            if IntrinsicSizeKeyword(raw) != nil { return .unsupported }
            if usesUnsupportedUnit(raw) { return .unsupported }
            if raw.contains("%"), axisBasis == nil { return .unsupported }
            guard let resolved = lengths.resolve(raw, basis: axisBasis ?? 0)?.layoutUnit() else {
                return .unsupported
            }
            let borderBox = max(extrasAxis, resolved + (isBorderBox ? 0 : extrasAxis))
            return .value(borderBox)
        }

        let dim = resolveAxisLength(isHorizontal ? "width" : "height")
        let minDim = resolveAxisLength(isHorizontal ? "min-width" : "min-height")
        let maxDim = resolveAxisLength(isHorizontal ? "max-width" : "max-height", isMax: true)

        let lower: Double
        switch minDim {
        case .unset: lower = extrasAxis
        case .value(let v): lower = max(extrasAxis, v)
        case .unsupported: return nil
        }
        let upper: Double
        switch maxDim {
        case .unset: upper = .infinity
        case .value(let v): upper = max(lower, v)
        case .unsupported: return nil
        }

        let borderBoxAxis: Double
        switch dim {
        case .value(let specified):
            borderBoxAxis = max(lower, min(specified, upper))
        case .unset:
            guard isFixedViewport, let basis = axisBasis else { return nil }
            let startProp = isHorizontal ? "left" : "top"
            let endProp = isHorizontal ? "right" : "bottom"
            let startRaw = nodeStyle[startProp] ?? ""
            let endRaw = nodeStyle[endProp] ?? ""
            guard !startRaw.isEmpty, startRaw != "auto", !endRaw.isEmpty, endRaw != "auto",
                !usesUnsupportedUnit(startRaw), !usesUnsupportedUnit(endRaw),
                let startInset = lengths.resolve(startRaw, basis: basis)?.layoutUnit(),
                let endInset = lengths.resolve(endRaw, basis: basis)?.layoutUnit()
            else { return nil }

            let alignProp = isHorizontal ? "justify-self" : "align-self"
            let align = BoxAlignment(nodeStyle[alignProp] ?? "")
            if !align.position.isEmpty,
                align.isSafe || align.isUnsafe
                    || (align.kind != .normal && align.kind != .stretch && align.kind != .auto)
            {
                return nil
            }

            func resolveMargin(_ prop: String) -> Double? {
                let raw = nodeStyle[prop] ?? nodeStyle["margin"] ?? ""
                if raw.isEmpty { return 0 }
                if raw == "auto" || usesUnsupportedUnit(raw) { return nil }
                return lengths.resolve(raw, basis: viewport.width)?.layoutUnit()
            }
            let marginAProp = isHorizontal ? "margin-left" : "margin-top"
            let marginBProp = isHorizontal ? "margin-right" : "margin-bottom"
            guard let marginA = resolveMargin(marginAProp), let marginB = resolveMargin(marginBProp)
            else { return nil }
            let stretched = basis - startInset - endInset - marginA - marginB
            borderBoxAxis = max(lower, min(stretched, upper))
        case .unsupported:
            return nil
        }

        return isClient ? max(0, borderBoxAxis - borderAxis) : borderBoxAxis
    }

    private static func hasAnchorDependence(_ style: ComputedStyle) -> Bool {
        if let anchor = style["position-anchor"], !anchor.isEmpty, anchor != "auto" { return true }
        if let area = style["position-area"], !area.isEmpty, area != "none" { return true }
        if let name = style["anchor-name"], !name.isEmpty, name != "none" { return true }
        for key in ["left", "right", "top", "bottom", "width", "height"] {
            if let raw = style[key], raw.contains("anchor(") || raw.contains("anchor-size(") {
                return true
            }
        }
        return false
    }

    private static func establishesFixedContainingBlock(
        style: ComputedStyle,
        isInline: Bool,
        isRoot: Bool
    ) -> Bool {
        if !isInline {
            for name in ["translate", "transform", "rotate", "scale", "perspective"] {
                if let value = style[name], value != "none" { return true }
            }
        }
        let hint = style.fixedContainingBlockHint
        if isInline ? hint.inline : hint.block { return true }
        for name in ["filter", "backdrop-filter"] {
            if let value = style[name], value != "none" { return !isRoot }
        }
        return false
    }

    private struct ChildListPlan {
        let parentBox: Box
        let currentNodes: [Node]
        let oldVisibleByID: [ObjectIdentifier: Box]
        let oldHiddenIDs: Set<ObjectIdentifier>
        let added: [Node]
        let removedVisible: [Box]
        let removedHidden: [Node]
        let leadingPseudo: [Box]
        let trailingPseudo: [Box]
    }

    /// Incrementally applies `child-list` DOM mutations to an existing box tree
    /// when surviving elements keep their matched CSS rules and formatting
    /// invariants. Returns `.unchanged` when only `display: none` or skipped
    /// nodes changed, `.reflow` when visible boxes were spliced in place and
    /// `layoutDocument(root)` should run, or `.rebuild` when a fresh box tree
    /// is required. Leaves the existing tree untouched on `.rebuild`.
    func updateChildListChanges(
        _ root: Box,
        parents: [Node],
        styledChildren: Set<ObjectIdentifier>,
        isStylesheetAffecting: (Node) -> Bool
    ) -> LayoutEngine.GeometryStyleUpdate {
        guard !hasQueryContainers, !hasAutoContentVisibility, !hasRuby, !usesCounters,
            timeline?.needsBoxSync != true
        else { return .rebuild }

        var plans: [ChildListPlan] = []
        var unresolved: [Node] = []
        var allAddedIDs = Set<ObjectIdentifier>()
        var allRemovedVisibleIDs = Set<ObjectIdentifier>()
        var changedExistingOrderOrNodes = false
        var knownHiddenAncestorIDs = Set<ObjectIdentifier>()

        func locateBox(for node: Node) -> (box: Box?, inHiddenSubtree: Bool) {
            if node === root.node { return (root, false) }
            let ancestors = node.flatTreeElementAncestors
            var cursor = root
            for ancestor in ancestors.reversed() {
                if ancestor === root.node { continue }
                if cursor.hiddenChildren.contains(where: { $0 === ancestor }) {
                    return (nil, true)
                }
                guard let next = cursor.styleChildren.first(where: { $0.node === ancestor }) else {
                    return (nil, false)
                }
                cursor = next
            }
            return (cursor, false)
        }

        func isEligibleParent(_ box: Box) -> Bool {
            let node = box.node
            guard node.namespace == .html, !box.isAnonymousBox, !box.isGenerated,
                !box.isTable, !box.displayKind.isTablePart, !box.displayKind.isRuby,
                !box.isLegacyFlexbox, !box.isReplaced, !box.usesTextControl,
                !box.hidesElementChildren, box.displayKind != .none,
                box.childrenBeforeFlattening == nil,
                node.tag != "details", node.tag != "select", node.tag != "textarea",
                node.tag != "option", node.tag != "optgroup", node.tag != "ruby",
                node.tag != "rtc", !node.isHTMLDialog
            else { return false }
            switch box.displayKind {
            case .block, .flowRoot, .flex, .grid:
                break
            default:
                return false
            }
            for child in box.styleChildren {
                if child.displayKind == .contents || child.isAnonymousBox
                    || child.displayKind.isTablePart || child.displayKind.isRuby
                    || child.isTopLayer
                {
                    return false
                }
            }
            return true
        }

        for parent in parents {
            guard parent.isElement else { return .rebuild }
            if Self.skippedTags.contains(parent.tag) {
                guard parent.tag == "head" else { return .rebuild }
                changedExistingOrderOrNodes = true
                continue
            }
            let (found, inHidden) = locateBox(for: parent)
            if inHidden {
                knownHiddenAncestorIDs.insert(ObjectIdentifier(parent))
                changedExistingOrderOrNodes = true
                continue
            }
            guard let parentBox = found else {
                unresolved.append(parent)
                continue
            }
            guard isEligibleParent(parentBox) else { return .rebuild }

            var leadingPseudo: [Box] = []
            var trailingPseudo: [Box] = []
            var oldVisible: [Box] = []
            var oldVisibleByID: [ObjectIdentifier: Box] = [:]
            var seenContent = false
            for child in parentBox.styleChildren {
                if child.isGenerated || child.isMarkerPart || child.pseudoElement != nil {
                    if !seenContent && (child.isMarkerPart || child.pseudoElement == "before") {
                        leadingPseudo.append(child)
                    } else if child.pseudoElement == "after" {
                        trailingPseudo.append(child)
                    } else {
                        return .rebuild
                    }
                    continue
                }
                seenContent = true
                oldVisible.append(child)
                oldVisibleByID[ObjectIdentifier(child.node)] = child
            }
            var oldHiddenByID: [ObjectIdentifier: Node] = [:]
            for hidden in parentBox.hiddenChildren {
                oldHiddenByID[ObjectIdentifier(hidden)] = hidden
            }

            let rawChildren = parent.flatTreeChildren
            var currentNodes: [Node] = []
            currentNodes.reserveCapacity(rawChildren.count)
            var currentIDs = Set<ObjectIdentifier>()
            var added: [Node] = []
            var lastSurvivingVisibleIndex = -1
            let oldVisibleOrder: [ObjectIdentifier: Int] = Dictionary(
                uniqueKeysWithValues: oldVisible.enumerated().map {
                    (ObjectIdentifier($0.element.node), $0.offset)
                }
            )

            for child in rawChildren {
                if Self.skippedTags.contains(child.tag) {
                    if isStylesheetAffecting(child) {
                        // A `<style>` or `<link rel=stylesheet>` inserted directly
                        // into a non-head parent is verified by the caller's snapshot
                        // check; `<head>` under `<html>` is skipped separately.
                        if !(parent.tag == "body" || (parent.tag == "html" && child.tag == "head")) {
                            return .rebuild
                        }
                    } else {
                        changedExistingOrderOrNodes = true
                    }
                    continue
                }
                let id = ObjectIdentifier(child)
                currentNodes.append(child)
                currentIDs.insert(id)
                if let orderIndex = oldVisibleOrder[id] {
                    if orderIndex < lastSurvivingVisibleIndex { return .rebuild }
                    lastSurvivingVisibleIndex = orderIndex
                } else if oldHiddenByID[id] == nil {
                    if isStylesheetAffecting(child) || child.isHTMLDialog { return .rebuild }
                    added.append(child)
                    allAddedIDs.insert(id)
                }
            }

            var removedVisible: [Box] = []
            for box in oldVisible where !currentIDs.contains(ObjectIdentifier(box.node)) {
                if box.isTopLayer || isStylesheetAffecting(box.node) { return .rebuild }
                removedVisible.append(box)
                allRemovedVisibleIDs.insert(ObjectIdentifier(box.node))
            }
            var removedHidden: [Node] = []
            for hidden in parentBox.hiddenChildren where !currentIDs.contains(ObjectIdentifier(hidden)) {
                if isStylesheetAffecting(hidden) { return .rebuild }
                removedHidden.append(hidden)
            }

            if !added.isEmpty || !removedVisible.isEmpty || !removedHidden.isEmpty {
                changedExistingOrderOrNodes = true
            }

            plans.append(
                ChildListPlan(
                    parentBox: parentBox,
                    currentNodes: currentNodes,
                    oldVisibleByID: oldVisibleByID,
                    oldHiddenIDs: Set(oldHiddenByID.keys),
                    added: added,
                    removedVisible: removedVisible,
                    removedHidden: removedHidden,
                    leadingPseudo: leadingPseudo,
                    trailingPseudo: trailingPseudo
                )
            )
        }

        // A dirty parent whose box was not found is safe only if it lies inside
        // a newly added node (which `build` reads fresh) or a hidden subtree.
        for parent in unresolved {
            let insideCovered = parent.flatTreeElementAncestors.dropFirst().contains { ancestor in
                let id = ObjectIdentifier(ancestor)
                return allAddedIDs.contains(id) || knownHiddenAncestorIDs.contains(id)
            }
            guard insideCovered else { return .rebuild }
        }

        // Only new boxes read their full style below. A surviving child may
        // have been detached, edited, and put back without a net list change.
        guard styledChildren.isSubset(of: allAddedIDs) else { return .rebuild }
        guard changedExistingOrderOrNodes else { return .unchanged }

        // Verify that no surviving element in the tree changed matched rules
        // (covers :last-child, :nth-*, +, ~, :empty, :has(), and descendant
        // rules like `.item:last-child > span`) without running StyleSheet.style
        // or rebuilding any existing Box.
        var removedHiddenOrVisible = allRemovedVisibleIDs
        for plan in plans {
            for node in plan.removedHidden {
                removedHiddenOrVisible.insert(ObjectIdentifier(node))
            }
        }
        // Only check generated content when the sheet actually defines `content`
        // rules and this box either currently has a pseudo box or matches one.
        let checkPseudoContent = !sheet.pseudoElementsWithContent.isEmpty
        var stack: [(box: Box, parent: Box?)] = [(root, nil)]
        while let (box, styleParent) = stack.popLast() {
            let node = box.node
            let id = ObjectIdentifier(node)
            if removedHiddenOrVisible.contains(id) { continue }
            let childStyleParent = box.isAnonymousBox && box.pseudoElement == nil ? styleParent : box
            if node.isElement && !box.isGenerated && !box.isMarkerPart && box.pseudoElement == nil
                && !node.tag.hasPrefix("#")
            {
                guard let previous = matched[id] else { return .rebuild }
                let fresh = sheet.match(node)
                if !previous.matchesSameRules(as: fresh) {
                    // Sibling rule sharing rejects elements with inline/presentation
                    // declarations or attr() values. Confirm the cascaded style for
                    // this same element stayed identical before reusing its Box.
                    let cascaded = cascadedStyle(for: node, parent: styleParent, rules: fresh)
                    let updated = resolvedFontSize(in: cascaded, parent: styleParent)
                    guard updated == box.cascadedStyle else { return .rebuild }
                }
                if checkPseudoContent,
                    !box.isReplaced || !box.generatedContent.isEmpty,
                    box.select == nil, !box.usesTextControl, !box.hidesElementChildren,
                    !generatedContentMatches(box)
                {
                    return .rebuild
                }
            }
            for hidden in box.hiddenChildren {
                let hiddenID = ObjectIdentifier(hidden)
                if removedHiddenOrVisible.contains(hiddenID) { continue }
                guard hidden.isElement else { continue }
                guard let previous = matched[hiddenID] else { return .rebuild }
                let fresh = sheet.match(hidden)
                if !previous.matchesSameRules(as: fresh) {
                    let style = cascadedStyle(for: hidden, parent: childStyleParent, rules: fresh)
                    guard style.displayKind == .none else { return .rebuild }
                }
            }
            for child in box.styleChildren
            where !removedHiddenOrVisible.contains(ObjectIdentifier(child.node)) {
                stack.append((child, childStyleParent))
            }
        }

        // Build only the newly added nodes, leaving existing sibling subtrees untouched.
        var geometryChanged = false
        for plan in plans where !plan.removedVisible.isEmpty {
            geometryChanged = true
        }
        var builtVisibleByParent: [[ObjectIdentifier: Box]] = Array(repeating: [:], count: plans.count)
        var builtHiddenByParent: [[Node]] = Array(repeating: [], count: plans.count)
        var builtAnyCounters = false

        let savedHasQueryContainers = hasQueryContainers
        let savedHasAutoContentVisibility = hasAutoContentVisibility
        let savedHasRuby = hasRuby
        let savedUsesCounters = usesCounters
        let savedTopLayerCount = topLayerBoxes.count

        for (index, plan) in plans.enumerated() where !plan.added.isEmpty {
            for node in plan.added {
                evictSubtreeMatches(of: node)
                let box = build(node, parent: plan.parentBox)
                if hasQueryContainers != savedHasQueryContainers
                    || hasAutoContentVisibility != savedHasAutoContentVisibility
                    || hasRuby != savedHasRuby
                    || usesCounters != savedUsesCounters
                    || topLayerBoxes.count != savedTopLayerCount
                {
                    hasQueryContainers = savedHasQueryContainers
                    hasAutoContentVisibility = savedHasAutoContentVisibility
                    hasRuby = savedHasRuby
                    usesCounters = savedUsesCounters
                    return .rebuild
                }
                if box.displayKind == .none {
                    builtHiddenByParent[index].append(node)
                    continue
                }
                if box.displayKind == .contents || box.displayKind.isTablePart
                    || box.displayKind.isRuby || box.isTopLayer || box.isLegacyFlexbox
                {
                    return .rebuild
                }
                if box.counterChanges != nil { builtAnyCounters = true }
                builtVisibleByParent[index][ObjectIdentifier(node)] = box
                geometryChanged = true
            }
        }

        if builtAnyCounters { return .rebuild }

        // Commit the validated splices in place.
        for (index, plan) in plans.enumerated() {
            for node in plan.removedHidden {
                evictSubtreeMatches(of: node)
            }
            for box in plan.removedVisible {
                evictSubtreeMatches(of: box.node)
            }
            var nextHidden: [Node] = []
            for child in plan.currentNodes {
                let id = ObjectIdentifier(child)
                if plan.oldHiddenIDs.contains(id) {
                    nextHidden.append(child)
                }
            }
            nextHidden.append(contentsOf: builtHiddenByParent[index])
            plan.parentBox.hiddenChildren = nextHidden

            if geometryChanged {
                var nextChildren = plan.leadingPseudo
                for child in plan.currentNodes {
                    let id = ObjectIdentifier(child)
                    if let existing = plan.oldVisibleByID[id] {
                        nextChildren.append(existing)
                    } else if let built = builtVisibleByParent[index][id] {
                        nextChildren.append(built)
                    }
                }
                nextChildren.append(contentsOf: plan.trailingPseudo)
                plan.parentBox.children = nextChildren
                if plan.parentBox.isFlex || plan.parentBox.isGrid {
                    blockifyItems(of: plan.parentBox)
                }
            }
        }

        return geometryChanged ? .reflow : .unchanged
    }

    private func evictSubtreeMatches(of node: Node) {
        matched.removeValue(forKey: ObjectIdentifier(node))
        for child in node.flatTreeChildren {
            evictSubtreeMatches(of: child)
        }
    }
}
