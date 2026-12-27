import CoreGraphics
import DOM
import Graphics
import HTML
import Synchronization
import Testing
import simd

@testable import Layout

@Suite("Transform animation pipeline")
struct TransformAnimationTests {
    private static func rotateZ(degrees: Double) -> Transform3D {
        let radians = degrees * .pi / 180
        let c = cos(radians)
        let s = sin(radians)
        var matrix = matrix_identity_double4x4
        matrix[0] = SIMD4(c, s, 0, 0)
        matrix[1] = SIMD4(-s, c, 0, 0)
        return Transform3D(matrix)
    }

    private static func rotateY(degrees: Double) -> Transform3D {
        let radians = degrees * .pi / 180
        let c = cos(radians)
        let s = sin(radians)
        var matrix = matrix_identity_double4x4
        matrix[0] = SIMD4(c, 0, -s, 0)
        matrix[2] = SIMD4(s, 0, c, 0)
        return Transform3D(matrix)
    }

    private static func scale(_ sx: Double, _ sy: Double) -> Transform3D {
        var matrix = matrix_identity_double4x4
        matrix[0][0] = sx
        matrix[1][1] = sy
        return Transform3D(matrix)
    }

    @Test func transformEffectRotatesAcrossTimestampsAndProjectsDynamicBounds() throws {
        let start = ContinuousClock.now
        let end = start + .seconds(1)
        let box = CGRect(x: 40, y: 40, width: 60, height: 20)
        let center = CGPoint(x: box.midX, y: box.midY)

        var effects = GroupEffects(opacity: 1)
        effects.localBounds = box
        effects.transformEffect = { time in
            let elapsed = max(0, min(1, (time - start) / .seconds(1)))
            let transform = Transform3D.about(center, Self.rotateZ(degrees: elapsed * 90).matrix)
            return TransformFrame(transform: transform, needsFrame: time < end)
        }

        let list = DisplayList(
            size: CGSize(width: 200, height: 200),
            commands: [
                .group(bounds: box, effects: effects, commands: [.fill(box, [1, 0, 0, 1], radius: 0)])
            ]
        )

        let atStart = list.sampled(at: start)
        #expect(atStart.needsFrame)
        #expect(atStart.transforms.count == 1)
        guard case .group(let startBounds, let startEffects, _) = atStart.list.commands.first else {
            Issue.record("Expected group command")
            return
        }
        #expect(startBounds == box)
        #expect(startEffects.transformEffect == nil)
        // Frozen sample must not advance when sampled again later.
        #expect(!atStart.list.sampled(at: end).needsFrame)

        let atEnd = list.sampled(at: end)
        #expect(!atEnd.needsFrame)
        #expect(atEnd.transforms != atStart.transforms)
        guard case .group(let rotatedBounds, _, _) = atEnd.list.commands.first else {
            Issue.record("Expected group command")
            return
        }
        // Rotating 60x20 around (70, 50) by 90° produces 20x60 at (60, 20) — never clipped to (40, 40, 60, 20).
        #expect(abs(rotatedBounds.minX - 60) < 1e-6)
        #expect(abs(rotatedBounds.minY - 20) < 1e-6)
        #expect(abs(rotatedBounds.width - 20) < 1e-6)
        #expect(abs(rotatedBounds.height - 60) < 1e-6)
    }

    @Test func nestedTransformEffectExpandsParentGroupBoundsAndOffsetsInEmbeddedLists() throws {
        let start = ContinuousClock.now
        let end = start + .seconds(1)
        let box = CGRect(x: 20, y: 20, width: 40, height: 10)
        let center = CGPoint(x: box.midX, y: box.midY)

        var innerEffects = GroupEffects(opacity: 1)
        innerEffects.localBounds = box
        innerEffects.transformEffect = { time in
            let degrees = time < end ? 0.0 : 90.0
            let transform = Transform3D.about(center, Self.rotateZ(degrees: degrees).matrix)
            return TransformFrame(transform: transform, needsFrame: time < end)
        }
        let inner = DrawCommand.group(
            bounds: box,
            effects: innerEffects,
            commands: [.fill(box, [0, 1, 0, 1], radius: 0)]
        )
        let outer = DrawCommand.group(
            bounds: box,
            effects: GroupEffects(opacity: 0.5),
            commands: [inner]
        )
        let embedded = DisplayList(size: CGSize(width: 100, height: 100), commands: [outer])

        var host = DisplayList(size: CGSize(width: 200, height: 200))
        host.append(
            embedded,
            at: CGPoint(x: 30, y: 15),
            clippedTo: CGRect(origin: .zero, size: host.size)
        )

        let sampled = host.sampled(at: end)
        #expect(!sampled.needsFrame)
        guard case .group(let parentBounds, _, let parentChildren) = sampled.list.commands[1],
            case .group(let childBounds, _, _) = parentChildren.first
        else {
            Issue.record("Expected nested group commands inside embedded list")
            return
        }
        // Shifted box is (50, 35, 40, 10) with center (70, 40); rotated 90° is (65, 20, 10, 40).
        for bounds in [parentBounds, childBounds] {
            #expect(abs(bounds.minX - 65) < 1e-6)
            #expect(abs(bounds.minY - 20) < 1e-6)
            #expect(abs(bounds.width - 10) < 1e-6)
            #expect(abs(bounds.height - 40) < 1e-6)
        }
    }

    @Test func transformEffectHandlesDelaysClippingSlideInScaleZeroAndReleaseDeadlines() throws {
        let start = ContinuousClock.now
        let wakeTime = start + .seconds(2)
        let releaseVisible = start + .seconds(4)
        let releaseClipped = start + .seconds(1)

        // 1. Delayed visible transform + clipped-out earlier release.
        let visibleBox = CGRect(x: 10, y: 10, width: 20, height: 20)
        var delayedEffects = GroupEffects(opacity: 1)
        delayedEffects.localBounds = visibleBox
        delayedEffects.transformRelease = releaseVisible
        delayedEffects.transformEffect = { time in
            if time < wakeTime {
                return TransformFrame(transform: .identity, needsFrame: false, wake: wakeTime)
            }
            return TransformFrame(transform: .translation(10, 0), needsFrame: false)
        }

        let clippedBox = CGRect(x: 130, y: 10, width: 20, height: 20)
        var clippedEffects = GroupEffects(opacity: 1)
        clippedEffects.localBounds = clippedBox
        clippedEffects.transformRelease = releaseClipped
        clippedEffects.transformEffect = { _ in
            TransformFrame(transform: .translation(5, 0), needsFrame: true, wake: start + .seconds(1))
        }

        let list = DisplayList(
            size: CGSize(width: 100, height: 50),
            commands: [
                .group(
                    bounds: visibleBox,
                    effects: delayedEffects,
                    commands: [.fill(visibleBox, [1, 0, 0, 1], radius: 0)]
                ),
                .clip(CGRect(x: 120, y: 0, width: 50, height: 50), radius: 0),
                .group(
                    bounds: clippedBox,
                    effects: clippedEffects,
                    commands: [.fill(clippedBox, [0, 0, 1, 1], radius: 0)]
                ),
                .restore,
            ]
        )

        #expect(list.nextAnimationRelease == releaseVisible)
        let waiting = list.sampled(at: start)
        #expect(!waiting.needsFrame)
        #expect(waiting.wake == wakeTime)
        #expect(waiting.transforms == [.identity, nil])

        let afterWake = list.sampled(at: wakeTime)
        #expect(!afterWake.needsFrame)
        #expect(afterWake.wake == nil)
        #expect(afterWake.transforms == [.translation(10, 0), nil])

        // 2. Slide-in from offscreen and scale(0) -> scale(1) keep scheduling frames while in viewport.
        let slideBox = CGRect(x: 10, y: 10, width: 40, height: 20)
        let center = CGPoint(x: slideBox.midX, y: slideBox.midY)
        var slideEffects = GroupEffects(opacity: 1)
        slideEffects.localBounds = slideBox
        slideEffects.transformEffect = { time in
            let tx = time < wakeTime ? -120.0 : 0.0
            return TransformFrame(transform: .translation(tx, 0), needsFrame: time < wakeTime)
        }
        var scaleEffects = GroupEffects(opacity: 1)
        scaleEffects.localBounds = slideBox
        scaleEffects.transformEffect = { time in
            let factor = time < wakeTime ? 0.0 : 1.0
            return TransformFrame(
                transform: .about(center, Self.scale(factor, factor).matrix),
                needsFrame: time < wakeTime
            )
        }
        let entranceList = DisplayList(
            size: CGSize(width: 100, height: 50),
            commands: [
                .group(
                    bounds: .null,
                    effects: slideEffects,
                    commands: [.fill(slideBox, [1, 0, 0, 1], radius: 0)]
                ),
                .group(
                    bounds: .null,
                    effects: scaleEffects,
                    commands: [.fill(slideBox, [0, 1, 0, 1], radius: 0)]
                ),
            ]
        )
        let entering = entranceList.sampled(at: start)
        #expect(entering.needsFrame)
        #expect(entering.transforms == [nil, nil])

        let entered = entranceList.sampled(at: wakeTime)
        #expect(!entered.needsFrame)
        #expect(entered.transforms[0] == .translation(0, 0))
        #expect(entered.transforms[1] != nil)

        // 3. Layout-offscreen box that animates INTO the viewport becomes visible via its animated bounds.
        let offscreenBox = CGRect(x: -60, y: 10, width: 40, height: 20)
        var movingInEffects = GroupEffects(opacity: 1)
        movingInEffects.localBounds = offscreenBox
        movingInEffects.transformEffect = { _ in
            TransformFrame(transform: .translation(80, 0), needsFrame: true)
        }
        let movingInList = DisplayList(
            size: CGSize(width: 100, height: 50),
            commands: [
                .group(
                    bounds: .null,
                    effects: movingInEffects,
                    commands: [.fill(offscreenBox, [1, 0, 0, 1], radius: 0)]
                )
            ]
        )
        let movedIn = movingInList.sampled(at: start)
        #expect(movedIn.needsFrame)
        #expect(movedIn.transforms == [.translation(80, 0)])
        guard case .group(let movedBounds, _, _) = movedIn.list.commands.first else {
            Issue.record("Expected group command")
            return
        }
        #expect(movedBounds == CGRect(x: 20, y: 10, width: 40, height: 20))
    }

    @Test func paintAttachesLiveTransformEffectWithOriginPerspectiveAndNoDoubleTranslation() throws {
        let start = ContinuousClock.now
        let mid = start + .milliseconds(500)
        let end = start + .seconds(1)
        let document = HTMLParser.parse("<section><div></div></section>")
        let engine = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                section { perspective: 400px; perspective-origin: 50% 50%; width: 200px; height: 200px }
                div { width: 60px; height: 20px; margin: 40px 0 0 40px; background: red;
                      transform: translateX(30px); transform-origin: 0 0 }
                """,
            viewport: CGSize(width: 200, height: 200),
            images: [:],
            fonts: [:]
        )
        let div = try #require(document.descendants.first { $0.tag == "div" })
        var targetBox: Box?
        engine.root.visitStyleTree { box in
            if box.node === div, !box.isGenerated { targetBox = box }
        }
        let box = try #require(targetBox)
        box.transformEffect = (
            sample: { time, size in
                #expect(size == CGSize(width: 60, height: 20))
                if time < mid {
                    return TransformFrame(transform: .translation(50, 0), needsFrame: true)
                }
                return TransformFrame(transform: Self.rotateY(degrees: 45), needsFrame: time < end)
            },
            release: end
        )

        #expect(box.hasTransformEffect)
        #expect(box.establishesFixedContainingBlock)

        let list = engine.paint(scroll: 0).displayList
        #expect(list.nextAnimationRelease == end)

        // At start: translation(50, 0) ONLY — static transform: translateX(30px) must NOT be double-applied!
        let first = list.sampled(at: start)
        #expect(first.needsFrame)
        guard case .group(let firstBounds, let firstEffects, let children) = first.list.commands.last else {
            Issue.record("Expected transformed group command")
            return
        }
        guard case .fill(let localFill, _, _) = children.first else {
            Issue.record("Expected untranslated fill inside group")
            return
        }
        // Untranslated layout frame is (40, 40, 60, 20), NOT shifted by static translateX(30px).
        #expect(localFill == CGRect(x: 40, y: 40, width: 60, height: 20))
        // Sampled bounds are shifted by animated translateX(50px) -> (90, 40, 60, 20).
        #expect(firstBounds == CGRect(x: 90, y: 40, width: 60, height: 20))
        #expect(firstEffects.transform.project(CGPoint(x: 40, y: 40)) == CGPoint(x: 90, y: 40))

        // At mid: rotateY(45deg) about transform-origin (0, 0) -> page (40, 40) with parent perspective 400px!
        let second = list.sampled(at: mid)
        #expect(second.needsFrame)
        guard case .group(_, let secondEffects, _) = second.list.commands.last else {
            Issue.record("Expected transformed group command")
            return
        }
        // Parent perspective makes the 3D rotateY projective (non-affine).
        #expect(secondEffects.transform.affine == nil)
        // Transform origin (40, 40) lies on the rotation axis at z=0, so it stays fixed at (40, 40).
        let projectedOrigin = try #require(secondEffects.transform.project(CGPoint(x: 40, y: 40)))
        #expect(abs(projectedOrigin.x - 40) < 1e-6)
        #expect(abs(projectedOrigin.y - 40) < 1e-6)
    }

    @Test func offscreenClippedSlideInAnd3DContextAnimationsKeepTicking() throws {
        let start = ContinuousClock.now
        let mid = start + .milliseconds(500)
        let end = start + .seconds(1)

        // 1. Box starting outside a visible clip (`overflow: hidden` drawer) still ticks at t = 0
        //    and slides into view, whereas a statically transparent (opacity: 0) group stays idle.
        let drawerBox = CGRect(x: 80, y: 10, width: 30, height: 20)
        var drawerEffects = GroupEffects(opacity: 1)
        drawerEffects.localBounds = drawerBox
        drawerEffects.transformRelease = end
        drawerEffects.transformEffect = { time in
            let progress = max(0, min(1, (time - start) / .seconds(1)))
            return TransformFrame(
                transform: .translation(-70 * progress, 0),
                needsFrame: time < end
            )
        }

        var hiddenEffects = GroupEffects(opacity: 0)
        hiddenEffects.localBounds = drawerBox
        hiddenEffects.transformRelease = mid
        hiddenEffects.transformEffect = { _ in
            TransformFrame(transform: .translation(-70, 0), needsFrame: true, wake: mid)
        }

        let clipList = DisplayList(
            size: CGSize(width: 100, height: 50),
            commands: [
                .clip(CGRect(x: 0, y: 0, width: 50, height: 50), radius: 0),
                .group(
                    bounds: .null,
                    effects: drawerEffects,
                    commands: [.fill(drawerBox, [1, 0, 0, 1], radius: 0)]
                ),
                .group(
                    bounds: .null,
                    effects: hiddenEffects,
                    commands: [.fill(drawerBox, [0, 1, 0, 1], radius: 0)]
                ),
                .restore,
            ]
        )

        // Statically transparent group is ignored; drawer's release is tracked.
        #expect(clipList.nextAnimationRelease == end)

        let atStart = clipList.sampled(at: start)
        #expect(atStart.needsFrame)
        #expect(atStart.transforms == [nil, nil])

        let atEnd = clipList.sampled(at: end)
        #expect(!atEnd.needsFrame)
        #expect(atEnd.transforms == [.translation(-70, 0), nil])
        guard case .group(let finalBounds, _, _) = atEnd.list.commands[1] else {
            Issue.record("Expected drawer group command")
            return
        }
        #expect(finalBounds == CGRect(x: 10, y: 10, width: 30, height: 20))

        // 2. Parent in 3D rendering context passing through rotateY(90deg) without perspective
        //    must not cull or suppress transform diffing for its 3D child animation.
        let cardBox = CGRect(x: 10, y: 10, width: 40, height: 40)
        let cardCenter = CGPoint(x: cardBox.midX, y: cardBox.midY)
        var childEffects = GroupEffects(opacity: 1)
        childEffects.localBounds = cardBox
        childEffects.transformEffect = { time in
            let angle = time < mid ? 0.0 : 45.0
            return TransformFrame(
                transform: .about(cardCenter, Self.rotateY(degrees: angle).matrix),
                needsFrame: time < end
            )
        }
        var parentEffects = GroupEffects(opacity: 1)
        parentEffects.preserves3D = true
        parentEffects.transform = .about(cardCenter, Self.rotateY(degrees: 90).matrix)
        parentEffects.hasDescendantTransformEffect = true

        let scene3D = DisplayList(
            size: CGSize(width: 100, height: 100),
            commands: [
                .group(
                    bounds: cardBox,
                    effects: parentEffects,
                    commands: [
                        .group(
                            bounds: cardBox,
                            effects: childEffects,
                            commands: [.fill(cardBox, [0, 0, 1, 1], radius: 0)]
                        )
                    ]
                )
            ]
        )
        let sample0 = scene3D.sampled(at: start)
        let sampleMid = scene3D.sampled(at: mid)
        #expect(sample0.needsFrame)
        #expect(sample0.transforms.count == 1)
        #expect(sample0.transforms[0] != nil)
        #expect(sampleMid.transforms[0] != nil)
        #expect(sample0.transforms != sampleMid.transforms)

        // 3. End-to-end overflow:hidden slide-in via LayoutEngine paints with live transformEffect
        //    and clientBoxes() reflects the live animated position.
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let document = HTMLParser.parse("<section><div id='drawer'></div></section>")
        let sheet = LayoutEngine.styleSheet(
            css: """
                body { margin: 0 }
                @keyframes slideIn {
                  from { transform: translateX(0px) }
                  to { transform: translateX(-80px) }
                }
                section { width: 60px; height: 40px; overflow: hidden; position: relative }
                #drawer { position: absolute; left: 80px; top: 5px; width: 40px; height: 20px;
                          background: red; animation: slideIn 1s linear forwards }
                """,
            scriptingEnabled: false,
            viewportWidth: 200
        )
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        let engine = LayoutEngine(prepared, timeline: timeline)
        let drawer = try #require(document.descendants.first { $0["id"] == "drawer" })
        let list = engine.paint(scroll: 0).displayList

        // At t = 0 drawer is outside the 60px clip, yet sampling must keep requesting frames.
        #expect(list.sampled(at: start).needsFrame)

        // At t = 500ms drawer has slid 40px left (x = 40..80, intersecting clip 0..60).
        clock.withLock { $0 = mid }
        let midSample = list.sampled(at: mid)
        #expect(midSample.needsFrame)
        #expect(midSample.transforms.contains { $0 != nil })
        let midClient = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(drawer)]?.rects.first)
        #expect(abs(midClient.minX - 40) < 1e-4)
        #expect(abs(midClient.minY - 5) < 1e-4)

        // At t = 1s drawer reaches x = 0..40 completely inside the clip.
        clock.withLock { $0 = end }
        let endClient = try #require(engine.clientBoxes(scroll: 0)[ObjectIdentifier(drawer)]?.rects.first)
        #expect(abs(endClient.minX - 0) < 1e-4)
    }

    @Test func staticRotatePropertyAcceptsAngleBeforeAxis() throws {
        func transform(for rotate: String) throws -> Transform3D {
            let result = LayoutEngine.render(
                HTMLParser.parse("<div></div>"),
                css: """
                    body { margin: 0 }
                    div { width: 40px; height: 20px; background: red; rotate: \(rotate) }
                    """,
                viewport: CGSize(width: 100, height: 100)
            )
            let group = result.displayList.commands.compactMap { command -> Transform3D? in
                if case .group(_, let effects, _) = command { return effects.transform }
                return nil
            }.first
            return try #require(group)
        }

        let axisFirstKeyword = try transform(for: "x 45deg")
        let angleFirstKeyword = try transform(for: "45deg x")
        let axisFirstVector = try transform(for: "1 0 0 45deg")
        let angleFirstVector = try transform(for: "45deg 1 0 0")

        #expect(!axisFirstKeyword.isIdentity)
        #expect(angleFirstKeyword == axisFirstKeyword)
        #expect(angleFirstVector == axisFirstVector)
        #expect(axisFirstKeyword == axisFirstVector)

        let generalAxisFirst = try transform(for: "1 2 3 60deg")
        let generalAngleFirst = try transform(for: "60deg 1 2 3")
        #expect(!generalAxisFirst.isIdentity)
        #expect(generalAngleFirst == generalAxisFirst)
    }

    @Test func motionPathEvaluatesOpenClampingClosedWrappingRotationRayAndCompositionOrder() throws {
        func transform(css: String) throws -> Transform3D {
            let document = HTMLParser.parse("<div class='target'></div>")
            let result = LayoutEngine.render(
                document,
                css: """
                    body { margin: 0; }
                    .target { width: 20px; height: 20px; background: red; \(css) }
                    """,
                viewport: CGSize(width: 200, height: 200)
            )
            let group = result.displayList.commands.compactMap { command -> Transform3D? in
                if case .group(_, let effects, _) = command { return effects.transform }
                return nil
            }.first
            return try #require(group)
        }
        func mapped(_ t: Transform3D, _ x: Double, _ y: Double) -> CGPoint {
            t.project(CGPoint(x: x, y: y)) ?? .zero
        }
        func approx(_ a: CGPoint, _ b: CGPoint, tol: Double = 0.01) -> Bool {
            abs(a.x - b.x) <= tol && abs(a.y - b.y) <= tol
        }

        // Open path clamps >100% to endpoint (100, 0) with auto rotation along +Y -> 90deg.
        let openClamped = try transform(
            css: #"offset-path: path("M 0 0 L 100 0 L 100 100"); offset-distance: 150%; offset-rotate: auto;"#
        )
        // Center (10, 10) maps to path endpoint (100, 100); right edge (20, 10) rotates down to (100, 110).
        #expect(approx(mapped(openClamped, 10, 10), CGPoint(x: 100, y: 100)))
        #expect(approx(mapped(openClamped, 20, 10), CGPoint(x: 100, y: 110)))

        // Closed square path (perimeter 400) wraps 125% -> 25% -> (100, 0).
        let closedWrapped = try transform(
            css:
                #"offset-path: path("M 0 0 L 100 0 L 100 100 L 0 100 Z"); offset-distance: 125%; offset-rotate: 0deg;"#
        )
        #expect(approx(mapped(closedWrapped, 10, 10), CGPoint(x: 100, y: 0)))
        #expect(approx(mapped(closedWrapped, 20, 10), CGPoint(x: 110, y: 0)))

        // `reverse` rotates 180deg relative to +X tangent on horizontal path.
        let reversed = try transform(
            css: #"offset-path: path("M 0 0 L 100 0"); offset-distance: 50%; offset-rotate: reverse;"#
        )
        #expect(approx(mapped(reversed, 10, 10), CGPoint(x: 50, y: 0)))
        #expect(approx(mapped(reversed, 20, 10), CGPoint(x: 40, y: 0)))

        // `ray(90deg)` points east (+X) from center (10, 10).
        let ray = try transform(css: "offset-path: ray(90deg); offset-distance: 30px; offset-rotate: 0deg;")
        #expect(approx(mapped(ray, 10, 10), CGPoint(x: 40, y: 10)))

        // Composition order: offset applies before `transform` (CSS Transforms 2 §7).
        let composed = try transform(
            css:
                #"offset-path: path("M 0 0 L 100 0"); offset-distance: 50%; offset-rotate: 0deg; transform: scale(2);"#
        )
        let offsetOnly = try transform(
            css: #"offset-path: path("M 0 0 L 100 0"); offset-distance: 50%; offset-rotate: 0deg;"#
        )
        #expect(!composed.isIdentity && composed != offsetOnly)
        // offset translates center (10,10)->(50,0), and scale(2) around origin (10,10) maps (20,10)->(70,0).
        #expect(approx(mapped(composed, 10, 10), CGPoint(x: 50, y: 0)))
        #expect(approx(mapped(composed, 20, 10), CGPoint(x: 70, y: 0)))
    }

    @Test func motionPathOffsetPositionSetsRayStartingOrigin() throws {
        func transform(html: String = "<div class='target'></div>", css: String, parentCSS: String = "")
            -> Transform3D?
        {
            let document = HTMLParser.parse(html)
            let result = LayoutEngine.render(
                document,
                css: """
                    body { margin: 0; }
                    \(parentCSS)
                    .target { width: 20px; height: 20px; background: red; \(css) }
                    """,
                viewport: CGSize(width: 200, height: 200)
            )
            return result.displayList.commands.compactMap { command -> Transform3D? in
                if case .group(_, let effects, _) = command { return effects.transform }
                return nil
            }.first
        }
        func mapped(_ t: Transform3D, _ x: Double, _ y: Double) -> CGPoint {
            t.project(CGPoint(x: x, y: y)) ?? .zero
        }
        func approx(_ a: CGPoint, _ b: CGPoint, tol: Double = 0.01) -> Bool {
            abs(a.x - b.x) <= tol && abs(a.y - b.y) <= tol
        }

        // 1. offset-position sets ray() starting point; offset-distance moves along ray angle.
        let atStart = try #require(
            transform(
                css:
                    "offset-path: ray(90deg); offset-position: 20px 40px; offset-distance: 0px; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(atStart, 10, 10), CGPoint(x: 20, y: 40)))

        let moved = try #require(
            transform(
                css:
                    "offset-path: ray(90deg); offset-position: 20px 40px; offset-distance: 30px; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(moved, 10, 10), CGPoint(x: 50, y: 40)))

        // 2. Explicit ray(... at <position>) overrides offset-position.
        let overridden = try #require(
            transform(
                css:
                    "offset-path: ray(90deg at 10px 10px); offset-position: 80px 80px; offset-distance: 25px; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(overridden, 10, 10), CGPoint(x: 35, y: 10)))

        // 3. offset-position: normal and auto fall back to box center (10, 10) for ray().
        for value in ["normal", "auto"] {
            let fallback = try #require(
                transform(
                    css:
                        "offset-path: ray(90deg); offset-position: \(value); offset-distance: 30px; offset-rotate: 0deg;"
                )
            )
            #expect(approx(mapped(fallback, 10, 10), CGPoint(x: 40, y: 10)), "\(value)")
        }

        // 4. Percentage offset-position resolves against containing block (viewport 200x200).
        let percentViewport = try #require(
            transform(
                css:
                    "offset-path: ray(90deg); offset-position: 50% 50%; offset-distance: 0px; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(percentViewport, 10, 10), CGPoint(x: 100, y: 100)))

        // Distance 100% resolves against containing block extent from (100, 100) to (200, 100).
        let percentDistance = try #require(
            transform(
                css:
                    "offset-path: ray(90deg); offset-position: 50% 50%; offset-distance: 100%; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(percentDistance, 10, 10), CGPoint(x: 200, y: 100)))

        // Percentage offset-position resolves against query container ancestor when present.
        let percentContainer = try #require(
            transform(
                html: "<div class='cb'><div class='target'></div></div>",
                css:
                    "offset-path: ray(90deg); offset-position: 50% 50%; offset-distance: 0px; offset-rotate: 0deg;",
                parentCSS: ".cb { container-type: size; width: 120px; height: 80px; }"
            )
        )
        #expect(approx(mapped(percentContainer, 10, 10), CGPoint(x: 60, y: 40)))

        // 5. offset-path: none ignores offset-position (no transform group emitted).
        let nonePath = transform(css: "offset-path: none; offset-position: 20px 40px;")
        #expect(nonePath == nil)
    }

    @Test("offset-path: ray(... contain) reduces distance by half the largest border-box dimension")
    func motionPathRayContain() throws {
        func transform(
            css: String,
            boxSize: CGSize = CGSize(width: 40, height: 20),
            viewport: CGSize = CGSize(width: 200, height: 200)
        ) -> Transform3D? {
            let document = HTMLParser.parse("<div class='target'></div>")
            let result = LayoutEngine.render(
                document,
                css: """
                    body { margin: 0; }
                    .target {
                        width: \(boxSize.width)px;
                        height: \(boxSize.height)px;
                        background: red;
                        \(css)
                    }
                    """,
                viewport: viewport
            )
            return result.displayList.commands.compactMap { command -> Transform3D? in
                if case .group(_, let effects, _) = command { return effects.transform }
                return nil
            }.first
        }
        func mapped(_ t: Transform3D, _ x: Double, _ y: Double) -> CGPoint {
            t.project(CGPoint(x: x, y: y)) ?? .zero
        }
        func approx(_ a: CGPoint, _ b: CGPoint, tol: Double = 0.01) -> Bool {
            abs(a.x - b.x) <= tol && abs(a.y - b.y) <= tol
        }

        // Without contain: origin (100, 100), closest-side = 100 -> 100% lands at (200, 100).
        let uncontained = try #require(
            transform(
                css:
                    "offset-path: ray(90deg closest-side at 50% 50%); offset-distance: 100%; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(uncontained, 20, 10), CGPoint(x: 200, y: 100)))

        // With contain on a 40x20 box: rayLength = 100 - max(40, 20) / 2 = 80 -> 100% lands at (180, 100).
        let contained = try #require(
            transform(
                css:
                    "offset-path: ray(90deg closest-side contain at 50% 50%); offset-distance: 100%; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(contained, 20, 10), CGPoint(x: 180, y: 100)))

        // 50% distance resolves against the reduced rayLength (40px -> (140, 100)).
        let containedHalf = try #require(
            transform(
                css:
                    "offset-path: ray(90deg closest-side contain at 50% 50%); offset-distance: 50%; offset-rotate: 0deg;"
            )
        )
        #expect(approx(mapped(containedHalf, 20, 10), CGPoint(x: 140, y: 100)))

        // Tall 20x60 box uses max(width, height) / 2 = 30 -> 100% lands at (170, 100).
        let tallContained = try #require(
            transform(
                css:
                    "offset-path: ray(90deg sides contain at 50% 50%); offset-distance: 100%; offset-rotate: 0deg;",
                boxSize: CGSize(width: 20, height: 60)
            )
        )
        #expect(approx(mapped(tallContained, 10, 30), CGPoint(x: 170, y: 100)))

        // Small containing block (16x16) with 40x20 box clamps rayLength to 0 instead of inverting.
        let clamped = try #require(
            transform(
                css:
                    "offset-path: ray(90deg closest-side contain at 50% 50%); offset-distance: 100%; offset-rotate: 0deg;",
                viewport: CGSize(width: 16, height: 16)
            )
        )
        #expect(approx(mapped(clamped, 20, 10), CGPoint(x: 8, y: 8)))
    }

    @Test(
        "offset-path basic shapes follow CSS Motion Path 1 §2.1.3 start points, clockwise direction, and wrapping"
    )
    func motionPathBasicShapes() throws {
        func transform(css: String, viewport: CGSize = CGSize(width: 200, height: 200)) throws -> Transform3D
        {
            let document = HTMLParser.parse("<div class='target'></div>")
            let result = LayoutEngine.render(
                document,
                css: """
                    body { margin: 0; }
                    .target { width: 20px; height: 20px; background: red; \(css) }
                    """,
                viewport: viewport
            )
            let group = result.displayList.commands.compactMap { command -> Transform3D? in
                if case .group(_, let effects, _) = command { return effects.transform }
                return nil
            }.first
            return try #require(group)
        }
        func mapped(_ t: Transform3D, _ x: Double, _ y: Double) -> CGPoint {
            t.project(CGPoint(x: x, y: y)) ?? .zero
        }
        func approx(_ a: CGPoint, _ b: CGPoint, tol: Double = 0.2) -> Bool {
            abs(a.x - b.x) <= tol && abs(a.y - b.y) <= tol
        }

        // 1. circle(): starts at 3 o'clock (cx + r, cy), proceeds clockwise (down at 0%, left at 25%).
        let circleStart = try transform(
            css: "offset-path: circle(50px at 100px 100px); offset-distance: 0%; offset-rotate: auto;"
        )
        #expect(approx(mapped(circleStart, 10, 10), CGPoint(x: 150, y: 100)))
        // Tangent at 3 o'clock clockwise points down (+Y = +90deg): (20, 10) -> (150, 110).
        #expect(approx(mapped(circleStart, 20, 10), CGPoint(x: 150, y: 110)))

        let circleQuarter = try transform(
            css: "offset-path: circle(50px at 100px 100px); offset-distance: 25%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(circleQuarter, 10, 10), CGPoint(x: 100, y: 150)))

        // Closed-path wrapping: 125% -> 25%, -25% -> 75% (12 o'clock).
        let circleOver = try transform(
            css: "offset-path: circle(50px at 100px 100px); offset-distance: 125%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(circleOver, 10, 10), CGPoint(x: 100, y: 150)))
        let circleNeg = try transform(
            css: "offset-path: circle(50px at 100px 100px); offset-distance: -25%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(circleNeg, 10, 10), CGPoint(x: 100, y: 50)))

        // 2. ellipse() with percentage center/radii against 200x200 viewport.
        let ellipseStart = try transform(
            css: "offset-path: ellipse(25% 15% at 50% 50%); offset-distance: 0%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(ellipseStart, 10, 10), CGPoint(x: 150, y: 100)))
        let ellipseHalf = try transform(
            css: "offset-path: ellipse(25% 15% at 50% 50%); offset-distance: 50%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(ellipseHalf, 10, 10), CGPoint(x: 50, y: 100)))

        // 3. inset() / rect() / xywh(): start at top-left, proceed clockwise.
        let insetStart = try transform(
            css: "offset-path: inset(20px 40px); offset-distance: 0%; offset-rotate: auto;"
        )
        #expect(approx(mapped(insetStart, 10, 10), CGPoint(x: 40, y: 20)))
        #expect(approx(mapped(insetStart, 20, 10), CGPoint(x: 50, y: 20)))

        let rectQuarter = try transform(
            css: "offset-path: rect(20px 120px 120px 20px); offset-distance: 25%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(rectQuarter, 10, 10), CGPoint(x: 120, y: 20)))

        let xywhHalf = try transform(
            css: "offset-path: xywh(20px 20px 100px 100px); offset-distance: 50%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(xywhHalf, 10, 10), CGPoint(x: 120, y: 120)))

        // 4. polygon(): starts at vertex 0, follows vertex order, closes back to vertex 0.
        let polyStart = try transform(
            css:
                "offset-path: polygon(10px 20px, 110px 20px, 110px 120px, 10px 120px); offset-distance: 0%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(polyStart, 10, 10), CGPoint(x: 10, y: 20)))
        let polyWrap = try transform(
            css:
                "offset-path: polygon(10px 20px, 110px 20px, 110px 120px, 10px 120px); offset-distance: -25%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(polyWrap, 10, 10), CGPoint(x: 10, y: 120)))

        // 5. Rounded inset(20px round 10px) starts at (bounds.minX + 10, bounds.minY) and has no phantom close chord.
        let roundedStart = try transform(
            css: "offset-path: inset(20px round 10px); offset-distance: 0%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(roundedStart, 10, 10), CGPoint(x: 30, y: 20)))
        let roundedHalf = try transform(
            css: "offset-path: inset(20px round 10px); offset-distance: 50%; offset-rotate: 0deg;"
        )
        #expect(approx(mapped(roundedHalf, 10, 10), CGPoint(x: 170, y: 180)))
        let roundedEnd = try transform(
            css: "offset-path: inset(20px round 10px); offset-distance: 99%; offset-rotate: 0deg;"
        )
        let roundedEndPt = mapped(roundedEnd, 10, 10)
        #expect(roundedEndPt.x >= 20 && roundedEndPt.x <= 30 && roundedEndPt.y >= 20 && roundedEndPt.y <= 30)

        // 6. Degenerate zero-radius circle places element at center without NaN.
        let zeroCircle = try transform(
            css: "offset-path: circle(0px at 80px 60px); offset-distance: 50%; offset-rotate: 0deg;"
        )
        let zeroPoint = mapped(zeroCircle, 10, 10)
        #expect(zeroPoint.x.isFinite && zeroPoint.y.isFinite)
        #expect(approx(zeroPoint, CGPoint(x: 80, y: 60)))
    }

    @Test func offsetDistanceAndRotateKeyframeAnimationSamplesSmoothly() throws {
        let start = ContinuousClock.now
        let mid = start.advanced(by: .milliseconds(500))
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let document = HTMLParser.parse("<div id='mover'></div>")
        let sheet = LayoutEngine.styleSheet(
            css: """
                body { margin: 0 }
                @keyframes slidePath {
                  from { offset-distance: 0%; offset-rotate: 0deg; }
                  to { offset-distance: 100%; offset-rotate: 90deg; }
                }
                #mover {
                  position: absolute; width: 10px; height: 10px;
                  offset-path: path("M 0 0 L 100 0");
                  offset-anchor: 0px 0px;
                  animation: slidePath 1s linear forwards;
                }
                """,
            scriptingEnabled: false,
            viewportWidth: 200
        )
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        let engine = LayoutEngine(prepared, timeline: timeline)
        let mover = try #require(document.descendants.first { $0["id"] == "mover" })
        _ = engine.paint(scroll: 0)
        clock.withLock { $0 = mid }
        _ = engine.paint(scroll: 0)
        let moverStyle = engine.engine.sheet.style(for: mover)
        let sampled = try #require(
            engine.engine.timeline?.computedStyle(for: mover, pseudo: nil, base: moverStyle)
        )
        #expect(sampled["offset-distance"] == "50%")
        #expect(sampled["offset-rotate"] == "45deg")
    }

    @Test func svgGeometryStrokeDasharrayAndBorderSpacingKeyframeAnimationSamplesSmoothly() throws {
        let start = ContinuousClock.now
        let mid = start.advanced(by: .milliseconds(500))
        let clock = Mutex(start)
        let timeline = DocumentTimeline(now: { clock.withLock { $0 } })
        let document = HTMLParser.parse(
            "<div id='dot'></div><table id='tbl'><tr><td>A</td></tr></table>"
        )
        let sheet = LayoutEngine.styleSheet(
            css: """
                body { margin: 0 }
                @keyframes pulseCircle {
                  from { cx: 10px; r: 5px; stroke-dasharray: 4px 8px; }
                  to { cx: 50px; r: 25px; stroke-dasharray: 20px; }
                }
                @keyframes spreadTable {
                  from { border-spacing: 2px 6px; text-emphasis-color: rgb(0, 0, 0); }
                  to { border-spacing: 10px 14px; text-emphasis-color: rgb(200, 100, 0); }
                }
                #dot { animation: pulseCircle 1s linear forwards; }
                #tbl { animation: spreadTable 1s linear forwards; }
                """,
            scriptingEnabled: false,
            viewportWidth: 200
        )
        let prepared = PreparedLayout(
            document,
            sheet: sheet,
            viewport: CGSize(width: 200, height: 100),
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            scrollOffsets: ElementScrollOffsets()
        )
        let engine = LayoutEngine(prepared, timeline: timeline)
        let dot = try #require(document.descendants.first { $0["id"] == "dot" })
        let tbl = try #require(document.descendants.first { $0["id"] == "tbl" })
        _ = engine.paint(scroll: 0)
        clock.withLock { $0 = mid }
        _ = engine.paint(scroll: 0)

        let dotStyle = engine.engine.sheet.style(for: dot)
        let sampledDot = try #require(
            engine.engine.timeline?.computedStyle(for: dot, pseudo: nil, base: dotStyle)
        )
        #expect(sampledDot["cx"] == "30px")
        #expect(sampledDot["r"] == "15px")
        #expect(sampledDot["stroke-dasharray"] == "12px, 14px")

        let tblStyle = engine.engine.sheet.style(for: tbl)
        let sampledTbl = try #require(
            engine.engine.timeline?.computedStyle(for: tbl, pseudo: nil, base: tblStyle)
        )
        #expect(sampledTbl["border-spacing"] == "6px 10px")
        #expect(sampledTbl["text-emphasis-color"] == "rgb(100, 50, 0)")
    }
}
