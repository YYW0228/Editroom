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
                 "The windows and displays that can be recorded right now: title, app and size for each window (use its label or window_id with start_recording), the displays, and the cameras (start_recording's camera parameter takes a camera label or \"default\"). Needs Screen Recording permission on first use; camera_permission says whether the camera is still to be allowed.",
                 readOnly: true),
            tool("start_recording", "Record the screen",
                 "Records a window (or the whole display) to an mp4 beside the project's movies folder, with sound, and returns its record_id. Give one of window_label (all or part of a window title or app name), window_id or display: true. camera also records the camera to a second mp4 in parallel — two files, not a picture-in-picture composite — and both import on stop. Several recordings can run at once (different windows); each answers to its record_id. While it runs, recording_status tells how it's going; stop_recording finishes it.",
                 ["window_label": str("Text to match against window titles and app names, e.g. \"Safari\" or \"the clip viewer\"."),
                  "window_id": num("A window_id from list_capture_targets (wins over window_label)."),
                  "display": ["type": "boolean", "description": "Record a whole display instead of a window. Default false."],
                  "fps": num("Frames a second, 1...120 (default 30.)"),
                  "codec": ["type": "string", "enum": ["h264", "hevc"], "description": "Default h264; hevc makes smaller files."],
                  "audio": ["type": "boolean", "description": "Capture sound (the app's for a window, the desktop's for a display). Default true."],
                  "cursor": ["type": "boolean", "description": "Show the pointer in the picture. Default true."],
                  "camera": ["type": "string", "description": "Also record a camera to its own mp4 alongside the screen file: \"default\" for the built-in camera, or a camera label from list_capture_targets. Needs Camera permission; without it the whole start is refused."]]),
            tool("stop_recording", "Stop recording",
                 "Finishes a recording and writes the file (import says to also bring it into the library, which the default does). Says where the file is — plus camera_file and camera_bytes when the take had a camera track; both files import together. With several running, give the record_id start_recording returned; otherwise, when exactly one is running, it stops that one.",
                 ["record_id": str("Which take to stop, from start_recording. Optional when only one is running."),
                  "import": ["type": "boolean", "description": "Add the file to the library so clips can use it. Default true."]]),
            tool("recording_status", "Recording status",
                 "Whether something is recording, what and for how long — or the file from the last take. With several running it lists each with its record_id.",
                 ["record_id": str("Ask about one take, from start_recording. Omit for the overall picture.")],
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
            // camera accepts "default", a label, or a plain true.
            let camera: String? = switch args["camera"] {
            case let s as String where !s.isEmpty: s
            case let b as Bool where b: "default"
            default: nil
            }
            do {
                let out = try await ScreenRecorder.shared.start(
                    windowID: windowID,
                    displayID: displayOn ? ScreenRecorder.mainDisplayID() : nil,
                    windowLabel: args["window_label"] as? String,
                    fps: fps,
                    codec: codec,
                    audio: (args["audio"] as? Bool) ?? true,
                    cursor: (args["cursor"] as? Bool) ?? true,
                    startedBy: who,
                    camera: camera)
                return json(out)
            } catch let e as RecorderError {
                throw MCPToolError(e.message)
            }

        case "stop_recording":
            do {
                let out = try await ScreenRecorder.shared.stop(recordID: args["record_id"] as? String)
                var result = out
                let wantsImport = (args["import"] as? Bool) ?? true
                var urls: [URL] = []
                if let path = out["file"] as? String { urls.append(URL(fileURLWithPath: path)) }
                if let path = out["camera_file"] as? String { urls.append(URL(fileURLWithPath: path)) }
                if wantsImport, !urls.isEmpty {
                    let assets: [MediaAsset] = await withCheckedContinuation { cont in
                        model.importFiles(urls, offerMatch: false) { cont.resume(returning: $0) }
                    }
                    result["imported"] = assets.map { ["id": $0.id.uuidString, "name": $0.name,
                                                       "duration": $0.duration, "width": $0.width, "height": $0.height] }
                }
                return json(result)
            } catch let e as RecorderError {
                throw MCPToolError(e.message)
            }

        case "recording_status":
            do {
                return json(try ScreenRecorder.shared.statusJSON(recordID: args["record_id"] as? String))
            } catch let e as RecorderError {
                throw MCPToolError(e.message)
            }

        default:
            return nil
        }
    }

    private static func recDouble(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) }
}
