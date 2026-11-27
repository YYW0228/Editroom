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
