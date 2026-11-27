import AppKit
import Combine
import Foundation
import SQLite3

/// Swift 无法直接桥接 C 宏 SQLITE_TRANSIENT，需显式转换以让 SQLite 拷贝临时字符串缓冲区，避免悬垂指针
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@MainActor
final class HistoryStore: ObservableObject {
    static let maxUnpinnedItems = 50
    static let maxRetentionInterval: TimeInterval = 7 * 24 * 60 * 60

    @Published private(set) var items: [HistoryItem] = []

    private let baseDirectory: URL
    private let payloadsDirectory: URL
    private let thumbnailsDirectory: URL
    private let databaseURL: URL

    private var db: OpaquePointer?
    private let thumbnailCache = NSCache<NSString, NSImage>()
    private var pruneTimer: Timer?

    init(baseDirectory: URL? = nil) {
        let resolvedBase: URL
        if let baseDirectory {
            resolvedBase = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            resolvedBase = appSupport.appendingPathComponent("ClipV", isDirectory: true)
        }

        self.baseDirectory = resolvedBase
        self.payloadsDirectory = resolvedBase.appendingPathComponent("Payloads", isDirectory: true)
        self.thumbnailsDirectory = resolvedBase.appendingPathComponent("Thumbnails", isDirectory: true)
        self.databaseURL = resolvedBase.appendingPathComponent("history.sqlite3")
        self.thumbnailCache.countLimit = 100

        prepareDirectories()
        openDatabase()
        createSchemaIfNeeded()
        pruneExpiredAndOverflow()
        reloadItems()
        sweepOrphanFiles()
        startHourlyPruneTimer()
    }

    deinit {
        pruneTimer?.invalidate()
        if let db {
            sqlite3_close(db)
        }
    }

    // MARK: - Public Mutations

    @discardableResult
    func save(_ entry: CapturedClipboardEntry) -> HistoryItem? {
        let now = Date().timeIntervalSince1970
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary

        guard let encodedPayload = try? encoder.encode(entry.payload) else {
            return nil
        }

        if let existing = findItem(byContentHash: entry.contentHash) {
            let payloadFile = existing.payloadFile
            let payloadURL = payloadsDirectory.appendingPathComponent(payloadFile)
            guard (try? encodedPayload.write(to: payloadURL, options: .atomic)) != nil else {
                return nil
            }

            let thumbnailFile: String?
            var effectiveWidth = entry.imageWidth
            var effectiveHeight = entry.imageHeight

            if let thumbData = entry.thumbnailPNGData {
                let name = "\(existing.id).png"
                let thumbURL = thumbnailsDirectory.appendingPathComponent(name)
                try? thumbData.write(to: thumbURL, options: .atomic)
                thumbnailCache.removeObject(forKey: name as NSString)
                thumbnailFile = name
            } else if entry.remoteImageURL != nil, let existingThumb = existing.thumbnailFile {
                // 重复复制含远端图片的网页图文时，保留上次已异步下载好的缩略图，避免闪烁与重复清理
                thumbnailFile = existingThumb
                effectiveWidth = existingWidthOrFallback(entry.imageWidth, fallback: existing.imageWidth)
                effectiveHeight = existingWidthOrFallback(entry.imageHeight, fallback: existing.imageHeight)
            } else {
                if let oldThumb = existing.thumbnailFile {
                    removeFileIfExists(thumbnailsDirectory.appendingPathComponent(oldThumb))
                    thumbnailCache.removeObject(forKey: oldThumb as NSString)
                }
                thumbnailFile = nil
            }

            updateExistingRow(
                id: existing.id,
                entry: entry,
                imageWidth: effectiveWidth,
                imageHeight: effectiveHeight,
                thumbnailFile: thumbnailFile,
                payloadSize: encodedPayload.count,
                now: now
            )
            pruneExpiredAndOverflow(now: now)
            reloadItems()
            return items.first { $0.id == existing.id }
        } else {
            let id = UUID().uuidString.lowercased()
            let payloadFile = "\(id).clipv"
            let payloadURL = payloadsDirectory.appendingPathComponent(payloadFile)
            guard (try? encodedPayload.write(to: payloadURL, options: .atomic)) != nil else {
                return nil
            }

            var thumbnailFile: String?
            if let thumbData = entry.thumbnailPNGData {
                let name = "\(id).png"
                let thumbURL = thumbnailsDirectory.appendingPathComponent(name)
                if (try? thumbData.write(to: thumbURL, options: .atomic)) != nil {
                    thumbnailFile = name
                }
            }

            let inserted = insertRow(
                id: id,
                entry: entry,
                thumbnailFile: thumbnailFile,
                payloadFile: payloadFile,
                payloadSize: encodedPayload.count,
                now: now
            )

            guard inserted else {
                removeFileIfExists(payloadURL)
                if let thumbnailFile {
                    removeFileIfExists(thumbnailsDirectory.appendingPathComponent(thumbnailFile))
                }
                return nil
            }

            pruneExpiredAndOverflow(now: now)
            reloadItems()
            return items.first { $0.id == id }
        }
    }

    func togglePin(id: String) {
        guard let current = items.first(where: { $0.id == id }) else { return }
        let nextPinned = current.isPinned ? 0 : 1
        let sql = "UPDATE history_items SET is_pinned = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, Int32(nextPinned))
            bindText(stmt, index: 2, value: id)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        // 取消置顶后若超出 50 条或已超过 7 天，立即按淘汰策略收敛
        if nextPinned == 0 {
            pruneExpiredAndOverflow()
        }
        reloadItems()
    }

    func touch(id: String) {
        let now = Date().timeIntervalSince1970
        let sql = "UPDATE history_items SET created_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, now)
            bindText(stmt, index: 2, value: id)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        reloadItems()
    }

    func delete(id: String) {
        guard let target = items.first(where: { $0.id == id }) else { return }
        let sql = "DELETE FROM history_items WHERE id = ?;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, index: 1, value: id)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        cleanupArtifacts(payloadFile: target.payloadFile, thumbnailFile: target.thumbnailFile)
        reloadItems()
    }

    func clearUnpinned() {
        let unpinned = items.filter { !$0.isPinned }
        guard !unpinned.isEmpty else { return }

        executeSQL("DELETE FROM history_items WHERE is_pinned = 0;")
        for item in unpinned {
            cleanupArtifacts(payloadFile: item.payloadFile, thumbnailFile: item.thumbnailFile)
        }
        reloadItems()
    }

    /// 异步拉取或历史回填缩略图完成后写盘并刷新列表
    func updateThumbnail(id: String, pngData: Data, pixelWidth: Int, pixelHeight: Int) {
        guard items.contains(where: { $0.id == id }) else { return }
        let fileName = "\(id).png"
        let thumbURL = thumbnailsDirectory.appendingPathComponent(fileName)
        guard (try? pngData.write(to: thumbURL, options: .atomic)) != nil else { return }
        thumbnailCache.removeObject(forKey: fileName as NSString)

        let sql = """
        UPDATE history_items
        SET thumbnail_file = ?, image_width = ?, image_height = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, index: 1, value: fileName)
            sqlite3_bind_int64(stmt, 2, sqlite3_int64(pixelWidth))
            sqlite3_bind_int64(stmt, 3, sqlite3_int64(pixelHeight))
            bindText(stmt, index: 4, value: id)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        reloadItems()
    }

    func updatePayload(id: String, payload: ClipVPayload) {
        guard let target = items.first(where: { $0.id == id }) else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let encoded = try? encoder.encode(payload) else { return }
        let payloadURL = payloadsDirectory.appendingPathComponent(target.payloadFile)
        guard (try? encoded.write(to: payloadURL, options: .atomic)) != nil else { return }

        let sql = "UPDATE history_items SET payload_size = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, sqlite3_int64(encoded.count))
            bindText(stmt, index: 2, value: id)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - Public Queries

    func loadPayload(for item: HistoryItem) -> ClipVPayload? {
        let url = payloadsDirectory.appendingPathComponent(item.payloadFile)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(ClipVPayload.self, from: data)
    }

    func thumbnailImage(for item: HistoryItem) -> NSImage? {
        guard let thumbnailFile = item.thumbnailFile else { return nil }
        let cacheKey = thumbnailFile as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }
        let url = thumbnailsDirectory.appendingPathComponent(thumbnailFile)
        guard let image = NSImage(contentsOf: url) else { return nil }
        thumbnailCache.setObject(image, forKey: cacheKey)
        return image
    }

    func thumbnailPNGData(for item: HistoryItem) -> Data? {
        guard let thumbnailFile = item.thumbnailFile else { return nil }
        let url = thumbnailsDirectory.appendingPathComponent(thumbnailFile)
        return try? Data(contentsOf: url)
    }

    func pruneExpiredAndOverflow(now: TimeInterval = Date().timeIntervalSince1970) {
        let cutoff = now - Self.maxRetentionInterval
        let selectObsoleteSQL = """
        SELECT id, payload_file, thumbnail_file
        FROM history_items
        WHERE is_pinned = 0
          AND (
            created_at < ?
            OR id NOT IN (
                SELECT id FROM history_items
                WHERE is_pinned = 0
                ORDER BY created_at DESC
                LIMIT ?
            )
          );
        """

        var obsolete: [(id: String, payload: String, thumbnail: String?)] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selectObsoleteSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, cutoff)
            sqlite3_bind_int(stmt, 2, Int32(Self.maxUnpinnedItems))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = columnString(stmt, index: 0),
                   let payload = columnString(stmt, index: 1) {
                    let thumb = columnString(stmt, index: 2)
                    obsolete.append((id, payload, thumb))
                }
            }
        }
        sqlite3_finalize(stmt)

        guard !obsolete.isEmpty else { return }

        let deleteSQL = "DELETE FROM history_items WHERE id = ?;"
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, deleteSQL, -1, &delStmt, nil) == SQLITE_OK {
            for entry in obsolete {
                sqlite3_reset(delStmt)
                sqlite3_clear_bindings(delStmt)
                bindText(delStmt, index: 1, value: entry.id)
                sqlite3_step(delStmt)
                cleanupArtifacts(payloadFile: entry.payload, thumbnailFile: entry.thumbnail)
            }
        }
        sqlite3_finalize(delStmt)
    }

    // MARK: - Private Storage Helpers

    private func prepareDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: payloadsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
    }

    private func openDatabase() {
        if sqlite3_open(databaseURL.path, &db) == SQLITE_OK {
            executeSQL("PRAGMA journal_mode = WAL;")
            executeSQL("PRAGMA synchronous = NORMAL;")
        }
    }

    private func createSchemaIfNeeded() {
        let schema = """
        CREATE TABLE IF NOT EXISTS history_items (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            plain_text TEXT,
            image_width INTEGER,
            image_height INTEGER,
            thumbnail_file TEXT,
            payload_file TEXT NOT NULL,
            payload_size INTEGER NOT NULL,
            source_bundle_id TEXT,
            content_hash TEXT NOT NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_history_sort ON history_items(is_pinned DESC, created_at DESC);
        CREATE UNIQUE INDEX IF NOT EXISTS idx_content_hash ON history_items(content_hash);
        """
        executeSQL(schema)
    }

    private func reloadItems() {
        let sql = """
        SELECT id, kind, plain_text, image_width, image_height, thumbnail_file,
               payload_file, payload_size, source_bundle_id, content_hash, is_pinned, created_at
        FROM history_items
        ORDER BY is_pinned DESC, created_at DESC;
        """
        var loaded: [HistoryItem] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let row = readHistoryItem(from: stmt) {
                    loaded.append(row)
                }
            }
        }
        sqlite3_finalize(stmt)
        items = loaded
    }

    private func findItem(byContentHash hash: String) -> HistoryItem? {
        let sql = """
        SELECT id, kind, plain_text, image_width, image_height, thumbnail_file,
               payload_file, payload_size, source_bundle_id, content_hash, is_pinned, created_at
        FROM history_items
        WHERE content_hash = ?
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bindText(stmt, index: 1, value: hash)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readHistoryItem(from: stmt)
    }

    private func insertRow(
        id: String,
        entry: CapturedClipboardEntry,
        thumbnailFile: String?,
        payloadFile: String,
        payloadSize: Int,
        now: TimeInterval
    ) -> Bool {
        let sql = """
        INSERT INTO history_items (
            id, kind, plain_text, image_width, image_height, thumbnail_file,
            payload_file, payload_size, source_bundle_id, content_hash, is_pinned, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }

        bindText(stmt, index: 1, value: id)
        bindText(stmt, index: 2, value: entry.kind.rawValue)
        bindOptionalText(stmt, index: 3, value: entry.plainText)
        bindOptionalInt(stmt, index: 4, value: entry.imageWidth)
        bindOptionalInt(stmt, index: 5, value: entry.imageHeight)
        bindOptionalText(stmt, index: 6, value: thumbnailFile)
        bindText(stmt, index: 7, value: payloadFile)
        sqlite3_bind_int64(stmt, 8, sqlite3_int64(payloadSize))
        bindOptionalText(stmt, index: 9, value: entry.sourceBundleID)
        bindText(stmt, index: 10, value: entry.contentHash)
        sqlite3_bind_double(stmt, 11, now)

        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func existingWidthOrFallback(_ primary: Int?, fallback: Int?) -> Int? {
        primary ?? fallback
    }

    private func updateExistingRow(
        id: String,
        entry: CapturedClipboardEntry,
        imageWidth: Int?,
        imageHeight: Int?,
        thumbnailFile: String?,
        payloadSize: Int,
        now: TimeInterval
    ) {
        let sql = """
        UPDATE history_items
        SET kind = ?,
            plain_text = ?,
            image_width = ?,
            image_height = ?,
            thumbnail_file = ?,
            payload_size = ?,
            source_bundle_id = ?,
            created_at = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }

        bindText(stmt, index: 1, value: entry.kind.rawValue)
        bindOptionalText(stmt, index: 2, value: entry.plainText)
        bindOptionalInt(stmt, index: 3, value: imageWidth)
        bindOptionalInt(stmt, index: 4, value: imageHeight)
        bindOptionalText(stmt, index: 5, value: thumbnailFile)
        sqlite3_bind_int64(stmt, 6, sqlite3_int64(payloadSize))
        bindOptionalText(stmt, index: 7, value: entry.sourceBundleID)
        sqlite3_bind_double(stmt, 8, now)
        bindText(stmt, index: 9, value: id)

        sqlite3_step(stmt)
    }

    private func readHistoryItem(from stmt: OpaquePointer?) -> HistoryItem? {
        guard let id = columnString(stmt, index: 0),
              let kindRaw = columnString(stmt, index: 1),
              let kind = HistoryItemKind(rawValue: kindRaw),
              let payloadFile = columnString(stmt, index: 6),
              let contentHash = columnString(stmt, index: 9)
        else {
            return nil
        }

        let plainText = columnString(stmt, index: 2)
        let imageWidth = columnOptionalInt(stmt, index: 3)
        let imageHeight = columnOptionalInt(stmt, index: 4)
        let thumbnailFile = columnString(stmt, index: 5)
        let payloadSize = Int(sqlite3_column_int64(stmt, 7))
        let sourceBundleID = columnString(stmt, index: 8)
        let isPinned = sqlite3_column_int(stmt, 10) != 0
        let createdAt = sqlite3_column_double(stmt, 11)

        return HistoryItem(
            id: id,
            kind: kind,
            plainText: plainText,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            thumbnailFile: thumbnailFile,
            payloadFile: payloadFile,
            payloadSize: payloadSize,
            sourceBundleID: sourceBundleID,
            contentHash: contentHash,
            isPinned: isPinned,
            createdAt: createdAt
        )
    }

    private func cleanupArtifacts(payloadFile: String, thumbnailFile: String?) {
        removeFileIfExists(payloadsDirectory.appendingPathComponent(payloadFile))
        if let thumbnailFile {
            removeFileIfExists(thumbnailsDirectory.appendingPathComponent(thumbnailFile))
            thumbnailCache.removeObject(forKey: thumbnailFile as NSString)
        }
    }

    /// 清理异常断电或强杀遗留的无主快照与缩略图文件
    private func sweepOrphanFiles() {
        let validPayloads = Set(items.map(\.payloadFile))
        let validThumbnails = Set(items.compactMap(\.thumbnailFile))
        let fm = FileManager.default

        if let payloadFiles = try? fm.contentsOfDirectory(atPath: payloadsDirectory.path) {
            for file in payloadFiles where !validPayloads.contains(file) {
                removeFileIfExists(payloadsDirectory.appendingPathComponent(file))
            }
        }
        if let thumbFiles = try? fm.contentsOfDirectory(atPath: thumbnailsDirectory.path) {
            for file in thumbFiles where !validThumbnails.contains(file) {
                removeFileIfExists(thumbnailsDirectory.appendingPathComponent(file))
            }
        }
    }

    private func startHourlyPruneTimer() {
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pruneExpiredAndOverflow()
                self.reloadItems()
            }
        }
    }

    private func removeFileIfExists(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func executeSQL(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer?, index: Int32, value: Int?) {
        if let value {
            sqlite3_bind_int64(stmt, index, sqlite3_int64(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnString(_ stmt: OpaquePointer?, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index)
        else {
            return nil
        }
        return String(cString: cStr)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer?, index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(stmt, index))
    }
}
