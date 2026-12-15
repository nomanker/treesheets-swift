import Foundation

public enum SplitAxis: String, Codable, Hashable, Sendable {
    case x
    case y
}

public enum TabDropPosition: String, Codable, Hashable, Sendable {
    case before
    case after
    case end
    case left
    case right
    case top
    case bottom
}

public struct TabGroup: Codable, Hashable, Sendable {
    public var tabs: [String]
    public var selected: String

    public init(tabs: [String], selected: String? = nil) {
        self.tabs = tabs
        if let selected, tabs.contains(selected) {
            self.selected = selected
        } else {
            self.selected = tabs.first ?? ""
        }
    }

    public init(single id: String) {
        self.tabs = [id]
        self.selected = id
    }
}

public indirect enum TabLayout: Codable, Hashable, Sendable {
    case group(TabGroup)
    case split(axis: SplitAxis, fraction: Double, first: TabLayout, second: TabLayout)

    private enum CodingKeys: String, CodingKey {
        case tabs
        case selected
        case axis
        case fraction
        case first
        case second
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let tabs = try container.decodeIfPresent([String].self, forKey: .tabs) {
            let selected = try container.decodeIfPresent(String.self, forKey: .selected)
            self = .group(TabGroup(tabs: tabs, selected: selected))
        } else {
            let axis = try container.decode(SplitAxis.self, forKey: .axis)
            let rawFraction = try container.decodeIfPresent(Double.self, forKey: .fraction) ?? 0.5
            let fraction = rawFraction.isFinite ? Self.clampFraction(rawFraction) : 0.5
            let first = try container.decode(TabLayout.self, forKey: .first)
            let second = try container.decode(TabLayout.self, forKey: .second)
            self = .split(axis: axis, fraction: fraction, first: first, second: second)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .group(let g):
            try container.encode(g.tabs, forKey: .tabs)
            try container.encode(g.selected, forKey: .selected)
        case .split(let axis, let fraction, let first, let second):
            try container.encode(axis, forKey: .axis)
            try container.encode(Self.clampFraction(fraction), forKey: .fraction)
            try container.encode(first, forKey: .first)
            try container.encode(second, forKey: .second)
        }
    }

    // MARK: - Queries & Helpers

    public static func clampFraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return max(0.08, min(0.92, value))
    }

    public static func singleGroup(_ id: String) -> TabLayout {
        .group(TabGroup(single: id))
    }

    public var groups: [TabGroup] {
        switch self {
        case .group(let g):
            return [g]
        case .split(_, _, let first, let second):
            return first.groups + second.groups
        }
    }

    public func group(containing id: String) -> TabGroup? {
        groups.first { $0.tabs.contains(id) }
    }

    /// Maps and sanitizes tab identifiers (e.g., session file paths <-> live tab IDs), deduplicating entries
    /// and collapsing empty branches (`mapTabLayout` in `tab-layout.ts`).
    public func mapped(_ transform: (String) -> String?) -> TabLayout? {
        var used = Set<String>()
        func visit(_ node: TabLayout) -> TabLayout? {
            switch node {
            case .group(let g):
                var mappedTabs: [String] = []
                for key in g.tabs {
                    guard let id = transform(key), !id.isEmpty, !used.contains(id) else { continue }
                    used.insert(id)
                    mappedTabs.append(id)
                }
                guard !mappedTabs.isEmpty else { return nil }
                let wanted = transform(g.selected)
                let sel = (wanted != nil && mappedTabs.contains(wanted!)) ? wanted! : mappedTabs[0]
                return .group(TabGroup(tabs: mappedTabs, selected: sel))

            case .split(let axis, let fraction, let first, let second):
                let f = visit(first)
                let s = visit(second)
                if f == nil || s == nil {
                    return f ?? s
                }
                return .split(axis: axis, fraction: Self.clampFraction(fraction), first: f!, second: s!)
            }
        }
        return visit(self)
    }

    private func replacingGroup(containing targetTabId: String, with replacement: TabLayout?) -> TabLayout? {
        switch self {
        case .group(let g):
            return g.tabs.contains(targetTabId) ? replacement : self
        case .split(let axis, let fraction, let first, let second):
            let f = first.replacingGroup(containing: targetTabId, with: replacement)
            let s = second.replacingGroup(containing: targetTabId, with: replacement)
            if f == nil || s == nil {
                return f ?? s
            }
            return .split(axis: axis, fraction: fraction, first: f!, second: s!)
        }
    }

    // MARK: - Operations (`split`, `moveTab`, `closeTab`, `resizeSplit`, `selectTab`)

    /// Closes / removes `id` from the tab layout, collapsing empty groups and updating group selection (`removeTab` in `tab-layout.ts`).
    public func closeTab(_ id: String) -> TabLayout? {
        guard var group = group(containing: id),
              let idx = group.tabs.firstIndex(of: id) else {
            return self
        }
        group.tabs.remove(at: idx)
        if group.tabs.isEmpty {
            return replacingGroup(containing: id, with: nil)
        }
        if group.selected == id {
            group.selected = group.tabs[min(idx, group.tabs.count - 1)]
        }
        return replacingGroup(containing: id, with: .group(group))
    }

    public func removeTab(_ id: String) -> TabLayout? {
        closeTab(id)
    }

    /// Splits the pane containing `targetTabId`, placing a new pane with `newTabId` alongside it.
    /// If `newTabId` already exists in the layout, it is moved into the new split pane.
    public func split(
        targetTabId: String,
        newTabId: String,
        axis: SplitAxis,
        leading: Bool = false,
        fraction: Double = 0.5
    ) -> TabLayout {
        guard let targetGroup = group(containing: targetTabId) else {
            return self
        }
        if targetGroup.tabs.contains(newTabId) && targetGroup.tabs.count == 1 {
            return self
        }
        let anchorTabId = (targetTabId == newTabId)
            ? (targetGroup.tabs.first(where: { $0 != newTabId }) ?? targetTabId)
            : targetTabId
        let base: TabLayout
        if group(containing: newTabId) != nil {
            guard let stripped = closeTab(newTabId) else {
                return .singleGroup(newTabId)
            }
            base = stripped
        } else {
            base = self
        }
        guard let refreshedTargetGroup = base.group(containing: anchorTabId) else {
            return self
        }
        let inserted = TabLayout.singleGroup(newTabId)
        let existing = TabLayout.group(refreshedTargetGroup)
        let splitNode = TabLayout.split(
            axis: axis,
            fraction: Self.clampFraction(fraction),
            first: leading ? inserted : existing,
            second: leading ? existing : inserted
        )
        return base.replacingGroup(containing: anchorTabId, with: splitNode) ?? splitNode
    }

    /// Moves `id` relative to `target` (tab reorder or pane split), matching `moveTab` in `tab-layout.ts`.
    public func moveTab(_ id: String, to target: String, position: TabDropPosition) -> TabLayout {
        guard let targetGroup = group(containing: target),
              let originGroup = group(containing: id) else {
            return self
        }
        let isSplit: Bool
        switch position {
        case .left, .right, .top, .bottom:
            isSplit = true
        case .before, .after, .end:
            isSplit = false
        }

        if originGroup == targetGroup {
            if isSplit && targetGroup.tabs.count == 1 {
                return self
            }
            if !isSplit && id == target && position != .end {
                return self
            }
        }

        let anchorTabId = (id == target)
            ? (targetGroup.tabs.first(where: { $0 != id }) ?? target)
            : target

        guard let rest = closeTab(id) else {
            return .singleGroup(id)
        }
        guard var updatedTargetGroup = rest.group(containing: anchorTabId) else {
            return self
        }

        if !isSplit {
            let insertIdx: Int
            if position == .end {
                insertIdx = updatedTargetGroup.tabs.count
            } else {
                let targetIdx = updatedTargetGroup.tabs.firstIndex(of: target) ?? updatedTargetGroup.tabs.count
                insertIdx = targetIdx + (position == .after ? 1 : 0)
            }
            updatedTargetGroup.tabs.insert(id, at: min(insertIdx, updatedTargetGroup.tabs.count))
            updatedTargetGroup.selected = id
            return rest.replacingGroup(containing: anchorTabId, with: .group(updatedTargetGroup)) ?? rest
        }

        let inserted = TabLayout.singleGroup(id)
        let existing = TabLayout.group(updatedTargetGroup)
        let leading = (position == .left || position == .top)
        let axis: SplitAxis = (position == .left || position == .right) ? .x : .y
        let splitNode = TabLayout.split(
            axis: axis,
            fraction: 0.5,
            first: leading ? inserted : existing,
            second: leading ? existing : inserted
        )
        return rest.replacingGroup(containing: anchorTabId, with: splitNode) ?? splitNode
    }

    /// Selects `id` within its owning `TabGroup`.
    public func selectTab(_ id: String) -> TabLayout {
        guard var g = group(containing: id) else { return self }
        g.selected = id
        return replacingGroup(containing: id, with: .group(g)) ?? self
    }

    /// Resizes the split node at `splitPath` (`0` = `.first`, `1` = `.second` branch steps from root).
    public func resizeSplit(at splitPath: [Int] = [], fraction: Double) -> TabLayout {
        switch self {
        case .group:
            return self
        case .split(let axis, let oldFraction, let first, let second):
            if splitPath.isEmpty {
                return .split(axis: axis, fraction: Self.clampFraction(fraction), first: first, second: second)
            }
            let head = splitPath[0]
            let tail = Array(splitPath.dropFirst())
            if head == 0 {
                return .split(axis: axis, fraction: oldFraction, first: first.resizeSplit(at: tail, fraction: fraction), second: second)
            } else if head == 1 {
                return .split(axis: axis, fraction: oldFraction, first: first, second: second.resizeSplit(at: tail, fraction: fraction))
            }
            return self
        }
    }

    // MARK: - Serialization / Deserialization (`mapTabLayout` JSON parity)

    public func serialize() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public func serializeString() throws -> String {
        let data = try serialize()
        return String(decoding: data, as: UTF8.self)
    }

    public static func deserialize(from data: Data, map: (String) -> String? = { $0 }) -> TabLayout? {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return nil
        }
        return deserialize(jsonObject: obj, map: map)
    }

    public static func deserialize(from json: String, map: (String) -> String? = { $0 }) -> TabLayout? {
        guard let data = json.data(using: .utf8) else { return nil }
        return deserialize(from: data, map: map)
    }

    public static func deserialize(jsonObject source: Any, map: (String) -> String? = { $0 }) -> TabLayout? {
        var used = Set<String>()
        func visit(_ node: Any) -> TabLayout? {
            guard let dict = node as? [String: Any] else { return nil }
            if let rawTabs = dict["tabs"] as? [Any] {
                var tabs: [String] = []
                for item in rawTabs {
                    guard let key = item as? String,
                          let id = map(key),
                          !id.isEmpty,
                          !used.contains(id) else {
                        continue
                    }
                    used.insert(id)
                    tabs.append(id)
                }
                guard !tabs.isEmpty else { return nil }
                let wanted: String? = (dict["selected"] as? String).flatMap(map)
                let selected = (wanted != nil && tabs.contains(wanted!)) ? wanted! : tabs[0]
                return .group(TabGroup(tabs: tabs, selected: selected))
            }

            guard let axisStr = dict["axis"] as? String,
                  let axis = SplitAxis(rawValue: axisStr),
                  let firstObj = dict["first"],
                  let secondObj = dict["second"] else {
                return nil
            }
            let first = visit(firstObj)
            let second = visit(secondObj)
            if first == nil || second == nil {
                return first ?? second
            }
            let rawFrac = (dict["fraction"] as? NSNumber)?.doubleValue
            let fraction: Double
            if let rawFrac, rawFrac.isFinite {
                fraction = clampFraction(rawFrac)
            } else {
                fraction = 0.5
            }
            return .split(axis: axis, fraction: fraction, first: first!, second: second!)
        }
        return visit(source)
    }
}
