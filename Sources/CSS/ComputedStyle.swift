/// The computed values of one element, as text by property name.
///
/// Custom properties inherit, and a page can define thousands of them on its root. They have
/// their own storage, so an element that declares none shares the values of its parent.
public struct ComputedStyle: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    package private(set) var properties: [String: String] = [:]
    package private(set) var customProperties: [String: String] = [:]
    /// The `color` declaration if the value depends on the color of the parent.
    var dependentColor: String?
    /// Whether a number comes from a calculation with a unit of the viewport.
    package internal(set) var hasViewportNumbers = false
    /// Decides whether the size of the font changes with its family.
    package var fontSizeBasis = CSSFontSizeBasis.keyword(CSSFontSize.mediumIndex)
    /// The length that the element declares for `font-size`. Absent if it inherits the size.
    package internal(set) var declaredFontSize: String?

    public init() {}

    package init(properties: [String: String], customProperties: [String: String]) {
        self.properties = properties
        self.customProperties = customProperties
    }

    public init(dictionaryLiteral elements: (String, String)...) {
        for (name, value) in elements { self[name] = value }
    }

    public var isEmpty: Bool { properties.isEmpty && customProperties.isEmpty }

    /// Names in no particular order.
    public var names: [String] { Array(properties.keys) + customProperties.keys }

    public subscript(name: String) -> String? {
        get { name.isCustomPropertyName ? customProperties[name] : properties[name] }
        set {
            guard name.isCustomPropertyName else {
                properties[name] = newValue
                return
            }
            // Setting a value that is already there would end the sharing.
            if customProperties[name] != newValue { customProperties[name] = newValue }
        }
    }

    package var hasDependentColor: Bool { dependentColor != nil }

    /// The value of `color` below a parent of another color, which an animation can give it.
    package func color(inheriting parent: String?) -> String? {
        dependentColor.map { CSSElementContext.color($0, inheriting: parent) } ?? parent
    }

    /// The names whose values differ, including those that only one style has.
    package func changedNames(from other: ComputedStyle) -> Set<String> {
        func changes(_ new: [String: String], _ old: [String: String]) -> [String] {
            guard new != old else { return [] }
            return Set(new.keys).union(old.keys).filter { new[$0] != old[$0] }
        }
        return Set(changes(properties, other.properties))
            .union(changes(customProperties, other.customProperties))
    }
}

extension String {
    var isCustomPropertyName: Bool {
        var bytes = utf8.makeIterator()
        return bytes.next() == UInt8(ascii: "-") && bytes.next() == UInt8(ascii: "-")
    }
}
