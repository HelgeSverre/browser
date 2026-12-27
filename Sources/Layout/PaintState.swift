import CoreGraphics
import Foundation
import Graphics

extension PaintPass {
    struct ClipState {
        let hit: HitClip
        let fixed: HitClip
        let absolute: HitClip
        let overflowCommands: [DrawCommand]
        let absoluteCommands: [DrawCommand]
        let fixedCommands: [DrawCommand]

        static func root(canvas: CGRect) -> Self {
            let clip = HitClip(bounds: canvas)
            return Self(
                hit: clip,
                fixed: clip,
                absolute: clip,
                overflowCommands: [],
                absoluteCommands: [],
                fixedCommands: []
            )
        }

        /// The clips of the in-flow children of a box. CSS 2.1 §11.1.1: overflow clips a positioned
        /// descendant only when its containing block is at or inside the clipping box.
        func inside(
            _ box: Box,
            containsFixed: Bool,
            content: HitClip,
            commands: [DrawCommand],
            path: BoxClip?,
            restartsOrder: Bool
        ) -> Self {
            let containsAbsolute = containsFixed || box.positioning != .static
            return Self(
                hit: content,
                fixed: containsFixed
                    ? content : fixed.intersecting(path),
                absolute: containsAbsolute ? content : absolute,
                overflowCommands: commands,
                absoluteCommands: containsAbsolute ? commands : restartsOrder ? [] : absoluteCommands,
                fixedCommands: containsFixed ? commands : restartsOrder ? [] : fixedCommands
            )
        }

        /// The clips of a child, which belong to its containing block.
        func applying(to child: Box) -> Self {
            guard child.outOfFlow else { return self }
            let isFixed = child.positioning == .fixed
            let clip = isFixed ? fixed : absolute
            let commands = isFixed ? fixedCommands : absoluteCommands
            return Self(
                hit: clip,
                fixed: fixed,
                absolute: clip,
                overflowCommands: commands,
                absoluteCommands: commands,
                fixedCommands: fixedCommands
            )
        }
    }

    struct Transform3DState {
        struct Step {
            let ownPlaneHidden: Bool
            let ownHitBase: HitClip
            let planeTransform: Transform3D
            let planeClipDepth: Int
            let opens3DContext: Bool
            let clears3DPlaneOnExit: Bool
            let childState: Transform3DState
        }

        let parentPerspective: Transform3D?
        let inTransform: Bool
        let in3DContext: Bool
        let accumulated: Transform3D
        let outerClip: HitClip?
        let planeHidesBackface: Bool
        let skipHits: Bool

        static let root = Self(
            parentPerspective: nil,
            inTransform: false,
            in3DContext: false,
            accumulated: .identity,
            outerClip: nil,
            planeHidesBackface: false,
            skipHits: false
        )

        func entering(
            effects: GroupEffects?,
            boxTransform: Transform3D,
            inheritedClip: HitClip,
            childPerspective: Transform3D?
        ) -> Step {
            let childInTransform =
                inTransform || effects?.transform.isIdentity == false || effects?.transformEffect != nil
                || effects?.preserves3D == true || effects?.hasSpatialFilters == true
            let childIn3DContext = effects.map(\.preserves3D) ?? in3DContext

            func isHidden(_ hidesBackface: Bool, _ transform: Transform3D) -> Bool {
                skipHits || (hidesBackface && transform.facesBackward)
                    || (!transform.isIdentity && transform.isSingular)
            }

            if !in3DContext && effects?.preserves3D != true {
                let ownPlaneHidden = isHidden(effects?.hidesBackface == true, boxTransform)
                let ownHitBase =
                    boxTransform.isIdentity ? inheritedClip : inheritedClip.transformed(by: boxTransform)
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: ownHitBase,
                    planeTransform: boxTransform,
                    planeClipDepth: ownHitBase.transformDepth,
                    opens3DContext: false,
                    clears3DPlaneOnExit: false,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: .identity,
                        outerClip: nil,
                        planeHidesBackface: false,
                        skipHits: ownPlaneHidden
                    )
                )
            }
            if !in3DContext && effects?.preserves3D == true {
                let nextAccumulated = boxTransform
                let nextOuterClip = inheritedClip
                let ownPlaneHidden = isHidden(effects?.hidesBackface == true, nextAccumulated)
                let ownHitBase =
                    nextAccumulated.isIdentity
                    ? nextOuterClip : nextOuterClip.transformed(by: nextAccumulated)
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: ownHitBase,
                    planeTransform: nextAccumulated,
                    planeClipDepth: ownHitBase.transformDepth,
                    opens3DContext: !skipHits,
                    clears3DPlaneOnExit: false,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: nextAccumulated,
                        outerClip: nextOuterClip,
                        planeHidesBackface: effects?.hidesBackface == true,
                        skipHits: skipHits
                    )
                )
            }
            if effects == nil {
                let nextAccumulated = accumulated
                let nextOuterClip = outerClip ?? inheritedClip
                let ownPlaneHidden = isHidden(planeHidesBackface, nextAccumulated)
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: inheritedClip,
                    planeTransform: nextAccumulated,
                    planeClipDepth: nextOuterClip.transformDepth + (nextAccumulated.isIdentity ? 0 : 1),
                    opens3DContext: false,
                    clears3DPlaneOnExit: false,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: nextAccumulated,
                        outerClip: nextOuterClip,
                        planeHidesBackface: planeHidesBackface,
                        skipHits: skipHits
                    )
                )
            }
            let nextAccumulated = accumulated.concatenating(boxTransform)
            let nextOuterClip = outerClip ?? inheritedClip
            let ownPlaneHidden = isHidden(effects?.hidesBackface == true, nextAccumulated)
            let ownHitBase =
                nextAccumulated.isIdentity
                ? nextOuterClip : nextOuterClip.transformed(by: nextAccumulated)
            if effects?.preserves3D == true {
                return Step(
                    ownPlaneHidden: ownPlaneHidden,
                    ownHitBase: ownHitBase,
                    planeTransform: nextAccumulated,
                    planeClipDepth: ownHitBase.transformDepth,
                    opens3DContext: false,
                    clears3DPlaneOnExit: !skipHits,
                    childState: Transform3DState(
                        parentPerspective: childPerspective,
                        inTransform: childInTransform,
                        in3DContext: childIn3DContext,
                        accumulated: nextAccumulated,
                        outerClip: nextOuterClip,
                        planeHidesBackface: effects?.hidesBackface == true,
                        skipHits: skipHits
                    )
                )
            }
            return Step(
                ownPlaneHidden: ownPlaneHidden,
                ownHitBase: ownHitBase,
                planeTransform: nextAccumulated,
                planeClipDepth: ownHitBase.transformDepth,
                opens3DContext: false,
                clears3DPlaneOnExit: !skipHits,
                childState: Transform3DState(
                    parentPerspective: childPerspective,
                    inTransform: childInTransform,
                    in3DContext: childIn3DContext,
                    accumulated: .identity,
                    outerClip: nil,
                    planeHidesBackface: false,
                    skipHits: ownPlaneHidden
                )
            )
        }
    }

}
