import Foundation

/// Snapshot-safe secondary indexes. Copying a catalog for publication shares the
/// inner dictionaries and pages until one is changed. Slot numbers never move.
struct ClassificationIndex: Equatable, Sendable {
    static let pageSize = 512
    struct Entry: Hashable, Sendable {
        let platform: String
        let id: String
    }

    struct Page: Sendable {
        var rows: [VideoClassification] = []
        var oldest: Int?
        var revision = UUID()

        mutating func put(_ row: VideoClassification, at offset: Int) {
            if offset == rows.count { rows.append(row) } else { rows[offset] = row }
            if oldest == offset {
                oldest = rows.indices.filter { rows[$0].source == .model }
                    .min { rows[$0].updatedAtMilliseconds < rows[$1].updatedAtMilliseconds }
            } else if row.source == .model,
                      oldest.map({ rows[$0].updatedAtMilliseconds > row.updatedAtMilliseconds }) ?? true {
                oldest = offset
            }
        }
    }

    private(set) var pages: [Page] = []
    private(set) var automaticCount = 0
    private(set) var invalidRecord = false
    private var recordIDs = Buckets<String, Bool>()
    private var entries = Buckets<Entry, [String: Int]>()
    private var creators = Buckets<String, Set<Int>>()
    var count: Int { pages.last.map { (pages.count - 1) * Self.pageSize + $0.rows.count } ?? 0 }
    var rows: [VideoClassification] { pages.flatMap(\.rows) }

    private struct Buckets<Key: Hashable & Sendable, Value: Sendable>: Sendable {
        private var storage = Array(repeating: [Key: Value](), count: 256)
        subscript(_ key: Key) -> Value? {
            get { storage[key.hashValue & 255][key] }
            _modify { yield &storage[key.hashValue & 255][key] }
        }
        var keys: [Key] { storage.flatMap(\.keys) }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pages.count == rhs.pages.count && zip(lhs.pages, rhs.pages).allSatisfy {
            $0.revision == $1.revision || $0.rows == $1.rows
        }
    }

    init(_ rows: [VideoClassification] = []) {
        for row in rows { insert(row, at: count) }
    }

    private subscript(_ slot: Int) -> VideoClassification {
        pages[slot / Self.pageSize].rows[slot % Self.pageSize]
    }

    func lookup(type: String, platform: String, id: String) -> VideoClassification? {
        entries[Entry(platform: platform, id: id)]?[type].map { self[$0] }
    }

    func matches(platform: String, id: String) -> [VideoClassification] {
        entries[Entry(platform: platform, id: id)]?.values.map { self[$0] } ?? []
    }

    func histogram(_ key: String) -> CreatorTagHistogram? {
        guard let slots = creators[key], let first = slots.first else { return nil }
        let row = self[first]
        var result = CreatorTagHistogram(classifierTypeID: row.classifierTypeID, platformID: row.platformID,
                                         creatorID: row.creatorID)
        var latest = Int64.min
        for position in slots {
            let item = self[position]
            latest = max(latest, item.updatedAtMilliseconds)
            result.record(item.tags, at: latest)
        }
        return result
    }

    var histograms: [CreatorTagHistogram] { creators.keys.compactMap(histogram) }

    private mutating func insert(_ row: VideoClassification, at slot: Int) {
        // A bulk import must be safe to publish without rescanning all rows
        // on every settings change, collection event or classification.
        if recordIDs[row.id] != nil || row.id.isEmpty || row.classifierTypeID.isEmpty ||
            row.platformID.isEmpty || row.entryID.isEmpty ||
            row.tags.contains(where: { !(ScoredTag.minConfidence...ScoredTag.maxConfidence).contains($0.confidence) }) {
            invalidRecord = true
        }
        recordIDs[row.id] = true
        let page = slot / Self.pageSize
        if pages.count == page { pages.append(Page()) }
        pages[page].put(row, at: slot % Self.pageSize)
        let key = Entry(platform: row.platformID, id: row.entryID)
        if entries[key] == nil { entries[key] = [:] }
        if entries[key]?.updateValue(slot, forKey: row.classifierTypeID) != nil { invalidRecord = true }
        if creators[row.creatorKey] == nil { creators[row.creatorKey] = [] }
        creators[row.creatorKey]?.insert(slot)
        if row.source == .model { automaticCount += 1 }
    }

    private func oldestAutomatic() -> Int? {
        var victim: Int?
        for i in pages.indices {
            guard let offset = pages[i].oldest else { continue }
            let slot = i * Self.pageSize + offset
            if let old = victim, self[old].updatedAtMilliseconds <= self[slot].updatedAtMilliseconds { continue }
            victim = slot
        }
        return victim
    }

    mutating func upsert(_ row: VideoClassification, limit: Int) {
        let key = Entry(platform: row.platformID, id: row.entryID)
        var slot = entries[key]?[row.classifierTypeID]
        if slot == nil, row.source == .model, automaticCount >= limit {
            guard let victim = oldestAutomatic(),
                  self[victim].updatedAtMilliseconds <= row.updatedAtMilliseconds else { return }
            slot = victim
        }
        if let slot {
            let old = self[slot]
            guard old.source != .humanCorrected || row.source == .humanCorrected else { return }
            if old == row { return }
            recordIDs[old.id] = nil
            let previous = Entry(platform: old.platformID, id: old.entryID)
            entries[previous]?[old.classifierTypeID] = nil
            if entries[previous]?.isEmpty == true { entries[previous] = nil }
            creators[old.creatorKey]?.remove(slot)
            if creators[old.creatorKey]?.isEmpty == true { creators[old.creatorKey] = nil }
            if old.source == .model { automaticCount -= 1 }
        }
        let target = slot ?? count
        insert(row, at: target)
        pages[target / Self.pageSize].revision = UUID()
    }
}

private extension VideoClassification {
    var creatorKey: String {
        CreatorTagHistogram.key(classifierTypeID: classifierTypeID, platformID: platformID, creatorID: creatorID)
    }
}
