import Foundation

/// Serializable Accessibility node snapshot mirroring macOS `AXUIElement` attributes.
public struct AXNode: Codable, Sendable, Equatable {
    public var role: String
    public var subrole: String?
    public var identifier: String?
    public var title: String?
    public var description: String?
    public var value: String?
    public var enabled: Bool?
    public var selected: Bool?
    public var help: String?
    public var children: [AXNode]?

    public init(
        role: String,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        enabled: Bool? = nil,
        selected: Bool? = nil,
        help: String? = nil,
        children: [AXNode]? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.description = description
        self.value = value
        self.enabled = enabled
        self.selected = selected
        self.help = help
        self.children = children
    }

    /// Returns all nodes in pre-order (including `self`) matching `predicate`.
    public func descendants(where predicate: (AXNode) -> Bool) -> [AXNode] {
        var result: [AXNode] = []
        collectDescendants(where: predicate, into: &result)
        return result
    }

    private func collectDescendants(where predicate: (AXNode) -> Bool, into result: inout [AXNode]) {
        if predicate(self) {
            result.append(self)
        }
        guard let children else { return }
        for child in children {
            child.collectDescendants(where: predicate, into: &result)
        }
    }

    /// Returns the first node in pre-order (including `self`) matching `predicate`.
    public func firstDescendant(where predicate: (AXNode) -> Bool) -> AXNode? {
        if predicate(self) {
            return self
        }
        guard let children else { return nil }
        for child in children {
            if let hit = child.firstDescendant(where: predicate) {
                return hit
            }
        }
        return nil
    }

    /// Non-empty trimmed `title`, `description`, and `value` candidates.
    public var textCandidates: [String] {
        [title, description, value]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Longest non-empty text among `title`, `description`, and `value` (useful for SwiftUI `AXButton`s).
    public var longestText: String? {
        textCandidates.max(by: { $0.count < $1.count })
    }

    /// Primary label preferring `description`, then `title`, then `value`.
    public var primaryLabel: String? {
        [description, title, value]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }
}
