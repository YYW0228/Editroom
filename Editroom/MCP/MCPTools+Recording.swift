//
//  MCPTools+Recording.swift
//  Editroom
//
//  The screen-recording half of the agent's toolkit: what's on screen, start and
//  stop a take, and bring the file into the library.
//

import CoreGraphics
import Foundation

extension MCPTools {
    static var recorderDefinitions: [[String: Any]] {
        [
            tool("list_capture_targets", "What to record",
                 "The windows and displays that can be recorded right now: title, app and size for each window (use its label or window_id with start_recording), and the displays. Needs Screen Recording permission on first use.",
                 readOnly: true),
            tool("start_recording", "Record the screen",
                 "Records a window (or the whole display) to an mp4 beside the project's movies folder, with sound. Give one of window_label (all or part of a window title or app name), window_id or display: true. While it runs, recording_status tells how it's going; stop_recording finishes it. One recording at a time.",
                 ["window_label": str("Text to match against window titles and app names, e.g. \"Safari\" or \"the clip viewer\"."),
                  "window_id": num("A window_id from list_capture_targets (wins over window_label)."),
                  "display": ["type": "boolean", "description": "Record a whole display instead of a window. Default false."],
                  "fps": num("Frames a second, 1...120 (default 30.)"),
                  "codec": ["type": "string", "enum": ["h264", "hevc"], "description": "Default h264; hevc makes smaller files."],
                  "audio": ["type": "boolean", "description": "Capture sound (the app's for a window, the desktop's for a display). Default true."],
                  "cursor": ["type": "boolean", "description": "Show the pointer in the picture. Default true."]]),
            tool("stop_recording", "Stop recording",
                 "Finishes the recording and writes the file (import says to also bring it into the library, which the default does). Says where the file is.",
                 ["import": ["type": "boolean", "description": "Add the file to the library so clips can use it. Default true."]]),
            tool("recording_status", "Recording status",
                 "Whether something is recording, what and for how long — or the file from the last take.",
                 readOnly: true),
        ]
    }

    /// The recording tools; nil for a name that isn't one of them.
    static func callRecording(_ name: String, _ args: [String: Any], model: EditorModel, who: String) async throws -> [[String: Any]]? {
        func text(_ s: String) -> [[String: Any]] { [["type": "text", "text": s]] }
        func json(_ v: Any) -> [[String: Any]] {
            let d = (try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            return text(String(data: d, encoding: .utf8) ?? "{}")
        }

        switch name {
        case "list_capture_targets":
            return json(try await ScreenRecorder.shared.listTargets())

        case "start_recording":
            let windowID: CGWindowID? = switch recDouble(args["window_id"]) {
            case .some(let n) where n > 0: CGWindowID(n)
            default: nil
            }
            let displayOn = (args["display"] as? Bool) ?? false
            let codec = (args["codec"] as? String) == "hevc" ? "hevc" : "h264"
            let fps = Int(recDouble(args["fps"]) ?? 30)
            do {
                let out = try await ScreenRecorder.shared.start(
                    windowID: windowID,
                    displayID: displayOn ? ScreenRecorder.mainDisplayID() : nil,
                    windowLabel: args["window_label"] as? String,
                    fps: fps,
                    codec: codec,
                    audio: (args["audio"] as? Bool) ?? true,
                    cursor: (args["cursor"] as? Bool) ?? true,
                    startedBy: who)
                return json(out)
            } catch let e as RecorderError {
                throw MCPToolError(e.message)
            }

        case "stop_recording":
            do {
                let out = try await ScreenRecorder.shared.stop()
                var result = out
                let wantsImport = (args["import"] as? Bool) ?? true
                if wantsImport, let path = out["file"] as? String {
                    let url = URL(fileURLWithPath: path)
                    let assets: [MediaAsset] = await withCheckedContinuation { cont in
                        model.importFiles([url], offerMatch: false) { cont.resume(returning: $0) }
                    }
                    result["imported"] = assets.map { ["id": $0.id.uuidString, "name": $0.name,
                                                       "duration": $0.duration, "width": $0.width, "height": $0.height] }
                }
                return json(result)
            } catch let e as RecorderError {
                throw MCPToolError(e.message)
            }

        case "recording_status":
            return json(ScreenRecorder.shared.statusJSON())

        default:
            return nil
        }
    }

    private static func recDouble(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) }
}
