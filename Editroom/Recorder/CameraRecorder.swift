//
//  CameraRecorder.swift
//  Editroom
//
//  The camera half of a take. ScreenFlow's model, verified in its binary:
//  recording does NOT composite the camera into the picture — the camera is a
//  second stream of its own (Clutch multi-stream blobs in ScreenFlow's case;
//  here, simply a second mp4 written in parallel). The editor joins them on
//  the timeline later. This file is driven by ScreenRecorder alongside the
//  screen session and shares its record_id; it mirrors RecordingSession's
//  lock-and-phase shape so stop/salvage behave the same on both tracks.
//

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// H.264 likes even dimensions.
private func even(_ value: Int) -> Int { value % 2 == 0 ? value : value - 1 }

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

// MARK: - Which cameras are attached

/// Device discovery for `list_capture_targets` and name matching for
/// `start_recording`. Builtin first, then Continuity (iPhone) cameras, then
/// anything USB — the order `camera: "default"` walks down.
enum CameraRecorder {
    static let deviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera, .continuityCamera, .externalUnknown,
    ]

    static var authorization: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }

    /// Tool-facing one-word grant state ("granted"/"denied"/…).
    static var permissionText: String {
        switch authorization {
        case .authorized: "granted"
        case .denied: "denied"
        case .restricted: "restricted"
        default: "not-determined"
        }
    }

    static func requestAccess() async -> Bool {
        switch authorization {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: deviceTypes, mediaType: .video,
                                         position: .unspecified).devices
    }

    /// One entry per camera for the tools and the panel. With no permission the
    /// list is empty (the OS hides devices until then), so `permission` tells
    /// why, and the prompt text says where to grant it.
    static func describe() -> [[String: Any]] {
        devices().map { device in
            let (format, _) = bestFormat(for: device, fps: 30)
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            var entry: [String: Any] = [
                "label": label(for: device),
                "device": device.deviceType == .builtInWideAngleCamera ? "built-in"
                    : device.deviceType == .continuityCamera ? "continuity" : "external",
                "width": Int(dims.width), "height": Int(dims.height),
                "max_fps": Int(maxFPS(for: device, format: format)),
                "unique_id": device.uniqueID,
            ]
            if !device.manufacturer.isEmpty { entry["manufacturer"] = device.manufacturer }
            return entry
        }
    }

    static func label(for device: AVCaptureDevice) -> String {
        if !device.localizedName.isEmpty { return device.localizedName }
        return switch device.deviceType {
        case .builtInWideAngleCamera: "Built-in Camera"
        case .continuityCamera: "Continuity Camera"
        default: "Camera"
        }
    }

    /// `nil`/""/"default"/"true"/"on" → the preferred camera; otherwise a case
    /// -insensitive substring of the label or an exact uniqueID match.
    static func resolve(_ selection: String?) throws -> AVCaptureDevice {
        let list = devices()
        let needle = (selection ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if needle.isEmpty || needle == "default" || needle == "true" || needle == "on" || needle == "yes" {
            guard let preferred = list.first(where: { $0.deviceType == .builtInWideAngleCamera })
                    ?? list.first(where: { $0.deviceType == .continuityCamera })
                    ?? list.first else {
                throw RecorderError("No camera found. Plug one in (or use an iPhone as a Continuity Camera), then try again.")
            }
            return preferred
        }
        if let exact = list.first(where: { $0.uniqueID == needle }) { return exact }
        if let named = list.first(where: { label(for: $0).lowercased().contains(needle) }) { return named }
        if list.isEmpty {
            throw RecorderError("No camera matching \"\(needle)\" — no cameras visible; Camera permission may still be refused.")
        }
        let known = list.map { label(for: $0) }.joined(separator: ", ")
        throw RecorderError("No camera matching \"\(needle)\". Cameras on this Mac: \(known) — or use \"default\".")
    }

    /// The format to drive the device with: exact 1080p when the camera has it,
    /// else the highest resolution offered.
    static func bestFormat(for device: AVCaptureDevice, fps: Int) -> (format: AVCaptureDevice.Format, fps: Int) {
        let usable = device.formats.filter { format in
            let sub = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return sub != kCVPixelFormatType_422YpCbCr8 && sub != kCVPixelFormatType_24RGB
                && sub != kCVPixelFormatType_24BGR
        }
        func dims(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        let fhd = usable.first(where: {
            let d = dims($0)
            return (d.width == 1920 && d.height == 1080) || (d.width == 1080 && d.height == 1920)
        })
        let chosen = fhd ?? usable.max(by: {
            let a = dims($0), b = dims($1)
            return Int(a.width) * Int(a.height) < Int(b.width) * Int(b.height)
        }) ?? device.activeFormat
        let ceiling = maxFPS(for: device, format: chosen)
        return (chosen, max(5, min(fps, Int(ceiling))))
    }

    static func maxFPS(for device: AVCaptureDevice, format: AVCaptureDevice.Format) -> Double {
        format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
    }
}

// MARK: - One camera take feeding one file

/// AVCaptureSession calls back on its own queue, so — like RecordingSession —
/// all mutable state lives behind one lock.
final class CameraRecordingSession: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                                    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum Phase: String {
        case starting, recording, stopping, finished, failed
    }

    let fileURL: URL
    let startedBy: String
    let fps: Int
    let codec: String

    private let lock = NSLock()
    private var _phase: Phase = .starting
    private var _error: String?
    private var _frames = 0
    private var _droppedFrames = 0
    private var _startedAt = Date()
    private var _seconds: TimeInterval = 0
    private var _sessionStarted = false
    private var _audioTrack = false

    private let device: AVCaptureDevice
    private let wantsMic: Bool
    private var width = 0
    private var height = 0

    private var session: AVCaptureSession?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let queue = DispatchQueue(label: "Editroom Camera Recording", qos: .userInitiated)

    private var firstVideoPTS: CMTime?
    private var firstAudioPTS: CMTime?
    /// Raw capture pts every append is measured against; the file itself runs
    /// from 0 (see `shifted`). AVCapture timestamps ride the host clock, so
    /// without this normalization an mp4 carries a start_time of hundreds of
    /// thousands of seconds and AVAssetReader crashes in AudioToolQueue
    /// (SIGSEGV in Fig) reading its audio track.
    private var timeAnchor = CMTime.zero
    private var pendingAudio: [CMSampleBuffer] = []
    private var stoppedHandlers: [(Result<URL, RecorderError>) -> Void] = []
    private var storedResult: Result<URL, RecorderError>?

    var phase: Phase { lock.taking { _phase } }
    var lastError: String? { lock.taking { _error } }

    init(device: AVCaptureDevice, fps: Int, codec: String, wantsMic: Bool, fileURL: URL, startedBy: String) {
        self.device = device
        self.fps = fps
        self.codec = codec
        self.wantsMic = wantsMic
        self.fileURL = fileURL
        self.startedBy = startedBy
    }

    var statusJSON: [String: Any] {
        let (phase, frames, dropped, audio, error) = lock.taking {
            (self._phase, self._frames, self._droppedFrames, self._audioTrack, self._error)
        }
        let elapsed = phase == .starting ? 0 : Date().timeIntervalSince(_startedAt)
        var out: [String: Any] = [
            "recording": phase == .starting || phase == .recording || phase == .stopping,
            "state": phase.rawValue,
            "target": CameraRecorder.label(for: device),
            "kind": "camera",
            "width": width, "height": height,
            "fps": fps, "codec": codec, "audio": audio,
            "frames": frames, "dropped_frames": dropped,
            "elapsed_seconds": max(0, elapsed),
        ]
        if let error { out["error"] = error }
        return out
    }

    // MARK: Starting

    func start() async throws {
        let mic: Bool
        if wantsMic {
            mic = await AVCaptureDevice.requestAccess(for: .audio) && AVCaptureDevice.default(for: .audio) != nil
        } else {
            mic = false
        }

        let chosen = CameraRecorder.bestFormat(for: device, fps: fps)
        try configure(device, format: chosen.format, fps: chosen.fps)

        let capture = AVCaptureSession()
        let videoDeviceInput = try AVCaptureDeviceInput(device: device)
        guard capture.canAddInput(videoDeviceInput) else {
            throw RecorderError("The camera is in use by another app right now.")
        }
        capture.addInput(videoDeviceInput)

        var audioDeviceInput: AVCaptureDeviceInput?
        if mic, let micDevice = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: micDevice), capture.canAddInput(input) {
            capture.addInput(input)
            audioDeviceInput = input
        }

        let dims = CMVideoFormatDescriptionGetDimensions(chosen.format.formatDescription)
        let w = even(Int(dims.width)), h = even(Int(dims.height))
        width = w
        height = h

        let assetWriter = try AVAssetWriter(url: fileURL, fileType: .mp4)
        let budget = Double(w * h) * Double(max(1, chosen.fps)) * 0.10
        let bits = Int(max(2_000_000, min(budget, 40_000_000)))
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec == "hevc" ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bits),
                AVVideoMaxKeyFrameIntervalKey: chosen.fps * 2,
                AVVideoExpectedSourceFrameRateKey: chosen.fps,
            ],
        ])
        vInput.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(vInput) else {
            throw RecorderError("This Mac can't write \(codec) at \(w)×\(h).")
        }
        assetWriter.add(vInput)
        let bufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
            ])

        let videoOutput = AVCaptureVideoDataOutput()
        // NV12 out of the box; the H.264 encoder takes it without conversion.
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        guard capture.canAddOutput(videoOutput) else { throw RecorderError("This Mac can't capture from \(CameraRecorder.label(for: device)).") }
        capture.addOutput(videoOutput)

        var aInput: AVAssetWriterInput?
        if audioDeviceInput != nil {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            a.expectsMediaDataInRealTime = true
            if assetWriter.canAdd(a) {
                assetWriter.add(a)
                aInput = a
            }
            let audioOutput = AVCaptureAudioDataOutput()
            audioOutput.setSampleBufferDelegate(self, queue: queue)
            if capture.canAddOutput(audioOutput) {
                capture.addOutput(audioOutput)
            } else {
                aInput = nil
            }
        }

        guard assetWriter.startWriting() else {
            throw RecorderError(assetWriter.error?.localizedDescription ?? "Couldn't start writing.")
        }
        lock.changing {
            self.session = capture
            self.writer = assetWriter
            self.videoInput = vInput
            self.audioInput = aInput
            self.adaptor = bufferAdaptor
            self._audioTrack = aInput != nil
            self._startedAt = Date()
        }

        // startRunning blocks until the device is live; never do it on the caller.
        queue.async { [weak self] in
            guard let self else { return }
            capture.startRunning()
            if !capture.isRunning {
                self.finish("The camera would not start — it may be in use by another app.")
            }
        }
    }

    /// 1080p30-ish on most webcams; some need the frame rate pinned or they
    /// wander at 4 frames while another app breathes down the USB port.
    private func configure(_ device: AVCaptureDevice, format: AVCaptureDevice.Format, fps: Int) throws {
        try? device.lockForConfiguration()
        defer { try? device.unlockForConfiguration() }
        if device.activeFormat != format { device.activeFormat = format }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameDuration <= duration && duration <= $0.maxFrameDuration }) {
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        }
    }

    // MARK: Capturing

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput { video(sampleBuffer) } else { audio(sampleBuffer) }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput { lock.changing { _droppedFrames += 1 } }
    }

    private func video(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer),
              let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = sampleBuffer.presentationTimeStamp
        guard lock.taking({ _phase }) == .recording || lock.taking({ _phase }) == .starting else { return }

        // AVCapture hands over one zero-pts placeholder buffer just after
        // startRunning. It must never anchor the file: anchoring on 0 would
        // leave every real host-clock frame unshifted and bake absolute
        // timestamps into the container.
        guard pts.isValid, CMTimeCompare(pts, .zero) != 0 else { return }

        // All buffers ride the capture session clock, so the first video frame
        // anchors the file; every append is shifted to anchor-relative time so
        // the file itself starts at 0 (camera-vs-screen alignment on the
        // timeline uses the import wall-clock, not these pts).
        if firstVideoPTS == nil {
            firstVideoPTS = pts
            lock.changing { if _phase == .starting { _phase = .recording } }
        }
        guard let start = firstVideoPTS else { return }
        if !lock.taking({ _sessionStarted }) {
            beginSession(at: min(start, firstAudioPTS ?? start))
            if !lock.taking({ _sessionStarted }) {
                // The mic never speaks (refused, or a camera with none): anchor
                // on the picture rather than wait on audio forever.
                if _audioTrack, Date().timeIntervalSince(_startedAt) > 1.5 {
                    lock.changing { _audioTrack = false }
                    beginSession(at: start)
                }
                return
            }
        }
        let (input, adaptor) = lock.taking { (self.videoInput, self.adaptor) }
        guard pts >= start, input?.isReadyForMoreMediaData == true else {
            lock.changing { _droppedFrames += 1 }
            return
        }
        let anchor = lock.taking { timeAnchor }
        let shiftedPTS = CMTimeSubtract(pts, anchor)
        if adaptor?.append(image, withPresentationTime: shiftedPTS) == true {
            lock.changing { _frames += 1 }
        } else {
            lock.changing { _droppedFrames += 1 }
        }
    }

    private func audio(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer), lock.taking({ _audioTrack }) else { return }
        let audioPTS = sampleBuffer.presentationTimeStamp
        if firstAudioPTS == nil, audioPTS.isValid, CMTimeCompare(audioPTS, .zero) != 0 {
            firstAudioPTS = audioPTS
        }
        let input = lock.taking { self.audioInput }
        if !lock.taking({ _sessionStarted }) {
            if pendingAudio.count < 240 { pendingAudio.append(sampleBuffer) }
            if let v = firstVideoPTS { beginSession(at: min(v, firstAudioPTS ?? v)) }
            return
        }
        guard let start = firstVideoPTS, let input,
              sampleBuffer.presentationTimeStamp >= start,
              input.isReadyForMoreMediaData else { return }
        let anchor = lock.taking { timeAnchor }
        guard let shifted = shifted(sampleBuffer, by: anchor) else { return }
        input.append(shifted)
    }

    /// The same sample at `pts - anchor`; nil on a CoreMedia hiccup (the
    /// buffer is small and the copy infallible in practice).
    private func shifted(_ buffer: CMSampleBuffer, by anchor: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTimeSubtract(buffer.presentationTimeStamp, anchor),
                                        decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: buffer,
                                                    sampleTimingEntryCount: 1,
                                                    sampleTimingArray: &timing,
                                                    sampleBufferOut: &out) == noErr,
              let out else { return nil }
        return out
    }

    private func beginSession(at start: CMTime) {
        guard !lock.taking({ _sessionStarted }) else { return }
        if lock.taking({ _audioTrack }) && firstAudioPTS == nil { return }
        let writer = lock.taking { self.writer }
        // Every sample after this point is appended anchor-relative, so the
        // session itself opens at 0 regardless of how far the host clock reads.
        writer?.startSession(atSourceTime: .zero)
        if writer?.status == .failed {
            lock.changing { if _error == nil { _error = writer?.error?.localizedDescription ?? "Couldn't start the writer session." } }
            return
        }
        lock.changing { _sessionStarted = true; timeAnchor = start }
        let pending = pendingAudio
        pendingAudio = []
        guard let input = lock.taking({ self.audioInput }) else { return }
        for buffer in pending where buffer.presentationTimeStamp >= start {
            guard let shifted = shifted(buffer, by: start) else { continue }
            input.append(shifted)
        }
    }

    // MARK: Stopping

    /// Stops capture and writes the file; completion runs once on the main thread.
    func stop(then completion: @escaping (Result<URL, RecorderError>) -> Void) {
        enum Kick {
            case finishedNow(Result<URL, RecorderError>)
            case waiting
            case start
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
            break // someone else's stop is winding down; finish() hands out its result
        case .start:
            // Serial queue: stopRunning halts the callbacks, and the block
            // after it runs once none is in flight — safe to mark finished.
            queue.async { [weak self] in
                guard let self else { return }
                self.session?.stopRunning()
                self.finish(nil)
            }
        }
    }

    /// Publishes the outcome exactly once, like RecordingSession's deliver.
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
                            ?? (writerFailed ? "The video writer failed." : "Nothing was recorded from the camera."))))
                    }
                }
            }
        } else {
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: fileURL)
            lock.changing { if _error == nil { _error = "Nothing was recorded from the camera." } }
            let reason = lock.taking { _error ?? "Nothing was recorded." }
            DispatchQueue.main.async {
                self.deliver(.failure(RecorderError(reason)))
            }
        }
    }
}
