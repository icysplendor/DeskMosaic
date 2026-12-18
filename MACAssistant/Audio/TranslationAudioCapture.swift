import AVFoundation
import CoreAudio
import ScreenCaptureKit

final class TranslationAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let receiveSystem: (AVAudioPCMBuffer) -> Void
    private let receiveMicrophone: (AVAudioPCMBuffer) -> Void
    private let fail: (Error) -> Void
    private let queue = DispatchQueue(label: "assistant.translation.system-audio")
    private var stream: SCStream?
    private var taps: [PlaybackTap] = []
    private var engine: AVAudioEngine?
    private var inputObserver: NSObjectProtocol?

    init(system: @escaping (AVAudioPCMBuffer) -> Void, microphone: @escaping (AVAudioPCMBuffer) -> Void,
         fail: @escaping (Error) -> Void) {
        receiveSystem = system
        receiveMicrophone = microphone
        self.fail = fail
    }

    @MainActor
    func start(system: Bool, microphone: Bool, outputs: [AudioDeviceInfo],
               receive: @escaping (Int, AVAudioPCMBuffer) -> Void) async throws {
        if microphone {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw TranslationError("请在系统设置中允许麦克风访问。", "Allow microphone access in System Settings.")
            }
            try Task.checkCancellation()
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw TranslationError("默认麦克风不可用。", "The default microphone is unavailable.")
            }
            let receive = receiveMicrophone
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in receive(buffer) }
            self.engine = engine
            try engine.start()
            let onError = fail
            inputObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { _ in
                onError(TranslationError("麦克风已变更，请重新开始。", "The microphone changed. Start again."))
            }
        }
        if !outputs.isEmpty {
            if #available(macOS 14.2, *) {
                for (index, device) in outputs.enumerated() {
                    try Task.checkCancellation()
                    let tap = PlaybackTap()
                    taps.append(tap)
                    try tap.start(uid: device.id, queue: queue) { receive(index, $0) }
                }
                return
            }
            throw TranslationError("按设备采集需要 macOS 14.2。", "Device capture requires macOS 14.2.")
        }
        if system {
            // ScreenCaptureKit supports playback capture on macOS 13 and requests screen/system-audio permission.
            // Only audio buffers are subscribed to. Windows uses WASAPI loopback instead.
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                try Task.checkCancellation()
                guard let display = content.displays.first else {
                    throw TranslationError("没有可用的显示器。", "No display is available.")
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let configuration = SCStreamConfiguration()
                configuration.width = 2
                configuration.height = 2
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                configuration.capturesAudio = true
                configuration.excludesCurrentProcessAudio = true
                configuration.sampleRate = 48_000
                configuration.channelCount = 2
                let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
                self.stream = stream
                try await stream.startCapture()
                if Task.isCancelled {
                    try? await stream.stopCapture()
                    throw CancellationError()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let detail = error.localizedDescription
                throw TranslationError("无法采集电脑声音，请检查屏幕与系统录音权限。\(detail)",
                                       "Could not capture system audio. Check Screen & System Audio Recording permissions. \(detail)")
            }
        }
    }

    @MainActor
    func stop() {
        if #available(macOS 14.2, *) { taps.forEach { $0.stop() } }
        taps.removeAll()
        if let inputObserver { NotificationCenter.default.removeObserver(inputObserver) }
        inputObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        if let stream { Task { try? await stream.stopCapture() } }
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, let description = sample.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        do {
            try sample.withAudioBufferList { list, _ in
                guard let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer) else { return }
                pcm.frameLength = AVAudioFrameCount(sample.numSamples)
                receiveSystem(pcm)
            }
        } catch {
            fail(error)
        }
    }
}

// ScreenCaptureKit exposes a single system mix. Device-specific capture
// uses a private HAL aggregate for each selected output on macOS 14.2+.
private final class PlaybackTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var callback: AudioDeviceIOProcID?

    @available(macOS 14.2, *)
    func start(uid: String, queue: DispatchQueue, receive: @escaping (AVAudioPCMBuffer) -> Void) throws {
        func check(_ result: OSStatus) throws {
            guard result == noErr else {
                throw TranslationError("无法监听输出设备，请检查系统录音权限（\(result)）。",
                                       "Cannot monitor output. Check system audio permission (\(result)).")
            }
        }
        let description = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap))
        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DeskMosaic Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
        ]
        try check(AudioHardwareCreateAggregateDevice(properties as CFDictionary, &aggregate))
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: stream))
        try check(AudioObjectGetPropertyData(aggregate, &address, 0, nil, &size, &stream))
        guard let format = AVAudioFormat(streamDescription: &stream), format.commonFormat == .pcmFormatFloat32,
              stream.mBytesPerFrame > 0 else {
            throw TranslationError("不支持的输出设备音频格式。", "Unsupported playback format.")
        }
        let bytes = stream.mBytesPerFrame
        try check(AudioDeviceCreateIOProcIDWithBlock(&callback, aggregate, queue) { _, input, _, _, _ in
            guard input.pointee.mNumberBuffers > 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input) else { return }
            pcm.frameLength = input.pointee.mBuffers.mDataByteSize / bytes
            receive(pcm)
        })
        try check(AudioDeviceStart(aggregate, callback))
    }

    @available(macOS 14.2, *)
    func stop() {
        if let callback {
            AudioDeviceStop(aggregate, callback)
            AudioDeviceDestroyIOProcID(aggregate, callback)
        }
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
    }
}
