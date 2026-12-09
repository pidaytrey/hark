import Foundation
import SQLite3

struct Transcript: Identifiable, Equatable {
    var id: String
    var created: Date
    var source: String       // dictate | file
    var appName: String
    var appBundle: String
    var status: String       // recording | queued | transcribing | done | empty | failed | cancelled
    var text: String
    var rawText: String
    var duration: Double
    var audioFile: String    // file name inside the audio folder; "" once deleted
    var fileName: String     // original name for uploaded files
    var pinned: Bool
    var error: String

    var audioURL: URL? { audioFile.isEmpty ? nil : Paths.audio.appendingPathComponent(audioFile) }
    var hasAudio: Bool { audioURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    var title: String {
        switch status {
        case "done": return text.replacingOccurrences(of: "\n", with: " ")
        case "recording": return "Recording…"
        case "queued": return fileName.isEmpty ? "Waiting to transcribe…" : "Waiting: \(fileName)"
        case "transcribing": return fileName.isEmpty ? "Transcribing…" : "Transcribing \(fileName)…"
        case "empty": return "No speech detected"
        case "cancelled": return "Cancelled recording"
        default: return "Failed: \(fileName.isEmpty ? "recording" : fileName)"
        }
    }

    var statusLabel: String {
        switch status {
        case "done": return "Success"
        case "empty": return "No speech"
        default: return status.prefix(1).uppercased() + status.dropFirst()
        }
    }
}

/// SQLite-backed transcript history. Every write is committed to disk before it returns.
final class Store {
    static let shared = Store()
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "hark.store")
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {
        if sqlite3_open(Paths.db.path, &db) != SQLITE_OK {
            Log.write("store: cannot open database")
        }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=FULL")
        exec("""
            CREATE TABLE IF NOT EXISTS transcripts(
              id TEXT PRIMARY KEY, created REAL, source TEXT, app_name TEXT, app_bundle TEXT,
              status TEXT, text TEXT, raw_text TEXT, duration REAL, audio_file TEXT,
              file_name TEXT, pinned INTEGER, error TEXT)
            """)
        exec("CREATE INDEX IF NOT EXISTS idx_created ON transcripts(created)")
    }

    private func exec(_ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            Log.write("store: \(String(cString: sqlite3_errmsg(db))) in \(sql.prefix(60))")
        }
    }

    private func prepare(_ sql: String, _ args: [Any?]) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            Log.write("store: \(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        for (i, arg) in args.enumerated() {
            let n = Int32(i + 1)
            switch arg {
            case let v as String: sqlite3_bind_text(stmt, n, v, -1, transient)
            case let v as Double: sqlite3_bind_double(stmt, n, v)
            case let v as Int: sqlite3_bind_int64(stmt, n, Int64(v))
            case let v as Bool: sqlite3_bind_int64(stmt, n, v ? 1 : 0)
            default: sqlite3_bind_null(stmt, n)
            }
        }
        return stmt
    }

    private func run(_ sql: String, _ args: [Any?] = [], notify: Bool = true) {
        queue.sync {
            guard let stmt = prepare(sql, args) else { return }
            if sqlite3_step(stmt) != SQLITE_DONE {
                Log.write("store: \(String(cString: sqlite3_errmsg(db)))")
            }
            sqlite3_finalize(stmt)
        }
        if notify { onMain { NotificationCenter.default.post(name: .storeChanged, object: nil) } }
    }

    private func query(_ sql: String, _ args: [Any?] = []) -> [Transcript] {
        queue.sync {
            guard let stmt = prepare(sql, args) else { return [] }
            defer { sqlite3_finalize(stmt) }
            var rows: [Transcript] = []
            func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(Transcript(
                    id: text(0), created: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                    source: text(2), appName: text(3), appBundle: text(4), status: text(5),
                    text: text(6), rawText: text(7), duration: sqlite3_column_double(stmt, 8),
                    audioFile: text(9), fileName: text(10), pinned: sqlite3_column_int64(stmt, 11) != 0,
                    error: text(12)))
            }
            return rows
        }
    }

    private let columns = "id, created, source, app_name, app_bundle, status, text, raw_text, duration, audio_file, file_name, pinned, error"

    // MARK: writes

    func insert(_ t: Transcript) {
        run("INSERT OR REPLACE INTO transcripts(\(columns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
            [t.id, t.created.timeIntervalSince1970, t.source, t.appName, t.appBundle, t.status, t.text,
             t.rawText, t.duration, t.audioFile, t.fileName, t.pinned, t.error])
    }

    func setStatus(_ id: String, _ status: String, error: String = "") {
        run("UPDATE transcripts SET status=?, error=? WHERE id=?", [status, error, id])
    }

    func setDuration(_ id: String, _ duration: Double) {
        run("UPDATE transcripts SET duration=? WHERE id=?", [duration, id])
    }

    func setResult(_ id: String, text: String, raw: String) {
        run("UPDATE transcripts SET status='done', error='', text=?, raw_text=? WHERE id=?", [text, raw, id])
    }

    func setPinned(_ id: String, _ pinned: Bool) {
        run("UPDATE transcripts SET pinned=? WHERE id=?", [pinned, id])
    }

    func clearAudio(_ id: String) {
        run("UPDATE transcripts SET audio_file='' WHERE id=?", [id], notify: false)
    }

    func delete(_ id: String) {
        run("DELETE FROM transcripts WHERE id=?", [id])
    }

    // MARK: reads

    func get(_ id: String) -> Transcript? {
        query("SELECT \(columns) FROM transcripts WHERE id=?", [id]).first
    }

    /// `everything: false` leaves out rows with nothing to read yet: in-progress ones and silent recordings.
    func list(search: String = "", limit: Int = 1000, everything: Bool = true) -> [Transcript] {
        var sql = "SELECT \(columns) FROM transcripts WHERE 1=1"
        var args: [Any?] = []
        if !everything { sql += " AND status IN ('done','failed','cancelled')" }
        // Every word must appear somewhere in the text, app name or file name.
        for word in search.trimmingCharacters(in: .whitespaces).split(separator: " ") {
            sql += " AND (text LIKE ? OR app_name LIKE ? OR file_name LIKE ?)"
            let pattern = "%\(word)%"
            args += [pattern, pattern, pattern]
        }
        sql += " ORDER BY created DESC LIMIT ?"
        args.append(limit)
        return query(sql, args)
    }

    func withStatus(_ statuses: [String]) -> [Transcript] {
        let marks = statuses.map { _ in "?" }.joined(separator: ",")
        return query("SELECT \(columns) FROM transcripts WHERE status IN (\(marks)) ORDER BY created ASC", statuses)
    }

    func withAudio() -> [Transcript] {
        query("SELECT \(columns) FROM transcripts WHERE audio_file != ''")
    }

    func lastDone() -> Transcript? {
        query("SELECT \(columns) FROM transcripts WHERE status='done' ORDER BY created DESC LIMIT 1").first
    }

    // MARK: safety copies

    /// One snapshot of the database per day, keeping the newest seven.
    func backupIfNeeded() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let target = Paths.backups.appendingPathComponent("hark-\(formatter.string(from: Date())).db")
        guard !FileManager.default.fileExists(atPath: target.path) else { return }
        let escaped = target.path.replacingOccurrences(of: "'", with: "''")
        queue.sync { exec("VACUUM INTO '\(escaped)'") }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: Paths.backups.path)) ?? [])
            .filter { $0.hasPrefix("hark-") && $0.hasSuffix(".db") }.sorted()
        for old in files.dropLast(7) {
            try? FileManager.default.removeItem(at: Paths.backups.appendingPathComponent(old))
        }
    }

    func exportMarkdown(to url: URL) throws {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var out = "# Hark transcripts\n\n"
        for t in list(limit: 1_000_000).reversed() where t.status == "done" {
            let origin = t.source == "file" ? t.fileName : t.appName
            out += "## \(formatter.string(from: t.created))\(origin.isEmpty ? "" : " · \(origin)")\n\n\(t.text)\n\n"
        }
        try out.write(to: url, atomically: true, encoding: .utf8)
    }
}
