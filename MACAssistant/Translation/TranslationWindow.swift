import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class TranslationWindowController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = TranslationWindowController()

    @Published private var speakerNames: [Int: String] = [:]
    private static let audioExtensions = ["wav", "mp3", "m4a", "aac", "flac", "ogg", "opus", "aif", "aiff", "webm"]
    private static let expandedMinimumHeight: CGFloat = 310
    @Published private(set) var audioFile: URL?
    @Published private(set) var fileSession = false
    @Published private(set) var fileCompleted = false
    @Published private(set) var captions: [TranslationCaption] = []
    @Published private(set) var running = false {
        didSet {
            if running {
                chromeTimer = Timer.scheduledTimer(timeInterval: 0.08, target: self,
                                                  selector: #selector(updateControls(_:)), userInfo: nil, repeats: true)
            } else {
                chromeTimer?.invalidate()
                chromeTimer = nil
                pointerLeftAt = nil
                setControlsVisible(true)
            }
        }
    }
    @Published private(set) var controlsVisible = true
    @Published private(set) var listening = false
    @Published private(set) var speechReady = false
    @Published private(set) var recording = false
    private var recordedInSession = false
    @Published private(set) var sourceOnlySession = false
    @Published private(set) var twoWaySession = false
    @Published private(set) var identifiesSpeakers = false
    @Published private(set) var savedRecordings: [URL] = []
    @Published private(set) var status = ""
    @Published private(set) var failed = false
    @Published var sourceLanguage = "Chinese"
    @Published var targetLanguage = "English"
    @Published var transcribeOnly = false
    @Published var outputIDs: Set<String>?
    @Published private(set) var changes: [String] = []
    @Published private(set) var canTranslate = false

    private var liveLabel: String {
        if recording { return t("正在录音", "Recording") }
        if transcribeOnly { return t("正在记录原文", "Transcribing") }
        return twoWaySession ? t("正在互译", "Two-way") : t("正在监听", "Listening")
    }

    private func logChange(_ name: String, _ enabled: Bool) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        changes.append("[\(formatter.string(from: Date()))] \(name) · \(enabled ? t("开", "On") : t("关", "Off"))")
        status = liveLabel
    }

    func changeMode(_ enabled: Bool) {
        transcribeOnly = enabled
        guard running else { return }
        engine?.changeMode(enabled)
        sourceOnlySession = sourceOnlySession && enabled
        logChange(t("仅记录", "Transcribe only"), enabled)
    }

    func changeRecording(_ enabled: Bool) {
        if running {
            do { try engine?.changeRecording(enabled) }
            catch {
                NSAlert(error: error).runModal()
                return
            }
            recording = enabled
            SessionAudio.shared.setRecording(enabled)
            recordedInSession = recordedInSession || enabled
            logChange(t("录音", "Record"), enabled)
        }
        SettingsManager.shared.translationBinding(\.recordAudio).wrappedValue = enabled
    }
    private var window: NSWindow?
    private var showTitleBar: ((Bool) -> Void)?
    private var chromeTimer: Timer?
    private var pointerLeftAt: TimeInterval?
    private var job: Task<Void, Never>?
    private var engine: TranslationEngine?
    private var clearedThroughCaption = 0
    private var inputFinishing = false

    func show() {
        if window?.isVisible != true && !running {
            setAudioFile(nil)
            transcribeOnly = false
            let defaults = SettingsManager.shared.translationOptions
            sourceLanguage = defaults.selectedSourceLanguage
            targetLanguage = defaults.selectedTargetLanguage
        }
        if window == nil {
            let newWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 490),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                     backing: .buffered, defer: false)
            newWindow.minSize = NSSize(width: SettingsManager.shared.language == "en-US" ? 900 : 780, height: Self.expandedMinimumHeight)
            newWindow.level = .floating
            newWindow.isReleasedWhenClosed = false
            newWindow.delegate = self
            let content = NSHostingView(rootView: TranslationWindowView(controller: self)
                .environmentObject(SettingsManager.shared))
            showTitleBar = DeskWindowChrome.wrap(content, in: newWindow, title: t("录写/翻译", "Transcribe / Translate"))
            newWindow.center()
            window = newWindow
        }
        window?.title = t("录写/翻译", "Transcribe / Translate")
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func updateControls(_ timer: Timer) {
        guard let window, window.isVisible, !window.isMiniaturized else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if window.frame.contains(NSEvent.mouseLocation) || NSEvent.pressedMouseButtons != 0
            || window.inLiveResize || window.isZoomed || window.styleMask.contains(.fullScreen)
            || window.attachedSheet != nil || NSApp.modalWindow != nil {
            pointerLeftAt = nil
            setControlsVisible(true)
        } else if let pointerLeftAt {
            if now - pointerLeftAt >= 0.35 { setControlsVisible(false) }
        } else {
            pointerLeftAt = now
        }
    }

    private func setControlsVisible(_ visible: Bool) {
        guard controlsVisible != visible, let window else { return }
        let controlsHeight = DeskWindowChrome.headerHeight + TranslationWindowView.controlsHeight
        var frame = window.frame
        frame.size.height += visible ? controlsHeight : -controlsHeight
        controlsVisible = visible
        showTitleBar?(visible)
        window.minSize.height = Self.expandedMinimumHeight - (visible ? 0 : controlsHeight)
        // AppKit frames are anchored at their bottom edge.
        window.setFrame(frame, display: window.isVisible)
    }

    func stop() {
        if recording, job?.isCancelled == false { status = t("正在保存录音…", "Saving recording…") }
        listening = false
        job?.cancel()
        engine?.stop()
    }

    func stopAndWait() async -> String? {
        let current = job
        let wasRecording = recordedInSession
        stop()
        await current?.value
        return wasRecording && failed ? status : nil
    }

    func windowWillClose(_ notification: Notification) {
        AgentHost.shared.hasSession = false
        SessionAudio.shared.stop()
        SessionAudio.shared.clear()
        stop()
        setAudioFile(nil)
    }

    func openSettings() {
        window?.orderOut(nil)
        stop()
        SettingsWindowController.shared.show(page: .translation)
    }

    var sessionOptions: TranslationOptions {
        var options = SettingsManager.shared.translationOptions
        options.importedAudio = audioFile != nil
        return options
    }

    func chooseAudioFile() {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.audioExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let file = panel.url { _ = importAudio(file) }
    }

    func importAudio(_ file: URL) -> Bool {
        guard !running, file.isFileURL, Self.audioExtensions.contains(file.pathExtension.lowercased()),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        setAudioFile(file, reselected: true)
        return true
    }

    func setAudioFile(_ file: URL?, reselected: Bool = false) {
        guard file != audioFile || reselected else { return }
        audioFile = file
        fileCompleted = false
        let options = sessionOptions
        sourceLanguage = TranslationOptions.selectLanguage(sourceLanguage, from: options.sessionSourceLanguages)
        targetLanguage = TranslationOptions.selectLanguage(targetLanguage, from: options.targetLanguages(for: sourceLanguage), fallback: "English")
        status = file == nil ? t("就绪", "Ready") : t("已准备好处理音频", "Ready to process audio")
        failed = false
    }

    var canSwapLanguages: Bool {
        let options = sessionOptions
        return !running && !transcribeOnly && options.sessionSourceLanguages.contains(targetLanguage) &&
            options.targetLanguages(for: targetLanguage).contains(sourceLanguage)
    }

    func swapLanguages() {
        guard canSwapLanguages else { return }
        let previousSource = sourceLanguage
        sourceLanguage = targetLanguage
        targetLanguage = previousSource
    }

    func toggle(twoWay: Bool = false) {
        if job != nil {
            if engine?.finishLiveInput() == true {
                inputFinishing = true
                listening = false
                status = t("正在处理剩余语音…", "Processing remaining speech…")
            } else { stop() }
            return
        }
        guard !fileCompleted else { return }
        let file = audioFile
        fileSession = file != nil
        var options = sessionOptions
        let record = file == nil && options.recordAudio
        options.sourceLanguage = sourceLanguage
        options.targetLanguage = targetLanguage
        options.transcribeOnly = transcribeOnly
        canTranslate = !options.selectedTranslationModel.isEmpty
        options.outputIDs = outputIDs
        changes = []
        options.twoWay = twoWay
        twoWaySession = twoWay
        sourceOnlySession = options.transcribeOnly
        identifiesSpeakers = !options.selectedSpeakerModel.isEmpty
        let engine = TranslationEngine()
        self.engine = engine
        running = true
        recording = record
        agentSources = ["imported": fileSession, "system": !fileSession && options.systemAudio, "microphone": !fileSession && options.microphone,
                        "input_name": (!fileSession && options.microphone ? AudioManager.shared.currentInput?.name : nil) as Any,
                        "separate": !fileSession && options.separateOutputs && options.systemAudio, "correction": options.enableCorrection,
                        "source": options.sourceLanguage, "target": options.targetLanguage, "two_way": twoWay]
        AgentHost.shared.hasSession = true
        SessionAudio.shared.begin(record)
        agentVersions.removeAll()
        recordedInSession = record
        savedRecordings = []
        failed = false
        clearedThroughCaption = 0
        captions = []
        speakerNames = [:]
        status = t("正在加载模型…", "Loading models…")
        job = Task {
            defer {
                self.engine = nil
                job = nil
                running = false
                SessionAudio.shared.stop()
                let previous = captions
                listening = false
                inputFinishing = false
                speechReady = false
                recording = false
                twoWaySession = false
                if !savedRecordings.isEmpty && !failed { status = t("录音已保存", "Recording saved") }
                if Task.isCancelled {
                    for index in captions.indices where !captions[index].sourceFinal && (sourceOnlySession || captions[index].sourceOnly) {
                        captions[index].sourceFinal = true
                    }
                }
                for index in captions.indices {
                    if captions[index].translation == nil, captions[index].reviewTurns.isEmpty { captions[index].translation = "" }
                    if captions[index].review == .pending { captions[index].review = .unavailable }
                    if previous[index] != captions[index] {
                        agentVersion += 1
                        agentVersions[captions[index].id] = agentVersion
                    }
                }
            }
            let onSaved: ((URL) -> Void)? = file == nil ? { self.savedRecordings.append($0) } : nil
            do {
                try await engine.run(options: options, capturing: {
                    guard file == nil else { return }
                    self.listening = true
                    self.status = record ? self.t("正在录音 · 加载模型…", "Recording · Loading models…") :
                        self.t("正在采集 · 加载模型…", "Capturing audio · Loading models…")
                }, status: { backend in
                    guard !self.inputFinishing else { return }
                    self.listening = true
                    self.speechReady = file == nil
                    if file != nil {
                        self.status = backend.map { self.t("正在处理音频 · 逐段翻译", "Processing audio · Translating") + " · " + $0 }
                            ?? self.t("正在识别音频文件…", "Transcribing audio file…")
                        return
                    }
                    let label = self.liveLabel
                    self.status = backend.map { label + " · " + $0 } ?? label
                }, caption: { item in
                    self.agentVersion += 1
                    self.agentVersions[item.id] = self.agentVersion
                    let index = item.id - self.clearedThroughCaption - 1
                    if index == self.captions.count { self.captions.append(item) }
                    else if self.captions.indices.contains(index) { self.captions[index] = item }
                }, recordingSaved: onSaved, audioFile: file)
                try Task.checkCancellation()
                fileCompleted = file != nil
                status = fileCompleted ? t("音频处理完成", "Audio processing complete") : t("已停止", "Stopped")
            } catch {
                if Task.isCancelled && !(error is TranslationRecordingError) { status = t("已停止", "Stopped") }
                else {
                    failed = true
                    if let error = error as? TranslationError { status = t(error.chinese, error.english) }
                    else { status = error.localizedDescription }
                }
            }
        }
    }

    @Published private(set) var agentActivity = ""
    private var activityTask: Task<Void, Never>?
    private var agentSources: [String: Any] = [:]
    private var agentVersions: [Int: Int] = [:]
    private var agentVersion = 0

    func agentRead(_ tool: String, _ args: [String: Any]) -> [String: Any] {
        if AgentHost.shared.notify {
            activityTask?.cancel()
            agentActivity = tool == "audio" ? "Agent · WAV" : tool == "status" ? "Agent" : "Agent · CC"
            activityTask = Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled { agentActivity = "" }
            }
        }
        guard tool == "transcript" else {
            return ["capture": listening, "running": running, "recording": recording, "source_only": transcribeOnly,
                    "sources": agentSources, "two_way": agentSources["two_way"] as? Bool ?? false, "audio": SessionAudio.shared.status()]
        }
        let prefix = SessionAudio.shared.key + ":"
        let cursor = args["cursor"] as? String ?? ""
        let since = Int(cursor.dropFirst(prefix.count)) ?? -1
        let reset = !cursor.hasPrefix(prefix) || since < 0 || since > agentVersion
        let start = args["start_ms"] as? Int ?? 0
        let end = args["end_ms"] as? Int ?? Int.max
        var rows: [[String: Any]] = []
        for row in captions where (reset || (agentVersions[row.id] ?? 0) > since) && row.endMs >= start && row.startMs < end {
            let turns = row.reviewTurns.isEmpty ? [row] : row.reviewTurns
            let values: [[String: Any]] = turns.map { item in
                ["original": item.source, "translation": item.translation as Any, "source_final": item.sourceFinal,
                 "translation_final": item.translationFinal, "speaker": item.speakerID, "start_ms": item.startMs,
                 "end_ms": item.endMs, "track": fileSession ? "file" : item.microphone ? "mic" : "system", "review": String(describing: item.review)]
            }
            rows.append(["id": row.id, "turns": values])
        }
        return ["reset": reset, "cursor": prefix + String(agentVersion), "rows": rows, "withdrawn": [Int]()]
    }
    func clearTranscript() {
        guard let last = captions.last else { return }
        clearedThroughCaption = last.id
        captions.removeAll()
        agentVersions.removeAll()
        SessionAudio.shared.clear()
        changes.removeAll()
    }

    func scopedSpeakerName(_ id: Int) -> String {
        id > 0 ? t("本段说话人 \(id)", "Passage speaker \(id)") : t("说话人待确认", "Speaker unconfirmed")
    }

    func speakerName(_ id: Int) -> String {
        speakerNames[id] ?? "\(t("说话人", "Speaker")) \(id)"
    }

    func renameSpeaker(_ id: Int, to name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        speakerNames[id] = value.isEmpty ? nil : value
    }

    var hasTranslations: Bool {
        captions.contains { $0.sourceFinal && $0.translationFinal && !($0.translation ?? "").isEmpty }
    }

    var hasFinalCaptions: Bool { captions.contains(where: \.sourceFinal) }

    func export(includeSource: Bool, includeTranslation: Bool) {
        var sections = changes
        let finalCaptions = captions.filter(\.sourceFinal).flatMap { item in
            item.reviewTurns.isEmpty ? [(item, item.id)] : item.reviewTurns.map { ($0, item.id) }
        }
        for (item, paragraph) in finalCaptions {
            let source = includeSource ? item.source : ""
            let translation = includeTranslation && item.translationFinal ? item.translation ?? "" : ""
            guard !source.isEmpty || !translation.isEmpty else { continue }

            var heading = sourceLabel(item)
            if item.speakerWithinParagraph {
                heading += " · " + t("段落 \(paragraph)", "Passage \(paragraph)") + " · " + scopedSpeakerName(item.speakerID)
            } else if item.review != .pending && item.speakerID > 0 {
                let speakerID = "\(t("说话人", "Speaker")) \(item.speakerID)"
                let speaker = speakerNames[item.speakerID].map {
                    "\($0.components(separatedBy: .newlines).joined(separator: " ")) (\(speakerID))"
                } ?? speakerID
                heading += " · " + speaker
            } else if identifiesSpeakers && item.review != .pending && item.turnSources.isEmpty {
                heading += " · " + t("说话人待确认", "Speaker unconfirmed")
            }
            heading += " · " + item.timeRange

            var section = ["**\(markdownText(heading))**"]
            if !source.isEmpty {
                if includeTranslation { section.append("**\(t("原文", "Source"))**") }
                section.append(markdownText(source))
            }
            if !translation.isEmpty {
                if includeSource { section.append("**\(t("译文", "Translation"))**") }
                section.append(markdownText(translation))
            }
            sections.append(section.joined(separator: "\n\n"))
        }
        guard !sections.isEmpty, let window else { return }
        let text = "# \(t("录写/翻译", "Transcribe / Translate"))\n\n\(sections.joined(separator: "\n\n"))\n"

        let save = NSSavePanel()
        if let markdownType = UTType(filenameExtension: "md") {
            save.allowedContentTypes = [markdownType]
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        save.nameFieldStringValue = "transcript-\(formatter.string(from: Date())).md"
        save.beginSheetModal(for: window) { response in
            guard response == .OK, let destination = save.url else { return }
            do {
                try text.write(to: destination, atomically: true, encoding: .utf8)
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }

    private func markdownText(_ value: String) -> String {
        var escaped = ""
        for character in value {
            if "\\`*_{}[]<>#|".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    func sourceLabel(_ item: TranslationCaption) -> String {
        if fileSession { return t("导入音频", "Imported audio") }
        return item.microphone ? t("麦克风", "Microphone") : t("电脑声音", "System audio")
    }

    private func t(_ chinese: String, _ english: String) -> String {
        SettingsManager.shared.language == "en-US" ? english : chinese
    }
}

private struct TranslationWindowView: View {
    private static let rowHeight: CGFloat = 38
    private static let rowSpacing: CGFloat = 2
    private static let toolbarControlHeight: CGFloat = 28
    static let controlsHeight = 2 * (rowHeight + rowSpacing)

    @ObservedObject var controller: TranslationWindowController
    @EnvironmentObject private var settings: SettingsManager
    @State private var scrollPosition = CaptionScrollPosition()
    @State private var confirmingClear = false
    @State private var selectingOutputs = false
    @State private var outputs: [AudioDeviceInfo] = []

    private enum AudioSource: Hashable {
        case none, system, microphone, both, file
    }

    private var audioSource: Binding<AudioSource> {
        Binding {
            if controller.audioFile != nil { return .file }
            switch (settings.translationOptions.systemAudio, settings.translationOptions.microphone) {
            case (true, true): return .both
            case (true, false): return .system
            case (false, true): return .microphone
            case (false, false): return .none
            }
        } set: { source in
            if source == .file {
                controller.chooseAudioFile()
                return
            }
            controller.setAudioFile(nil)
            var options = settings.translationOptions
            options.systemAudio = source == .system || source == .both
            options.microphone = source == .microphone || source == .both
            settings.setTranslationOptions(options)
        }
    }

    private var dark: Bool { settings.theme == "Dark" }
    private let accent = Color(red: 0.30, green: 0.35, blue: 0.45)
    private let stopAccent = Color(red: 0.70, green: 0.24, blue: 0.30)
    private let sessionActionWidth: CGFloat = 82
    private let sessionActionSpacing: CGFloat = 4
    private var canStartTwoWay: Bool {
        !controller.transcribeOnly && controller.sessionOptions.canTranslateTwoWay
    }
    private var line: Color {
        dark ? Color(red: 0.20, green: 0.25, blue: 0.35) : Color(red: 0.85, green: 0.86, blue: 0.89)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            if controller.controlsVisible {
                HStack(spacing: 6) {
                    dropdown(t("音源", "Audio source"), selection: audioSource, choices: [
                        (.system, t("电脑声音", "System audio")),
                        (.microphone, t("麦克风", "Microphone")),
                        (.both, t("电脑声＋麦克风", "System + mic")),
                        (.file, controller.audioFile?.lastPathComponent ?? t("导入音频", "Import audio"))
                    ], placeholder: t("请选择", "Select"), width: 112)
                    .disabled(controller.running)
                    if audioSource.wrappedValue == .system || audioSource.wrappedValue == .both {
                        outputPicker
                    }
                    fileControl
                    toolbarDivider
                    sessionOptions
                        .toggleStyle(.switch)
                        .tint(Color(red: 0, green: 0.525, blue: 0.357))
                    toolbarDivider
                    sessionActions
                    sessionStatus
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .controlSize(.small)
                .frame(height: Self.rowHeight)

                HStack(spacing: 4) {
                    languageControls
                    toolbarDivider
                    dropdown(t("推理设备", "Compute"), selection: settings.translationBinding(\.compute), choices: [
                        ("auto", t("自动", "Auto")), ("cpu", "CPU"), ("gpu", "GPU")
                    ], placeholder: t("自动", "Auto"), width: 70)
                    .help(t("推理设备 · GPU 不可用时使用 CPU", "Compute device · Falls back to CPU when GPU is unavailable"))
                    .disabled(controller.running)
                    toolbarDivider
                    fontSizePicker(t("原文", "Orig."), description: t("原文字号", "Source size"),
                                   settings.translationBinding(\.sourceFontSize))
                    fontSizePicker(t("译文", "Trans."), description: t("译文字号", "Translation size"),
                                   settings.translationBinding(\.targetFontSize))
                    Toggle(t("显示原文", "Show source"), isOn: settings.translationBinding(\.showSource))
                        .help(t("译文定稿后继续显示原文", "Keep the source visible after the translation is final"))
                    Spacer(minLength: 0)
                    exportMenu
                    toolbarIcon("trash", t("清空当前字幕", "Clear current captions"),
                                enabled: !controller.captions.isEmpty) { confirmingClear = true }
                    toolbarIcon("gearshape", t("录写与翻译设置", "Transcription and translation settings")) {
                        controller.openSettings()
                    }
                }
                .controlSize(.small)
                .font(.system(size: 12))
                .frame(height: Self.rowHeight)
            }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 0) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(displayedCaptions) { row in
                                captionRow(row.caption, latest: row.id == latestCaptionID)
                            }
                        }
                        .padding(8)
                        Color.clear.frame(height: 1).id("caption-bottom")
                    }
                    .background {
                        CaptionScrollObserver { atBottom in
                            scrollPosition.following = atBottom
                            if atBottom { scrollPosition.firstParagraph = nil }
                            else if scrollPosition.firstParagraph == nil {
                                scrollPosition.firstParagraph = controller.captions.suffix(250).first?.id
                            }
                        }
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                    }
                }
                .onChange(of: controller.captions.last) { last in
                    if last == nil {
                        scrollPosition.following = true
                        scrollPosition.firstParagraph = nil
                    } else if scrollPosition.following {
                        reader.scrollTo("caption-bottom", anchor: .bottom)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(dark ? Color(red: 0.08, green: 0.125, blue: 0.2) : DeskPalette.iceWhite, in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .top) {
                if controller.controlsVisible { Rectangle().fill(line).frame(height: 1) }
            }
            .overlay(alignment: .bottom) {
                if controller.controlsVisible { Rectangle().fill(line).frame(height: 1) }
            }
            .overlay(alignment: controller.captions.isEmpty ? .center : .topLeading) {
                if controller.captions.isEmpty || controller.failed {
                    Text(controller.speechReady ? t("等待语音…", "Waiting for speech…")
                         : (controller.status.isEmpty ? t("选择音源和语言，然后开始录写。", "Choose an audio source and languages, then start transcription.") : controller.status))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .frame(minWidth: 670, minHeight: 270 - (controller.controlsVisible ? 0 : Self.controlsHeight))
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard !controller.running, providers.count == 1, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: NSURL.self) { url, _ in
                guard let file = url as? URL else { return }
                Task { @MainActor in _ = controller.importAudio(file) }
            }
            return true
        }
        .background(dark ? Color(red: 0.067, green: 0.106, blue: 0.169) : DeskPalette.iceWhite)
        .preferredColorScheme(dark ? .dark : .light)
        .sheet(isPresented: $confirmingClear) { clearConfirmation }
        .onChange(of: controller.sessionOptions.sessionSourceLanguages) { available in
            if !controller.running {
                controller.sourceLanguage = TranslationOptions.selectLanguage(controller.sourceLanguage, from: available)
            }
        }
        .onChange(of: controller.sessionOptions.targetLanguages(for: controller.sourceLanguage)) { available in
            if !controller.running {
                controller.targetLanguage = TranslationOptions.selectLanguage(controller.targetLanguage, from: available, fallback: "English")
            }
        }
    }

    private var languageControls: some View {
        HStack(spacing: 4) {
            languageDropdown(t("源语言", "Source language"), selection: $controller.sourceLanguage,
                             available: controller.sessionOptions.sessionSourceLanguages)
                .disabled(controller.sessionOptions.sessionSourceLanguages.isEmpty)
            toolbarIcon("arrow.left.arrow.right", t("交换语言", "Swap languages"),
                        enabled: controller.canSwapLanguages) { controller.swapLanguages() }
            languageDropdown(t("目标语言", "Target language"), selection: $controller.targetLanguage,
                             available: controller.sessionOptions.targetLanguages(for: controller.sourceLanguage))
                .disabled(controller.transcribeOnly || controller.sessionOptions.availableTargetLanguages.isEmpty)
        }
        .disabled(controller.running)
    }

    @ViewBuilder private var fileControl: some View {
        if let file = controller.audioFile {
            toolbarIcon("waveform", t("更换音频文件", "Change audio file"), enabled: !controller.running) {
                controller.chooseAudioFile()
            }
            .help(file.path + "\n" + t("点击更换音频文件", "Click to choose another audio file"))
        }
    }

    private var toolbarDivider: some View {
        Rectangle().fill(line).frame(width: 1, height: 16).padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    private func toolbarIcon(_ symbol: String, _ title: String, enabled: Bool = true,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) { toolbarIconImage(symbol) }
            .buttonStyle(DeskPlainButtonStyle())
            .accessibilityLabel(title)
            .help(title)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.45)
    }

    private func toolbarIconImage(_ symbol: String, tint: Color = .secondary, fill: Color = .clear,
                                  border: Color? = nil) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: Self.toolbarControlHeight, height: Self.toolbarControlHeight)
            .background(fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border ?? line).allowsHitTesting(false))
            .contentShape(Rectangle())
    }

    @ViewBuilder private var outputPicker: some View {
        if #available(macOS 14.2, *) {
            Button {
                do {
                    outputs = try AudioManager.playbackOutputs()
                    selectingOutputs = true
                } catch { NSAlert(error: error).runModal() }
            } label: {
                HStack(spacing: 4) {
                    Text(controller.outputIDs.map { t("输出 \($0.count)", "\($0.count) outputs") } ?? t("全部输出", "All outputs"))
                    Image(systemName: "chevron.down")
                }
                .padding(.horizontal, 6)
                .frame(height: Self.toolbarControlHeight)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(line))
            }
            .buttonStyle(DeskPlainButtonStyle())
            .disabled(controller.running)
            .help(t("选择要监听的播放设备，可多选", "Select one or more playback devices"))
            .popover(isPresented: $selectingOutputs) {
                VStack(alignment: .leading, spacing: 8) {
                    Button(t("全部输出", "All outputs")) { controller.outputIDs = nil }
                    Divider()
                    ForEach(outputs) { device in
                        Toggle(device.name, isOn: Binding(get: {
                            controller.outputIDs?.contains(device.id) ?? true
                        }, set: { enabled in
                            let available = Set(outputs.map(\.id))
                            var ids = controller.outputIDs?.intersection(available) ?? available
                            if enabled { ids.insert(device.id) } else { ids.remove(device.id) }
                            if !ids.isEmpty { controller.outputIDs = ids == available ? nil : ids }
                        }))
                    }
                }.padding(12).frame(minWidth: 200)
            }
        } else {
            Text(t("全部输出", "All outputs")).foregroundStyle(.secondary)
                .help(t("按设备采集需要 macOS 14.2", "Device selection requires macOS 14.2"))
        }
    }

    @ViewBuilder private var sessionOptions: some View {
        let locked = controller.running && (!controller.listening || controller.fileSession)
        Toggle(t("仅记录", "Transcribe only"), isOn: Binding(get: { controller.transcribeOnly }, set: controller.changeMode))
            .help(controller.running && !controller.canTranslate ? t("请先安装文本翻译模型", "Install a translation model first")
                  : t("从下一段起只显示原文，不翻译", "Skip translation from the next passage"))
            .fixedSize()
            .disabled(locked || (controller.running && !controller.canTranslate))
        Toggle(t("录音", "Record"), isOn: Binding(get: {
            controller.running ? controller.recording : controller.audioFile == nil && settings.translationOptions.recordAudio
        }, set: controller.changeRecording))
            .help(controller.audioFile == nil
                  ? t("随时开关，每次录音单独保存到下载文件夹", "Each recording goes to a separate WAV in Downloads")
                  : t("导入音频时无法录音", "Recording is unavailable for imported audio"))
            .fixedSize()
            .disabled(locked || controller.audioFile != nil)
        advancedReviewControl
    }

    private var sessionStatus: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(controller.failed || (controller.listening && controller.recording) ? Color.red
                      : controller.listening ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            if !controller.agentActivity.isEmpty {
                Text(controller.agentActivity).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
            Text(controller.status.isEmpty ? t("就绪", "Ready") : controller.status)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(([controller.status] + controller.savedRecordings.map(\.path) + controller.changes).joined(separator: "\n"))
        .accessibilityLabel(controller.status)
    }

    private var advancedReviewControl: some View {
        let options = settings.translationOptions
        let mossReady = !options.selectedMossModel.isEmpty
        let active = mossReady && options.enableCorrection && options.usesMossReview
        let label = t("精细校准", "Refine")
        let help = t("每段说完后，MOSS 会重新听一遍，修正文字和说话人。\n", "MOSS rechecks words and speakers after each passage.\n") +
            (!mossReady ? t("请在设置 → 录写/翻译 → 段末复核下载 MOSS。", "Install MOSS in Settings → Transcribe / Translate → Second pass.")
            : controller.audioFile != nil ? t("仅用于实时录写", "Live audio only")
            : controller.running ? t("请在开始前选择。", "Choose before starting.")
            : active ? t("点击切回普通复核", "Switch to standard review") : t("点击开启精细校准", "Enable refinement"))
        return Group {
            if mossReady {
                Toggle(label, isOn: Binding(get: { active }, set: { enabled in
                    var updated = settings.translationOptions
                    updated.reviewModel = enabled ? "moss" : "x-asr"
                    if enabled { updated.enableCorrection = true }
                    settings.setTranslationOptions(updated)
                }))
                .fixedSize()
            } else {
                Button { controller.openSettings() } label: {
                    Text(label + " · " + t("去安装", "Set up"))
                        .padding(.horizontal, 6)
                        .frame(height: Self.toolbarControlHeight)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(line))
                }
                .buttonStyle(DeskPlainButtonStyle())
            }
        }
        .disabled(controller.running || controller.audioFile != nil)
        .accessibilityHint(Text(help))
        .help(help)
    }

    @ViewBuilder private var sessionActions: some View {
        if controller.running {
            let title = controller.twoWaySession
                ? t("结束互译", "End two-way") : t("结束翻译", "End translation")
            sessionButton(title, fill: stopAccent, ink: .white,
                          width: 2 * sessionActionWidth + sessionActionSpacing) { controller.toggle() }
        } else {
            let ink: Color = dark ? .white : DeskPalette.buttonInk
            let twoWayFill = dark
                ? Color(red: 90/255, green: 105/255, blue: 135/255)
                : Color(red: 195/255, green: 209/255, blue: 238/255)
            HStack(spacing: sessionActionSpacing) {
                sessionButton(controller.fileCompleted ? t("音频执行完毕", "Completed") : t("开始", "Start"),
                              fill: dark ? accent : DeskPalette.grayBlue, ink: ink,
                              width: sessionActionWidth, enabled: !controller.fileCompleted) { controller.toggle() }
                sessionButton(t("互译", "Two-way"), fill: twoWayFill, ink: ink,
                              width: sessionActionWidth, enabled: !controller.fileCompleted && canStartTwoWay) {
                    controller.toggle(twoWay: true)
                }
                .help(twoWayHelp)
            }
        }
    }

    private func sessionButton(_ title: String, fill: Color, ink: Color, width: CGFloat,
                               enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(ink)
                .frame(width: width, height: Self.toolbarControlHeight)
                .background(fill, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(DeskPlainButtonStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }

    private var twoWayHelp: String {
        if controller.transcribeOnly { return t("互译需要关闭「仅记录」", "Turn off Transcribe only to use two-way translation") }
        if !controller.sessionOptions.canTranslateTwoWay {
            return t("需要中英流式识别模型和文本翻译模型", "Requires Chinese/English streaming recognition and a translation model")
        }
        return t("开始中英互译，按段落自动选择方向", "Start two-way translation and choose a direction per paragraph")
    }

    private var clearConfirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(stopAccent)
                    .frame(width: 40, height: 40)
                    .background(stopAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(t("清空当前字幕？", "Clear current captions?"))
                        .font(.headline)
                    Text(t("已显示的原文和译文将从窗口和后续导出中移除。录音和已保存的文件会保留。",
                           "Visible captions and translations will be removed from the window and future exports. Audio recordings and saved files are kept."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(t("保留字幕", "Keep captions")) { confirmingClear = false }
                    .keyboardShortcut(.cancelAction)
                Button(t("清空字幕", "Clear captions"), role: .destructive) {
                    controller.clearTranscript()
                    confirmingClear = false
                }
                .buttonStyle(.borderedProminent)
                .tint(stopAccent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var exportMenu: some View {
        Menu {
            if !controller.changes.isEmpty {
                Menu(t("切换记录", "Mode history")) {
                    ForEach(controller.changes.indices, id: \.self) { Text(controller.changes[$0]) }
                }
                Divider()
            }
            if !controller.sourceOnlySession {
                Button(t("原文和译文", "Source and translation")) {
                    controller.export(includeSource: true, includeTranslation: true)
                }
            }
            Button(t("仅原文", "Source only")) {
                controller.export(includeSource: true, includeTranslation: false)
            }
            if !controller.sourceOnlySession {
                Button(t("仅译文", "Translation only")) {
                    controller.export(includeSource: false, includeTranslation: true)
                }
                .disabled(!controller.hasTranslations)
            }
        } label: {
            toolbarIconImage("square.and.arrow.down")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(t("导出全文", "Export transcript"))
        .help(t("导出全文", "Export transcript"))
        .fixedSize()
        .frame(width: Self.toolbarControlHeight, height: Self.toolbarControlHeight)
        .disabled(!controller.hasFinalCaptions && controller.changes.isEmpty)
    }

    private func dropdown<Value: Hashable>(_ title: String, selection: Binding<Value>,
                                           choices: [(Value, String)], placeholder: String = "",
                                           width: CGFloat) -> some View {
        let selectedIndex = choices.firstIndex { $0.0 == selection.wrappedValue }
        let current = selectedIndex.map { choices[$0].1 } ?? placeholder
        return HStack(spacing: 4) {
            Text(current).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Path { path in
                path.move(to: CGPoint(x: 1, y: 1))
                path.addLine(to: CGPoint(x: 5, y: 5))
                path.addLine(to: CGPoint(x: 9, y: 1))
            }
            .stroke(dark ? Color(red: 0.67, green: 0.73, blue: 0.82) : Color(red: 0.32, green: 0.38, blue: 0.48),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            .frame(width: 10, height: 6)
        }
        .padding(.horizontal, 6)
        .frame(width: width, height: Self.toolbarControlHeight)
        .background(dark ? Color(red: 0.082, green: 0.125, blue: 0.2) : DeskPalette.iceWhite,
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(line).allowsHitTesting(false))
        .accessibilityHidden(true)
        .overlay {
            // macOS can reduce a SwiftUI Menu label to text, losing custom drawing.
            CaptionPopup(title: title, items: choices.map { $0.1 }, selectedIndex: selectedIndex ?? -1) { index in
                selection.wrappedValue = choices[index].0
                // A canceled file picker leaves the audio source unchanged.
                return choices.firstIndex { $0.0 == selection.wrappedValue } ?? -1
            }
        }
        .fixedSize()
    }

    private func languageDropdown(_ title: String, selection: Binding<String>, available: [String]) -> some View {
        dropdown(title, selection: selection, choices: available.compactMap { id in
            translationLanguageLabel(id, english: settings.language == "en-US").map { (id, $0) }
        }, placeholder: t("未配置模型", "No model"), width: 94)
    }

    private func fontSizePicker(_ title: String, description: String, _ selection: Binding<Int>) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            dropdown(description, selection: selection,
                     choices: TranslationOptions.fontSizes.map { ($0, String($0)) }, width: 44)
        }
        .help(description)
    }

    private func captionReviewLabel(_ review: CaptionReview) -> String {
        switch review {
        case .pending: t("复核中", "Reviewing")
        case .kept: t("已复核 · 保留原文", "Reviewed · Original kept")
        case .mossReviewed: t("已复核", "Reviewed")
        case .revised: t("已修正", "Revised")
        case .disabled: t("未复核 · 功能已关闭", "Not reviewed · Disabled")
        case .modelMissing: t("未复核 · 缺少所选复核模型", "Not reviewed · Selected review model missing")
        case .languageUnsupported: t("未复核 · 源语言不支持", "Not reviewed · Unsupported source language")
        case .modelPreparing: t("未复核 · 模型正在准备", "Not reviewed · Model preparing")
        case .modelFailed: t("未复核 · 模型加载失败", "Not reviewed · Model failed to load")
        case .noReviewableText: t("未复核 · 无可复核文字", "Not reviewed · No reviewable text")
        case .audioUnaligned: t("未复核 · 音频边界不明确", "Not reviewed · Unclear audio boundaries")
        case .outsideLimits: t("未复核 · 段落长度超出范围", "Not reviewed · Passage length out of range")
        case .queueFull: t("未复核 · 队列已满", "Not reviewed · Queue full")
        case .unavailable: t("未复核 · 状态不可用", "Not reviewed · Status unavailable")
        }
    }

    private struct DisplayedCaption: Identifiable {
        struct ID: Hashable {
            let paragraph: Int
            let turn: Int
        }

        let id: ID
        let caption: TranslationCaption
    }

    private var displayedCaptions: [DisplayedCaption] {
        let captions = controller.captions
        let first = scrollPosition.firstParagraph.flatMap { id in
            captions.firstIndex(where: { $0.id == id })
        } ?? max(0, captions.count - 250)
        return captions[first...].flatMap { paragraph in
            let rows = paragraph.reviewTurns.isEmpty ? [paragraph] : paragraph.reviewTurns
            return rows.enumerated().map { index, caption in
                DisplayedCaption(id: .init(paragraph: paragraph.id, turn: index), caption: caption)
            }
        }
    }

    private var latestCaptionID: DisplayedCaption.ID? {
        controller.captions.last.map { .init(paragraph: $0.id, turn: max(0, $0.reviewTurns.count - 1)) }
    }

    private func captionRow(_ caption: TranslationCaption, latest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            let translation = caption.translation ?? ""
            if controller.sourceOnlySession || caption.sourceOnly || !caption.translationFinal ||
                ((settings.translationOptions.showSource || translation.isEmpty) && translation != caption.source) {
                Text(caption.source)
                    .font(.system(size: CGFloat(settings.translationOptions.sourceFontSize)))
                    .foregroundStyle(translation.isEmpty ? Color.primary : Color.secondary)
                    .textSelection(.enabled)
            }
            if !controller.sourceOnlySession && !caption.sourceOnly {
                let visibleText = caption.translation == nil ? t("正在翻译…", "Translating…") :
                    (translation.isEmpty ? t("未生成译文", "Translation unavailable") : translation)
                Text(visibleText + (caption.translationFinal || translation.isEmpty ? "" : " …"))
                    .font(.system(size: CGFloat(settings.translationOptions.targetFontSize), weight: .semibold))
                    .foregroundStyle(translation.isEmpty ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Label(controller.sourceLabel(caption),
                      systemImage: controller.fileSession ? "waveform" : caption.microphone ? "mic" : "speaker.wave.2")
                    .foregroundStyle(.secondary)
                if caption.speakerWithinParagraph {
                    Text(controller.scopedSpeakerName(caption.speakerID))
                        .foregroundStyle(.secondary)
                        .help(t("说话人编号仅在本段复核内有效", "Speaker numbers apply within this reviewed passage"))
                } else if caption.sourceFinal && caption.review != .pending && caption.speakerID > 0 {
                    SpeakerNameView(controller: controller, speakerID: caption.speakerID,
                                    help: t("双击修改说话人姓名", "Double-click to rename the speaker"),
                                    editingLabel: t("编辑中", "Editing"))
                        .id(caption.speakerID)
                } else if controller.identifiesSpeakers && caption.sourceFinal && caption.review != .pending && caption.turnSources.isEmpty {
                    Text(t("说话人待确认", "Speaker unconfirmed"))
                        .foregroundStyle(.secondary)
                        .help(t("这句话的声音不足以可靠区分说话人", "This phrase cannot be assigned to a speaker reliably"))
                }
                Text(caption.timeRange)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help(t("这段音频的起止时间", "Start and end time of this passage"))
                if let review = caption.review {
                    Text(captionReviewLabel(review))
                        .foregroundStyle(review == .revised || review == .mossReviewed ? accent : Color.secondary)
                }
            }
            .font(.system(size: 11))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .background(latest ? accent.opacity(dark ? 0.20 : 0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if latest { RoundedRectangle(cornerRadius: 2).fill(accent).frame(width: 3) }
        }
        .overlay(alignment: .bottom) {
            if !latest { Rectangle().fill(line).frame(height: 1) }
        }
    }

    private func t(_ chinese: String, _ english: String) -> String {
        settings.language == "en-US" ? english : chinese
    }
}

private final class CaptionScrollPosition {
    var following = true
    var firstParagraph: Int?
}

private struct CaptionScrollObserver: NSViewRepresentable {
    let didScroll: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView() }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.didScroll = didScroll
        view.observeScrollView()
    }

    final class ObserverView: NSView {
        var didScroll: ((Bool) -> Void)?
        private weak var clipView: NSClipView?
        private var lastOffset: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeScrollView()
        }

        func observeScrollView() {
            let clip = enclosingScrollView?.contentView
            guard clipView !== clip else { return }
            if let clipView {
                NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clipView)
            }
            clipView = clip
            if let clip {
                lastOffset = clip.bounds.origin.y
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged(_:)),
                    name: NSView.boundsDidChangeNotification, object: clip)
            }
        }

        @objc private func boundsChanged(_ notification: Notification) {
            guard let clipView, let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            let offset = clipView.bounds.origin.y
            guard offset != lastOffset else { return }
            lastOffset = offset
            let visible = scroll.documentVisibleRect
            let distance = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            didScroll?(distance <= 2)
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

private struct CaptionPopup: NSViewRepresentable {
    let title: String
    let items: [String]
    let selectedIndex: Int
    let onSelect: (Int) -> Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.isTransparent = true
        popup.controlSize = .small
        popup.target = context.coordinator
        popup.action = #selector(Coordinator.selectionChanged(_:))
        return popup
    }

    func updateNSView(_ popup: NSPopUpButton, context: Context) {
        context.coordinator.onSelect = onSelect
        popup.setAccessibilityLabel(title)
        if popup.itemTitles != items {
            popup.removeAllItems()
            popup.addItems(withTitles: items)
        }
        if popup.indexOfSelectedItem != selectedIndex {
            popup.selectItem(at: selectedIndex)
        }
        popup.isEnabled = context.environment.isEnabled && !items.isEmpty
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: nsView.intrinsicContentSize)
    }

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: ((Int) -> Int)?

        @objc func selectionChanged(_ popup: NSPopUpButton) {
            let index = popup.indexOfSelectedItem
            guard index >= 0, let onSelect else { return }
            let appliedIndex = onSelect(index)
            if popup.indexOfSelectedItem != appliedIndex {
                popup.selectItem(at: appliedIndex)
            }
        }
    }
}

private struct SpeakerNameView: View {
    @ObservedObject var controller: TranslationWindowController
    let speakerID: Int
    let help: String
    let editingLabel: String
    @State private var draft = ""
    @State private var original = ""
    @State private var editing = false
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            HStack(spacing: 5) {
                TextField(help, text: $draft)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .frame(width: 148)
                    .background(.background, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 1.5))
                    .focused($focused)
                    .onAppear { focused = true }
                    .onChange(of: draft) { controller.renameSpeaker(speakerID, to: $0) }
                    .onChange(of: focused) { if !$0 { editing = false } }
                    .onSubmit { editing = false }
                    .onExitCommand {
                        controller.renameSpeaker(speakerID, to: original)
                        editing = false
                    }
                Text(editingLabel).foregroundStyle(Color.accentColor)
            }
        } else {
            Text(controller.speakerName(speakerID))
                .help(help)
                .onTapGesture(count: 2) {
                    original = controller.speakerName(speakerID)
                    draft = original
                    editing = true
                }
        }
    }
}

struct TranslationSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @State private var openSections: Set<Int> = [0]
    @State private var downloading: Set<String> = []
    @State private var downloadErrors: [String: String] = [:]


    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            section(0, t("实时识别", "Live recognition")) {
                settingRow(t("按输出设备分轨录音", "Record separate output tracks")) {
                    if #available(macOS 14.2, *) {
                        Toggle(t("关闭时混音，开启后每台设备一个 WAV", "Off mixes audio. On saves a WAV per device."), isOn: settings.translationBinding(\.separateOutputs))
                    } else {
                        Text(t("仅混音 · 分轨需要 macOS 14.2", "Mix only · Tracks require macOS 14.2"))
                    }
                }
                settingRow(t("默认源语言", "Default source language")) {
                    Picker("", selection: Binding(
                        get: { settings.translationOptions.selectedSourceLanguage },
                        set: { settings.translationBinding(\.sourceLanguage).wrappedValue = $0 }
                    )) {
                        translationLanguageChoices(settings.translationOptions.availableSourceLanguages, english: settings.language == "en-US")
                    }
                    .disabled(settings.translationOptions.availableSourceLanguages.isEmpty)
                }
                ForEach(StreamingSpeechModel.catalog) { speech in
                    file(t(speech.chinese, speech.english), path: Binding(
                        get: { settings.translationOptions.path(for: speech) },
                        set: { path in
                            var options = settings.translationOptions
                            options.selectModel(speech, path: path)
                            settings.setTranslationOptions(options)
                        }
                    ), url: speech.download.url, type: .data, model: speech.download)
                }
                file(t("流式说话人模型", "Streaming speaker model"), path: Binding(
                    get: { settings.translationOptions.selectedSpeakerModel },
                    set: { settings.translationBinding(\.onlineSpeakerModel).wrappedValue = $0 }
                ), url: TranslationModelDownload.onlineSpeaker.url, type: UTType(filenameExtension: "gguf"), model: .onlineSpeaker)
            }
            section(1, t("段末复核", "Second pass")) {
                let mossReady = !settings.translationOptions.selectedMossModel.isEmpty
                settingRow(t("启用段末复核", "Enable second pass")) {
                    Toggle("", isOn: settings.translationBinding(\.enableCorrection))
                }
                settingRow(t("复核模型", "Review model")) {
                    Picker("", selection: Binding(
                        get: { mossReady && settings.translationOptions.usesMossReview ? "moss" : "x-asr" },
                        set: { settings.translationBinding(\.reviewModel).wrappedValue = $0 }
                    )) {
                        Text("X-ASR 1920 ms").tag("x-asr")
                        if mossReady { Text("MOSS 0.9B Q8").tag("moss") }
                    }
                    .disabled(!settings.translationOptions.enableCorrection)
                }
                let correction = StreamingSpeechModel.correction
                file("X-ASR 1920 ms", path: Binding(
                    get: { settings.translationOptions.selectedCorrectionModel },
                    set: { settings.translationBinding(\.correctionModel).wrappedValue = $0 }
                ), url: correction.download.url, type: .data, model: correction.download)
                file("MOSS 0.9B Q8", path: Binding(
                    get: { settings.translationOptions.selectedMossModel },
                    set: { settings.translationBinding(\.mossModel).wrappedValue = $0 }
                ), url: TranslationModelDownload.moss.url, type: UTType(filenameExtension: "gguf"), model: .moss)
            }
            section(2, t("文本翻译", "Text translation")) {
                settingRow(t("默认目标语言", "Default target language")) {
                    Picker("", selection: Binding(
                        get: { settings.translationOptions.selectedTargetLanguage },
                        set: { settings.translationBinding(\.targetLanguage).wrappedValue = $0 }
                    )) {
                        translationLanguageChoices(settings.translationOptions.availableTargetLanguages, english: settings.language == "en-US")
                    }
                    .disabled(settings.translationOptions.availableTargetLanguages.isEmpty)
                }
                settingRow(t("文本翻译模型", "Translation model")) {
                    Picker("", selection: settings.translationBinding(\.useLmtTranslation)) {
                        Text("Hy-MT3 1.8B").tag(false)
                        Text("LMT-60 0.6B").tag(true)
                    }
                }
                settingRow(t("实时译文刷新间隔", "Live translation interval")) {
                    Picker("", selection: settings.translationBinding(\.previewIntervalMs)) {
                        ForEach(TranslationOptions.previewIntervalsMs, id: \.self) { interval in
                            Text("\((Double(interval) / 1000).formatted()) \(t("秒", "s"))").tag(interval)
                        }
                    }
                }
                file("Hy-MT3 · 1.35 GB", path: Binding(
                    get: { settings.translationOptions.standardTranslationPath },
                    set: { path in
                        var options = settings.translationOptions
                        options.translationModel = path
                        options.useLmtTranslation = false
                        settings.setTranslationOptions(options)
                    }
                ), url: TranslationModelDownload.llama.url, type: UTType(filenameExtension: "gguf"), model: .llama)
                file("LMT-60 · 805 MB", path: Binding(
                    get: { settings.translationOptions.lmtTranslationPath },
                    set: { path in
                        var options = settings.translationOptions
                        options.lmtTranslationModel = path
                        options.useLmtTranslation = true
                        settings.setTranslationOptions(options)
                    }
                ), url: TranslationModelDownload.lmt.url, type: UTType(filenameExtension: "gguf"), model: .lmt)
            }
            section(3, t("音频与诊断", "Audio and diagnostics")) {
                settingRow(t("麦克风人声检测", "Microphone speech detection")) {
                    Picker("", selection: settings.translationBinding(\.microphoneFilter)) {
                        Text(t("温和", "Gentle")).tag("gentle")
                        Text(t("均衡", "Balanced")).tag("balanced")
                        Text(t("关闭", "Off")).tag("off")
                    }
                }
                settingRow(t("麦克风断句等待", "Microphone end-of-speech pause")) {
                    Picker("", selection: settings.translationBinding(\.microphonePause)) {
                        Text(t("标准", "Standard")).tag("normal")
                        Text(t("较长", "Longer")).tag("long")
                    }
                }
                settingRow(t("推理设备", "Compute")) {
                    Picker("", selection: settings.translationBinding(\.compute)) {
                        Text(t("自动", "Automatic")).tag("auto")
                        Text("CPU").tag("cpu")
                        Text(t("优先 GPU", "Prefer GPU")).tag("gpu")
                    }
                }
                settingRow(t("诊断日志（保存到下载）", "Diagnostic log (Downloads)")) {
                    Toggle("", isOn: settings.translationBinding(\.diagnosticsEnabled))
                }
                DisclosureGroup(t("自定义推理引擎", "Custom inference engines")) {
                    file("llama-server / llama", path: settings.translationBinding(\.llamaServer), url: TranslationOptions.llamaRelease,
                         canReset: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 8) {
            Text(label)
            Spacer(minLength: 0)
            control().labelsHidden().frame(width: 180, alignment: .trailing).accessibilityLabel(label)
        }
        .frame(minHeight: 26)
    }

    private func section<Content: View>(_ index: Int, _ title: String, @ViewBuilder content: () -> Content) -> some View {
        let sectionContent = VStack(alignment: .leading, spacing: 10, content: content)
        return DisclosureGroup(isExpanded: Binding(
            get: { openSections.contains(index) },
            set: { if $0 { openSections.insert(index) } else { openSections.remove(index) } }
        )) {
            sectionContent.padding(.top, 8)
        } label: {
            Text(title).font(.system(size: 15, weight: .semibold))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(settings.theme == "Dark" ? Color.primary.opacity(0.035) : DeskPalette.iceWhite, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1) }
    }

    private func file(_ label: String, path: Binding<String>, url: URL, type: UTType? = nil,
                      canReset: Bool = false, model: TranslationModelDownload? = nil) -> some View {
        let busy = model.map { downloading.contains($0.name) } ?? false
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(label).lineLimit(2)
                Spacer(minLength: 4)
                if let model {
                    let installed = !path.wrappedValue.isEmpty
                    HStack(spacing: 5) {
                        Circle().fill(installed ? Color.green : Color.secondary).frame(width: 6, height: 6)
                        Text(installed ? t("已安装", "Installed") : t("去安装", "Set up"))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(installed ? path.wrappedValue : model.name)
                } else if canReset && !path.wrappedValue.isEmpty {
                    Button(t("恢复自动", "Reset")) { path.wrappedValue = "" }
                        .help(path.wrappedValue)
                }
                Button {
                    let panel = NSOpenPanel()
                    panel.title = label
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    if let type { panel.allowedContentTypes = [type] }
                    if panel.runModal() == .OK, let url = panel.url {
                        if let model, !model.hasExpectedSize(url.path) {
                            downloadErrors[model.name] = t("请选择此行对应的模型文件。", "Select the model file listed on this row.")
                        } else {
                            if let model { downloadErrors[model.name] = nil }
                            path.wrappedValue = url.path
                        }
                    }
                } label: {
                    Text(t("选择…", "Choose…")).frame(width: 70)
                }
                .frame(width: 86)
                .disabled(busy)
                .accessibilityLabel(t("选择 \(label)", "Choose \(label)"))
                if let model {
                    Button {
                        downloading.insert(model.name)
                        downloadErrors[model.name] = nil
                        Task {
                            defer { downloading.remove(model.name) }
                            do {
                                path.wrappedValue = try await TranslationModelDownloads.shared.install(model)
                            } catch {
                                if let error = error as? TranslationError {
                                    downloadErrors[model.name] = t(error.chinese, error.english)
                                } else {
                                    downloadErrors[model.name] = error.localizedDescription
                                }
                            }
                        }
                    } label: {
                        Text(busy ? t("下载中…", "Working…") : t("下载", "Download")).frame(width: 70)
                    }
                    .frame(width: 86)
                    .disabled(busy)
                    .accessibilityLabel(t("下载 \(label)", "Download \(label)"))
                } else {
                    Link(t("下载", "Download"), destination: url).frame(width: 86)
                }
            }
            .frame(minHeight: 26)
            if let model, let error = downloadErrors[model.name] {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func t(_ chinese: String, _ english: String) -> String {
        settings.language == "en-US" ? english : chinese
    }
}


@ViewBuilder
private func translationLanguageChoices(_ available: [String], english: Bool) -> some View {
    if available.isEmpty {
        Text(english ? "No model" : "未配置模型").tag("")
    }
    ForEach(available, id: \.self) { id in
        if let label = translationLanguageLabel(id, english: english) {
            Text(label).tag(id)
        }
    }
}

private func translationLanguageLabel(_ id: String, english: Bool) -> String? {
    if id == "auto" { return english ? "Auto-detect" : "自动识别" }
    guard let language = TranslationOptions.languages.first(where: { $0.id == id }) else { return nil }
    return english ? language.id : language.chinese
}
