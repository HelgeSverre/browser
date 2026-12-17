import Foundation

// Greedily cover every pair of axis values. Input order breaks ties so IDs stay reproducible.
private func coveringRows(_ axes: [[String]]) -> [[String]] {
    struct Pair: Hashable {
        let i, j: Int
        let left, right: String
    }
    let rows = axes.reduce([[String]()]) { rows, values in
        rows.flatMap { row in values.map { row + [$0] } }
    }
    let pairs = rows.map { row in
        Set(
            row.indices.flatMap { i in
                (0..<i).map { j in Pair(i: i, j: j, left: row[i], right: row[j]) }
            }
        )
    }
    var remaining = Set(pairs.joined())
    var result: [[String]] = []
    while !remaining.isEmpty {
        let scores = pairs.map { remaining.intersection($0).count }
        let best = scores.indices.max { scores[$0] < scores[$1] }!
        remaining.subtract(pairs[best])
        result.append(rows[best])
    }
    return result
}

func generatedPages() -> [String: String] {
    var pages: [String: String] = [:]
    func add(_ prefix: String, _ title: String, _ sections: [String]) {
        for start in stride(from: 0, to: sections.count, by: 4) {
            let batch = sections[start..<min(start + 4, sections.count)]
            pages["\(prefix)\(start/4+1)"] = """
                <!doctype html><meta charset="utf-8"><title>\(title)</title>
                <link rel="stylesheet" href="../common.css">
                \(batch.joined(separator: "\n"))
                """
        }
    }
    let flex = coveringRows([
        ["row", "row-reverse", "column", "column-reverse"], ["nowrap", "wrap", "wrap-reverse"],
        ["ltr", "rtl"], ["0", "4"], ["short", "fit", "extra"],
    ])
    add(
        "PF",
        "Flex pairs",
        flex.map { values in
            let column = values[0].hasPrefix("column")
            let basis = column ? 30 : 76
            let length = basis * 3 + 2 * Int(values[3])! + ["short": -1, "fit": 0, "extra": 12][values[4]]!
            let size = column ? "height:\(length)px;width:256px" : "width:\(length)px;height:80px"
            let children = String(repeating: "<b style=\"flex:1 1 \(basis)px\"></b>", count: 3)
            return """
                <section title="\(values.joined(separator: " · "))"><div style="display:flex;flex-flow:\(values[0]) \(values[1]);direction:\(values[2]);gap:\(values[3])px;\(size)">\(children)</div></section>
                """
        }
    )
    let grid = coveringRows([
        ["row", "column"], ["sparse", "dense"], ["1", "2"], ["auto", "fixed"], ["2", "3", "4"],
    ])
    add(
        "PG",
        "Grid pairs",
        grid.map { values in
            let axis = values[0] == "row" ? "column" : "row"
            let dense = values[1] == "dense" ? " dense" : ""
            let line = values[3] == "fixed" ? "grid-\(axis):2" : ""
            return """
                <section title="\(values[0]) · \(values[1]) · span \(values[2]) · \(values[3]) · \(values[4]) tracks"><div style="display:grid;grid-auto-flow:\(values[0])\(dense);grid-template-\(axis)s:repeat(\(values[4]),\(axis == "row" ? 24 : 96)px);grid-auto-columns:96px;grid-auto-rows:24px;gap:4px"><b></b><b style="grid-\(axis):span \(values[2])"></b><b style="\(line)"></b><b></b><b></b></div></section>
                """
        }
    )
    // Pair coverage alone can miss an interaction right at a line or track threshold.
    var wrapping: [String] = []
    var minima: [String] = []
    var repeats: [String] = []
    for gap in [0, 7] {
        for flow in ["nowrap", "wrap"] {
            for offset in [-1, 0, 1] {
                let width = 3 * 80 + 2 * gap + offset
                let items = String(repeating: "<b style=\"flex:0 1 80px\"></b>", count: 3)
                wrapping.append(
                    """
                    <section title="\(flow) · \(gap)px gap · \(width)px"><div style="display:flex;flex-wrap:\(flow);gap:\(gap)px;width:\(width)px">\(items)</div></section>
                    """
                )
            }
        }
    }
    for minimum in ["auto", "0"] {
        for overflow in ["visible", "hidden"] {
            for text in ["north east bay", "northeastbay"] {
                minima.append(
                    """
                    <section title="min \(minimum) · \(overflow) · \(text)"><div style="display:flex;width:156px;gap:4px;font:12px/18px Ahem"><b style="flex:none;width:60px"></b><b style="min-width:\(minimum);overflow:\(overflow)">\(text)</b></div></section>
                    """
                )
            }
        }
    }
    for mode in ["auto-fill", "auto-fit"] {
        for count in [2, 4] {
            for span in [1, 2] {
                let others = String(repeating: "<b></b>", count: count - 1)
                repeats.append(
                    """
                    <section title="\(mode) · \(count) items · span \(span)"><div style="display:grid;width:300px;gap:4px;grid-template-columns:repeat(\(mode),minmax(72px,1fr))"><b style="grid-column:span \(span)"></b>\(others)</div></section>
                    """
                )
            }
        }
    }
    add("PW", "Wrap thresholds", wrapping)
    add("PM", "Minimum contributions", minima)
    add("PR", "Empty track collapse", repeats)
    return pages
}
