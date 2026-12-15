import CoreFoundation
import Foundation

public enum TreeSheetsNodeContent {
    private static let prefix = "<!-- treesheets-ts:node/1 "
    private static let uuidRegex = try! NSRegularExpression(
        pattern: "^[\\da-f]{8}-(?:[\\da-f]{4}-){3}[\\da-f]{12}$",
        options: [.caseInsensitive]
    )
    private static let refRegex = try! NSRegularExpression(
        pattern: "^ {0,3}(!?)\\[((?:\\\\.|[^\\]\\\\])*)\\]\\(treesheets:(grid|image)\\/([\\da-f-]+)\\)[ \\t]*$",
        options: [.caseInsensitive]
    )
    private static let fenceRegex = try! NSRegularExpression(
        pattern: "^ {0,3}(`{3,}|~{3,})(.*)$"
    )

    public static func isValidUUID(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return uuidRegex.firstMatch(in: value, options: [], range: range) != nil
    }

    public static func ensureNodeId(_ cell: inout Cell) -> String {
        if let existing = cell.nodeId { return existing }
        let id = UUID().uuidString.lowercased()
        cell.nodeId = id
        return id
    }

    public static func matchReference(_ line: String) -> (bang: String, label: String, kind: String, id: String)? {
        let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let m = refRegex.firstMatch(in: line, options: [], range: nsRange),
              let r1 = Range(m.range(at: 1), in: line),
              let r2 = Range(m.range(at: 2), in: line),
              let r3 = Range(m.range(at: 3), in: line),
              let r4 = Range(m.range(at: 4), in: line) else {
            return nil
        }
        let id = String(line[r4])
        guard isValidUUID(id) else { return nil }
        return (String(line[r1]), String(line[r2]), String(line[r3]), id)
    }

    public static func updateFence(line: String, open: String) -> String {
        let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let m = fenceRegex.firstMatch(in: line, options: [], range: nsRange),
              let r1 = Range(m.range(at: 1), in: line),
              let r2 = Range(m.range(at: 2), in: line) else {
            return open
        }
        let ticks = String(line[r1])
        let trailing = String(line[r2])
        if open.isEmpty { return ticks }
        if ticks.first == open.first && ticks.count >= open.count && trailing.trimmingCharacters(in: .whitespaces).isEmpty {
            return ""
        }
        return open
    }

    public static func remapReferences(_ source: String, mapping: (String, String) -> String?) -> String {
        var openFence = ""
        var output = ""
        let scalars = source.unicodeScalars
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let sc = scalars[idx]
            if sc == "\r" || sc == "\n" {
                output.unicodeScalars.append(sc)
                idx = scalars.index(after: idx)
                continue
            }
            var lineEnd = idx
            while lineEnd < scalars.endIndex && scalars[lineEnd] != "\r" && scalars[lineEnd] != "\n" {
                lineEnd = scalars.index(after: lineEnd)
            }
            let line = String(scalars[idx..<lineEnd])
            let ref = openFence.isEmpty ? matchReference(line) : nil
            openFence = updateFence(line: line, open: openFence)
            if let ref, let mapped = mapping(ref.id, ref.kind),
               let idRange = line.range(of: ref.id + ")", options: [.backwards, .caseInsensitive]) {
                var replaced = line
                let onlyIdEnd = replaced.index(before: idRange.upperBound)
                replaced.replaceSubrange(idRange.lowerBound..<onlyIdEnd, with: mapped)
                output.append(replaced)
            } else {
                output.append(line)
            }
            idx = lineEnd
        }
        return output
    }

    public static func occupiedIds(in root: Cell) -> Set<String> {
        var ids = Set<String>()
        root.walk { c, _ in
            if let id = c.nodeId { ids.insert(id) }
        }
        return ids
    }

    public static func copyCellsWithReferences(
        sources: [Cell],
        destinations: [Cell],
        occupied: Set<String>? = nil
    ) -> [Cell] {
        var copies = sources
        var seen = occupied
        var mapping: [String: String] = [:]

        func rewriteIds(cell: inout Cell, isTopLevel: Bool, destNodeId: String?) {
            let old = cell.nodeId
            let dest = isTopLevel ? destNodeId : nil
            if old != nil || dest != nil {
                let assigned: String
                if let dest {
                    assigned = dest
                } else if let old {
                    if let seenSet = seen, seenSet.contains(old) {
                        assigned = UUID().uuidString.lowercased()
                    } else {
                        assigned = old
                    }
                } else {
                    assigned = UUID().uuidString.lowercased()
                }
                cell.nodeId = assigned
                seen?.insert(assigned)
                if let old, old != assigned {
                    mapping[old] = assigned
                }
            }
            if cell.grid != nil {
                for i in 0..<cell.grid!.cells.count {
                    rewriteIds(cell: &cell.grid!.cells[i], isTopLevel: false, destNodeId: nil)
                }
            }
        }

        for i in 0..<copies.count {
            let destId = i < destinations.count ? destinations[i].nodeId : nil
            rewriteIds(cell: &copies[i], isTopLevel: true, destNodeId: destId)
        }

        if !mapping.isEmpty {
            func remapCell(_ cell: inout Cell) {
                if let md = cell.markdown {
                    cell.markdown = remapReferences(md) { id, _ in mapping[id] }
                }
                if cell.grid != nil {
                    for i in 0..<cell.grid!.cells.count {
                        remapCell(&cell.grid!.cells[i])
                    }
                }
            }
            for i in 0..<copies.count {
                remapCell(&copies[i])
            }
        }
        return copies
    }

    public static func copyWithReferences(
        _ cell: Cell,
        root: Cell,
        destination: Cell,
        keepIds: Bool = false
    ) -> Cell {
        copyCellsWithReferences(
            sources: [cell],
            destinations: [destination],
            occupied: keepIds ? nil : occupiedIds(in: root)
        )[0]
    }

    public static func encodeNote(_ cell: Cell) -> String {
        if cell.nodeId == nil && cell.markdown == nil && !cell.note.hasPrefix(prefix) {
            return cell.note
        }
        var separator = 0
        func divider(_ n: Int) -> String { "\n<!-- treesheets-ts:body/\(n) -->\n" }
        while cell.note.range(of: divider(separator), options: .literal) != nil {
            separator += 1
        }
        var parts: [String] = []
        if let id = cell.nodeId {
            let escaped = id.replacingOccurrences(of: "\"", with: "\\\"", options: .literal)
            parts.append("\"id\":\"\(escaped)\"")
        }
        if cell.markdown != nil {
            parts.append("\"body\":\(separator)")
        }
        let json = "{\(parts.joined(separator: ","))}"
        return prefix + json + " -->\n" + cell.note + (cell.markdown.map { divider(separator) + $0 } ?? "")
    }

    private static func safeNonNegativeInteger(_ value: Any) -> Int? {
        guard let num = value as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = num.doubleValue
        guard d.isFinite,
              d >= 0,
              d <= 9_007_199_254_740_991, // Number.MAX_SAFE_INTEGER
              d.rounded(.towardZero) == d else {
            return nil
        }
        return Int(exactly: num.int64Value)
    }

    public static func decodeNote(into cell: inout Cell, rawNote: String) {
        cell.note = rawNote
        guard rawNote.hasPrefix(prefix) else { return }
        let searchStart = rawNote.index(rawNote.startIndex, offsetBy: prefix.count)
        guard let endRange = rawNote.range(of: " -->\n", options: .literal, range: searchStart..<rawNote.endIndex) else { return }
        let jsonSlice = String(rawNote[searchStart..<endRange.lowerBound])
        guard let jsonData = jsonSlice.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            return
        }
        if let idVal = obj["id"] {
            guard let idStr = idVal as? String, isValidUUID(idStr) else { return }
            let content = String(rawNote[endRange.upperBound...])
            if let bodyVal = obj["body"] {
                guard let sep = safeNonNegativeInteger(bodyVal) else { return }
                let div = "\n<!-- treesheets-ts:body/\(sep) -->\n"
                guard let divRange = content.range(of: div, options: .literal) else { return }
                cell.note = String(content[..<divRange.lowerBound])
                cell.markdown = String(content[divRange.upperBound...])
            } else {
                cell.note = content
            }
            cell.nodeId = idStr
        } else if let bodyVal = obj["body"] {
            guard let sep = safeNonNegativeInteger(bodyVal) else { return }
            let content = String(rawNote[endRange.upperBound...])
            let div = "\n<!-- treesheets-ts:body/\(sep) -->\n"
            guard let divRange = content.range(of: div, options: .literal) else { return }
            cell.note = String(content[..<divRange.lowerBound])
            cell.markdown = String(content[divRange.upperBound...])
        } else {
            cell.note = String(rawNote[endRange.upperBound...])
        }
    }
}
