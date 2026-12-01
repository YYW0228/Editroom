//
//  RecordPanel.swift
//  Editroom
//
//  The toolbar Record button. Quiet, it opens a popover that lists the screen
//  and the windows on screen; red with a running clock, it stops the take and
//  drops the file into the media bin. It drives ScreenRecorder, the same
//  engine the MCP tools use, and watches it through `statusJSON`, since the
//  recorder keeps its own state.
//

import CoreGraphics
import SwiftUI

/// Watches the recorder's JSON status on a short timer so the toolbar can show
/// what's going on. The recorder has no observable object of its own.
@MainActor
final class RecordUI: ObservableObject {
    /// Whether anything is being captured right now.
    @Published private(set) var recording = false
    /// How many takes are live.
    @Published private(set) var count = 0
    /// Elapsed seconds of the youngest live take.
    @Published private(set) var elapsed: Double = 0

    init() {
        refresh()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        let st = (try? ScreenRecorder.shared.statusJSON(recordID: nil)) ?? [:]
        apply(st)
    }

    private func apply(_ st: [String: Any]) {
        func live(_ state: String?) -> Bool { ["starting", "recording", "stopping"].contains(state ?? "") }
        if let list = st["recordings"] as? [[String: Any]] {
            let active = list.filter { live($0["state"] as? String) }
            recording = !active.isEmpty
            count = active.count
            elapsed = active.last.flatMap { $0["elapsed_seconds"] as? Double } ?? 0
        } else if st["state"] != nil {
            let on = live(st["state"] as? String)
            recording = on
            count = on ? 1 : 0
            elapsed = (st["elapsed_seconds"] as? Double) ?? 0
        } else {
            recording = false
            count = 0
            elapsed = 0
        }
    }

    /// The running clock, mm:ss (or h:mm:ss past the hour).
    var timeText: String {
        let t = Int(elapsed.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Stops the youngest take and puts the file into the media bin; used by the
/// toolbar button and the popover's own stop rows alike. A camera take gives a
/// second file; both land in one import so the pair stays siblings.
@MainActor
func stopRecordingAndImport(_ model: EditorModel) {
    Task {
        do {
            let out = try await ScreenRecorder.shared.stop(recordID: nil)
            var urls: [URL] = []
            if let path = out["file"] as? String { urls.append(URL(fileURLWithPath: path)) }
            if let path = out["camera_file"] as? String { urls.append(URL(fileURLWithPath: path)) }
            if !urls.isEmpty {
                model.importFiles(urls, offerMatch: false)
            }
        } catch let e as RecorderError {
            model.importError = e.message
        } catch {
            model.importError = error.localizedDescription
        }
    }
}

/// The toolbar pill: grey dot + "Record", or a red dot + running clock while
/// capturing. Click to choose a target, click again to stop.
struct RecordButton: View {
    let model: EditorModel
    @StateObject private var rec = RecordUI()
    @State private var showPanel = false

    var body: some View {
        Button(action: tap) {
            HStack(spacing: 6) {
                Circle()
                    .fill(rec.recording ? Color.red : Theme.textDim)
                    .frame(width: 7, height: 7)
                Text(rec.recording ? rec.timeText : "Record")
                    .font(.system(size: 11.5, weight: .semibold, design: rec.recording ? .monospaced : .default))
                    .foregroundStyle(rec.recording ? Color.red : Theme.text)
                    .monospacedDigit()
            }
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(Capsule().fill(rec.recording
                ? AnyShapeStyle(Color.red.opacity(0.12))
                : AnyShapeStyle(Theme.ink.opacity(0.08))))
            .overlay(Capsule().strokeBorder(rec.recording ? Color.red.opacity(0.45) : Theme.ink.opacity(0.05)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showPanel, arrowEdge: .bottom) {
            RecordPanel(model: model, rec: rec, shown: $showPanel)
        }
        .help(rec.recording
            ? "Stop recording and add the take to the media bin (started by \(rec.count > 1 ? "several" : "the interface"))"
            : "Record the screen or one window")
    }

    private func tap() {
        if rec.recording { stopRecordingAndImport(model) } else { showPanel = true }
    }
}

/// One entry in the target list: a display or a single window.
private struct RecordTarget: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let displayID: CGDirectDisplayID?
    let windowID: CGWindowID?
    let windowLabel: String?
}

/// The popover: pick what to capture, then Start. While a take is running the
/// panel says so and offers Stop, so a person who dismissed the popover by
/// clicking elsewhere still has a way out besides the toolbar pill.
struct RecordPanel: View {
    let model: EditorModel
    @ObservedObject var rec: RecordUI
    @Binding var shown: Bool

    @State private var targets: [RecordTarget] = []
    @State private var selection: String?
    @State private var audio = true
    @State private var cursor = true
    @State private var loading = false
    @State private var starting = false
    @State private var error: String?
    /// Camera is off by default; when on, the screen take and a second camera
    /// file start and stop together ("one knob, both tracks").
    @State private var cameraOn = false
    @AppStorage("recordCameraDevice") private var cameraDevice = ""   // "" = default, else a camera label
    @State private var cameras: [String] = []
    @State private var cameraPermission = "not-determined"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.text)

            if rec.recording {
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    Text("Recording \(rec.count > 1 ? "\(rec.count) takes" : "take") · \(rec.timeText)")
                        .font(Theme.mono(11.5))
                        .foregroundStyle(Theme.text)
                }
            } else if targets.isEmpty && loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for windows…")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textDim)
                }
            } else if targets.isEmpty {
                Text("No windows found. Allow screen recording for Editroom in System Settings → Privacy & Security, then reopen this panel.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("", selection: $selection) {
                    ForEach(targets) { t in
                        Text(t.subtitle.isEmpty ? t.title : "\(t.title)  —  \(t.subtitle)").tag(t.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)

                Toggle("Capture system audio", isOn: $audio)
                    .font(.system(size: 11.5))
                Toggle("Show cursor in recording", isOn: $cursor)
                    .font(.system(size: 11.5))
            }

            Toggle("Also record camera (second file)", isOn: $cameraOn)
                .font(.system(size: 11.5))
            if cameraOn {
                Picker("", selection: $cameraDevice) {
                    Text("Default camera").tag("")
                    ForEach(cameras, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                if cameraPermission == "denied" || cameraPermission == "restricted" {
                    Text("Camera access is denied. Allow Editroom in System Settings → Privacy & Security → Camera; recording will refuse until you do.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.alert)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.alert)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Refresh") { load() }
                    .disabled(loading)
                Spacer()
                if rec.recording {
                    PillButton(title: "Stop", prominent: true) {
                        stopRecordingAndImport(model)
                        shown = false
                    }
                } else {
                    PillButton(title: starting ? "Starting…" : "Start Recording", prominent: true) { start() }
                        .disabled(starting || selection == nil || targets.isEmpty)
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(Theme.panel)
        .onAppear { load() }
    }

    private func load() {
        loading = true
        error = nil
        Task {
            // Camera facts ride independently of screen permission — the list
            // and the grant state must show even when window listing throws.
            let cams = await Task.detached(priority: .utility) { CameraRecorder.describe() }.value
            let names = cams.compactMap { $0["label"] as? String }
            let permission = CameraRecorder.permissionText
            await MainActor.run { cameras = names; cameraPermission = permission }
            do {
                let out = try await ScreenRecorder.shared.listTargets()
                var list: [RecordTarget] = []
                for d in (out["displays"] as? [[String: Any]]) ?? [] {
                    guard let id = d["display_id"] as? Int else { continue }
                    let w = d["width"] as? Int ?? 0, h = d["height"] as? Int ?? 0
                    list.append(RecordTarget(id: "d:\(id)", title: d["label"] as? String ?? "Display",
                                             subtitle: "\(w) × \(h)",
                                             displayID: CGDirectDisplayID(id), windowID: nil, windowLabel: nil))
                }
                for wv in (out["windows"] as? [[String: Any]]) ?? [] {
                    guard let id = wv["window_id"] as? Int else { continue }
                    let app = wv["app"] as? String ?? "", title = wv["label"] as? String ?? "Window"
                    list.append(RecordTarget(id: "w:\(id)", title: title.isEmpty ? app : title,
                                             subtitle: app,
                                             displayID: nil, windowID: CGWindowID(id),
                                             windowLabel: wv["label"] as? String))
                }
                await MainActor.run {
                    targets = list
                    loading = false
                    // Keep the person's pick if it's still around; otherwise the main display.
                    if selection.map({ s in list.contains { $0.id == s } }) != true {
                        selection = ScreenRecorder.mainDisplayID() != 0
                            ? list.first(where: { $0.displayID != nil })?.id : list.first?.id
                    }
                }
            } catch let e as RecorderError {
                await MainActor.run { error = e.message; loading = false }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; loading = false }
            }
        }
    }

    private func start() {
        guard let t = targets.first(where: { $0.id == selection }) else { return }
        starting = true
        error = nil
        let audio = audio, cursor = cursor
        let camera = cameraOn ? (cameraDevice.isEmpty ? "default" : cameraDevice) : nil
        Task {
            do {
                _ = try await ScreenRecorder.shared.start(
                    windowID: t.windowID, displayID: t.displayID, windowLabel: t.windowLabel,
                    fps: 30, codec: "h264", audio: audio, cursor: cursor, startedBy: "Interface",
                    camera: camera)
                await MainActor.run { starting = false; shown = false }
            } catch let e as RecorderError {
                await MainActor.run { error = e.message; starting = false }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; starting = false }
            }
        }
    }
}
