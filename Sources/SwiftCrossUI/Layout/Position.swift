/// A positon.
struct Position: Hashable, Sendable {
    /// The zero position (aka the origin).
    static let zero = Self(0, 0)

    /// The position's x component.
    var x: Double
    /// The position's y component.
    var y: Double

    /// Fork: rounded down (with a rounding error's tolerance), where sizes round up. A child's
    /// right edge, `floor(x) + ceil(width)`, then never passes `ceil(x + width)`, so children
    /// that fit their stack in fractional points fit its rounded size too. Rounding positions up
    /// as well put a stack's last child up to a pixel past its parent (the window's sidebar,
    /// divider and board summed to 1681 pixels in a 1680-pixel window), and GTK warned on every
    /// measure of each such container.
    var vector: SIMD2<Int> {
        SIMD2(Self.round(x), Self.round(y))
    }

    private static func round(_ value: Double) -> Int {
        guard value.isFinite else { return value > 0 ? Int.max : (value < 0 ? Int.min : 0) }
        let rounded = (value + 1e-6).rounded(.down)
        if rounded >= Double(Int.max) { return Int.max }
        if rounded <= Double(Int.min) { return Int.min }
        return Int(rounded)
    }

    /// Creates a new position.
    init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    /// The position component associated with the given orientation's main axis.
    public subscript(component orientation: Orientation) -> Double {
        get {
            switch orientation {
                case .horizontal:
                    x
                case .vertical:
                    y
            }
        }
        set {
            switch orientation {
                case .horizontal:
                    x = newValue
                case .vertical:
                    y = newValue
            }
        }
    }

    /// The position component associated with the given axis.
    public subscript(component axis: Axis) -> Double {
        get {
            self[component: axis.orientation]
        }
        set {
            self[component: axis.orientation] = newValue
        }
    }
}
