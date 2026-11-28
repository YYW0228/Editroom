import AppKit

/// Local publish pipeline: renders the cut with one of the platform presets
/// (YouTube / Bilibili / Vimeo / WeChat) and drops the finished file plus a
/// metadata sidecar into a queue folder. Uploading stays somebody else's job:
/// an optional hook command runs with the file on hand, so no platform
/// credentials are ever held here.
enum PublishPipeline {
    struct Preset {
        let label: String
        let height: Int
        let codec: ExportSettings.Codec
        let bitrateKbps: Int
        let loudness: Double
        let note: String
    }

    /// Encoding recipes per platform, from their public upload guides.
    static let presets: [(name: String, preset: Preset)] = [
        ("youtube", Preset(label: "YouTube", height: 1080, codec: .h264, bitrateKbps: 16_000, loudness: -14,
                           note: "1080p H.264, AAC; YouTube normalises loudness on ingest.")),
        ("bilibili", Preset(label: "Bilibili", height: 1080, codec: .h264, bitrateKbps: 20_000, loudness: -16,
                             note: "1080p high-bitrate H.264; Bilibili re-encodes, start rich.")),
        ("vimeo", Preset(label: "Vimeo", height: 1080, codec: .hevc, bitrateKbps: 10_000, loudness: -18,
                         note: "1080p HEVC; Vimeo's own transcode handles the rest.")),
        ("wechat", Preset(label: "WeChat Channels", height: 1080, codec: .h264, bitrateKbps: 8_000, loudness: -16,
                          note: "1080p H.264; Channels compresses hard, so the source stays modest.")),
    ]

    static var names: [String] { presets.map(\.name) }

    static func settings(for preset: Preset) -> ExportSettings {
        var s = ExportSettings()
        s.height = preset.height
        s.codec = preset.codec
        s.loudness = preset.loudness
        s.bitrateKbps = preset.bitrateKbps
        return s
    }

    /// The queue folder: Movies/Editroom Publish Queue, made if it isn't there.
    static func defaultFolder() -> URL {
        let url = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Editroom Publish Queue")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The metadata sidecar sits next to the video, same stem + `.metadata.json`.
    static func metadataURL(for file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("metadata.json")
    }

    static func writeJSON(_ obj: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    /// One line per publish, so the queue folder keeps a running log.
    static func log(_ line: [String: Any], in folder: URL) {
        let url = folder.appendingPathComponent("publish-log.jsonl")
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        let payload = data + Data("\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: payload)
        } else {
            try? payload.write(to: url)
        }
    }

    /// Quote a path for the shell, single-quotes and all.
    static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs the optional upload command with the finished file on hand. `{file}`,
    /// `{metadata}`, `{preset}` and `{title}` are filled in (quoted), and the same
    /// values sit in PUBLISH_* environment variables. A hook that fails leaves a
    /// note in the report; the queued file is never thrown away for it.
    /// Returns a hook report: ran, exit status and the tail of the output.
    static func runHook(_ command: String, file: URL, metadata: URL, preset: String, title: String) -> [String: Any] {
        var script = command
        for (placeholder, value) in [("{file}", file.path), ("{metadata}", metadata.path), ("{preset}", preset), ("{title}", title)] {
            script = script.replacingOccurrences(of: placeholder, with: placeholder == "{title}" ? quoted(title) : quoted(value))
        }
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("editroom-publish-hook.txt")
        try? Data().write(to: outURL)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", script]
        var env = ProcessInfo.processInfo.environment
        env["PUBLISH_FILE"] = file.path
        env["PUBLISH_METADATA"] = metadata.path
        env["PUBLISH_PRESET"] = preset
        env["PUBLISH_TITLE"] = title
        p.environment = env
        if let out = try? FileHandle(forWritingTo: outURL) {
            p.standardOutput = out
            p.standardError = out
        }
        do { try p.run() } catch {
            return ["ran": false, "exit": "spawn failed", "error": "\(error)"]
        }
        let deadline = Date().addingTimeInterval(120)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.25) }
        var report: [String: Any] = ["ran": true]
        if p.isRunning {
            p.terminate()
            report["exit"] = "timed out after 120s"
        } else {
            report["exit"] = p.terminationStatus
        }
        if let tail = try? String(contentsOf: outURL, encoding: .utf8) {
            let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            report["output"] = String(trimmed.suffix(2_000))
        }
        try? FileManager.default.removeItem(at: outURL)
        return report
    }
}

/// An error meant to be shown to the person: the tool wraps it, the sheet
/// displays it. Message text is the whole of it.
struct PublishFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

extension PublishPipeline {
    /// The whole publish run, shared by the MCP tool and the File ▸ Publish…
    /// sheet so the two can never drift: make sure the cut is finished, render it
    /// with the preset's settings, write the sidecar and the queue log, then
    /// (optionally) run the upload hook. Returns the same dictionary the tool
    /// reports: status, platform, file, metadata and the hook's report.
    @MainActor
    static func publish(model: EditorModel, presetName: String, title rawTitle: String,
                        description: String = "", tags: [String] = [], category: String = "",
                        visibility: String = "unlisted", directory: URL? = nil,
                        hook: String? = nil) async throws -> [String: Any] {
        model.commitLive()
        let q = model.project
        guard !q.clips.isEmpty else { throw PublishFailure("The timeline is empty; nothing to publish.") }
        let pname = presetName.lowercased()
        guard let entry = presets.first(where: { $0.name == pname }) else {
            throw PublishFailure("preset is one of \(names.joined(separator: ", ")); list_publish_presets says what each wants.")
        }
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? model.title : trimmed
        guard ["public", "unlisted", "private"].contains(visibility) else {
            throw PublishFailure("visibility is public, unlisted or private.")
        }
        let s = settings(for: entry.preset)
        let fm = FileManager.default
        let folder: URL = try {
            if let u = directory {
                do { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
                catch { throw PublishFailure("Can't make \(u.path): \(error.localizedDescription)") }
                return u
            }
            return defaultFolder()
        }()
        guard fm.isWritableFile(atPath: folder.path) else { throw PublishFailure("Can't write to \(folder.path).") }
        var stem = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        if stem.isEmpty { stem = model.title }
        var url = folder.appendingPathComponent("\(stem)-\(entry.name)." + s.fileExtension)
        var n = 2
        while fm.fileExists(atPath: url.path) || model.exports.items.contains(where: { $0.url == url }) {
            url = folder.appendingPathComponent("\(stem)-\(entry.name) \(n)." + s.fileExtension)
            n += 1
        }
        model.exports.add(project: q, media: model.media, settings: s, url: url)
        // Render before queueing the upload: an uploader wants a finished file.
        let started = Date()
        var rendered = false
        while Date().timeIntervalSince(started) < 240 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let item = model.exports.items.first(where: { $0.url == url }) else { rendered = true; break }
            switch item.status {
            case .failed(let why): throw PublishFailure("Rendering failed: \(why)")
            case .done, .cancelled: rendered = true
            default: break
            }
            if rendered { break }
        }
        guard rendered else {
            return ["status": "still rendering; check export_status or the export pill",
                    "file": url.path] as [String: Any]
        }
        let metaURL = metadataURL(for: url)
        let meta: [String: Any] = [
            "platform": entry.preset.label, "preset": entry.name,
            "title": title, "description": description,
            "tags": tags, "category": category,
            "visibility": visibility, "file": url.path,
            "render": ["height": entry.preset.height, "codec": entry.preset.codec == .h264 ? "h264" : "hevc",
                       "bitrate_kbps": entry.preset.bitrateKbps, "loudness_lufs": entry.preset.loudness],
            "created": ISO8601DateFormatter().string(from: Date()),
        ]
        do { try writeJSON(meta, to: metaURL) }
        catch { throw PublishFailure("Rendered \(url.path) but couldn't write the sidecar: \(error.localizedDescription)") }
        var out: [String: Any] = ["status": "queued", "platform": entry.preset.label, "preset": entry.name,
                                  "file": url.path, "metadata": metaURL.path]
        let hookLine = hook?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hookLine, !hookLine.isEmpty {
            let report = runHook(hookLine, file: url, metadata: metaURL, preset: entry.name, title: title)
            out["hook"] = report
            log(meta.merging(["hook": report]) { _, new in new }, in: folder)
        } else {
            log(meta, in: folder)
        }
        return out
    }
}
