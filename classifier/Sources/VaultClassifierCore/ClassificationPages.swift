import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension CodingUserInfoKey {
    static let tagPages = CodingUserInfoKey(rawValue: "vault.classificationPages")!
}

/// Immutable, content-addressed pages. Only the atomic state file publishes a
/// new generation. Plain Codable exports (including backups) remain self-contained.
enum ClassificationPages {
    struct Manifest: Codable, Equatable {
        let version: Int
        let count: Int
        let digests: [String]

        func check() throws {
            guard version == 1, count > 0, (count - 1) / ClassificationIndex.pageSize + 1 == digests.count,
                  Set(digests).count == digests.count,
                  digests.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy {
                      (48...57).contains($0) || (97...102).contains($0)
                  } }) else { throw invalid }
        }
    }

    struct Receipt {
        var manifest: Manifest?
        var digests: [UUID: String] = [:]
        var stamps: [String: Stamp] = [:]
    }

    struct Stamp: Equatable {
        let inode: UInt64
        let bytes: UInt64
        let modified: Date
        let change: Change?

        struct Change: Equatable {
            let device: Int64
            let seconds: Int64
            let nanoseconds: Int64
        }
    }

    /// Cleanup belongs only to files actually created by this attempt, never
    /// to a pre-existing page, an externally replaced file, or a committed page.
    final class Staging {
        private var owned: [URL: Stamp] = [:]
        func created(_ file: URL) throws { owned[file] = try stamp(file) }
        func committed() { owned.removeAll() }
        func cancel() {
            for (file, proof) in owned {
                guard (try? checkDirectory(file.deletingLastPathComponent())) != nil,
                      (try? stamp(file)) == proof, let data = try? Data(contentsOf: file),
                      digest(data) == file.lastPathComponent else { continue }
                try? FileManager.default.removeItem(at: file)
            }
            owned.removeAll()
        }
    }

    private static var invalid: StorageSchemaError { .unsupported("invalid or missing classification page") }
    static func directory(_ url: URL) -> URL { url.appendingPathExtension("tags") }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkDirectory(_ root: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw invalid }
    }

    static func requireNoOrphanPages(at url: URL) throws {
        let root = directory(url)
        do {
            try checkDirectory(root)
            guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else { throw invalid }
        } catch where LocalStateFile.isAbsent(error) { return }
    }

    private static func stamp(_ file: URL) throws -> Stamp {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let time = attrs[.modificationDate] as? Date,
              let bytes = attrs[.size] as? NSNumber else { throw invalid }
        // mtime and file size can be restored by an in-place writer. Only
        // reuse a digest with a kernel change timestamp and matching device.
        #if canImport(Darwin)
        var info = stat()
        guard file.withUnsafeFileSystemRepresentation({ path in
            path.map { lstat($0, &info) == 0 } ?? false
        }), (info.st_mode & S_IFMT) == S_IFREG else { throw invalid }
        let change = Stamp.Change(device: Int64(info.st_dev), seconds: Int64(info.st_ctimespec.tv_sec),
                                  nanoseconds: Int64(info.st_ctimespec.tv_nsec))
        #else
        let change: Stamp.Change? = nil
        #endif
        return Stamp(inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                     bytes: bytes.uint64Value, modified: time, change: change)
    }

    static func decode(_ data: Data, reader: Reader) throws -> LocalClassifierState {
        let decoder = JSONDecoder()
        decoder.userInfo[.tagPages] = reader
        return try decoder.decode(LocalClassifierState.self, from: data)
    }

    final class Reader {
        enum Mode { case load, header, verify }
        let url: URL
        let mode: Mode
        let previous: Receipt
        var receipt = Receipt()
        init(_ url: URL, _ mode: Mode, previous: Receipt = Receipt()) {
            self.url = url
            self.mode = mode
            self.previous = previous
        }

        func read(_ manifest: Manifest) throws -> ClassificationIndex {
            try manifest.check()
            receipt.manifest = manifest
            // The synchronous save admission checks structure. Only the serial
            // writer checks the old generation and publishes new references.
            if mode == .header { return ClassificationIndex() }
            let root = directory(url)
            try checkDirectory(root)
            var rows: [VideoClassification] = []
            for (i, hash) in manifest.digests.enumerated() {
                let file = root.appendingPathComponent(hash)
                let before = try stamp(file)
                receipt.stamps[hash] = before
                if mode == .verify, before.change != nil, before.inode != 0, previous.stamps[hash] == before { continue }
                let data = try Data(contentsOf: file)
                guard digest(data) == hash, try stamp(file) == before else { throw invalid }
                // Verification needs the exact bytes named by the manifest.
                // Full decoding is required only when loading into the catalog.
                if mode == .verify { continue }
                let page = try JSONDecoder().decode([VideoClassification].self, from: data)
                guard page.count == min(ClassificationIndex.pageSize, manifest.count - i * ClassificationIndex.pageSize)
                else { throw invalid }
                rows.append(contentsOf: page)
            }
            let index = ClassificationIndex(rows)
            for (page, hash) in zip(index.pages, manifest.digests) { receipt.digests[page.revision] = hash }
            return index
        }
    }

    /// Called only on the state IO queue. A failed write leaves the previous
    /// manifest usable. Reusing an existing filename requires identical bytes.
    static func stage(_ index: ClassificationIndex, at url: URL, previous: Receipt, staging: Staging) throws -> Receipt {
        guard index.count > ClassificationIndex.pageSize else { return Receipt() }
        let root = directory(url)
        do { try checkDirectory(root) } catch where LocalStateFile.isAbsent(error) {
            try VaultPrivateFile.createDirectory(at: root)
            try checkDirectory(root)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hashes: [String] = []
        var result = Receipt()
        for page in index.pages {
            let hash: String
            if let reused = previous.digests[page.revision], let proof = previous.stamps[reused] {
                hash = reused
                result.stamps[hash] = proof
            } else {
                let bytes = try encoder.encode(page.rows)
                hash = digest(bytes)
                let file = root.appendingPathComponent(hash)
                do {
                    _ = try stamp(file)
                    guard try Data(contentsOf: file) == bytes else { throw invalid }
                } catch where LocalStateFile.isAbsent(error) {
                    let temporary = root.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    try bytes.write(to: temporary, options: .withoutOverwriting)
                    try VaultPrivateFile.restrict(temporary)
                    try FileManager.default.moveItem(at: temporary, to: file)
                    try staging.created(file)
                }
                result.stamps[hash] = try stamp(file)
            }
            result.digests[page.revision] = hash
            hashes.append(hash)
        }
        result.manifest = Manifest(version: 1, count: index.count, digests: hashes)
        try result.manifest?.check()
        return result
    }

    static func verifyStaged(_ receipt: Receipt, previous: Receipt, at url: URL) throws {
        guard let manifest = receipt.manifest else { return }
        let root = directory(url)
        try checkDirectory(root)
        for hash in manifest.digests where previous.stamps[hash] == nil {
            let file = root.appendingPathComponent(hash)
            guard try stamp(file) == receipt.stamps[hash],
                  digest(try Data(contentsOf: file)) == hash else { throw invalid }
        }
    }

    /// Never sweep unknown files. Reclaim only superseded pages with the
    /// expected digest after the main file has committed.
    static func retire(_ previous: Receipt, keeping receipt: Receipt, at url: URL) {
        let root = directory(url)
        guard let old = previous.manifest, (try? checkDirectory(root)) != nil else { return }
        for hash in Set(old.digests).subtracting(receipt.manifest?.digests ?? []) {
            let file = root.appendingPathComponent(hash)
            guard (try? stamp(file)) != nil, let bytes = try? Data(contentsOf: file), digest(bytes) == hash else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
