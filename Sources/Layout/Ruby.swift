import CoreGraphics
import DOM
import Foundation
import Graphics

/// A single styled text run belonging to either a ruby base or `<rt>` annotation.
struct RubyRun {
    let box: Box
    let text: String
    let width: Double
}

/// Pre-measured layout for one atomic base + `<rt>` annotation pair inside `<ruby>`.
struct RubyPairLayout {
    let box: Box
    let ruby: Box
    let base: [RubyRun]
    let annotation: [RubyRun]
    let baseWidth: Double
    let annotationWidth: Double
    let width: Double
    let height: Double
    /// Distance from the top edge of the pair box to the base text baseline.
    let baseline: Double
    /// Distance from the top edge of the pair box to the annotation baseline.
    let annotationBaseline: Double
    let isUnder: Bool
}

enum RubyLayout {
    /// Decomposes a `<ruby>` box into atomic base + `<rt>` annotation pairs.
    ///
    /// `<rp>` fallback parentheses and `display: none` subtrees are skipped.
    /// Empty `<rt>` elements do not reserve extra vertical track height.
    static func buildPairs(for ruby: Box, width availableWidth: Double, engine: Engine) -> [RubyPairLayout] {
        let isUnder =
            ruby["ruby-position"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "under"
        var rawPairs: [(base: [Box], annotation: [Box])] = []
        var pendingBase: [Box] = []

        func collectTextBoxes(from box: Box, into target: inout [Box]) {
            guard box.display != "none", box.node.tag != "rp" else { return }
            if box.node.tag == "#text" {
                target.append(box)
                return
            }
            for child in box.children {
                collectTextBoxes(from: child, into: &target)
            }
        }

        func flushPendingBase(with annotation: [Box]) {
            if !pendingBase.isEmpty || !annotation.isEmpty {
                rawPairs.append((base: pendingBase, annotation: annotation))
                pendingBase.removeAll(keepingCapacity: true)
            }
        }

        func walk(_ box: Box) {
            for child in box.children {
                let tag = child.node.tag
                guard child.display != "none", tag != "rp" else { continue }
                if tag == "rt" {
                    var annotation: [Box] = []
                    collectTextBoxes(from: child, into: &annotation)
                    flushPendingBase(with: annotation)
                } else if tag == "#text" {
                    pendingBase.append(child)
                } else {
                    walk(child)
                }
            }
        }

        walk(ruby)
        if !pendingBase.isEmpty {
            rawPairs.append((base: pendingBase, annotation: []))
        }

        var result: [RubyPairLayout] = []
        result.reserveCapacity(rawPairs.count)
        for pair in rawPairs {
            let baseRuns = measureRuns(pair.base, width: availableWidth, engine: engine)
            let annotationRuns = measureRuns(pair.annotation, width: availableWidth, engine: engine)
            let hasBase = baseRuns.contains { !$0.text.isEmpty }
            let hasAnnotation = annotationRuns.contains { !$0.text.isEmpty }
            guard hasBase || hasAnnotation else { continue }

            let baseWidth = baseRuns.reduce(0.0) { $0 + $1.width }
            let annotationWidth = annotationRuns.reduce(0.0) { $0 + $1.width }
            let pairWidth = max(baseWidth, annotationWidth)

            let baseHeight = baseRuns.reduce(0.0) { max($0, $1.box.lineHeight) }
            let resolvedBaseHeight = hasBase ? baseHeight : ruby.lineHeight
            let baseBaseline =
                hasBase
                ? baseRuns.reduce(0.0) {
                    max($0, $1.box.fontMetrics.baseline(lineHeight: resolvedBaseHeight))
                }
                : ruby.fontMetrics.baseline(lineHeight: resolvedBaseHeight)

            let totalHeight: Double
            let resolvedBaseBaseline: Double
            let resolvedAnnotationBaseline: Double
            if hasAnnotation {
                let annotationHeight = annotationRuns.reduce(0.0) { max($0, $1.box.lineHeight) }
                let annotationBaseline = annotationRuns.reduce(0.0) {
                    max($0, $1.box.fontMetrics.baseline(lineHeight: annotationHeight))
                }
                totalHeight = resolvedBaseHeight + annotationHeight
                if isUnder {
                    resolvedBaseBaseline = baseBaseline
                    resolvedAnnotationBaseline = resolvedBaseHeight + annotationBaseline
                } else {
                    resolvedAnnotationBaseline = annotationBaseline
                    resolvedBaseBaseline = annotationHeight + baseBaseline
                }
            } else {
                totalHeight = resolvedBaseHeight
                resolvedBaseBaseline = baseBaseline
                resolvedAnnotationBaseline = 0
            }

            let pairBox = Box(node: ruby.node, style: [:], parent: nil, engine: engine)
            let verticalAlign = ruby["vertical-align"]
            if !verticalAlign.isEmpty { pairBox.style["vertical-align"] = verticalAlign }
            pairBox.frame.size = CGSize(width: pairWidth, height: totalHeight)
            result.append(
                RubyPairLayout(
                    box: pairBox,
                    ruby: ruby,
                    base: baseRuns,
                    annotation: annotationRuns,
                    baseWidth: baseWidth,
                    annotationWidth: annotationWidth,
                    width: pairWidth,
                    height: totalHeight,
                    baseline: resolvedBaseBaseline,
                    annotationBaseline: resolvedAnnotationBaseline,
                    isUnder: isUnder
                )
            )
        }
        return result
    }

    private static func measureRuns(_ boxes: [Box], width availableWidth: Double, engine: Engine) -> [RubyRun]
    {
        var prepared: [(box: Box, text: String, collapses: Bool)] = []
        prepared.reserveCapacity(boxes.count)
        for box in boxes {
            engine.prepare(box, width: availableWidth)
            let mode = box["white-space-collapse"].lowercased()
            let collapses = mode.isEmpty || mode == "collapse" || mode == "preserve-breaks"
            let raw = collapses ? collapseASCIIWhitespace(box.node.data) : box.node.data
            let transformed = box.textTransform.apply(to: raw, continuesWord: false)
            prepared.append((box, transformed, collapses))
        }

        // Trim leading collapsible whitespace on the first run and trailing on the last run.
        while let first = prepared.first, first.collapses {
            let trimmed = String(first.text.drop { isASCIIWhitespace($0) })
            if trimmed.isEmpty {
                prepared.removeFirst()
            } else {
                prepared[0].text = trimmed
                break
            }
        }
        while let last = prepared.last, last.collapses {
            var text = last.text
            while let ch = text.last, isASCIIWhitespace(ch) { text.removeLast() }
            if text.isEmpty {
                prepared.removeLast()
            } else {
                prepared[prepared.count - 1].text = text
                break
            }
        }

        var runs: [RubyRun] = []
        runs.reserveCapacity(prepared.count)
        for entry in prepared where !entry.text.isEmpty {
            let runWidth = engine.textWidth(entry.text, box: entry.box, spacing: entry.box.spacing)
            runs.append(RubyRun(box: entry.box, text: entry.text, width: runWidth))
        }
        return runs
    }

    private static func isASCIIWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{000C}"
    }

    private static func collapseASCIIWhitespace(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var sawSpace = false
        for ch in input {
            if isASCIIWhitespace(ch) {
                if !sawSpace {
                    out.append(" ")
                    sawSpace = true
                }
            } else {
                out.append(ch)
                sawSpace = false
            }
        }
        return out
    }
}
