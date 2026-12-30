import CoreGraphics
import DOM
import Foundation
import Testing
import simd

@testable import CSS

@Suite("CSS Animations 1 & Transitions 1 core engine")
struct CSSAnimationEngineTests {
    // MARK: - @keyframes Retention, Shorthands, var() & !important Suppression

    @Test func keyframesRetainAllPropertiesExpandShorthandsAndResolveVarsAndKeywords() throws {
        let sheet = StyleSheet(
            """
            @keyframes card {
                0% {
                    opacity: 0;
                    margin: 10px 20px;
                    border: 2px solid red;
                    border-radius: 4px;
                    gap: 8px;
                    flex: 1;
                    animation-duration: 99s;
                    animation-timing-function: linear;
                    transform: translateX(0px);
                }
                0% {
                    margin-left: 30px;
                    opacity: 0.9 !important;
                }
                50% {
                    color: inherit;
                    background-color: var(--bg);
                    margin: var(--m);
                }
                to {
                    opacity: initial;
                    transform: translateX(100px);
                }
            }
            .box {
                --bg: rgb(0, 128, 255);
                --m: 4px 8px;
                animation: card 2s ease-in;
            }
            """,
            viewportWidth: 800
        )
        let node = Node(tag: "div", attributes: ["class": "box"])
        let parentStyle: ComputedStyle = ["color": "rgb(10, 20, 30)"]
        let style = sheet.style(for: node, inheriting: parentStyle)
        let (rules, important) = sheet.cssAnimations(for: node, style: style, parentStyle: parentStyle)

        #expect(important.isEmpty)
        let anim = try #require(rules.first)
        #expect(anim.name == "card")
        #expect(anim.duration == 2)
        // Ignored animation-duration inside @keyframes; kept animation-timing-function on 0%.
        #expect(anim.properties["animation-duration"] == nil)
        #expect(anim.properties["animation-timing-function"] == nil)

        // Duplicate 0% merged in source order; !important ignored; initial resolved on 100%.
        let opacityStops = try #require(anim.properties["opacity"])
        #expect(opacityStops.count == 2)
        #expect(opacityStops[0] == CSSKeyframeStop(offset: 0, value: "0", timing: .linear))
        #expect(opacityStops[1] == CSSKeyframeStop(offset: 1, value: "1", timing: nil))

        // Shorthand expansion + var() inside shorthand + duplicate-offset override.
        #expect(anim.properties["margin-top"]?.first?.value == "10px")
        #expect(anim.properties["margin-right"]?.first?.value == "20px")
        #expect(anim.properties["margin-left"]?.first?.value == "30px")
        #expect(anim.properties["margin-top"]?.last?.value == "4px")
        #expect(anim.properties["margin-right"]?.last?.value == "8px")
        #expect(anim.properties["border-top-width"]?.first?.value == "2px")
        #expect(anim.properties["border-left-color"]?.first?.value == "red")
        #expect(anim.properties["border-top-left-radius"]?.first?.value == "4px")
        #expect(anim.properties["row-gap"]?.first?.value == "8px")
        #expect(anim.properties["column-gap"]?.first?.value == "8px")
        #expect(anim.properties["flex-grow"]?.first?.value == "1")
        #expect(anim.properties["flex-shrink"]?.first?.value == "1")
        #expect(anim.properties["flex-basis"]?.first?.value == "0%")

        // inherit and var() resolved at 50%.
        #expect(anim.properties["color"] == [CSSKeyframeStop(offset: 0.5, value: "rgb(10, 20, 30)")])
        #expect(
            anim.properties["background-color"]
                == [CSSKeyframeStop(offset: 0.5, value: "rgb(0, 128, 255)")]
        )
    }

    @Test func importantAuthorDeclarationSuppressesOnlyThatProperty() throws {
        let sheet = StyleSheet(
            """
            @keyframes fadeSlide {
                from { opacity: 0; transform: translateX(0px); background-color: red; }
                to { opacity: 1; transform: translateX(100px); background-color: blue; }
            }
            .item {
                animation: fadeSlide 1s linear;
                opacity: 0.5 !important;
            }
            """,
            viewportWidth: 800
        )
        let node = Node(tag: "div", attributes: ["class": "item"])
        let style = sheet.style(for: node)
        let (rules, important) = sheet.cssAnimations(for: node, style: style)

        #expect(rules.count == 1)
        #expect(important == ["opacity"])
        #expect(!important.contains("transform"))
        #expect(!important.contains("background-color"))
    }

    // MARK: - General Timing & Event Elapsed Times

    @Test func timingSampleTracksPhasesIterationsFillAndEventElapsedTimes() {
        let effect = CSSAnimationEffect(
            name: "slide",
            properties: [
                "left": [
                    CSSKeyframeStop(offset: 0, value: "0px"),
                    CSSKeyframeStop(offset: 1, value: "100px"),
                ]
            ],
            duration: 2,
            delay: 0.5,
            timing: .linear,
            iterations: 2.5,
            direction: .alternate,
            fill: .none
        )

        #expect(effect.activeDuration == 5)
        #expect(effect.startEventElapsedTime() == 0)
        #expect(effect.iterationEventElapsedTime(iteration: 1) == 2)
        #expect(effect.iterationEventElapsedTime(iteration: 2) == 4)
        #expect(effect.endEventElapsedTime() == 5)

        let before = effect.timingSample(elapsed: 0.25)
        #expect(before.phase == .before)
        #expect(!before.isFilling && before.needsFrame)
        #expect(effect.sampleProperty("left", elapsed: 0.25, underlying: "50px").value == nil)

        // Active iteration 0 (forward): elapsed 1.5 => activeTime 1.0 => progress 0.5 => 50px
        let iter0 = effect.timingSample(elapsed: 1.5)
        #expect(iter0.phase == .active && iter0.currentIteration == 0 && iter0.iterationProgress == 0.5)
        #expect(effect.sampleProperty("left", elapsed: 1.5, underlying: "0px").value == "50px")

        // Active iteration 1 (reversed): elapsed 3.0 => activeTime 2.5 => fraction 0.25 => reversed 0.75 => 75px
        let iter1 = effect.timingSample(elapsed: 3.0)
        #expect(iter1.phase == .active && iter1.currentIteration == 1 && iter1.iterationProgress == 0.75)
        #expect(effect.sampleProperty("left", elapsed: 3.0, underlying: "0px").value == "75px")

        // Cancel mid-flight
        #expect(effect.cancelEventElapsedTime(elapsed: 3.0) == 2.5)

        // After completion
        let after = effect.timingSample(elapsed: 5.5)
        #expect(after.phase == .after && !after.isFilling && !after.needsFrame)

        // Negative delay start elapsedTime
        var negDelay = effect
        negDelay.delay = -1.25
        #expect(negDelay.startEventElapsedTime() == 1.25)
        negDelay.delay = -10
        #expect(negDelay.startEventElapsedTime() == 5)
    }

    @Test func missingKeyframeEndpointUsesUnderlyingValue() {
        let effect = CSSAnimationEffect(
            name: "grow",
            properties: [
                "width": [CSSKeyframeStop(offset: 1, value: "200px")]
            ],
            duration: 1,
            timing: .linear
        )
        let mid = effect.sampleProperty("width", elapsed: 0.5, underlying: "100px")
        #expect(mid.value == "150px")
        #expect(mid.usesUnderlying)
    }

    // MARK: - Multi-Property Transitions & Shorthands

    @Test func transitionsExpandShorthandsAndRespectAllowDiscreteAndReversing() throws {
        let sheet = StyleSheet(
            """
            .card {
                transition: margin 1s linear, background 2s ease-in, border-color 500ms linear;
            }
            .discrete {
                transition: display 1s linear allow-discrete, width 1s linear;
            }
            """,
            viewportWidth: 800
        )
        let cardStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "card"]))
        let bgTransition = try #require(sheet.cssTransition(for: "background-color", style: cardStyle))
        #expect(bgTransition.duration == 2)
        let marginTransition = try #require(sheet.cssTransition(for: "margin-top", style: cardStyle))
        #expect(marginTransition.duration == 1)
        let borderTransition = try #require(sheet.cssTransition(for: "border-left-color", style: cardStyle))
        #expect(borderTransition.duration == 0.5)
        #expect(sheet.cssTransition(for: "opacity", style: cardStyle) == nil)

        // Reversing shortening factor on a color transition (semantic equality #ff0000 == rgb(255, 0, 0)).
        let running = try #require(borderTransition.start(from: "#ff0000", to: "rgb(0, 0, 255)"))
        #expect(running.phase(elapsed: 0.25) == .active)
        #expect(running.sample(elapsed: 0.25).value == "rgb(128, 0, 128)")
        let reversed = try #require(
            running.retarget(to: "rgb(255, 0, 0)", elapsed: 0.25, transition: borderTransition)
        )
        #expect(abs(reversed.duration - 0.25) < 1e-9)
        #expect(reversed.endEventElapsedTime() == reversed.duration)

        // Normal vs allow-discrete transition behavior.
        let discreteStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "discrete"]))
        let displayTrans = try #require(sheet.cssTransition(for: "display", style: discreteStyle))
        #expect(displayTrans.allowDiscrete)
        let runningDisplay = try #require(displayTrans.start(from: "block", to: "none"))
        #expect(runningDisplay.sample(elapsed: 0.25).value == "block")
        #expect(runningDisplay.sample(elapsed: 0.99).value == "block")
        #expect(runningDisplay.sample(elapsed: 1.0).value == nil)

        let widthTrans = try #require(sheet.cssTransition(for: "width", style: discreteStyle))
        #expect(!widthTrans.allowDiscrete)
        #expect(widthTrans.start(from: "100px", to: "auto") == nil)
        #expect(widthTrans.start(from: "100px", to: "200px") != nil)
    }

    // MARK: - Spec-Compliant Value Interpolation

    @Test func interpolatesNumbersIntegersLengthsCalcAndColors() {
        let ctx = CSSInterpolationContext(
            fontSize: 20,
            rootFontSize: 16,
            viewport: CGSize(width: 1000, height: 500)
        )

        // Numbers & integers
        #expect(CSSInterpolation.interpolate(property: "opacity", from: "0", to: "1", progress: 1.5) == "1")
        #expect(CSSInterpolation.interpolate(property: "z-index", from: "0", to: "1", progress: 0.5) == "1")
        #expect(CSSInterpolation.interpolate(property: "z-index", from: "1", to: "4", progress: 0.5) == "3")
        #expect(
            CSSInterpolation.interpolate(property: "font-weight", from: "normal", to: "bold", progress: 0.5)
                == "550"
        )
        #expect(
            CSSInterpolation.interpolate(property: "flex-grow", from: "1", to: "3", progress: 0.25) == "1.5"
        )

        // Lengths, relative units, percentages, calc(), clamping
        #expect(
            CSSInterpolation.interpolate(
                property: "width",
                from: "1em",
                to: "100px",
                progress: 0.5,
                context: ctx
            )
                == "60px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "width",
                from: "20px",
                to: "100px",
                progress: -0.5,
                context: ctx
            )
                == "0px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "margin-left",
                from: "0px",
                to: "-40px",
                progress: 0.5,
                context: ctx
            )
                == "-20px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "left",
                from: "20px",
                to: "50%",
                progress: 0.5,
                context: ctx
            )
                == "calc(25% + 10px)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "border-top-width",
                from: "thin",
                to: "thick",
                progress: 0.5,
                context: ctx
            ) == "3px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "border-top-left-radius",
                from: "10px",
                to: "20px 30px",
                progress: 0.5,
                context: ctx
            ) == "15px 20px"
        )

        // Premultiplied sRGB color interpolation (red -> transparent stays red, not dark brown!)
        #expect(
            CSSInterpolation.interpolate(
                property: "background-color",
                from: "red",
                to: "transparent",
                progress: 0.5
            ) == "rgba(255, 0, 0, 0.5)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "color",
                from: "#000000",
                to: "#ffffff",
                progress: 0.5
            ) == "rgb(128, 128, 128)"
        )

        // Visibility special rule (CSS Transitions 1 §2.2)
        #expect(
            CSSInterpolation.interpolate(property: "visibility", from: "hidden", to: "visible", progress: 0)
                == "hidden"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "visibility",
                from: "hidden",
                to: "visible",
                progress: 0.01
            ) == "visible"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "visibility",
                from: "hidden",
                to: "visible",
                progress: 0.99
            ) == "visible"
        )
        #expect(
            CSSInterpolation.interpolate(property: "visibility", from: "hidden", to: "visible", progress: 1)
                == "visible"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "visibility",
                from: "hidden",
                to: "collapse",
                progress: 0.25
            ) == "hidden"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "visibility",
                from: "hidden",
                to: "collapse",
                progress: 0.75
            ) == "collapse"
        )
    }

    @Test func interpolatesFiltersShadowsClipPathAndPositions() {
        // Filter with none identity padding
        #expect(
            CSSInterpolation.interpolate(
                property: "filter",
                from: "none",
                to: "brightness(0.5) blur(4px) hue-rotate(180deg)",
                progress: 0.5
            ) == "brightness(0.75) blur(2px) hue-rotate(90deg)"
        )

        // Box-shadow list padding with transparent zero shadow
        #expect(
            CSSInterpolation.interpolate(
                property: "box-shadow",
                from: "none",
                to: "10px 20px 4px 2px rgb(255, 0, 0)",
                progress: 0.5
            ) == "rgba(255, 0, 0, 0.5) 5px 10px 2px 1px"
        )

        // Inset vs non-inset shadow falls back to discrete 50% flip in canonical CSSOM order
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "box-shadow",
                from: "10px 10px 0px 0px rgb(255, 0, 0)",
                to: "inset 20px 20px 0px 0px rgb(0, 0, 255)"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "box-shadow",
                from: "10px 10px 0px 0px rgb(255, 0, 0)",
                to: "inset 20px 20px 0px 0px rgb(0, 0, 255)",
                progress: 0.49
            ) == "rgb(255, 0, 0) 10px 10px 0px 0px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "box-shadow",
                from: "10px 10px 0px 0px rgb(255, 0, 0)",
                to: "inset 20px 20px 0px 0px rgb(0, 0, 255)",
                progress: 0.5
            ) == "rgb(0, 0, 255) 20px 20px 0px 0px inset"
        )

        // clip-path: inset(...)
        #expect(
            CSSInterpolation.interpolate(
                property: "clip-path",
                from: "inset(0px 10px 20px 30px)",
                to: "inset(20px 30px 40px 50px)",
                progress: 0.5
            ) == "inset(10px 20px 30px 40px)"
        )

        // Position axes repeat their layers and measure offsets from the start edge.
        #expect(
            CSSInterpolation.interpolate(
                property: "background-position-y",
                from: "bottom 20px, top 10px",
                to: "50%",
                progress: 0.5
            ) == "calc(75% - 10px), calc(25% + 5px)"
        )
        #expect(CSSInterpolation.valuesEqual(property: "background-position-x", "left, center", "0%, 50%"))

        // background-position keywords & transform-origin
        #expect(
            CSSInterpolation.interpolate(
                property: "background-position",
                from: "left top",
                to: "right bottom",
                progress: 0.5
            ) == "50% 50%"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "background-size",
                from: "100px 50px",
                to: "200px 150px",
                progress: 0.5
            ) == "150px 100px"
        )
    }

    // MARK: - Transforms (Spinner, Prefix Matching, 2D & 3D Decomposition, Individual Properties)

    @Test func transformSpinnerRotatesFull360DegreesWithoutWrappingToZero() throws {
        let q1 = try #require(
            TransformInterpolation.interpolate(from: "none", to: "rotate(360deg)", progress: 0.25)
        )
        #expect(q1.is2D)
        #expect(q1.cssText == "matrix(0, 1, -1, 0, 0, 0)")

        let half = try #require(
            TransformInterpolation.interpolate(from: "rotate(0deg)", to: "rotate(360deg)", progress: 0.5)
        )
        #expect(half.cssText == "matrix(-1, 0, 0, -1, 0, 0)")

        let q3 = try #require(
            TransformInterpolation.interpolate(from: "rotate(0deg)", to: "rotate(360deg)", progress: 0.75)
        )
        #expect(q3.cssText == "matrix(0, -1, 1, 0, 0, 0)")

        let full = try #require(
            TransformInterpolation.interpolate(from: "rotate(0deg)", to: "rotate(360deg)", progress: 1.0)
        )
        #expect(full.cssText == "matrix(1, 0, 0, 1, 0, 0)")
    }

    @Test func transformMatchesCommonPrefixAndDecomposes2DAnd3DMismatchedTails() throws {
        // Common prefix translateX + mismatched 2D tail (rotate vs scale)
        let mixed2D = try #require(
            TransformInterpolation.interpolate(
                from: "translateX(100px) rotate(90deg)",
                to: "translateX(200px) scale(2)",
                progress: 0.5
            )
        )
        #expect(mixed2D.is2D)
        // Prefix gives translateX(150px); tail gives rotate(45deg) * scale(1.5).
        #expect(abs(mixed2D.matrix[3][0] - 150) < 1e-6)
        let expected = 1.5 * cos(Double.pi / 4)
        #expect(abs(mixed2D.matrix[0][0] - expected) < 1e-6)
        #expect(abs(mixed2D.matrix[0][1] - expected) < 1e-6)

        // 3D quaternion slerp + perspective
        let mixed3D = try #require(
            TransformInterpolation.interpolate(
                from: "perspective(500px) rotateY(0deg)",
                to: "perspective(1000px) rotateY(90deg)",
                progress: 0.5
            )
        )
        #expect(!mixed3D.is2D)
        // Perspective at midpoint: lerp(-1/500, -1/1000, 0.5) = -0.0015; post-multiplied by rotateY(45deg) scales [2][3] by cos(45deg).
        #expect(abs(mixed3D.matrix[2][3] - (-0.0015 * cos(Double.pi / 4))) < 1e-6)
        #expect(mixed3D.cssText.hasPrefix("matrix3d("))

        // 3D prefix quaternion slerp + 3D tail decomposition (rotateX(90deg) scale3d(1,1,1) -> rotateY(90deg) translateZ(50px))
        let decomp3D = try #require(
            TransformInterpolation.interpolate(
                from: "rotateX(90deg) scale3d(1, 1, 1)",
                to: "rotateY(90deg) translateZ(50px)",
                progress: 0.5
            )
        )
        #expect(
            decomp3D.cssText
                == "matrix3d(0.666667, 0.333333, -0.666667, 0, 0.333333, 0.666667, 0.666667, 0, 0.666667, -0.666667, 0.333333, 0, 16.6667, -16.6667, 8.33333, 1)"
        )

        // 2D decomposition of mismatched skew primitives (skewX vs skewY, skew vs skewX)
        let skewXY = try #require(
            TransformInterpolation.interpolate(from: "skewX(30deg)", to: "skewY(30deg)", progress: 0.5)
        )
        #expect(skewXY.cssText == "matrix(1.04064, 0.278839, 0.278839, 1.04064, 0, 0)")

        let skewVsX = try #require(
            TransformInterpolation.interpolate(from: "skew(30deg, 0deg)", to: "skewX(60deg)", progress: 0.5)
        )
        #expect(skewVsX.cssText == "matrix(1, 0, 1.1547, 1, 0, 0)")

        // Zero-axis rotate3d & different-axis rotate slerp
        let zeroAxis = try #require(
            TransformInterpolation.interpolate(
                from: "rotate3d(0, 0, 0, 90deg)",
                to: "rotate3d(0, 0, 1, 90deg)",
                progress: 0.5
            )
        )
        #expect(zeroAxis.cssText == "matrix(0.707107, 0.707107, -0.707107, 0.707107, 0, 0)")

        let diffAxis = try #require(
            TransformInterpolation.interpolate(from: "rotateX(0deg)", to: "rotateY(180deg)", progress: 0.5)
        )
        #expect(diffAxis.cssText == "matrix3d(0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1)")

        // Individual transform properties (including 3D axis slerp on rotate)
        #expect(
            TransformInterpolation.interpolateTranslate(from: "none", to: "100px 50px", progress: 0.5)
                == "50px 25px"
        )
        #expect(
            TransformInterpolation.interpolateRotate(from: "none", to: "180deg", progress: 0.5) == "90deg"
        )
        #expect(
            TransformInterpolation.interpolateRotate(from: "x 90deg", to: "y 90deg", progress: 0.5)
                == "0.707107 0.707107 0 70.5288deg"
        )
        #expect(
            TransformInterpolation.interpolateScale(from: "none", to: "2 3", progress: 0.5) == "1.5 2"
        )

        // Premultiplied alpha mix + clip-path inset quad collapse
        #expect(
            CSSInterpolation.interpolate(
                property: "background-color",
                from: "rgba(255, 0, 0, 0.2)",
                to: "rgba(0, 0, 255, 0.8)",
                progress: 0.5
            ) == "rgba(51, 0, 204, 0.5)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "clip-path",
                from: "inset(0px 0px 0px 0px)",
                to: "inset(10px 20px 30px 40px round 10px)",
                progress: 0
            ) == "inset(0px)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "clip-path",
                from: "inset(0px 0px 0px 0px)",
                to: "inset(10px 20px 30px 40px round 10px)",
                progress: 0.5
            ) == "inset(5px 10px 15px 20px round 5px)"
        )

        // Elliptical round clip-path and drop-shadow filter round-trip cleanly with parser
        let elliptical = CSSInterpolation.interpolate(
            property: "clip-path",
            from: "inset(0px round 10px / 20px)",
            to: "inset(10px round 20px / 40px)",
            progress: 0.5
        )
        #expect(elliptical == "inset(5px round 15px / 30px)")
        #expect(StyleSheet.supports("clip-path: \(elliptical)"))

        // CSS Shapes 1 §3.4. Shapes of the same kind with matching parts mix their coordinates.
        for (from, to, middle) in [
            ("circle(10px)", "circle(20px)", "circle(15px)"),
            ("circle(10px)", "circle(20px at 0 0)", "circle(15px at 25% 25%)"),
            (
                "polygon(0 0, 10px 0, 0 100%)", "polygon(10px 0, 20px 0, 0 50%)",
                "polygon(5px 0px, 15px 0px, 0px 75%)"
            ),
            ("path('M0 0h10')", "path('M0 0H20')", "path(\"M 0 0 H 15\")"),
            ("rect(0 100% 100% 0)", "inset(10px)", "inset(5px)"),
            (
                "shape(from 0 0, line to 10px 0)", "shape(from 0 10px, line to 20px 0)",
                "shape(from 0px 5px, line to 15px 0px)"
            ),
        ] {
            let value = CSSInterpolation.interpolate(property: "clip-path", from: from, to: to, progress: 0.5)
            #expect(value == middle)
        }
        // Different numbers of points and different fill rules have no common form.
        for to in ["polygon(0 0, 1px 1px)", "polygon(evenodd, 0 0, 1px 1px, 2px 2px)", "circle(1px)"] {
            let from = "polygon(0 0, 0 0, 0 0)"
            #expect(!CSSInterpolation.canSmoothlyInterpolate(property: "clip-path", from: from, to: to))
            #expect(
                CSSInterpolation.interpolate(property: "clip-path", from: from, to: to, progress: 0.6) == to
            )
        }

        let filterMid = CSSInterpolation.interpolate(
            property: "filter",
            from: "blur(0px) drop-shadow(0px 0px 0px rgba(0, 0, 255, 0))",
            to: "blur(8px) drop-shadow(10px 20px 6px rgba(0, 0, 255, 1))",
            progress: 0.5
        )
        #expect(filterMid == "blur(4px) drop-shadow(rgba(0, 0, 255, 0.5) 5px 10px 3px)")
        #expect(StyleSheet.supports("filter: \(filterMid)"))
    }

    // MARK: - CSSOM CSSKeyframesRule & CSSKeyframeRule

    @Test func cssomParsesAndMutatesKeyframesRules() throws {
        let rules = StyleSheet.cssRules(
            in:
                "@keyframes spin { from { transform: rotate(0deg); } 50% { opacity: 0.5 !important; color: red; } to { transform: rotate(360deg); } }",
            viewportWidth: 800
        )
        let rule = try #require(rules.first)
        #expect(rule.kind == .keyframes)
        #expect(rule.kind.type == 7)
        #expect(rule.children.count == 3)
        #expect(rule.children[0].kind == .keyframe)
        #expect(rule.children[0].kind.type == 8)

        var kf = try #require(rule.keyframesRule)
        #expect(kf.name == "spin")
        #expect(kf.findRule("from")?.keyText == "0%")
        #expect(kf.findRule("0%")?.style.value(for: "transform") == "rotate(0deg)")
        // !important declarations dropped inside keyframe rules
        #expect(kf.findRule("50%")?.style.value(for: "opacity") == "")
        #expect(kf.findRule("50%")?.style.value(for: "color") == "red")

        // appendRule, findRule (last wins), deleteRule (removes last match)
        kf.appendRule("50% { color: blue; }")
        #expect(kf.findRule("50%")?.style.value(for: "color") == "blue")
        kf.deleteRule("50%")
        #expect(kf.findRule("50%")?.style.value(for: "color") == "red")
        #expect(kf.cssText.hasPrefix("@keyframes spin {"))
    }

    // MARK: - Edge-Case & Safety Regressions

    @Test func clampsLargeIntegerInterpolationAndPreservesColorOvershoot() {
        // Large integer endpoints clamp safely without trapping.
        #expect(
            CSSInterpolation.interpolate(property: "z-index", from: "0", to: "1e30", progress: 0.5)
                == String(Int32.max)
        )
        #expect(
            CSSInterpolation.interpolate(property: "z-index", from: "-1e30", to: "0", progress: 0.5)
                == String(Int32.min)
        )
        #expect(
            CSSInterpolation.interpolate(property: "z-index", from: "-1e308", to: "1e308", progress: 0.5)
                == "1e308"
        )
        #expect(
            CSSInterpolation.interpolate(property: "column-count", from: "1", to: "1e30", progress: 0.5)
                == String(Int32.max)
        )

        // Premultiplied sRGB overshoot unpremultiplies by unclamped alpha before clamping channels.
        #expect(
            CSSInterpolation.interpolate(
                property: "background-color",
                from: "rgba(100, 0, 0, 0.5)",
                to: "rgb(100, 0, 0)",
                progress: 1.5
            ) == "rgb(100, 0, 0)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "background-color",
                from: "rgba(255, 0, 0, 0.2)",
                to: "rgba(255, 0, 0, 0.8)",
                progress: -0.5
            ) == "rgba(0, 0, 0, 0)"
        )
    }

    @Test func transformEqualitySingularFallbacksOverflowAndRotateIdentitySafety() throws {
        // Quaternion slerp with opposite-sign / identity 360deg endpoints never emits NaN axis.
        #expect(
            TransformInterpolation.interpolateRotate(from: "x 360deg", to: "y 360deg", progress: 0.5)
                == "0deg"
        )
        #expect(
            TransformInterpolation.interpolateRotate(from: "x 0deg", to: "y 0deg", progress: 0.5) == "0deg"
        )

        // Structural transform list equality preserves unnormalized turns and distinguishes % from px.
        #expect(TransformInterpolation.listsEqual("none", "none"))
        #expect(!TransformInterpolation.listsEqual("rotate(0deg)", "rotate(360deg)"))
        #expect(!TransformInterpolation.listsEqual("translateX(0px)", "translateX(50%)"))
        #expect(TransformInterpolation.listsEqual("translateX(10px)", "translateX(10.0px)"))
        #expect(TransformInterpolation.listsEqual("rotate(0deg)", "rotate(0rad)"))
        #expect(TransformInterpolation.listsEqual("rotate(0deg)", "rotate(0turn)"))

        let transformTransition = CSSTransition(property: "transform", duration: 1, timing: .linear)
        #expect(transformTransition.start(from: "rotate(0deg)", to: "rotate(360deg)") != nil)
        #expect(transformTransition.start(from: "translateX(0px)", to: "translateX(50%)") != nil)
        #expect(transformTransition.start(from: "rotate(0deg)", to: "rotate(0rad)") == nil)

        // Singular matrix decomposition falls back discretely and reports !canSmoothlyInterpolate.
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "transform",
                from: "matrix(0, 0, 0, 0, 0, 0)",
                to: "matrix(1, 0, 0, 1, 0, 0)"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "transform",
                from: "scale(0)",
                to: "rotate(90deg)"
            )
        )
        #expect(
            CSSInterpolation.canSmoothlyInterpolate(
                property: "transform",
                from: "scale(0)",
                to: "scale(1)"
            )
        )

        // Overflowing 2D/3D matrices fail decomposition cleanly without producing NaN/Inf.
        let big2D = try #require(
            TransformInterpolation.interpolate(
                from: "matrix(1e308, 0, 0, 1e308, 0, 0)",
                to: "matrix(1, 0, 0, 1, 0, 0)",
                progress: 0.5
            )
        )
        #expect(big2D.usedDiscreteFallback)
        #expect(!big2D.cssText.lowercased().contains("nan"))
        #expect(!big2D.cssText.lowercased().contains("inf"))

        let big3D = try #require(
            TransformInterpolation.interpolate(
                from: "matrix3d(1e308, 0, 0, 0, 0, 1e308, 0, 0, 0, 0, 1e308, 0, 0, 0, 0, 1)",
                to: "rotateX(90deg)",
                progress: 0.5
            )
        )
        #expect(big3D.usedDiscreteFallback)
        #expect(!big3D.cssText.lowercased().contains("nan"))
        #expect(!big3D.cssText.lowercased().contains("inf"))

        // Negative overshoot on perspective clamps invDepth to <= 0.
        let overshotPersp = try #require(
            TransformInterpolation.interpolate(
                from: "perspective(none)",
                to: "perspective(500px)",
                progress: -0.5
            )
        )
        #expect(overshotPersp.matrix[2][3] <= 0)

        // Non-finite matrices sanitize back to identity.
        var nanMatrix = matrix_identity_double4x4
        nanMatrix[0][0] = .nan
        #expect(TransformInterpolation.matrixString(for: nanMatrix, is2D: true) == "matrix(1, 0, 0, 1, 0, 0)")
    }

    @Test func displayNoneAllowDiscreteAndNonLinearMathLengthChecks() throws {
        let sheet = StyleSheet(
            """
            .hiding {
                display: none;
                transition: display 1s linear allow-discrete, opacity 1s linear;
            }
            .hiding-normal {
                display: none;
                transition: display 1s linear;
            }
            """,
            viewportWidth: 800
        )
        let hidingStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "hiding"]))
        let displayTrans = try #require(sheet.cssTransition(for: "display", style: hidingStyle))
        #expect(displayTrans.allowDiscrete)
        #expect(displayTrans.duration == 1)
        #expect(sheet.cssTransition(for: "opacity", style: hidingStyle) == nil)
        let batch = sheet.cssTransitions(style: hidingStyle, properties: ["display", "opacity"])
        #expect(batch["display"] != nil)
        #expect(batch["opacity"] == nil)

        let normalStyle = sheet.style(for: Node(tag: "div", attributes: ["class": "hiding-normal"]))
        #expect(sheet.cssTransition(for: "display", style: normalStyle) == nil)
        #expect(sheet.cssTransitions(style: normalStyle, properties: ["display"]).isEmpty)

        // Non-linear CSS math functions with % are rejected by linear length-percent interpolation.
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "width",
                from: "min(50%, 500px)",
                to: "100px"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "width",
                from: "clamp(200px, 50%, 800px)",
                to: "400px"
            )
        )
        #expect(
            CSSInterpolation.canSmoothlyInterpolate(
                property: "width",
                from: "calc(50% + 10px)",
                to: "100px"
            )
        )
        #expect(
            CSSInterpolation.canSmoothlyInterpolate(
                property: "width",
                from: "min(100px, 200px)",
                to: "200px"
            )
        )
    }

    @Test func zeroDurationInfiniteIterationsPositionsTimingAndImportantRules() throws {
        // Zero duration + infinite iterations with alternate-reverse avoids NaN and stays reversed.
        #expect(AnimationDirection.alternateReverse.isReversed(iteration: .infinity))
        #expect(!AnimationDirection.alternate.isReversed(iteration: .infinity))

        let zeroInf = CSSAnimationEffect(
            name: "zeroInf",
            properties: [
                "opacity": [
                    CSSKeyframeStop(offset: 0, value: "0"),
                    CSSKeyframeStop(offset: 1, value: "1"),
                ]
            ],
            duration: 0,
            iterations: .infinity,
            direction: .alternateReverse,
            fill: .forwards
        )
        let sample = zeroInf.timingSample(elapsed: 0)
        #expect(sample.phase == .after)
        #expect(sample.iterationProgress == 0)
        #expect(zeroInf.sampleProperty("opacity", elapsed: 0, underlying: "0.5").value == "0")
        let iterElapsed = zeroInf.iterationEventElapsedTime(iteration: .infinity)
        #expect(iterElapsed.isFinite && iterElapsed == 0)

        // Position edge-offset with leading `center` and 4-token transform-origin rejection.
        #expect(
            CSSInterpolation.interpolate(
                property: "background-position",
                from: "center left 10px",
                to: "left 30px center",
                progress: 0.5
            ) == "20px 50%"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "background-position",
                from: "center top 10px",
                to: "center top 30px",
                progress: 0.5
            ) == "50% 20px"
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "transform-origin",
                from: "left 10px top 20px",
                to: "50% 50%"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "transform-origin",
                from: "left top 0px",
                to: "right bottom 20px",
                progress: 0.5
            ) == "50% 50% 10px"
        )

        // Invalid comma-list animation-timing-function does not clobber prior easing; `initial` resolves to `.ease`.
        // `flex: 2 !important` suppresses animated flex longhands.
        let sheet = StyleSheet(
            """
            @keyframes timingAndFlex {
                0% {
                    animation-timing-function: linear;
                    animation-timing-function: ease-in, ease-out;
                    opacity: 0;
                    flex: 1;
                }
                50% {
                    animation-timing-function: initial;
                    opacity: 0.5;
                }
                to {
                    opacity: 1;
                    flex: 3;
                }
            }
            .box {
                animation: timingAndFlex 2s linear;
                flex: 2 !important;
            }
            """,
            viewportWidth: 800
        )
        let node = Node(tag: "div", attributes: ["class": "box"])
        let style = sheet.style(for: node)
        let (rules, important) = sheet.cssAnimations(for: node, style: style)
        let effect = try #require(rules.first)
        let opacityStops = try #require(effect.properties["opacity"])
        #expect(opacityStops[0].timing == .linear)
        #expect(opacityStops[1].timing == .ease)
        #expect(important.contains("flex-grow"))
        #expect(important.contains("flex-shrink"))
        #expect(important.contains("flex-basis"))
        #expect(!important.contains("opacity"))

        // Keyframe inlineStyle strips !important declarations.
        let keyframeStyle = StyleSheet.inlineStyle("opacity: 0.5 !important; color: red;", in: .keyframe)
        #expect(keyframeStyle.value(for: "opacity") == "")
        #expect(keyframeStyle.value(for: "color") == "red")

        // CSSKeyframesRule safely serializes special/keyword/empty names as quoted CSS strings.
        #expect(CSSKeyframesRule(name: "my anim").cssText == "@keyframes \"my anim\" { }")
        #expect(CSSKeyframesRule(name: "none").cssText == "@keyframes \"none\" { }")
        #expect(CSSKeyframesRule(name: "initial").cssText == "@keyframes \"initial\" { }")
        #expect(CSSKeyframesRule(name: "").cssText == "@keyframes \"\" { }")
        #expect(CSSKeyframesRule(name: "a\"b\\c").cssText == "@keyframes \"a\\\"b\\\\c\" { }")
        let injected = CSSKeyframesRule(name: "x} body { color: red } @keyframes y{")
        #expect(injected.cssText == "@keyframes \"x} body { color: red } @keyframes y{\" { }")
        let roundTrip = StyleSheet.cssRules(
            in: CSSKeyframesRule(name: "my anim", body: "from { opacity: 0; }").cssText,
            viewportWidth: 800
        )
        #expect(roundTrip.count == 1)
        #expect(roundTrip.first?.keyframesRule?.name == "my anim")
    }

    @Test func animationCompositionValidationCyclingAndValues() throws {
        #expect(StyleSheet.supports("animation-composition: replace"))
        #expect(StyleSheet.supports("animation-composition: add"))
        #expect(StyleSheet.supports("animation-composition: accumulate"))
        #expect(StyleSheet.supports("animation-composition: REPLACE, Add, accumulate"))
        #expect(!StyleSheet.supports("animation-composition: multiply"))
        #expect(!StyleSheet.supports("animation-composition: add replace"))
        #expect(!StyleSheet.supports("animation-composition: add,"))
        #expect(
            CSSParser.normalizedValue("ADD, Accumulate", for: "animation-composition") == "add, accumulate"
        )

        // Composition cycles across animation names. A keyframe can override its own endpoint.
        let sheet = StyleSheet(
            """
            @keyframes a {
                from { opacity: 0.2; animation-composition: replace; }
                to { opacity: 0.2; }
            }
            @keyframes b { from { opacity: 0.3; } to { opacity: 0.3; } }
            @keyframes c { from { opacity: 0.1; } to { opacity: 0.1; } }
            .box {
                animation-composition: add, accumulate;
                animation: a 1s linear, b 1s linear, c 1s linear;
            }
            """,
            viewportWidth: 800
        )
        let node = Node(tag: "div", attributes: ["class": "box"])
        let style = sheet.style(for: node)
        #expect(style["animation-composition"] == "add, accumulate")
        let (rules, _) = sheet.cssAnimations(for: node, style: style)
        #expect(rules.map(\.composition) == [.add, .accumulate, .add])
        let first = try #require(rules.first)
        #expect(first.sampleProperty("opacity", elapsed: 0.5, underlying: "0.4").value == "0.4")
        #expect(first.sampleOpacity(elapsed: 0.5, underlying: 0.4).opacity == 0.4)

        // Combine each endpoint before extrapolation so the intermediate effect is never clamped early.
        let size = CSSAnimationEffect(
            name: "size",
            properties: [
                "background-size": [
                    CSSKeyframeStop(offset: 0, value: "200px 50px"),
                    CSSKeyframeStop(offset: 1, value: "60px 30px"),
                ]
            ],
            duration: 1,
            timing: .linear,
            effectTiming: try #require(TimingFunction.parse("linear(0, 1.5 50%, 1)")),
            composition: .add
        )
        #expect(
            size.sampleProperty("background-size", elapsed: 0.5, underlying: "40px 15px").value == "30px 35px"
        )

        // Numbers, lengths/percentages, and colors.
        #expect(
            CSSInterpolation.composite(
                property: "opacity",
                underlying: "0.4",
                effect: "0.5",
                operation: .add
            ) == "0.9"
        )
        #expect(
            CSSInterpolation.composite(
                property: "opacity",
                underlying: "0.7",
                effect: "0.6",
                operation: .accumulate
            ) == "1"
        )
        #expect(
            CSSInterpolation.composite(
                property: "z-index",
                underlying: "2",
                effect: "3",
                operation: .add
            ) == "5"
        )
        #expect(
            CSSInterpolation.composite(
                property: "margin-left",
                underlying: "10px",
                effect: "20px",
                operation: .add
            ) == "30px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "margin-left",
                underlying: "10%",
                effect: "15px",
                operation: .accumulate
            ) == "calc(10% + 15px)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "color",
                underlying: "rgb(100, 0, 0)",
                effect: "rgb(50, 120, 0)",
                operation: .add
            ) == "rgb(150, 120, 0)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "color",
                underlying: "rgba(255, 0, 0, 0.5)",
                effect: "rgba(0, 0, 255, 0.5)",
                operation: .add
            ) == "rgb(128, 0, 128)"
        )

        // Transforms: add concatenates; accumulate merges matching functions pairwise.
        #expect(
            CSSInterpolation.composite(
                property: "transform",
                underlying: "translateX(10px)",
                effect: "rotate(45deg)",
                operation: .add
            ) == "translate(10px, 0px) rotate(45deg)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "transform",
                underlying: "translateX(10px) rotate(10deg)",
                effect: "translateX(20px) rotate(20deg)",
                operation: .accumulate
            ) == "translate(30px, 0px) rotate(30deg)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "transform",
                underlying: "scale(2)",
                effect: "scale(3)",
                operation: .add
            ) == "scale(2, 2) scale(3, 3)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "transform",
                underlying: "scale(2)",
                effect: "scale(3)",
                operation: .accumulate
            ) == "scale(4, 4)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "transform",
                underlying: "translateX(10px)",
                effect: "rotate(30deg)",
                operation: .accumulate
            ) == "translate(10px, 0px) rotate(30deg)"
        )

        // Individual transform properties.
        #expect(
            CSSInterpolation.composite(
                property: "scale",
                underlying: "2",
                effect: "3",
                operation: .add
            ) == "6"
        )
        #expect(
            CSSInterpolation.composite(
                property: "scale",
                underlying: "2",
                effect: "3",
                operation: .accumulate
            ) == "4"
        )

        // Shadows and filters.
        #expect(
            CSSInterpolation.composite(
                property: "box-shadow",
                underlying: "rgb(255, 0, 0) 2px 4px 0px 0px",
                effect: "rgb(0, 0, 255) 1px 2px 3px 0px",
                operation: .accumulate
            ) == "rgb(255, 0, 255) 3px 6px 3px 0px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "box-shadow",
                underlying: "rgb(255, 0, 0) 2px 4px 0px 0px",
                effect: "rgb(0, 0, 255) 1px 2px 3px 0px inset",
                operation: .accumulate
            ) == "rgb(255, 0, 0) 2px 4px 0px 0px, rgb(0, 0, 255) 1px 2px 3px 0px inset"
        )
        #expect(
            CSSInterpolation.composite(
                property: "filter",
                underlying: "brightness(1.5) blur(2px)",
                effect: "brightness(1.2) blur(3px)",
                operation: .accumulate
            ) == "brightness(1.7) blur(5px)"
        )

        // Discrete properties fall back to replace.
        #expect(
            CSSInterpolation.composite(
                property: "visibility",
                underlying: "visible",
                effect: "hidden",
                operation: .add
            ) == "hidden"
        )
        #expect(
            CSSInterpolation.composite(
                property: "text-align",
                underlying: "left",
                effect: "right",
                operation: .accumulate
            ) == "right"
        )
    }

    // MARK: - Grid Track List Interpolation (CSS Grid 2 §7.2)

    @Test func gridTemplateTracksInterpolateCompatibleListsAndClampNegativeOvershoot() {
        let context = CSSInterpolationContext(fontSize: 16, rootFontSize: 16)
        for property in ["grid-template-rows", "grid-template-columns"] {
            #expect(CSSInterpolation.kind(for: property) == .continuous)
            #expect(CSSInterpolation.initialValue(for: property) == "none")
        }

        // fr accordion interpolation (0fr -> 1fr) and multi-track lists.
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-rows",
                from: "0fr",
                to: "1fr",
                progress: 0.5,
                context: context
            ) == "0.5fr"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "0fr 100px",
                to: "1fr 200px",
                progress: 0.25,
                context: context
            ) == "0.25fr 125px"
        )

        // Length, percentage, and calc() interpolation.
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "100px",
                to: "50%",
                progress: 0.5,
                context: context
            ) == "calc(25% + 50px)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "calc(10% + 20px)",
                to: "calc(50% + 60px)",
                progress: 0.5,
                context: context
            ) == "calc(30% + 40px)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "1em 20%",
                to: "48px 60%",
                progress: 0.5,
                context: context
            ) == "32px 40%"
        )

        // minmax() with matching keywords and flexible max.
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "minmax(100px, 1fr) minmax(min-content, 1fr)",
                to: "minmax(200px, 3fr) minmax(min-content, 2fr)",
                progress: 0.5,
                context: context
            ) == "minmax(150px, 2fr) minmax(min-content, 1.5fr)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "fit-content(100px)",
                to: "fit-content(300px)",
                progress: 0.5,
                context: context
            ) == "fit-content(200px)"
        )

        // Fixed integer repeat() expansion and adjacent line-name merging.
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "repeat(2, [a] 100px [b])",
                to: "200px 300px",
                progress: 0.25,
                context: context
            ) == "[a] 125px [b a] 150px [b]"
        )

        // Named grid lines preserved when identical, flipped at 50% when differing.
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "[start] 100px [mid] 1fr [end]",
                to: "[start] 200px [mid] 2fr [end]",
                progress: 0.5,
                context: context
            ) == "[start] 150px [mid] 1.5fr [end]"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "[a] 100px [b]",
                to: "[x] 200px [y]",
                progress: 0.49,
                context: context
            ) == "[a] 149px [b]"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "[a] 100px [b]",
                to: "[x] 200px [y]",
                progress: 0.5,
                context: context
            ) == "[x] 150px [y]"
        )

        // Negative overshoot clamps track lengths, percentages, and fr to 0.
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-rows",
                from: "0fr 10px 0%",
                to: "1fr 50px 100%",
                progress: -0.5,
                context: context
            ) == "0fr 0px 0%"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "grid-template-columns",
                from: "minmax(10px, 1fr)",
                to: "minmax(50px, 3fr)",
                progress: -0.5,
                context: context
            ) == "minmax(0px, 0fr)"
        )
    }

    @Test func gridTemplateTracksFallBackDiscretelyAndCompareSemantically() {
        let context = CSSInterpolationContext(fontSize: 16, rootFontSize: 16)
        let discretePairs: [(String, String)] = [
            ("none", "100px 1fr"),
            ("subgrid", "100px 1fr"),
            ("100px", "100px 200px"),
            ("1fr", "100px"),
            ("auto", "100px"),
            ("fit-content(100px)", "100px"),
            ("minmax(min-content, 1fr)", "minmax(max-content, 1fr)"),
            ("minmax(100px, 200px)", "minmax(100px, 1fr)"),
            ("repeat(auto-fill, 100px)", "repeat(auto-fill, 200px)"),
            ("-50%", "50%"),
            ("fit-content(-50%)", "fit-content(50%)"),
            ("repeat(1000000, 10px)", "repeat(1000000, 20px)"),
        ]
        for (from, to) in discretePairs {
            #expect(
                !CSSInterpolation.canSmoothlyInterpolate(
                    property: "grid-template-columns",
                    from: from,
                    to: to,
                    context: context
                )
            )
            #expect(
                CSSInterpolation.interpolate(
                    property: "grid-template-columns",
                    from: from,
                    to: to,
                    progress: 0.49,
                    context: context
                ) == from
            )
            #expect(
                CSSInterpolation.interpolate(
                    property: "grid-template-columns",
                    from: from,
                    to: to,
                    progress: 0.5,
                    context: context
                ) == to
            )
        }

        // Semantic equality.
        #expect(
            CSSInterpolation.valuesEqual(
                property: "grid-template-columns",
                "1em 1.0fr",
                "16px 1fr",
                context: context
            )
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "grid-template-columns",
                "repeat(2, 100px)",
                "100px 100px",
                context: context
            )
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "grid-template-columns",
                "minmax(0px, 1fr)",
                "minmax(0, 1.0fr)",
                context: context
            )
        )
        #expect(
            !CSSInterpolation.valuesEqual(
                property: "grid-template-columns",
                "[a] 100px",
                "100px",
                context: context
            )
        )
        #expect(
            !CSSInterpolation.valuesEqual(
                property: "grid-template-columns",
                "100px",
                "1fr",
                context: context
            )
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "grid-template-rows",
                "NONE",
                "none",
                context: context
            )
        )

        // Matching flexible tracks add their flex factors.
        #expect(
            CSSInterpolation.composite(
                property: "grid-template-rows",
                underlying: "1fr",
                effect: "2fr",
                operation: .add,
                context: context
            ) == "3fr"
        )
    }

    @Test("scroll-timeline, animation-timeline, and animation-range parse and validate")
    func scrollDrivenAnimationProperties() throws {
        // Valid declarations.
        #expect(CSSPropertyValue.normalized("scroll()", for: "animation-timeline") == "scroll()")
        #expect(
            CSSPropertyValue.normalized("scroll(root block)", for: "animation-timeline") == "scroll(root)"
        )
        #expect(
            CSSPropertyValue.normalized("scroll(y self)", for: "animation-timeline") == "scroll(self y)"
        )
        #expect(CSSPropertyValue.normalized("--scroller", for: "animation-timeline") == "--scroller")
        #expect(CSSPropertyValue.normalized("none", for: "animation-timeline") == "none")
        #expect(CSSPropertyValue.normalized("auto", for: "animation-timeline") == "auto")
        #expect(CSSPropertyValue.normalized("20% 80%", for: "animation-range") == "20% 80%")
        #expect(CSSPropertyValue.normalized("normal", for: "animation-range") == "normal")
        #expect(CSSPropertyValue.normalized("--bar y", for: "scroll-timeline") == "--bar y")
        #expect(CSSPropertyValue.normalized("--bar block", for: "scroll-timeline") == "--bar")

        // Invalid declarations rejected.
        #expect(CSSPropertyValue.normalized("scroll(bogus)", for: "animation-timeline") == nil)
        #expect(CSSPropertyValue.normalized("scroll(root self)", for: "animation-timeline") == nil)
        #expect(CSSPropertyValue.normalized("not-dashed", for: "animation-timeline") == nil)
        #expect(CSSPropertyValue.normalized("not-dashed", for: "scroll-timeline-name") == nil)
        #expect(CSSPropertyValue.normalized("diagonal", for: "scroll-timeline-axis") == nil)
        #expect(CSSPropertyValue.normalized("10% 20% 30%", for: "animation-range") == nil)

        // Shorthand expansion and CSSAnimationEffect population.
        let sheet = StyleSheet(
            """
            @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
            .scroller { scroll-timeline: --deck y; }
            .card {
                animation: fade 1s linear;
                animation-timeline: --deck;
                animation-range: 25% 75%;
            }
            """,
            viewportWidth: 400
        )
        let scroller = Node(tag: "div", attributes: ["class": "scroller"])
        let scrollerStyle = sheet.style(for: scroller)
        #expect(scrollerStyle["scroll-timeline-name"] == "--deck")
        #expect(scrollerStyle["scroll-timeline-axis"] == "y")

        let card = Node(tag: "div", attributes: ["class": "card"])
        let cardStyle = sheet.style(for: card)
        #expect(cardStyle["animation-timeline"] == "--deck")
        #expect(cardStyle["animation-range-start"] == "25%")
        #expect(cardStyle["animation-range-end"] == "75%")

        let (effects, _) = sheet.cssAnimations(for: card, style: cardStyle, parentStyle: [:])
        let effect = try #require(effects.first)
        #expect(effect.timeline == .named("--deck"))
        #expect(effect.range == AnimationRange(start: .percentage(0.25), end: .percentage(0.75)))
        #expect(effect.range.progress(scrollOffset: 25, maxScroll: 100) == 0)
        #expect(effect.range.progress(scrollOffset: 50, maxScroll: 100) == 0.5)
        #expect(effect.range.progress(scrollOffset: 75, maxScroll: 100) == 1)
    }

    @Test("view-timeline, view(), and named view ranges parse, validate, and evaluate")
    func viewTimelinePropertiesAndRanges() throws {
        // view() function normalization.
        #expect(CSSPropertyValue.normalized("view()", for: "animation-timeline") == "view()")
        #expect(CSSPropertyValue.normalized("view(block)", for: "animation-timeline") == "view()")
        #expect(CSSPropertyValue.normalized("view(inline)", for: "animation-timeline") == "view(inline)")
        #expect(CSSPropertyValue.normalized("view(x 20px)", for: "animation-timeline") == "view(x 20px)")
        #expect(
            CSSPropertyValue.normalized("view(10% 20% y)", for: "animation-timeline") == "view(y 10% 20%)"
        )
        #expect(CSSPropertyValue.normalized("view(20px 20px)", for: "animation-timeline") == "view(20px)")
        #expect(CSSPropertyValue.normalized("view(bogus)", for: "animation-timeline") == nil)
        #expect(CSSPropertyValue.normalized("view(20px x 40px)", for: "animation-timeline") == nil)
        #expect(CSSPropertyValue.normalized("view(x y)", for: "animation-timeline") == nil)

        // view-timeline shorthand and longhands.
        #expect(CSSPropertyValue.normalized("--reveal", for: "view-timeline") == "--reveal")
        #expect(
            CSSPropertyValue.normalized("--reveal y 10% 20%", for: "view-timeline")
                == "--reveal y 10% 20%"
        )
        #expect(
            CSSPropertyValue.normalized("--reveal block auto", for: "view-timeline") == "--reveal"
        )
        #expect(CSSPropertyValue.normalized("not-dashed", for: "view-timeline-name") == nil)
        #expect(CSSPropertyValue.normalized("diagonal", for: "view-timeline-axis") == nil)
        #expect(CSSPropertyValue.normalized("10px 20px 30px", for: "view-timeline-inset") == nil)
        #expect(CSSPropertyValue.normalized("10px 10px", for: "view-timeline-inset") == "10px")

        // Named animation-range expansion and validation.
        #expect(CSSPropertyValue.normalized("entry", for: "animation-range") == "entry 0% entry 100%")
        #expect(
            CSSPropertyValue.normalized("entry exit", for: "animation-range") == "entry 0% exit 100%"
        )
        #expect(
            CSSPropertyValue.normalized("entry 25% exit 75%", for: "animation-range")
                == "entry 25% exit 75%"
        )
        #expect(
            CSSPropertyValue.normalized("contain", for: "animation-range") == "contain 0% contain 100%"
        )
        #expect(
            CSSPropertyValue.normalized("entry-crossing 0% exit-crossing 100%", for: "animation-range")
                == "entry-crossing 0% exit-crossing 100%"
        )
        #expect(CSSPropertyValue.normalized("bogus 0%", for: "animation-range") == nil)

        let mixed = try #require(
            ScrollTimeline.expandAnimationRange("entry calc(20% + 1em) exit calc(100% - 10px)")
        )
        let range = try AnimationRange(
            start: #require(ScrollTimeline.parseRangeEdge(mixed.starts)),
            end: #require(ScrollTimeline.parseRangeEdge(mixed.ends, isEnd: true))
        )
        // Entry spans 300..400 and exit spans 500..600, so the active interval is 330..590.
        let sample = ViewTimelineMetrics(
            subjectStart: 500,
            subjectSize: 100,
            scrollportSize: 200,
            scrollOffset: 460
        )
        #expect(range.viewProgress(metrics: sample, lengths: CSSLength(fontSize: 10, viewport: .zero)) == 0.5)
        #expect(ScrollTimeline.parseRangeEdge("entry calc(20% + 1deg)") == nil)
        #expect(ScrollTimeline.parseRangeEdge("calc(2 + 3)") == nil)

        let calculated = try #require(
            ScrollTimeline.parseAnimationTimeline("view(y calc(10% + 1em) calc(20% - 5px))")
        )
        guard case .view(_, let inset) = calculated else {
            Issue.record("Expected a view timeline")
            return
        }
        let insetLengths = CSSLength(fontSize: 12, viewport: .zero)
        #expect(inset.start.resolve(scrollportSize: 200, lengths: insetLengths) == 32)
        #expect(inset.end.resolve(scrollportSize: 200, lengths: insetLengths) == 35)
        #expect(ScrollTimeline.parseAnimationTimeline(ScrollTimeline.serialize(calculated)) == calculated)
        #expect(ScrollTimeline.parseInset("calc(5% + 1s)") == nil)

        // Shorthand expansion + named range math (V=200, S=100, S_0=500, no inset):
        // cover=[300,600], contain=[400,500], entry=[300,400], exit=[500,600].
        let sheet = StyleSheet(
            """
            @keyframes fade { from { opacity: 0 } to { opacity: 1 } }
            .subject { view-timeline: --card y 20px 40px; }
            .anon {
                animation: fade 1s linear;
                animation-timeline: view(y 10px);
                animation-range: entry exit;
            }
            """,
            viewportWidth: 400
        )
        let subject = Node(tag: "div", attributes: ["class": "subject"])
        let subjectStyle = sheet.style(for: subject)
        #expect(subjectStyle["view-timeline-name"] == "--card")
        #expect(subjectStyle["view-timeline-axis"] == "y")
        #expect(subjectStyle["view-timeline-inset"] == "20px 40px")

        let anon = Node(tag: "div", attributes: ["class": "anon"])
        let anonStyle = sheet.style(for: anon)
        #expect(anonStyle["animation-timeline"] == "view(y 10px)")
        #expect(anonStyle["animation-range-start"] == "entry 0%")
        #expect(anonStyle["animation-range-end"] == "exit 100%")

        let (effects, _) = sheet.cssAnimations(for: anon, style: anonStyle, parentStyle: [:])
        let effect = try #require(effects.first)
        #expect(
            effect.timeline
                == .view(
                    axis: .y,
                    inset: ViewTimelineInset(start: .length(10, "px"), end: .length(10, "px"))
                )
        )

        let metrics = ViewTimelineMetrics(subjectStart: 500, subjectSize: 100, scrollportSize: 200)
        #expect(
            AnimationRange.normal.viewProgress(
                metrics: ViewTimelineMetrics(
                    subjectStart: 500,
                    subjectSize: 100,
                    scrollportSize: 200,
                    scrollOffset: 300
                )
            ) == 0
        )
        #expect(
            AnimationRange.normal.viewProgress(
                metrics: ViewTimelineMetrics(
                    subjectStart: 500,
                    subjectSize: 100,
                    scrollportSize: 200,
                    scrollOffset: 450
                )
            ) == 0.5
        )
        #expect(
            AnimationRange.normal.viewProgress(
                metrics: ViewTimelineMetrics(
                    subjectStart: 500,
                    subjectSize: 100,
                    scrollportSize: 200,
                    scrollOffset: 600
                )
            ) == 1
        )

        let contain = AnimationRange(
            start: .named(.contain, offset: .percentage(0)),
            end: .named(.contain, offset: .percentage(1))
        )
        #expect(
            contain.viewProgress(
                metrics: ViewTimelineMetrics(
                    subjectStart: 500,
                    subjectSize: 100,
                    scrollportSize: 200,
                    scrollOffset: 400
                )
            ) == 0
        )
        #expect(
            contain.viewProgress(
                metrics: ViewTimelineMetrics(
                    subjectStart: 500,
                    subjectSize: 100,
                    scrollportSize: 200,
                    scrollOffset: 450
                )
            ) == 0.5
        )
        #expect(
            contain.viewProgress(
                metrics: ViewTimelineMetrics(
                    subjectStart: 500,
                    subjectSize: 100,
                    scrollportSize: 200,
                    scrollOffset: 500
                )
            ) == 1
        )

        // Subject taller than scrollport (S=300 > V=200): contain=[500,600], entry=[300,500], exit=[600,800].
        let tallEntry = metrics.bounds(for: .entry)
        #expect(tallEntry.start == 300 && tallEntry.end == 400)
        let tallMetrics = ViewTimelineMetrics(subjectStart: 500, subjectSize: 300, scrollportSize: 200)
        #expect(tallMetrics.bounds(for: .contain) == (500, 600))
        #expect(tallMetrics.bounds(for: .entry) == (300, 500))
        #expect(tallMetrics.bounds(for: .exit) == (600, 800))

        // Degenerate zero-span range never produces NaN.
        let degenerate = ViewTimelineMetrics(
            subjectStart: 100,
            subjectSize: 0,
            scrollportSize: 0,
            scrollOffset: 100
        )
        #expect(contain.viewProgress(metrics: degenerate) == 1)

        // The subject enters through the end edge and leaves through the start edge.
        let asymmetric = ViewTimelineMetrics(
            subjectStart: 240,
            subjectSize: 80,
            scrollportSize: 160,
            insetStart: 40,
            insetEnd: 10
        )
        #expect(asymmetric.cover == (90, 280))
        #expect(asymmetric.bounds(for: .entry) == (90, 170))
        #expect(asymmetric.bounds(for: .exit) == (200, 280))

        // Named range edge resolved against maxScroll does not double-add maxScroll.
        let lengths = CSSLength(fontSize: 16, viewport: .zero)
        #expect(
            AnimationRangeEdge.named(.cover, offset: .percentage(1))
                .resolve(maxScroll: 100, lengths: lengths, isEnd: true) == 100
        )
    }

    @Test func motionPathAndStrokeDashoffsetInterpolateContinuouslyWithDiscreteFallbacks() {
        // offset-distance: lengths, percentages, and negative values.
        #expect(CSSInterpolation.kind(for: "offset-distance") == .continuous)
        #expect(
            CSSInterpolation.interpolate(property: "offset-distance", from: "0%", to: "100%", progress: 0.5)
                == "50%"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-distance",
                from: "-20px",
                to: "60px",
                progress: 0.25
            )
                == "0px"
        )
        #expect(CSSInterpolation.initialValue(for: "offset-distance") == "0px")

        // offset-rotate: matching auto/reverse or fixed angles interpolate; mismatched forms fall back discretely.
        #expect(CSSInterpolation.kind(for: "offset-rotate") == .continuous)
        #expect(
            CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-rotate",
                from: "auto",
                to: "reverse"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-rotate",
                from: "auto",
                to: "reverse",
                progress: 0.5
            )
                == "auto 90deg"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-rotate",
                from: "auto 30deg",
                to: "reverse 30deg",
                progress: 0.5
            ) == "auto 120deg"
        )
        #expect(
            CSSInterpolation.interpolate(property: "offset-rotate", from: "0deg", to: "180deg", progress: 0.5)
                == "90deg"
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(property: "offset-rotate", from: "auto", to: "90deg")
        )
        #expect(
            CSSInterpolation.interpolate(property: "offset-rotate", from: "auto", to: "90deg", progress: 0.25)
                == "auto"
        )
        #expect(
            CSSInterpolation.interpolate(property: "offset-rotate", from: "auto", to: "90deg", progress: 0.75)
                == "90deg"
        )
        #expect(CSSInterpolation.valuesEqual(property: "offset-rotate", "reverse", "auto 180deg"))

        // offset-anchor & offset-position: position pairs interpolate; auto/normal fall back discretely.
        #expect(CSSInterpolation.kind(for: "offset-anchor") == .continuous)
        #expect(CSSInterpolation.kind(for: "offset-position") == .continuous)
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-anchor",
                from: "left top",
                to: "right bottom",
                progress: 0.5
            ) == "50% 50%"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-position",
                from: "10px 20%",
                to: "50px 60%",
                progress: 0.5
            ) == "30px 40%"
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(property: "offset-anchor", from: "auto", to: "50% 50%")
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-position",
                from: "normal",
                to: "50% 50%"
            )
        )

        // stroke-dashoffset: supports unitless numbers, lengths, and percentages.
        #expect(CSSInterpolation.kind(for: "stroke-dashoffset") == .continuous)
        #expect(
            CSSInterpolation.interpolate(property: "stroke-dashoffset", from: "10", to: "30", progress: 0.5)
                == "20px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dashoffset",
                from: "10",
                to: "30px",
                progress: 0.25
            )
                == "15px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dashoffset",
                from: "0%",
                to: "100%",
                progress: 0.5
            ) == "50%"
        )
        #expect(CSSInterpolation.valuesEqual(property: "stroke-dashoffset", "12", "12px"))
    }

    @Test("stroke-dasharray, border-spacing, text-emphasis-color, and SVG geometry properties interpolate")
    func strokeDasharrayBorderSpacingTextEmphasisAndSVGGeometry() {
        // stroke-dasharray: repeatable-list LCM interpolation; `none` and empty fall back discretely.
        #expect(CSSInterpolation.kind(for: "stroke-dasharray") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "stroke-dasharray") == "none")
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dasharray",
                from: "10 20",
                to: "30px, 60px",
                progress: 0.5
            ) == "20px, 40px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dasharray",
                from: "0 5",
                to: "15 20 25",
                progress: 0.2
            ) == "3px, 8px, 5px, 7px, 4px, 9px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dasharray",
                from: "0%",
                to: "100% 50%",
                progress: 0.5
            ) == "50%, 25%"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dasharray",
                from: "10px",
                to: "20px",
                progress: -2.0
            ) == "0px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "stroke-dasharray",
                underlying: "10px",
                effect: "5px 15px",
                operation: .add
            ) == "15px, 25px"
        )
        #expect(CSSInterpolation.valuesEqual(property: "stroke-dasharray", "10 20", "10px, 20px"))
        #expect(CSSInterpolation.valuesEqual(property: "stroke-dasharray", "10", "10px, 10px"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "stroke-dasharray",
                from: "none",
                to: "10px 20px"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dasharray",
                from: "none",
                to: "10px 20px",
                progress: 0.25
            ) == "none"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "stroke-dasharray",
                from: "none",
                to: "10px 20px",
                progress: 0.75
            ) == "10px 20px"
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(property: "stroke-dasharray", from: "", to: "10px")
        )

        // border-spacing: 1-or-2 non-negative lengths (percentages rejected).
        #expect(CSSInterpolation.kind(for: "border-spacing") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "border-spacing") == "0px")
        #expect(
            CSSInterpolation.interpolate(
                property: "border-spacing",
                from: "4px",
                to: "12px 20px",
                progress: 0.5
            ) == "8px 12px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "border-spacing",
                from: "4px 4px",
                to: "12px",
                progress: 0.5
            ) == "8px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "border-spacing",
                underlying: "4px 6px",
                effect: "2px",
                operation: .add
            ) == "6px 8px"
        )
        #expect(CSSInterpolation.valuesEqual(property: "border-spacing", "10px", "10px 10px"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(property: "border-spacing", from: "10%", to: "20%")
        )

        // text-emphasis-color: continuous color interpolation with initial `currentcolor`.
        #expect(CSSInterpolation.kind(for: "text-emphasis-color") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "text-emphasis-color") == "currentcolor")
        #expect(
            CSSInterpolation.interpolate(
                property: "text-emphasis-color",
                from: "rgb(0, 0, 0)",
                to: "rgb(200, 100, 50)",
                progress: 0.5
            ) == "rgb(100, 50, 25)"
        )

        // SVG geometry properties: cx/cy/x/y signed <length-percentage>; r/rx/ry non-negative (`auto` discrete).
        for signedProp in ["cx", "cy", "x", "y"] {
            #expect(CSSInterpolation.kind(for: signedProp) == .continuous)
            #expect(CSSInterpolation.initialValue(for: signedProp) == "0px")
            #expect(
                CSSInterpolation.interpolate(property: signedProp, from: "-10px", to: "30px", progress: 0.5)
                    == "10px"
            )
            #expect(
                CSSInterpolation.interpolate(property: signedProp, from: "0%", to: "50%", progress: 0.5)
                    == "25%"
            )
            #expect(CSSInterpolation.valuesEqual(property: signedProp, "12", "12px"))
        }
        for radiusProp in ["r", "rx", "ry"] {
            #expect(CSSInterpolation.kind(for: radiusProp) == .continuous)
            #expect(
                CSSInterpolation.interpolate(property: radiusProp, from: "10px", to: "50px", progress: 0.25)
                    == "20px"
            )
            #expect(
                CSSInterpolation.interpolate(property: radiusProp, from: "10px", to: "20px", progress: -2.0)
                    == "0px"
            )
        }
        #expect(CSSInterpolation.initialValue(for: "r") == "0px")
        #expect(CSSInterpolation.initialValue(for: "rx") == "auto")
        #expect(CSSInterpolation.initialValue(for: "ry") == "auto")
        #expect(!CSSInterpolation.canSmoothlyInterpolate(property: "rx", from: "auto", to: "10px"))
        #expect(
            CSSInterpolation.interpolate(property: "rx", from: "auto", to: "10px", progress: 0.25) == "auto"
        )
        #expect(
            CSSInterpolation.interpolate(property: "rx", from: "auto", to: "10px", progress: 0.75) == "10px"
        )
    }

    @Test("interpolates offset-path, object-view-box, overflow-clip-margin, and border-image properties")
    func offsetPathViewBoxClipMarginAndBorderImageInterpolation() {
        // 1. offset-path: ray() + basic shapes / path() / shape().
        #expect(CSSInterpolation.kind(for: "offset-path") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "offset-path") == "none")
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "ray(0deg)",
                to: "ray(90deg)",
                progress: 0.5
            ) == "ray(45deg)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "ray(0deg farthest-side contain at 0% 20%)",
                to: "ray(180deg farthest-side contain at 100% 80%)",
                progress: 0.5
            ) == "ray(90deg farthest-side contain at 50% 50%)"
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "offset-path",
                "ray(90deg closest-side)",
                "ray(0.25turn)"
            )
        )
        // Mismatched ray() size, contain, or position presence falls back to discrete.
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "ray(0deg closest-side)",
                to: "ray(90deg farthest-side)"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "ray(0deg contain)",
                to: "ray(90deg)"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "ray(0deg)",
                to: "ray(90deg at 50% 50%)"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "circle(20px at 0% 50%)",
                to: "circle(60px at 100% 50%)",
                progress: 0.5
            ) == "circle(40px at 50% 50%)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: #"path("M 0 0 L 100 0")"#,
                to: #"path("M 0 0 L 200 100")"#,
                progress: 0.5
            ) == #"path("M 0 0 L 150 50")"#
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "offset-path",
                from: "shape(from 0px 0px, line to 100px 0px)",
                to: "shape(from 0px 0px, line to 200px 100px)",
                progress: 0.5
            ) == "shape(from 0px 0px, line to 150px 50px)"
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "offset-path",
                from: "none",
                to: "ray(90deg)"
            )
        )

        // 2. object-view-box: inset() / rect() / xywh() without round.
        #expect(CSSInterpolation.kind(for: "object-view-box") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "object-view-box") == "none")
        #expect(
            CSSInterpolation.interpolate(
                property: "object-view-box",
                from: "inset(10px 20px)",
                to: "inset(30px 60px)",
                progress: 0.5
            ) == "inset(20px 40px)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "object-view-box",
                from: "xywh(10px 20px 60px 40px)",
                to: "xywh(30px 40px 80px 60px)",
                progress: 0.5
            ) == "inset(30px calc(100% - 90px) calc(100% - 80px) 20px)"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "object-view-box",
                from: "rect(0px 100px 100px 0px)",
                to: "inset(20px 20px 20px 20px)",
                progress: 0.5
            ) == "inset(10px calc(50% - 40px) calc(50% - 40px) 10px)"
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "object-view-box",
                "inset(10px)",
                "inset(10px 10px 10px 10px)"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "object-view-box",
                from: "none",
                to: "inset(10px)"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "object-view-box",
                from: "inset(10px round 5px)",
                to: "inset(20px round 10px)"
            )
        )

        // 3. overflow-clip-margin: matching <visual-box> + non-negative <length>.
        #expect(CSSInterpolation.kind(for: "overflow-clip-margin") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "overflow-clip-margin") == "0px")
        #expect(
            CSSInterpolation.interpolate(
                property: "overflow-clip-margin",
                from: "10px",
                to: "padding-box 30px",
                progress: 0.5
            ) == "20px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "overflow-clip-margin",
                from: "content-box 10px",
                to: "content-box 50px",
                progress: 0.25
            ) == "content-box 20px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "overflow-clip-margin",
                from: "border-box 10px",
                to: "border-box 20px",
                progress: -2.0
            ) == "border-box 0px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "overflow-clip-margin",
                underlying: "content-box 10px",
                effect: "content-box 5px",
                operation: .add
            ) == "content-box 15px"
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "overflow-clip-margin",
                "0px",
                "padding-box"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "overflow-clip-margin",
                from: "content-box 10px",
                to: "border-box 20px"
            )
        )

        // 4. border-image-slice: 4-side <number> | <percentage> with matching fill.
        #expect(CSSInterpolation.kind(for: "border-image-slice") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "border-image-slice") == "100%")
        #expect(
            CSSInterpolation.interpolate(
                property: "border-image-slice",
                from: "10 20",
                to: "30 60 50 100",
                progress: 0.5
            ) == "20 40 30 60"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "border-image-slice",
                from: "10% fill",
                to: "50% fill",
                progress: 0.5
            ) == "30% fill"
        )
        #expect(
            CSSInterpolation.composite(
                property: "border-image-slice",
                underlying: "10 20",
                effect: "5",
                operation: .add
            ) == "15 25"
        )
        #expect(CSSInterpolation.valuesEqual(property: "border-image-slice", "20", "20 20 20 20"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "border-image-slice",
                from: "10 fill",
                to: "20"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "border-image-slice",
                from: "10",
                to: "20%"
            )
        )

        // 5. border-image-width: 4-side <length-percentage> | <number> | auto.
        #expect(CSSInterpolation.kind(for: "border-image-width") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "border-image-width") == "1")
        #expect(
            CSSInterpolation.interpolate(
                property: "border-image-width",
                from: "10px auto 2 20%",
                to: "30px auto 4 40px",
                progress: 0.5
            ) == "20px auto 3 calc(10% + 20px)"
        )
        #expect(
            CSSInterpolation.composite(
                property: "border-image-width",
                underlying: "1 auto",
                effect: "2 auto",
                operation: .add
            ) == "3 auto"
        )
        #expect(CSSInterpolation.valuesEqual(property: "border-image-width", "1", "1 1 1 1"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "border-image-width",
                from: "auto",
                to: "10px"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "border-image-width",
                from: "1",
                to: "10px"
            )
        )

        // 6. border-image-outset: 4-side <length> | <number>.
        #expect(CSSInterpolation.kind(for: "border-image-outset") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "border-image-outset") == "0")
        #expect(
            CSSInterpolation.interpolate(
                property: "border-image-outset",
                from: "0 10px",
                to: "2 30px",
                progress: 0.5
            ) == "1 20px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "border-image-outset",
                from: "10px",
                to: "20px",
                progress: -2.0
            ) == "0px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "border-image-outset",
                underlying: "1 4px",
                effect: "2 6px",
                operation: .add
            ) == "3 10px"
        )
        #expect(CSSInterpolation.valuesEqual(property: "border-image-outset", "0", "0 0 0 0"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "border-image-outset",
                from: "1",
                to: "10px"
            )
        )
    }

    @Test(
        "Interpolation supports aspect-ratio, zoom, -webkit-text-stroke-width, font-size-adjust, and background-image"
    )
    func aspectRatioZoomStrokeWidthFontSizeAdjustAndBackgroundImage() {
        let context = CSSInterpolationContext(fontSize: 16, rootFontSize: 16)

        // 1. aspect-ratio: log-ratio interpolation for matching <ratio> / auto <ratio>.
        #expect(CSSInterpolation.kind(for: "aspect-ratio") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "aspect-ratio") == "auto")
        #expect(
            CSSInterpolation.interpolate(
                property: "aspect-ratio",
                from: "1 / 1",
                to: "4 / 1",
                progress: 0.5
            ) == "2 / 1"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "aspect-ratio",
                from: "1 / 2",
                to: "2 / 1",
                progress: 0.5
            ) == "1 / 1"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "aspect-ratio",
                from: "auto 1 / 1",
                to: "4 / 1 auto",
                progress: 0.5
            ) == "auto 2 / 1"
        )
        #expect(
            CSSInterpolation.composite(
                property: "aspect-ratio",
                underlying: "2 / 1",
                effect: "3 / 1",
                operation: .add
            ) == "6 / 1"
        )
        #expect(CSSInterpolation.valuesEqual(property: "aspect-ratio", "16 / 9", "32 / 18"))
        #expect(CSSInterpolation.valuesEqual(property: "aspect-ratio", "auto 2 / 1", "2 auto"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "aspect-ratio",
                from: "auto",
                to: "16 / 9"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "aspect-ratio",
                from: "auto 16 / 9",
                to: "16 / 9"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "aspect-ratio",
                from: "0 / 1",
                to: "2 / 1"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "aspect-ratio",
                from: "auto",
                to: "2 / 1",
                progress: 0.25
            ) == "auto"
        )

        // 2. zoom: non-negative number or percentage.
        #expect(CSSInterpolation.kind(for: "zoom") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "zoom") == "1")
        #expect(
            CSSInterpolation.interpolate(
                property: "zoom",
                from: "100%",
                to: "2",
                progress: 0.5
            ) == "1.5"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "zoom",
                from: "1",
                to: "2",
                progress: -2.0
            ) == "0"
        )
        #expect(
            CSSInterpolation.composite(
                property: "zoom",
                underlying: "120%",
                effect: "0.3",
                operation: .add
            ) == "1.5"
        )
        #expect(CSSInterpolation.valuesEqual(property: "zoom", "150%", "1.5"))
        #expect(!CSSInterpolation.canSmoothlyInterpolate(property: "zoom", from: "-1", to: "2"))

        // 3. -webkit-text-stroke-width: <line-width>.
        #expect(CSSInterpolation.kind(for: "-webkit-text-stroke-width") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "-webkit-text-stroke-width") == "0px")
        #expect(
            CSSInterpolation.interpolate(
                property: "-webkit-text-stroke-width",
                from: "thin",
                to: "thick",
                progress: 0.5,
                context: context
            ) == "3px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "-webkit-text-stroke-width",
                from: "0px",
                to: "1em",
                progress: 0.25,
                context: context
            ) == "4px"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "-webkit-text-stroke-width",
                from: "2px",
                to: "6px",
                progress: -1.0,
                context: context
            ) == "0px"
        )
        #expect(
            CSSInterpolation.composite(
                property: "-webkit-text-stroke-width",
                underlying: "thin",
                effect: "2px",
                operation: .add,
                context: context
            ) == "3px"
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "-webkit-text-stroke-width",
                "medium",
                "3px",
                context: context
            )
        )

        // 4. font-size-adjust: matching metric basis + non-negative number.
        #expect(CSSInterpolation.kind(for: "font-size-adjust") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "font-size-adjust") == "none")
        #expect(
            CSSInterpolation.interpolate(
                property: "font-size-adjust",
                from: "0.4",
                to: "ex-height 0.8",
                progress: 0.5
            ) == "0.6"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "font-size-adjust",
                from: "cap-height 0.5",
                to: "cap-height 0.9",
                progress: 0.25
            ) == "cap-height 0.6"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "font-size-adjust",
                from: "0.2",
                to: "0.6",
                progress: -1.0
            ) == "0"
        )
        #expect(
            CSSInterpolation.composite(
                property: "font-size-adjust",
                underlying: "ch-width 0.3",
                effect: "ch-width 0.2",
                operation: .add
            ) == "ch-width 0.5"
        )
        #expect(CSSInterpolation.valuesEqual(property: "font-size-adjust", "0.5", "ex-height 0.5"))
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "font-size-adjust",
                from: "cap-height 0.5",
                to: "ex-height 0.8"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "font-size-adjust",
                from: "none",
                to: "0.5"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "font-size-adjust",
                from: "from-font",
                to: "0.5"
            )
        )

        // 5. background-image: per-layer cross-fade() when neither layer is none.
        #expect(CSSInterpolation.kind(for: "background-image") == .continuous)
        #expect(CSSInterpolation.initialValue(for: "background-image") == "none")
        let faded = CSSInterpolation.interpolate(
            property: "background-image",
            from: "url(a.png)",
            to: "url(b.png)",
            progress: 0.25
        )
        #expect(faded == "cross-fade(75% url(\"a.png\"), 25% url(\"b.png\"))")
        #expect(CSSCrossFade.parse(faded) != nil)
        #expect(
            CSSInterpolation.interpolate(
                property: "background-image",
                from: "url(a.png)",
                to: "url(b.png)",
                progress: 0
            ) == "url(\"a.png\")"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "background-image",
                from: "url(a.png)",
                to: "url(b.png)",
                progress: 1
            ) == "url(\"b.png\")"
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "background-image",
                from: "linear-gradient(red, blue), url(a.png)",
                to: "linear-gradient(green, yellow)",
                progress: 0.5
            )
                == "cross-fade(50% linear-gradient(red, blue), 50% linear-gradient(green, yellow)), cross-fade(50% url(\"a.png\"), 50% linear-gradient(green, yellow))"
        )
        #expect(
            CSSInterpolation.valuesEqual(
                property: "background-image",
                "url(a.png)",
                "url(\"a.png\"), url(\"a.png\")"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "background-image",
                from: "none",
                to: "url(a.png)"
            )
        )
        #expect(
            !CSSInterpolation.canSmoothlyInterpolate(
                property: "background-image",
                from: "url(a.png), none",
                to: "url(b.png), url(c.png)"
            )
        )
        #expect(
            CSSInterpolation.interpolate(
                property: "background-image",
                from: "none",
                to: "url(a.png)",
                progress: 0.75
            ) == "url(a.png)"
        )
    }
}
