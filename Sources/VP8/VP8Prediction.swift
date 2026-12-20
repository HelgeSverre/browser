/// Pixel prediction primitives specified by RFC 6386 sections 12 and 18.
///
/// The decoder keeps reconstructed planes in raster order, so intra prediction
/// reads from the destination plane while inter prediction reads from the
/// selected, already-filtered reference picture.
enum VP8Prediction {
    private static let bilinearFilters = [
        [0, 0, 128, 0, 0, 0],
        [0, 0, 112, 16, 0, 0],
        [0, 0, 96, 32, 0, 0],
        [0, 0, 80, 48, 0, 0],
        [0, 0, 64, 64, 0, 0],
        [0, 0, 48, 80, 0, 0],
        [0, 0, 32, 96, 0, 0],
        [0, 0, 16, 112, 0, 0],
    ]

    private static let sixTapFilters = [
        [0, 0, 128, 0, 0, 0],
        [0, -6, 123, 12, -1, 0],
        [2, -11, 108, 36, -8, 1],
        [0, -9, 93, 50, -6, 0],
        [3, -16, 77, 77, -16, 3],
        [0, -6, 50, 93, -9, 0],
        [1, -8, 36, 108, -11, 2],
        [0, -1, 12, 123, -6, 0],
    ]

    static func intra(
        mode: VP8Mode,
        plane: VP8Plane,
        x: Int,
        y: Int,
        size: Int
    ) throws -> [UInt8] {
        guard size == 8 || size == 16 else {
            throw VP8Error.malformed
        }

        let hasAbove = y > 0
        let hasLeft = x > 0
        let above = (0..<size).map { sample(plane, x: x + $0, y: y - 1, outside: 127) }
        let left = (0..<size).map { sample(plane, x: x - 1, y: y + $0, outside: 129) }
        let topLeft = sample(plane, x: x - 1, y: y - 1, outside: y == 0 ? 127 : 129)

        switch mode {
        case .dc:
            let value: Int
            switch (hasAbove, hasLeft) {
            case (true, true):
                value = (above.reduce(0, +) + left.reduce(0, +) + size) / (size * 2)
            case (true, false):
                value = (above.reduce(0, +) + size / 2) / size
            case (false, true):
                value = (left.reduce(0, +) + size / 2) / size
            case (false, false):
                value = 128
            }
            return [UInt8](repeating: UInt8(value), count: size * size)

        case .vertical:
            return (0..<size).flatMap { _ in above.map(UInt8.init) }

        case .horizontal:
            return left.flatMap { [UInt8](repeating: UInt8($0), count: size) }

        case .trueMotion:
            return (0..<size).flatMap { row in
                above.map { column in
                    UInt8(clamp(left[row] + column - topLeft))
                }
            }

        default:
            throw VP8Error.malformed
        }
    }

    static func intra4x4(
        mode: VP8BlockMode,
        plane: VP8Plane,
        x: Int,
        y: Int
    ) -> [UInt8] {
        // The rightmost 4×4 blocks borrow their above-right samples from
        // the row above the entire macroblock. The next one is undecoded.
        let above = (0..<8).map { index in
            let row = x % 16 == 12 && index >= 4 ? y - (y % 16) - 1 : y - 1
            return sample(plane, x: x + index, y: row, outside: 127)
        }
        let left = (0..<4).map { sample(plane, x: x - 1, y: y + $0, outside: 129) }
        let topLeft = sample(plane, x: x - 1, y: y - 1, outside: y == 0 ? 127 : 129)
        let edge = [left[3], left[2], left[1], left[0], topLeft, above[0], above[1], above[2], above[3]]
        var output = [UInt8](repeating: 0, count: 16)

        func set(_ row: Int, _ column: Int, _ value: Int) {
            output[row * 4 + column] = UInt8(clamp(value))
        }
        func setRow(_ row: Int, _ value: Int) {
            for column in 0..<4 {
                set(row, column, value)
            }
        }
        func weightedAverage(_ first: Int, _ center: Int, _ last: Int) -> Int {
            (first + 2 * center + last + 2) >> 2
        }
        func average(_ first: Int, _ second: Int) -> Int {
            (first + second + 1) >> 1
        }
        func e3(_ index: Int) -> Int {
            weightedAverage(edge[index - 1], edge[index], edge[index + 1])
        }
        func a3(_ index: Int) -> Int {
            weightedAverage(index == 0 ? topLeft : above[index - 1], above[index], above[index + 1])
        }

        switch mode {
        case .dc:
            let value = (above.prefix(4).reduce(0, +) + left.reduce(0, +) + 4) >> 3
            for row in 0..<4 {
                setRow(row, value)
            }

        case .trueMotion:
            for row in 0..<4 {
                for column in 0..<4 {
                    set(row, column, left[row] + above[column] - topLeft)
                }
            }

        case .vertical:
            for column in 0..<4 {
                let value = a3(column)
                for row in 0..<4 {
                    set(row, column, value)
                }
            }

        case .horizontal:
            setRow(0, weightedAverage(topLeft, left[0], left[1]))
            setRow(1, weightedAverage(left[0], left[1], left[2]))
            setRow(2, weightedAverage(left[1], left[2], left[3]))
            setRow(3, weightedAverage(left[2], left[3], left[3]))

        case .leftDown:
            set(0, 0, a3(1))
            set(0, 1, a3(2))
            set(1, 0, a3(2))
            set(0, 2, a3(3))
            set(1, 1, a3(3))
            set(2, 0, a3(3))
            set(0, 3, a3(4))
            set(1, 2, a3(4))
            set(2, 1, a3(4))
            set(3, 0, a3(4))
            set(1, 3, a3(5))
            set(2, 2, a3(5))
            set(3, 1, a3(5))
            set(2, 3, a3(6))
            set(3, 2, a3(6))
            set(3, 3, weightedAverage(above[6], above[7], above[7]))

        case .rightDown:
            set(3, 0, e3(1))
            set(3, 1, e3(2))
            set(2, 0, e3(2))
            set(3, 2, e3(3))
            set(2, 1, e3(3))
            set(1, 0, e3(3))
            set(3, 3, e3(4))
            set(2, 2, e3(4))
            set(1, 1, e3(4))
            set(0, 0, e3(4))
            set(2, 3, e3(5))
            set(1, 2, e3(5))
            set(0, 1, e3(5))
            set(1, 3, e3(6))
            set(0, 2, e3(6))
            set(0, 3, e3(7))

        case .verticalRight:
            set(3, 0, e3(2))
            set(2, 0, e3(3))
            set(3, 1, e3(4))
            set(1, 0, e3(4))
            set(2, 1, average(edge[4], edge[5]))
            set(0, 0, average(edge[4], edge[5]))
            set(3, 2, e3(5))
            set(1, 1, e3(5))
            set(2, 2, average(edge[5], edge[6]))
            set(0, 1, average(edge[5], edge[6]))
            set(3, 3, e3(6))
            set(1, 2, e3(6))
            set(2, 3, average(edge[6], edge[7]))
            set(0, 2, average(edge[6], edge[7]))
            set(1, 3, e3(7))
            set(0, 3, average(edge[7], edge[8]))

        case .verticalLeft:
            set(0, 0, average(above[0], above[1]))
            set(1, 0, a3(1))
            set(2, 0, average(above[1], above[2]))
            set(0, 1, average(above[1], above[2]))
            set(1, 1, a3(2))
            set(3, 0, a3(2))
            set(2, 1, average(above[2], above[3]))
            set(0, 2, average(above[2], above[3]))
            set(3, 1, a3(3))
            set(1, 2, a3(3))
            set(2, 2, average(above[3], above[4]))
            set(0, 3, average(above[3], above[4]))
            set(3, 2, a3(4))
            set(1, 3, a3(4))
            set(2, 3, a3(5))
            set(3, 3, a3(6))

        case .horizontalDown:
            set(3, 0, average(edge[0], edge[1]))
            set(3, 1, e3(1))
            set(2, 0, average(edge[1], edge[2]))
            set(3, 2, average(edge[1], edge[2]))
            set(2, 1, e3(2))
            set(3, 3, e3(2))
            set(2, 2, average(edge[2], edge[3]))
            set(1, 0, average(edge[2], edge[3]))
            set(2, 3, e3(3))
            set(1, 1, e3(3))
            set(1, 2, average(edge[3], edge[4]))
            set(0, 0, average(edge[3], edge[4]))
            set(1, 3, e3(4))
            set(0, 1, e3(4))
            set(0, 2, e3(5))
            set(0, 3, e3(6))

        case .horizontalUp:
            set(0, 0, average(left[0], left[1]))
            set(0, 1, weightedAverage(left[0], left[1], left[2]))
            set(0, 2, average(left[1], left[2]))
            set(1, 0, average(left[1], left[2]))
            set(0, 3, weightedAverage(left[1], left[2], left[3]))
            set(1, 1, weightedAverage(left[1], left[2], left[3]))
            set(1, 2, average(left[2], left[3]))
            set(2, 0, average(left[2], left[3]))
            let bottom = weightedAverage(left[2], left[3], left[3])
            set(1, 3, bottom)
            set(2, 1, bottom)
            for row in 2..<4 {
                for column in (row == 2 ? 2 : 0)..<4 {
                    set(row, column, left[3])
                }
            }
        }

        return output
    }

    static func inter4x4(
        reference: VP8Plane,
        x: Int,
        y: Int,
        motion: VP8MotionVector,
        version: Int
    ) -> [UInt8] {
        let horizontal = dividedByEight(motion.x)
        let vertical = dividedByEight(motion.y)
        let originX = x + horizontal.whole
        let originY = y + vertical.whole
        let horizontalFraction = version == 3 ? 0 : horizontal.fraction
        let verticalFraction = version == 3 ? 0 : vertical.fraction
        func extendedSample(_ x: Int, _ y: Int) -> Int {
            sample(reference, x: max(0, x), y: max(0, y), outside: 0)
        }
        if horizontalFraction == 0, verticalFraction == 0 {
            var result = [UInt8](repeating: 0, count: 16)
            for row in 0..<4 {
                for column in 0..<4 {
                    result[row * 4 + column] = UInt8(extendedSample(originX + column, originY + row))
                }
            }
            return result
        }
        let filters = version == 0 ? sixTapFilters : bilinearFilters
        let horizontalFilter = filters[horizontalFraction]
        let verticalFilter = filters[verticalFraction]

        var intermediate = [[Int]](repeating: [Int](repeating: 0, count: 4), count: 9)
        for row in 0..<9 {
            for column in 0..<4 {
                intermediate[row][column] = interpolate(
                    filter: horizontalFilter,
                    samples: { offset in
                        extendedSample(originX + column + offset, originY + row - 2)
                    }
                )
            }
        }

        var output = [UInt8](repeating: 0, count: 16)
        for row in 0..<4 {
            for column in 0..<4 {
                output[row * 4 + column] = UInt8(
                    interpolate(
                        filter: verticalFilter,
                        samples: { offset in intermediate[row + offset + 2][column] }
                    )
                )
            }
        }
        return output
    }

    private static func interpolate(filter: [Int], samples: (Int) -> Int) -> Int {
        let value = zip(filter, -2...3).reduce(0) { partial, pair in
            partial + pair.0 * samples(pair.1)
        }
        return clamp((value + 64) >> 7)
    }

    private static func dividedByEight(_ value: Int) -> (whole: Int, fraction: Int) {
        let whole = value >= 0 ? value / 8 : -((-value + 7) / 8)
        return (whole, value - whole * 8)
    }

    private static func sample(_ plane: VP8Plane, x: Int, y: Int, outside: Int) -> Int {
        guard x >= 0, y >= 0, plane.width > 0, plane.height > 0 else {
            return outside
        }
        let boundedX = min(x, plane.width - 1)
        let boundedY = min(y, plane.height - 1)
        return Int(plane.pixels[boundedY * plane.width + boundedX])
    }

    private static func clamp(_ value: Int) -> Int {
        min(255, max(0, value))
    }
}
