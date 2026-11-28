//
//  PublishSheet.swift
//  Editroom
//
//  File ▸ Publish…: pick a platform preset, render the cut with it and drop
//  the file, a metadata sidecar and a queue-log line into the publish queue.
//  The run itself is `PublishPipeline.publish`, the same one the MCP tool
//  calls; the toolbar export pill shows the render progress while it works.
//

import AppKit
import SwiftUI

struct PublishSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var preset = "youtube"
    @State private var title = ""
    @State private var visibility = "unlisted"
    @State private var hook = ""
    @State private var busy = false
    @State private var error: String?
    /// What the run returned: status, file and metadata paths.
    @State private var result: [String: Any]?

    private var presetEntry: PublishPipeline.Preset {
        PublishPipeline.presets.first { $0.name == preset }?.preset ?? PublishPipeline.presets[0].preset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Publish")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Spacer()
                Text("Renders the cut, queues the file for upload")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textFaint)
            }

            if let result {
                doneView(result)
            } else {
                form
            }

            HStack {
                if error == nil, result == nil {
                    Text("Queue: \(PublishPipeline.defaultFolder().path)")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textFaint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if result != nil || error != nil {
                    PillButton(title: "Close", prominent: false) { dismiss() }
                }
                if result == nil {
                    PillButton(title: "Cancel", prominent: false) { dismiss() }
                        .disabled(busy)
                    PillButton(title: busy ? "Publishing…" : "Publish", prominent: true) { publish() }
                        .disabled(busy || model.project.clips.isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(Theme.panel)
        .onAppear { if title.isEmpty { title = model.title } }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Text("Platform")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 74, alignment: .leading)
                    .padding(.top, 7)
                VStack(alignment: .leading, spacing: 5) {
                    Picker("", selection: $preset) {
                        ForEach(PublishPipeline.presets, id: \.name) { entry in
                            Text(entry.preset.label).tag(entry.name)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Text(presetEntry.note)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textFaint)
                    Text("\(presetEntry.height)p · \(presetEntry.codec == .h264 ? "H.264" : "HEVC") · \(presetEntry.bitrateKbps) kbps · \(String(format: "%.0f", presetEntry.loudness)) LUFS")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Theme.textDim)
                }
            }
            HStack(spacing: 10) {
                Text("Title")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 74, alignment: .leading)
                TextField("File name in the queue", text: $title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .sheetField()
                    .disabled(busy)
            }
            HStack(spacing: 10) {
                Text("Visibility")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 74, alignment: .leading)
                Picker("", selection: $visibility) {
                    Text("Public").tag("public")
                    Text("Unlisted").tag("unlisted")
                    Text("Private").tag("private")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(busy)
            }
            HStack(spacing: 10) {
                Text("Hook")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textDim)
                    .frame(width: 74, alignment: .leading)
                    .padding(.top, 7)
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Optional upload command; {file} {metadata} {preset} {title}", text: $hook)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .sheetField()
                        .disabled(busy)
                    Text("Runs after the render with the finished file; nothing is uploaded without it.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textFaint)
                }
            }
            if let error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.alert)
            }
            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Rendering… watch the Export pill for progress.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textDim)
                }
            }
        }
    }

    /// The finished run: where the file and its sidecar went, and a reveal.
    @ViewBuilder private func doneView(_ result: [String: Any]) -> some View {
        let file = (result["file"] as? String).flatMap { URL(fileURLWithPath: $0) }
        VStack(alignment: .leading, spacing: 10) {
            Label("Queued for \(result["platform"] as? String ?? "upload")", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.text)
            if let file {
                Text(file.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textDim)
                    .textSelection(.enabled)
                if let meta = result["metadata"] as? String {
                    Text(meta)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.textFaint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
            }
            if let hook = result["hook"] as? [String: Any] {
                Text("Hook: \(hook["output"] as? String ?? (hook["note"] as? String ?? ""))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(hook["failed"] as? Bool == true ? Color.red : Theme.textDim)
            }
        }
    }

    private func publish() {
        busy = true
        error = nil
        let preset = preset
        let title = title
        let visibility = visibility
        let hook = hook
        Task {
            do {
                let out = try await PublishPipeline.publish(model: model, presetName: preset, title: title,
                                                            visibility: visibility, hook: hook.isEmpty ? nil : hook)
                await MainActor.run { result = out }
            } catch let f as PublishFailure {
                await MainActor.run { error = f.message }
            } catch {
                await MainActor.run { self.error = "\(error.localizedDescription)" }
            }
            await MainActor.run { busy = false }
        }
    }
}
