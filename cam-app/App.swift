import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import CoreHaptics
import AudioToolbox
import UIKit

@main
struct SilentCamApp: App {
    @StateObject private var engine = CamEngine()

    var body: some Scene {
        WindowGroup {
            ContentView(engine: engine)
        }
    }
}

struct ContentView: View {
    @ObservedObject var engine: CamEngine

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // إبقاء عنصر الصوت داخل حدود الشاشة بشفافية شبه معدومة لضمان عمل UISlider في iOS
            HiddenVolumeView(engine: engine)
                .frame(width: 40, height: 40)
                .allowsHitTesting(false)

            // دعم واجهة آبل الرسمية لأزرار الصوت/الكاميرا في iOS 17.2+
            HardwareCaptureTriggerView {
                engine.triggerFromHardwareButton()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)

            ThreeFingerHoldView {
                engine.openSettings()
            }
            .ignoresSafeArea()
        }
        .statusBarHidden(!engine.showSettings)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $engine.showSettings, onDismiss: {
            engine.enterStealthMode()
        }) {
            SettingsView(engine: engine)
        }
        .onAppear {
            engine.start()
        }
    }
}

// MARK: - Settings Screen (3-Finger Hold for 1.5s)
struct SettingsView: View {
    @ObservedObject var engine: CamEngine

    var body: some View {
        NavigationStack {
            Form {
                Section("بيانات بوت التليجرام (تُحفظ محليًا في جهازك فقط)") {
                    TextField("Bot Token", text: $engine.botToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Chat ID (مع علامة السالب للمجموعة)", text: $engine.chatId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("قوة الهزة عند التقاط الصورة") {
                    Picker("مستوى الاهتزاز", selection: $engine.hapticLevel) {
                        Text("إيقاف").tag(0)
                        Text("خفيفة").tag(1)
                        Text("متوسطة").tag(2)
                        Text("قوية").tag(3)
                        Text("أقصى قوة").tag(4)
                    }
                    .pickerStyle(.segmented)

                    Button("تجربة قوة الهزة الآن في يدك") {
                        engine.playCaptureHaptic(forceTest: true)
                    }
                }

                Section("إعدادات التشغيل والجودة") {
                    Toggle("نبض إبقاء البث حيًا (كل 45 ثانية)", isOn: $engine.keepAliveEnabled)
                    HStack {
                        Text("العدسة النشطة")
                        Spacer()
                        Text("0.5x Ultra-Wide (جودة أصلية)")
                            .foregroundColor(.secondary)
                    }
                }

                Section("حالة الجهاز الآن") {
                    HStack {
                        Text("البطارية")
                        Spacer()
                        Text("\(engine.batteryPercent)%")
                    }
                    HStack {
                        Text("حرارة المعالج")
                        Spacer()
                        Text(engine.thermalLabel)
                    }
                    HStack {
                        Text("صور تنتظر الرفع (الطابور)")
                        Spacer()
                        Text("\(engine.pendingCount)")
                    }
                    HStack {
                        Text("آخر عملية")
                        Spacer()
                        Text(engine.lastStatus)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }

                Section("الاختبار والتشغيل") {
                    Button("اختبار الاتصال (إرسال رسالة تجربة)") {
                        engine.sendTestMessage()
                    }
                    Button("تصوير وإرسال تجريبي (0.5x جودة أصلية)") {
                        engine.captureUltraWide()
                    }
                    Button("مسح الطابور وتصفير العداد", role: .destructive) {
                        engine.clearQueueAndReset()
                    }
                }

                Section {
                    Button {
                        engine.showSettings = false
                        engine.enterStealthMode()
                    } label: {
                        Text("دخول الوضع الأسود الآن")
                            .frame(maxWidth: .infinity)
                            .font(.headline)
                    }
                    .disabled(engine.botToken.trimmingCharacters(in: .whitespaces).isEmpty ||
                              engine.chatId.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("زر رفع الصوت (+) أو خفض الصوت (-) كلاهما يلتقط بـ 0.5x بالجودة الأصلية فوراً.\nللرجوع لهذه الشاشة من الوضع الأسود: المس الشاشة بـ 3 أصابع مطولاً لمدة ثانيتين.")
                }
            }
            .navigationTitle("إعدادات SilentCam")
            .environment(\.layoutDirection, .rightToLeft)
        }
    }
}

// MARK: - Core Engine (0.5x Original Quality + Watchdog + Resilient Volume Trigger)
final class CamEngine: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var botToken: String {
        didSet { UserDefaults.standard.set(botToken, forKey: "sc_botToken") }
    }
    @Published var chatId: String {
        didSet { UserDefaults.standard.set(chatId, forKey: "sc_chatId") }
    }
    @Published var hapticLevel: Int {
        didSet { UserDefaults.standard.set(hapticLevel, forKey: "sc_hapticLevel") }
    }
    @Published var keepAliveEnabled: Bool {
        didSet { UserDefaults.standard.set(keepAliveEnabled, forKey: "sc_keepAlive") }
    }

    @Published var showSettings: Bool = false
    @Published var pendingCount: Int = 0
    @Published var lastStatus: String = "جاهز"
    @Published var batteryPercent: Int = 100
    @Published var thermalLabel: String = "بارد"

    weak var volumeView: MPVolumeView?

    private let cameraQueue = DispatchQueue(label: "com.silentcam.camera", qos: .userInitiated)
    private let uploadQueue = DispatchQueue(label: "com.silentcam.upload", qos: .utility)

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var isConfigured: Bool = false
    private var isCapturing: Bool = false
    private var captureWatchdog: DispatchWorkItem?
    private var warmHoldWorkItem: DispatchWorkItem?
    private var activeLensTag: String = "0.5x"

    private var volumeObservation: NSKeyValueObservation?
    private var isResettingVolume: Bool = false
    private var lastKnownVolume: Float = 0.5
    private var lastTriggerTime: Date = .distantPast
    private var savedBrightness: CGFloat = 0.5

    private var hapticEngine: CHHapticEngine?
    private var keepAliveTimer: Timer?
    private var isUploading: Bool = false
    private var sentLowBatteryAlert: Bool = false
    private var lastThermalAlertState: ProcessInfo.ThermalState = .nominal

    private var shotCounter: Int {
        get { UserDefaults.standard.integer(forKey: "sc_shotCounter") }
        set { UserDefaults.standard.set(newValue, forKey: "sc_shotCounter") }
    }

    private var queueDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("UploadQueue", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    override init() {
        let ud = UserDefaults.standard
        self.botToken = ud.string(forKey: "sc_botToken") ?? ""
        self.chatId = ud.string(forKey: "sc_chatId") ?? ""
        self.hapticLevel = ud.object(forKey: "sc_hapticLevel") == nil ? 4 : ud.integer(forKey: "sc_hapticLevel")
        self.keepAliveEnabled = ud.object(forKey: "sc_keepAlive") == nil ? true : ud.bool(forKey: "sc_keepAlive")
        super.init()
    }

    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateTelemetry()

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleBatteryChange),
            name: UIDevice.batteryLevelDidChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleThermalChange),
            name: ProcessInfo.thermalStateDidChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAppBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAudioRouteOrInterruption),
            name: AVAudioSession.routeChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAudioRouteOrInterruption),
            name: AVAudioSession.interruptionNotification, object: nil
        )

        AVCaptureDevice.requestAccess(for: .video) { granted in
            if granted {
                self.cameraQueue.async {
                    _ = self.configureSessionIfNeeded()
                }
            }
        }

        prepareHaptics()
        setupVolumeListener()
        startKeepAliveTimer()
        processQueue()

        if botToken.trimmingCharacters(in: .whitespaces).isEmpty ||
           chatId.trimmingCharacters(in: .whitespaces).isEmpty {
            openSettings()
        } else {
            enterStealthMode()
        }
    }

    @objc private func handleAppBecomeActive() {
        activateAudioSession()
        if !showSettings {
            enterStealthMode()
        }
    }

    @objc private func handleAudioRouteOrInterruption() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.activateAudioSession()
            self.resetVolumeToMiddle()
        }
    }

    func openSettings() {
        DispatchQueue.main.async {
            self.showSettings = true
            UIScreen.main.brightness = max(self.savedBrightness, 0.45)
            self.updateTelemetry()
        }
    }

    func enterStealthMode() {
        DispatchQueue.main.async {
            self.savedBrightness = UIScreen.main.brightness
            UIApplication.shared.isIdleTimerDisabled = true
            UIScreen.main.brightness = 0.0
            self.activateAudioSession()
            self.resetVolumeToMiddle()
            self.cameraQueue.async {
                if self.configureSessionIfNeeded(), !self.session.isRunning {
                    self.session.startRunning()
                    self.scheduleCameraSleep(after: 20.0)
                }
            }
        }
    }

    // MARK: - Unified Trigger (Debounce + Hardware Button Support)
    func triggerFromHardwareButton() {
        guard !showSettings else { return }
        let now = Date()
        guard now.timeIntervalSince(lastTriggerTime) > 0.75 else {
            resetVolumeToMiddle()
            return
        }
        lastTriggerTime = now
        captureUltraWide()
        resetVolumeToMiddle()
    }

    // MARK: - Resilient Volume Listener (Both + and - trigger 0.5x)
    private func activateAudioSession() {
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audio.setActive(true)
        } catch {}
    }

    private func setupVolumeListener() {
        activateAudioSession()
        let audio = AVAudioSession.sharedInstance()
        lastKnownVolume = audio.outputVolume

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.resetVolumeToMiddle()
        }

        volumeObservation?.invalidate()
        volumeObservation = audio.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self = self, let newVal = change.newValue else { return }
            guard !self.showSettings, !self.isResettingVolume else {
                self.lastKnownVolume = newVal
                return
            }

            let diff = abs(newVal - self.lastKnownVolume)
            self.lastKnownVolume = newVal
            guard diff > 0.005 else { return }

            self.triggerFromHardwareButton()
        }
    }

    private func resetVolumeToMiddle() {
        DispatchQueue.main.async {
            self.isResettingVolume = true
            self.activateAudioSession()
            if let slider = self.findVolumeSlider() {
                slider.value = 0.5
                slider.setValue(0.5, animated: false)
                slider.sendActions(for: .touchUpInside)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                self.lastKnownVolume = AVAudioSession.sharedInstance().outputVolume
                self.isResettingVolume = false
            }
        }
    }

    private func findVolumeSlider() -> UISlider? {
        guard let v = volumeView else { return nil }
        for sub in v.subviews {
            if let slider = sub as? UISlider { return slider }
            for sub2 in sub.subviews {
                if let slider = sub2 as? UISlider { return slider }
            }
        }
        return nil
    }

    // MARK: - 0.5x Ultra-Wide Camera Engine (Original Quality + Watchdog)
    func captureUltraWide() {
        cameraQueue.async { [weak self] in
            guard let self = self, !self.isCapturing else { return }
            self.isCapturing = true
            self.warmHoldWorkItem?.cancel()

            // مؤقت أمان لفك القفل تلقائياً خلال 3 ثوانٍ في حال حدوث أي مقاطعة من النظام
            self.captureWatchdog?.cancel()
            let watchdog = DispatchWorkItem { [weak self] in
                self?.isCapturing = false
            }
            self.captureWatchdog = watchdog
            self.cameraQueue.asyncAfter(deadline: .now() + 3.0, execute: watchdog)

            guard self.configureSessionIfNeeded() else {
                self.captureWatchdog?.cancel()
                self.isCapturing = false
                return
            }

            var justStarted = false
            if !self.session.isRunning {
                self.session.startRunning()
                justStarted = true
            }

            // فترة استقرار كافية للتعريض والتركيز بعد السكون البارد لمنع الصور السوداء
            let settleDelay: TimeInterval = justStarted ? 0.85 : 0.06
            self.cameraQueue.asyncAfter(deadline: .now() + settleDelay) {
                self.fireShutter()
            }
        }
    }

    private func configureSessionIfNeeded() -> Bool {
        if isConfigured && !session.inputs.isEmpty && !session.outputs.isEmpty {
            return true
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .photo
        for input in session.inputs { session.removeInput(input) }

        // إجبار اختيار العدسة فائقة الاتساع 0.5x أولاً
        let chosenDevice = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)

        guard let device = chosenDevice else { return false }

        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.unlockForConfiguration()
        } catch {}

        guard let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return false
        }

        session.addInput(input)
        activeLensTag = (device.deviceType == .builtInUltraWideCamera) ? "0.5x" : "1x"

        if session.outputs.isEmpty && session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.isHighResolutionCaptureEnabled = true
            photoOutput.maxPhotoQualityPrioritization = .quality
        }

        isConfigured = true
        return true
    }

    private func fireShutter() {
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.flashMode = .off
        settings.isHighResolutionPhotoEnabled = true
        settings.photoQualityPrioritization = .quality
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        AudioServicesDisposeSystemSoundID(1108)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        playCaptureHaptic(forceTest: false)

        if let data = photo.fileDataRepresentation() {
            savePhotoToQueue(data: data, lens: activeLensTag)
        }

        cameraQueue.async { [weak self] in
            guard let self = self else { return }
            self.captureWatchdog?.cancel()
            self.isCapturing = false

            let thermal = ProcessInfo.processInfo.thermalState
            if thermal == .serious || thermal == .critical {
                if self.session.isRunning { self.session.stopRunning() }
            } else {
                self.scheduleCameraSleep(after: 20.0)
            }
        }
    }

    private func scheduleCameraSleep(after seconds: TimeInterval) {
        warmHoldWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isCapturing else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
        warmHoldWorkItem = work
        cameraQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: - Adjustable Haptic Feedback (Levels 0 to 4)
    private func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        hapticEngine = try? CHHapticEngine()
        try? hapticEngine?.start()
    }

    func playCaptureHaptic(forceTest: Bool) {
        let level = forceTest ? max(hapticLevel, 1) : hapticLevel
        guard level > 0 else { return }

        DispatchQueue.main.async {
            if CHHapticEngine.capabilitiesForHardware().supportsHaptics {
                do {
                    if self.hapticEngine == nil {
                        self.hapticEngine = try CHHapticEngine()
                    }
                    try self.hapticEngine?.start()

                    let intensityVal: Float
                    let sharpnessVal: Float
                    let durationVal: TimeInterval

                    switch level {
                    case 1:
                        intensityVal = 0.45
                        sharpnessVal = 0.25
                        durationVal = 0.08
                    case 2:
                        intensityVal = 0.70
                        sharpnessVal = 0.45
                        durationVal = 0.14
                    case 3:
                        intensityVal = 0.90
                        sharpnessVal = 0.65
                        durationVal = 0.20
                    default:
                        intensityVal = 1.0
                        sharpnessVal = 0.85
                        durationVal = 0.28
                    }

                    let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: intensityVal)
                    let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpnessVal)
                    let event = CHHapticEvent(
                        eventType: .hapticContinuous,
                        parameters: [intensity, sharpness],
                        relativeTime: 0,
                        duration: durationVal
                    )
                    let pattern = try CHHapticPattern(events: [event], parameters: [])
                    let player = try self.hapticEngine?.makePlayer(with: pattern)
                    try player?.start(atTime: 0)
                    return
                } catch {}
            }

            let style: UIImpactFeedbackGenerator.FeedbackStyle = (level >= 3) ? .heavy : .medium
            let gen = UIImpactFeedbackGenerator(style: style)
            gen.impactOccurred(intensity: 1.0)
        }
    }

    // MARK: - Persistent Disk Queue (100% Original Quality Upload)
    private func savePhotoToQueue(data: Data, lens: String) {
        uploadQueue.async { [weak self] in
            guard let self = self else { return }
            let nextNum = self.shotCounter + 1
            self.shotCounter = nextNum
            let ts = Int(Date().timeIntervalSince1970 * 1000)
            let name = String(format: "%lld_%03d_%@.jpg", ts, nextNum, lens)
            let fileURL = self.queueDir.appendingPathComponent(name)
            try? data.write(to: fileURL, options: .atomic)
            self.updatePendingCount()
            self.processQueue()
        }
    }

    private func updatePendingCount() {
        let files = (try? FileManager.default.contentsOfDirectory(at: queueDir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "jpg" } ?? []
        DispatchQueue.main.async {
            self.pendingCount = files.count
        }
    }

    func clearQueueAndReset() {
        uploadQueue.async { [weak self] in
            guard let self = self else { return }
            let files = (try? FileManager.default.contentsOfDirectory(at: self.queueDir, includingPropertiesForKeys: nil)) ?? []
            for f in files { try? FileManager.default.removeItem(at: f) }
            self.shotCounter = 0
            self.updatePendingCount()
            DispatchQueue.main.async { self.lastStatus = "تم المسح والتصفير" }
        }
    }

    private func processQueue() {
        uploadQueue.async { [weak self] in
            guard let self = self, !self.isUploading else { return }

            let token = self.botToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let chat = self.chatId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, !chat.isEmpty else { return }

            let files = ((try? FileManager.default.contentsOfDirectory(at: self.queueDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "jpg" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }

            DispatchQueue.main.async { self.pendingCount = files.count }
            guard let nextFile = files.first else { return }

            self.isUploading = true
            let filename = nextFile.lastPathComponent

            // إرسال الملف الأصلي بالكامل دون أي ضغط أو تصغير مهما تكررت المحاولات
            guard let imgData = try? Data(contentsOf: nextFile) else {
                try? FileManager.default.removeItem(at: nextFile)
                self.isUploading = false
                self.processQueue()
                return
            }

            let parts = filename.replacingOccurrences(of: ".jpg", with: "").split(separator: "_")
            let shotNum = parts.count > 1 ? String(parts[1]) : "00"
            let lens = parts.count > 2 ? String(parts[2]) : "0.5x"

            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let timeStr = df.string(from: Date())
            let remaining = max(0, files.count - 1)
            let caption = "#\(shotNum) | \(lens) | جودة أصلية | 🔋\(self.currentBattery())% | 🌡️\(self.currentThermalArabic()) | طابور: \(remaining) | \(timeStr)"

            self.uploadDocument(token: token, chatId: chat, data: imgData, filename: "IMG_\(shotNum).jpg", caption: caption) { success in
                self.uploadQueue.async {
                    self.isUploading = false
                    if success {
                        try? FileManager.default.removeItem(at: nextFile)
                        self.updatePendingCount()
                        DispatchQueue.main.async { self.lastStatus = "تم إرسال #\(shotNum) ✅" }
                        self.processQueue()
                    } else {
                        DispatchQueue.main.async { self.lastStatus = "إعادة محاولة #\(shotNum)..." }
                        self.uploadQueue.asyncAfter(deadline: .now() + 2.5) {
                            self.processQueue()
                        }
                    }
                }
            }
        }
    }

    private func uploadDocument(token: String, chatId: String, data: Data, filename: String, caption: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/sendDocument") else {
            completion(false)
            return
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"chat_id\"\r\n\r\n")
        body.appendUTF8("\(chatId)\r\n")

        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"caption\"\r\n\r\n")
        body.appendUTF8("\(caption)\r\n")

        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"document\"; filename=\"\(filename)\"\r\n")
        body.appendUTF8("Content-Type: image/jpeg\r\n\r\n")
        body.append(data)
        body.appendUTF8("\r\n--\(boundary)--\r\n")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let urlSession = URLSession(configuration: config)

        urlSession.uploadTask(with: request, from: body) { respData, _, _ in
            defer { urlSession.invalidateAndCancel() }
            if let respData = respData,
               let text = String(data: respData, encoding: .utf8),
               text.contains("\"ok\":true") && text.contains("message_id") {
                completion(true)
            } else {
                completion(false)
            }
        }.resume()
    }

    func sendTestMessage() {
        sendTextAlert("✅ SilentCam متصل وجاهز | 🔋\(currentBattery())% | 🌡️\(currentThermalArabic())")
    }

    private func sendTextAlert(_ text: String) {
        let token = botToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let chat = chatId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !chat.isEmpty,
              let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage") else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = ["chat_id": chat, "text": text]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: req) { respData, _, _ in
            let ok = respData.flatMap { String(data: $0, encoding: .utf8) }?.contains("\"ok\":true") ?? false
            DispatchQueue.main.async {
                self.lastStatus = ok ? "الاتصال ناجح ✅" : "فشل الاتصال ❌"
            }
        }.resume()
    }

    // MARK: - Keep-Alive & Telemetry
    private func startKeepAliveTimer() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: true) { [weak self] _ in
            guard let self = self, self.keepAliveEnabled else { return }
            let state = ProcessInfo.processInfo.thermalState
            guard state == .nominal || state == .fair else { return }
            let token = self.botToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, let url = URL(string: "https://api.telegram.org/bot\(token)/getMe") else { return }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
        }
    }

    @objc private func handleBatteryChange() {
        updateTelemetry()
        let pct = currentBattery()
        if pct > 0 && pct <= 15 && !sentLowBatteryAlert {
            sentLowBatteryAlert = true
            sendTextAlert("🪫 تنبيه: بطارية جوال التصوير وصلت \(pct)%")
        }
    }

    @objc private func handleThermalChange() {
        updateTelemetry()
        let state = ProcessInfo.processInfo.thermalState
        if (state == .serious || state == .critical) && state != lastThermalAlertState {
            lastThermalAlertState = state
            sendTextAlert("⚠️ تنبيه حرارة: حالة الجوال الآن (\(currentThermalArabic())) — تم تفعيل التبريد الفوري")
        } else if state == .nominal {
            lastThermalAlertState = .nominal
        }
    }

    private func updateTelemetry() {
        DispatchQueue.main.async {
            self.batteryPercent = self.currentBattery()
            self.thermalLabel = self.currentThermalArabic()
        }
    }

    private func currentBattery() -> Int {
        let lvl = UIDevice.current.batteryLevel
        return lvl < 0 ? 100 : Int(lvl * 100)
    }

    private func currentThermalArabic() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "بارد"
        case .fair: return "دافئ"
        case .serious: return "حار"
        case .critical: return "حرج"
        @unknown default: return "طبيعي"
        }
    }
}

// MARK: - UIKit Helpers
struct HiddenVolumeView: UIViewRepresentable {
    let engine: CamEngine
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        view.alpha = 0.001
        view.isUserInteractionEnabled = false
        engine.volumeView = view
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        engine.volumeView = uiView
    }
}

struct HardwareCaptureTriggerView: UIViewRepresentable {
    let onTrigger: () -> Void
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { event in
                if event.phase == .began {
                    onTrigger()
                }
            }
            view.addInteraction(interaction)
        }
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct ThreeFingerHoldView: UIViewRepresentable {
    let onTrigger: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onTrigger: onTrigger) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let gesture = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handle(_:)))
        gesture.numberOfTouchesRequired = 3
        gesture.minimumPressDuration = 1.5
        view.addGestureRecognizer(gesture)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Coordinator: NSObject {
        let onTrigger: () -> Void
        init(onTrigger: @escaping () -> Void) { self.onTrigger = onTrigger }
        @objc func handle(_ sender: UILongPressGestureRecognizer) {
            if sender.state == .began { onTrigger() }
        }
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) {
        if let d = string.data(using: .utf8) { append(d) }
    }
}
