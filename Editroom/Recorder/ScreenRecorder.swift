//
//  ScreenRecorder.swift
//  Editroom
//
//  Screen recording straight to a file: pick a window or a display, capture with
//  ScreenCaptureKit, write H.264/HEVC with AVAssetWriter. The agent drives it over
//  MCP (list_capture_targets → start_recording → stop_recording) and the result
//  imports like any other media.
//

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

struct RecorderError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private extension NSLock {
    func taking<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }

    func changing(_ body: () -> Void) {
        lock(); defer { unlock() }
        body()
    }
}

// MARK: - One recording: a stream feeding one file

/// ScreenCaptureKit calls back on its own queue, so all mutable state lives behind
/// one lock. Everything reads or writes through it.
final class RecordingSession: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    enum Phase: String {
        case starting, recording, stopping, finished, failed
    }

    let target: CaptureTarget
    let fps: Int
    let codec: String
    let showsCursor: Bool
    let fileURL: URL
    let startedBy: String

    private let lock = NSLock()
    private var _phase: Phase = .starting
    private var _error: String?
    private var _frames = 0
    private var _droppedFrames = 0
    private var _startedAt = Date()
    private var _seconds = 0.0
    private var _audioWanted = false
    private var _audioTrack = false
    private var _sessionStarted = false

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var stream: SCStream?
    private var firstVideoPTS: CMTime?
    private var firstAudioPTS: CMTime?
    private var audioWait: Date?
    private var pendingAudio: [CMSampleBuffer] = []
    private var stoppedHandlers: [(Result<URL, RecorderError>) -> Void] = []
    private var storedResult: Result<URL, RecorderError>?

    var phase: Phase { lock.taking { _phase } }
    var lastError: String? { lock.taking { _error } }

    init(target: CaptureTarget, fps: Int, codec: String, wantsAudio: Bool, showsCursor: Bool,
         fileURL: URL, startedBy: String) {
        self.target = target
        self.fps = max(1, min(fps, 120))
        self.codec = codec
        self.showsCursor = showsCursor
        self.fileURL = fileURL
        self.startedBy = startedBy
        self._audioWanted = wantsAudio
        super.init()
    }

    var statusJSON: [String: Any] {
        let p = lock.taking { _phase }
        var seconds: TimeInterval
        if p == .recording || p == .stopping {
            seconds = Date().timeIntervalSince(lock.taking { _startedAt })
        } else {
            seconds = lock.taking { _seconds }
        }
        var out: [String: Any] = [
            "state": p.rawValue,
            "target": target.label,
            "kind": target.isDisplay ? "display" : "window",
            "width": target.width,
            "height": target.height,
            "fps": fps,
            "codec": codec,
            "audio": (p == .recording || p == .stopping || p == .finished) ? lock.taking { _audioTrack } : lock.taking { _audioWanted },
            "frames": lock.taking { _frames },
            "dropped_frames": lock.taking { _droppedFrames },
            "elapsed_seconds": (seconds * 100).rounded() / 100,
            "file": fileURL.path,
        ]
        if let e = lock.taking({ _error }) { out["error"] = e }
        return out
    }

    // MARK: Starting

    func start() async throws {
        let content = try await ScreenRecorder.shareableContent()
        guard let filter = Self.filter(for: target, in: content) else {
            throw RecorderError("That window or display is gone; run list_capture_targets again.")
        }

        let config = SCStreamConfiguration()
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 12
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.width = target.width
        config.height = target.height
        config.showsCursor = showsCursor

        var wantsAudio = lock.taking { _audioWanted }
        if wantsAudio {
            // The stream is silent unless you say so; these match the AAC settings below.
            config.capturesAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
        }
        do {
            try await startStream(filter: filter, config: config, wantsAudio: wantsAudio)
        } catch {
            // The OS refuses audio sometimes (a window nothing plays sound through).
            // One video-only retry keeps a promise rather than failing the take.
            guard wantsAudio else { cancelSetup(); throw error }
            cancelSetup()
            wantsAudio = false
            config.capturesAudio = false
            config.sampleRate = 0
            config.channelCount = 0
            try await startStream(filter: filter, config: config, wantsAudio: false)
            lock.changing { _audioWanted = false }
        }

        lock.changing {
            _startedAt = Date()
            if _phase == .starting { _phase = .recording }
        }
    }

    static func filter(for target: CaptureTarget, in content: SCShareableContent) -> SCContentFilter? {
        if let windowID = target.windowID,
           let window = content.windows.first(where: { $0.windowID == windowID }) {
            return SCContentFilter(desktopIndependentWindow: window)
        }
        if let displayID = target.displayID,
           let display = content.displays.first(where: { $0.displayID == displayID }) {
            let own = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
            return SCContentFilter(display: display, excludingWindows: own)
        }
        return nil
    }

    private func startStream(filter: SCContentFilter, config: SCStreamConfiguration, wantsAudio: Bool) async throws {
        let writer = try AVAssetWriter(url: fileURL, fileType: .mp4)

        let bits = max(2_000_000, min(Double(config.width) * Double(config.height) * Double(fps) * 0.10, 40_000_000))
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec == "hevc" ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bits),
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoExpectedSourceFrameRateKey: fps,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw RecorderError("This Mac can't write \(codec) at this size.") }
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])

        var audioInput: AVAssetWriterInput?
        if wantsAudio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            a.expectsMediaDataInRealTime = true
            if writer.canAdd(a) {
                writer.add(a)
                audioInput = a
            }
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        let queue = DispatchQueue(label: "Editroom Recording", qos: .userInitiated)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if audioInput != nil {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }

        guard writer.startWriting() else {
            throw RecorderError(writer.error?.localizedDescription ?? "Couldn't start writing.")
        }

        lock.changing {
            self.writer = writer
            self.videoInput = videoInput
            self.adaptor = adaptor
            self.audioInput = audioInput
            self.stream = stream
            self._audioTrack = audioInput != nil
        }

        do {
            try await ScreenRecorder.startCapture(stream)
        } catch {
            cancelSetup()
            throw error
        }
    }

    private func cancelSetup() {
        let writer = lock.taking { self.writer }
        writer?.cancelWriting()
        lock.changing {
            self.writer = nil
            self.videoInput = nil
            self.adaptor = nil
            self.audioInput = nil
            self.stream = nil
            self._audioTrack = false
        }
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: Capturing

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen { video(sampleBuffer) }
        else if type == .audio { audio(sampleBuffer) }
    }

    private func video(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer),
              let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = sampleBuffer.presentationTimeStamp
        guard lock.taking({ _phase }) == .recording || lock.taking({ _phase }) == .starting else { return }

        if firstVideoPTS == nil {
            firstVideoPTS = pts
            lock.changing { if _phase == .starting { _phase = .recording } }
        }
        guard let start = firstVideoPTS else { return }
        if !lock.taking({ _sessionStarted }) {
            beginSession(at: min(start, firstAudioPTS ?? start))
            if !lock.taking({ _sessionStarted }) {
                // Sound never arrives (silent window, refused permission): after a
                // beat, drop the track and anchor the session on this frame so the
                // file begins with a picture, not a hole.
                if audioWait == nil { audioWait = Date() }
                else if Date().timeIntervalSince(audioWait!) > 1.5, demoteAudio() {
                    firstVideoPTS = pts
                    beginSession(at: pts)
                }
                return
            }
        }
        let (input, adaptor) = lock.taking { (self.videoInput, self.adaptor) }
        guard pts >= start, input?.isReadyForMoreMediaData == true else {
            lock.changing { _droppedFrames += 1 }
            return
        }
        if adaptor?.append(image, withPresentationTime: pts) == true {
            lock.changing { _frames += 1 }
        } else {
            lock.changing { _droppedFrames += 1 }
        }
    }

    private func audio(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer), lock.taking({ _audioTrack }) else { return }
        if firstAudioPTS == nil { firstAudioPTS = sampleBuffer.presentationTimeStamp }
        let input = lock.taking { self.audioInput }
        if !lock.taking({ _sessionStarted }) {
            if pendingAudio.count < 240 { pendingAudio.append(sampleBuffer) }
            if let v = firstVideoPTS { beginSession(at: min(v, firstAudioPTS ?? v)) }
            return
        }
        guard let start = firstVideoPTS, let input,
              sampleBuffer.presentationTimeStamp >= start,
              input.isReadyForMoreMediaData else { return }
        input.append(sampleBuffer)
    }

    /// Starts the writer session once both tracks have a timestamp (or there's no audio track),
    /// so the sound doesn't begin ahead of the picture. Appended samples keep their original
    /// presentation time — the session anchor is what offsets them to zero.
    private func beginSession(at start: CMTime) {
        guard !lock.taking({ _sessionStarted }) else { return }
        if lock.taking({ _audioTrack }) && firstAudioPTS == nil { return }
        let writer = lock.taking { self.writer }
        writer?.startSession(atSourceTime: start)
        if writer?.status == .failed {
            lock.changing { if _error == nil { _error = writer?.error?.localizedDescription ?? "Couldn't start the writer session." } }
            return
        }
        lock.changing { _sessionStarted = true }
        let pending = pendingAudio
        pendingAudio = []
        guard let input = lock.taking({ self.audioInput }) else { return }
        for buffer in pending where buffer.presentationTimeStamp >= start {
            input.append(buffer)
        }
    }

    /// When audio samples never arrive (no mic permission, silent window): downgrade to picture-only.
    /// The audio input stays attached and gets marked finished at stop — an empty track is what
    /// a file looks like when nothing was ever playing.
    private func demoteAudio() -> Bool {
        guard lock.taking({ _audioTrack }) else { return false }
        lock.changing {
            _audioTrack = false
            _audioWanted = false
        }
        pendingAudio = []
        return true
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        finish(error.localizedDescription)
    }

    // MARK: Stopping

    /// Stops the capture and writes the file; completion runs once on the main thread.
    func stop(then completion: @escaping (Result<URL, RecorderError>) -> Void) {
        enum Kick {
            case finishedNow(Result<URL, RecorderError>), waiting, start
        }
        let action: Kick = lock.taking {
            if let done = storedResult { return .finishedNow(done) }
            stoppedHandlers.append(completion)
            guard _phase == .starting || _phase == .recording else { return .waiting }
            _seconds = Date().timeIntervalSince(_startedAt)
            _phase = .stopping
            return .start
        }
        switch action {
        case .finishedNow(let result):
            DispatchQueue.main.async { completion(result) }
        case .waiting:
            break // someone else's stop is winding down; finish() will hand us its result
        case .start:
            let stream = lock.taking { self.stream }
            guard let stream else {
                finish(nil)
                return
            }
            stream.stopCapture { [weak self] error in
                self?.finish(error?.localizedDescription)
            }
        }
    }

    /// Publishes the outcome exactly once: late `stop`s that arrive while the writer
    /// is closing get the same result instead of hanging.
    private func deliver(_ result: Result<URL, RecorderError>) {
        assert(Thread.isMainThread)
        let handlers: [(Result<URL, RecorderError>) -> Void] = lock.taking {
            guard storedResult == nil else { return [] }
            storedResult = result
            switch result {
            case .success: _phase = .finished
            case .failure: _phase = .failed
            }
            let hs = stoppedHandlers
            stoppedHandlers = []
            return hs
        }
        for handler in handlers { handler(result) }
    }

    private func finish(_ error: String?) {
        let go = lock.taking { () -> Bool in
            guard _phase == .stopping || _phase == .recording || _phase == .starting else { return false }
            _phase = .stopping
            if let error, _error == nil { _error = error }
            return storedResult == nil
        }
        guard go else { return }

        let (started, writer, videoInput, audioInput) = lock.taking {
            (_sessionStarted, self.writer, self.videoInput, self.audioInput)
        }

        if started {
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            writer?.finishWriting {
                // A stream hiccup after good frames (the window closing at the end
                // is the usual one) still leaves a usable movie: keep the file, the
                // warning stays visible in status. Only a failed writer or empty
                // footage throws the file away.
                let (writerFailed, errText, frames) = self.lock.taking {
                    (self.writer?.status == .failed, self._error, self._frames)
                }
                let salvage = !writerFailed && frames > 0
                if !salvage { try? FileManager.default.removeItem(at: self.fileURL) }
                DispatchQueue.main.async {
                    if salvage {
                        self.deliver(.success(self.fileURL))
                    } else {
                        self.deliver(.failure(RecorderError(errText
                            ?? (writerFailed ? "The video writer failed." : "Nothing was recorded — the window may have closed, or permission was refused."))))
                    }
                }
            }
        } else {
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: fileURL)
            lock.changing { if _error == nil { _error = "Nothing was recorded — the window may have closed, or permission was refused." } }
            let reason = lock.taking { _error ?? "Nothing was recorded." }
            DispatchQueue.main.async {
                self.deliver(.failure(RecorderError(reason)))
            }
        }
    }
}

// MARK: - What can be recorded

struct CaptureTarget: Sendable {
    let windowID: CGWindowID?
    let displayID: CGDirectDisplayID?
    let label: String
    let appName: String
    let width: Int
    let height: Int

    var isDisplay: Bool { displayID != nil }
}

// MARK: - The recorder everything else talks to

/// Several recordings at once, each kept under its own id. MainActor so the
/// tools and any later UI agree.
@MainActor
final class ScreenRecorder {
    static let shared = ScreenRecorder()

    private var sessions: [String: RecordingSession] = [:]
    /// Camera takes ride along under the same record_id as their screen take.
    private var cameraSessions: [String: CameraRecordingSession] = [:]
    private var order: [String] = [] // start order; the youngest is the default track
    private var starting = false

    private init() {}

    private func isActive(_ session: RecordingSession) -> Bool {
        switch session.phase {
        case .starting, .recording, .stopping: return true
        case .finished, .failed: return false
        }
    }

    private func activeIDs() -> [String] {
        order.filter { sessions[$0].map(isActive) ?? false }
    }

    var isActive: Bool { !activeIDs().isEmpty }

    /// `recordID` may be the full id or any unique prefix of one (the file
    /// names and status output show only the first six characters).
    private func resolve(recordID: String) throws -> String {
        if sessions[recordID] != nil { return recordID }
        let hits = order.filter { $0.hasPrefix(recordID) }
        guard let only = hits.first, hits.count == 1 else {
            throw RecorderError(hits.isEmpty ? "No recording with id \(recordID)."
                                             : "Id prefix \(recordID) matches several recordings; give the full id.")
        }
        return only
    }

    /// One track's status with `recordID`, or the aggregate: the old flat shape
    /// while there is at most one track, a `recordings` list when several.
    func statusJSON(recordID: String? = nil) throws -> [String: Any] {
        if let recordID {
            let id = try resolve(recordID: recordID)
            var out = flatStatus(id: id, session: sessions[id]!)
            out["record_id"] = id
            return out
        }
        guard !sessions.isEmpty else { return ["recording": false] }
        if sessions.count == 1, let only = sessions[order[0]] {
            var out = flatStatus(id: order[0], session: only)
            out["record_id"] = order[0]
            return out
        }
        var recordings: [[String: Any]] = []
        for id in order {
            guard let session = sessions[id] else { continue }
            var entry = session.statusJSON
            entry["record_id"] = id
            if let camera = cameraSessions[id]?.statusJSON { entry["camera"] = camera }
            recordings.append(entry)
        }
        return ["recording": isActive, "record_count": activeIDs().count, "recordings": recordings]
    }

    private func flatStatus(id: String, session: RecordingSession) -> [String: Any] {
        if isActive(session) {
            var out = session.statusJSON
            out["started_by"] = session.startedBy
            if let camera = cameraSessions[id]?.statusJSON { out["camera"] = camera }
            return out
        }
        if session.phase == .finished {
            var out: [String: Any] = ["recording": false, "last_file": session.fileURL.path]
            if let e = session.lastError { out["warning"] = e }
            return out
        }
        if session.phase == .failed {
            return ["recording": false, "last_error": session.lastError ?? "The recording failed."]
        }
        return ["recording": false]
    }

    func listTargets() async throws -> [String: Any] {
        let content = try await Self.contentOrPrompting()
        let pid = ProcessInfo.processInfo.processIdentifier
        let visible = content.windows.filter { window in
            guard window.owningApplication?.processID != pid else { return false }
            return window.windowLayer == 0 && window.frame.width > 10 && window.frame.height > 10
        }
        var windows: [[String: Any]] = []
        for window in visible.sorted(by: { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }).prefix(60) {
            windows.append([
                "label": window.title ?? "",
                "app": window.owningApplication?.applicationName ?? "",
                "window_id": Int(window.windowID),
                "width": Int(window.frame.width),
                "height": Int(window.frame.height),
            ])
        }
        var displays: [[String: Any]] = []
        for display in content.displays {
            displays.append([
                "label": "Display \(display.displayID)",
                "display_id": Int(display.displayID),
                "width": Int(display.width),
                "height": Int(display.height),
            ])
        }
        let permission = CameraRecorder.permissionText
        return ["windows": windows, "window_count": visible.count, "displays": displays,
                "cameras": CameraRecorder.describe(), "camera_count": CameraRecorder.devices().count,
                "camera_permission": permission]
    }

    func start(windowID: CGWindowID?, displayID: CGDirectDisplayID?, windowLabel: String?, fps: Int,
               codec: String, audio: Bool, cursor: Bool, startedBy: String,
               camera: String? = nil) async throws -> [String: Any] {
        guard !starting else { throw RecorderError("Another start is still in flight; try again in a moment.") }
        starting = true
        defer { starting = false }
        let content = try await Self.contentOrPrompting()

        // Settle the camera before the screen stream opens: a person who asked
        // for the camera deserves a clean "no camera" answer, not half a take.
        var cameraDevice: AVCaptureDevice?
        if camera != nil {
            guard await CameraRecorder.requestAccess() else {
                throw RecorderError("Editroom needs Camera permission to record it: System Settings → Privacy & Security → Camera, allow Editroom, then try again.")
            }
            cameraDevice = try CameraRecorder.resolve(camera)
        }

        var found: CaptureTarget?
        func capture(_ window: SCWindow) -> CaptureTarget {
            CaptureTarget(windowID: window.windowID, displayID: nil,
                          label: window.title ?? window.owningApplication?.applicationName ?? "window",
                          appName: window.owningApplication?.applicationName ?? "",
                          width: Self.pixels(CGFloat(window.frame.width), frame: window.frame),
                          height: Self.pixels(CGFloat(window.frame.height), frame: window.frame))
        }
        if let windowID, let window = content.windows.first(where: { $0.windowID == windowID }) {
            found = capture(window)
        } else if let displayID, let display = content.displays.first(where: { $0.displayID == displayID }) {
            // SCDisplay.width is points; the writer wants panel pixels.
            let mode = CGDisplayCopyDisplayMode(displayID)
            let w = mode.map { Int($0.width) } ?? Int(display.width)
            let h = mode.map { Int($0.height) } ?? Int(display.height)
            found = CaptureTarget(windowID: nil, displayID: displayID, label: "Display \(displayID)",
                                  appName: "", width: Self.even(w), height: Self.even(h))
        } else if let label = windowLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let needle = label.lowercased()
            if let window = content.windows.first(where: {
                $0.windowLayer == 0 &&
                (($0.title ?? "").lowercased().contains(needle) ||
                 ($0.owningApplication?.applicationName ?? "").lowercased().contains(needle))
            }) {
                found = capture(window)
            }
        }
        guard let found else {
            throw RecorderError("Nothing matched: give a window_label (part of a title or app), a window_id, or display: true. list_capture_targets shows what's open.")
        }
        for id in activeIDs() {
            guard let taken = sessions[id] else { continue }
            if (found.windowID != nil && taken.target.windowID == found.windowID)
                || (found.displayID != nil && taken.target.displayID == found.displayID) {
                throw RecorderError("That target is already recording (record_id \(id)).")
            }
        }
        // Retire old finished tracks once the map grows past a handful.
        while sessions.count > 8,
              let slot = order.firstIndex(where: { id in sessions[id].map { !isActive($0) } ?? true }) {
            let retired = order.remove(at: slot)
            sessions.removeValue(forKey: retired)
            cameraSessions.removeValue(forKey: retired)
        }

        let id = UUID().uuidString
        let session = RecordingSession(target: found, fps: fps, codec: codec, wantsAudio: audio,
                                       showsCursor: cursor, fileURL: Self.fileURL(for: found, id: id), startedBy: startedBy)
        sessions[id] = session
        order.append(id)
        do {
            try await session.start()
        } catch {
            sessions.removeValue(forKey: id)
            order.removeAll { $0 == id }
            throw error
        }
        if let cameraDevice {
            let cameraSession = CameraRecordingSession(device: cameraDevice, fps: fps, codec: codec,
                                                       wantsMic: true, fileURL: Self.cameraFileURL(id: id),
                                                       startedBy: startedBy)
            do {
                try await cameraSession.start()
            } catch {
                // One knob, both tracks: if the camera won't roll, hand the
                // screen take back too rather than leave a half promise.
                _ = await withCheckedContinuation { (cont: CheckedContinuation<Result<URL, RecorderError>, Never>) in
                    session.stop(then: cont.resume)
                }
                sessions.removeValue(forKey: id)
                order.removeAll { $0 == id }
                throw error
            }
            cameraSessions[id] = cameraSession
        }
        var out = session.statusJSON
        out["record_id"] = id
        if let camera = cameraSessions[id]?.statusJSON { out["camera_started"] = camera["target"] }
        return out
    }

    func stop(recordID: String? = nil) async throws -> [String: Any] {
        // A start in flight: give it a beat to settle before saying no.
        while starting {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
        let id: String
        if let recordID {
            id = try resolve(recordID: recordID)
        } else {
            let running = activeIDs()
            if running.count == 1 {
                id = running[0]
            } else if running.isEmpty {
                throw RecorderError("Nothing is recording.")
            } else {
                throw RecorderError("Multiple recordings are running; stop one by its record_id: \(running.joined(separator: ", "))")
            }
        }
        let session = sessions[id]!
        // Kick the camera first so both tracks wind down at once; their files
        // then cover nearly the same span and line up on the timeline.
        let cameraTask = cameraSessions.removeValue(forKey: id).map { cameraSession in
            Task { () -> Result<URL, RecorderError> in
                await withCheckedContinuation { cont in cameraSession.stop(then: cont.resume) }
            }
        }
        let result: Result<URL, RecorderError> = await withCheckedContinuation { cont in
            session.stop { cont.resume(returning: $0) }
        }
        sessions.removeValue(forKey: id)
        order.removeAll { $0 == id }
        switch result {
        case .failure(let error):
            if let cameraTask { _ = await cameraTask.value } // keep the file either way
            throw error
        case .success(let url):
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0
            var out = session.statusJSON
            out["record_id"] = id
            out["file"] = url.path
            out["bytes"] = size
            if let cameraTask {
                switch await cameraTask.value {
                case .success(let cameraURL):
                    out["camera_file"] = cameraURL.path
                    out["camera_bytes"] = (try? FileManager.default.attributesOfItem(atPath: cameraURL.path)[.size]) as? Int ?? 0
                case .failure(let error):
                    out["camera_warning"] = error.message
                }
            }
            out["recording"] = sessions.values.contains { isActive($0) }
            return out
        }
    }

    // MARK: Helpers

    /// Window points to whole pixels, even-sided for the codecs. Scale comes from
    /// the screen the window actually sits on, not whatever the main one is.
    static func pixels(_ points: CGFloat, frame: CGRect? = nil) -> Int {
        let v = Int((points * screenScale(for: frame)).rounded())
        return even(v)
    }

    static func screenScale(for frame: CGRect?) -> CGFloat {
        if let frame,
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) {
            return screen.backingScaleFactor
        }
        return NSScreen.main?.backingScaleFactor ?? 2
    }

    static func even(_ v: Int) -> Int { max(2, v - v % 2) }

    static func contentOrPrompting() async throws -> SCShareableContent {
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            throw RecorderError("Editroom needs Screen Recording permission: System Settings → Privacy & Security → Screen & System Audio Recording, allow Editroom, then relaunch Editroom.")
        }
        return try await shareableContent()
    }

    static func shareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    static func mainDisplayID() -> CGDirectDisplayID { CGMainDisplayID() }

    static func startCapture(_ stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            stream.startCapture { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    /// `id` lands in the name so two tracks of the same target started within
    /// the same second cannot fight over one file.
    static func fileURL(for target: CaptureTarget, id: String) -> URL {
        let stamp = fileStamp.string(from: Date())
        let base = target.appName.isEmpty ? target.label : target.appName
        let safe = base.replacingOccurrences(of: "/", with: "-").prefix(28)
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Editroom Recordings", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(safe)-\(stamp)-\(id.prefix(6)).mp4")
    }

    /// The camera file sits beside the screen file, same stamp and id suffix,
    /// so a pair is two adjacent Finder entries.
    static func cameraFileURL(id: String) -> URL {
        let stamp = fileStamp.string(from: Date())
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Editroom Recordings", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("Camera-\(stamp)-\(id.prefix(6)).mp4")
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        return f
    }()
}
