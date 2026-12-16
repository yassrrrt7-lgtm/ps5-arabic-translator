import SwiftUI
import AVFoundation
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

            HiddenVolumeView(engine: engine)
                .frame(width: 1, height: 1)
                .offset(x: -2000, y: -2000)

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

                Section("إعدادات التشغيل") {
                    Toggle("هزة ناعمة واحدة عند الالتقاط", isOn: $engine.hapticEnabled)
                    Toggle("نبض إبقاء البث حيًا (كل 45 ثانية)", isOn: $engine.keepAliveEnabled)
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
                    Button("تصوير وإرسال تجريبي (0.5x)") {
                        engine.capture(ultraWide: true)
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
                    Text("للرجوع لهذه الشاشة من الوضع الأسود: المس الشاشة بـ 3 أصابع مطولًا لمدة ثانيتين.\nزر رفع الصوت (+) = عدسة 0.5x | زر خفض الصوت (-) = عدسة 1x.")
                }
            }
            .navigationTitle("إعدادات SilentCam")
            .environment(\.layoutDirection, .rightToLeft)
        }
    }
}

// MARK: - Core Engine (Cold-Sleep Camera + Volume Trigger + Persistent Queue)
final class CamEngine: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var botToken: String {
        didSet { UserDefaults.standard.set(botToken, forKey: "sc_botToken") }
    }
    @Published var chatId: String {
        didSet { UserDefaults.standard.set(chatId, forKey: "sc_chatId") }
    }
    @Published var hapticEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticEnabled, forKey: "sc_haptic") }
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

    private let cameraQueue = DispatchQueue(label: "com.silentcam.camera")
    private let uploadQueue = DispatchQueue(label: "com.silentcam.upload")

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var activeDevice: AVCaptureDevice?
    private var currentLensIsUltraWide: Bool = true
    private var isCapturing: Bool = false
    private var warmHoldWorkItem: DispatchWorkItem?
    private var pendingLensTag: String = "0.5x"

    private var volumeObservation: NSKeyValueObservation?
    private var isResettingVolume: Bool = false
    private var lastTriggerTime: Date = .distantPast
    private var savedBrightness: CGFloat = 0.5

    private var hapticEngine: CHHapticEngine?
    private var keepAliveTimer: Timer?
    private var isUploading: Bool = false
    private var retryCounts: [String: Int] = [:]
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
        self.hapticEnabled = ud.object(forKey: "sc_haptic") == nil ? true : ud.bool(forKey: "sc_haptic")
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

        AVCaptureDevice.requestAccess(for: .video) { _ in }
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
            self.resetVolumeToMiddle()
        }
    }

    // MARK: - Volume Button Trigger (+ = 0.5x, - = 1x)
    private func setupVolumeListener() {
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playback, options: [.mixWithOthers])
            try audio.setActive(true)
        } catch {}

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            self.resetVolumeToMiddle()
        }

        volumeObservation = audio.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self = self, let newVal = change.newValue else { return }
            guard !self.showSettings, !self.isResettingVolume else { return }

            let now = Date()
            guard now.timeIntervalSince(self.lastTriggerTime) > 1.2 else {
                self.resetVolumeToMiddle()
                return
            }

            if newVal > 0.52 {
                self.lastTriggerTime = now
                self.capture(ultraWide: true)
                self.resetVolumeToMiddle()
            } else if newVal < 0.48 {
                self.lastTriggerTime = now
                self.capture(ultraWide: false)
                self.resetVolumeToMiddle()
            }
        }
    }

    private func resetVolumeToMiddle() {
        DispatchQueue.main.async {
            self.isResettingVolume = true
            if let slider = self.volumeView?.subviews.first(where: { $0 is UISlider }) as? UISlider {
                slider.value = 0.5
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.isResettingVolume = false
            }
        }
    }

    // MARK: - Hybrid Cold-Sleep Camera
    func capture(ultraWide: Bool) {
        cameraQueue.async { [weak self] in
            guard let self = self, !self.isCapturing else { return }
            self.isCapturing = true
            self.warmHoldWorkItem?.cancel()
            self.pendingLensTag = ultraWide ? "0.5x" : "1x"

            let needsReconfigure = (!self.session.isRunning) || (self.activeDevice == nil) || (self.currentLensIsUltraWide != ultraWide)
            var justStarted = false

            if needsReconfigure {
                if self.session.isRunning {
                    self.session.stopRunning()
                }
                if !self.configureSession(ultraWide: ultraWide) {
                    self.isCapturing = false
                    return
                }
                self.session.startRunning()
                justStarted = true
            }

            let settleDelay: TimeInterval = justStarted ? 0.65 : 0.08
            self.cameraQueue.asyncAfter(deadline: .now() + settleDelay) {
                self.fireShutter()
            }
        }
    }

    private func configureSession(ultraWide: Bool) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .photo
        for input in session.inputs { session.removeInput(input) }

        let chosenDevice: AVCaptureDevice?
        if ultraWide {
            chosenDevice = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        } else {
            chosenDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }

        guard let device = chosenDevice,
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return false
        }

        session.addInput(input)
        activeDevice = device
        currentLensIsUltraWide = (device.deviceType == .builtInUltraWideCamera)
        pendingLensTag = currentLensIsUltraWide ? "0.5x" : "1x"

        if session.outputs.isEmpty && session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .balanced
        }
        return true
    }

    private func fireShutter() {
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.flashMode = .off
        settings.photoQualityPrioritization = .balanced
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        AudioServicesDisposeSystemSoundID(1108)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        playSingleCaptureHaptic()

        if let data = photo.fileDataRepresentation() {
            savePhotoToQueue(data: data, lens: pendingLensTag)
        }

        cameraQueue.async { [weak self] in
            guard let self = self else { return }
            self.isCapturing = false

            let thermal = ProcessInfo.processInfo.thermalState
            if thermal == .serious || thermal == .critical {
                if self.session.isRunning { self.session.stopRunning() }
            } else {
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, !self.isCapturing else { return }
                    if self.session.isRunning { self.session.stopRunning() }
                }
                self.warmHoldWorkItem = work
                self.cameraQueue.asyncAfter(deadline: .now() + 8.0, execute: work)
            }
        }
    }

    // MARK: - Single Soft Haptic Only
    private func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        hapticEngine = try? CHHapticEngine()
        try? hapticEngine?.start()
    }

    private func playSingleCaptureHaptic() {
        guard hapticEnabled else { return }
        DispatchQueue.main.async {
            if CHHapticEngine.capabilitiesForHardware().supportsHaptics {
                do {
                    if self.hapticEngine == nil {
                        self.hapticEngine = try CHHapticEngine()
                    }
                    try self.hapticEngine?.start()
                    let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.45)
                    let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.15)
                    let event = CHHapticEvent(eventType: .hapticTransient, parameters: [intensity, sharpness], relativeTime: 0)
                    let pattern = try CHHapticPattern(events: [event], parameters: [])
                    let player = try self.hapticEngine?.makePlayer(withPattern: pattern)
                    try player?.start(atTime: 0)
                    return
                } catch {}
            }
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.impactOccurred()
        }
    }

    // MARK: - Persistent Disk Queue & Telegram Upload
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
            self.retryCounts.removeAll()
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
            let fails = self.retryCounts[filename] ?? 0

            guard var imgData = try? Data(contentsOf: nextFile) else {
                try? FileManager.default.removeItem(at: nextFile)
                self.isUploading = false
                self.processQueue()
                return
            }

            // Adaptive fallback compression after 2 network failures
            if fails >= 2, let smaller = self.downscaleJPEG(data: imgData, maxSide: 2200, quality: 0.72) {
                imgData = smaller
            }

            let parts = filename.replacingOccurrences(of: ".jpg", with: "").split(separator: "_")
            let shotNum = parts.count > 1 ? String(parts[1]) : "00"
            let lens = parts.count > 2 ? String(parts[2]) : "0.5x"

            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let timeStr = df.string(from: Date())
            let remaining = max(0, files.count - 1)
            let caption = "#\(shotNum) | \(lens) | 🔋\(self.currentBattery())% | 🌡️\(self.currentThermalArabic()) | طابور: \(remaining) | \(timeStr)"

            self.uploadDocument(token: token, chatId: chat, data: imgData, filename: "IMG_\(shotNum).jpg", caption: caption) { success in
                self.uploadQueue.async {
                    self.isUploading = false
                    if success {
                        try? FileManager.default.removeItem(at: nextFile)
                        self.retryCounts.removeValue(forKey: filename)
                        self.updatePendingCount()
                        DispatchQueue.main.async { self.lastStatus = "تم إرسال #\(shotNum) ✅" }
                        self.processQueue()
                    } else {
                        self.retryCounts[filename] = fails + 1
                        DispatchQueue.main.async { self.lastStatus = "إعادة محاولة #\(shotNum)..." }
                        self.uploadQueue.asyncAfter(deadline: .now() + 4.0) {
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
        request.timeoutInterval = 18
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
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 30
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
        req.timeoutInterval = 12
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

    private func downscaleJPEG(data: Data, maxSide: CGFloat, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide else { return image.jpegData(compressionQuality: quality) }
        let scale = maxSide / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.jpegData(compressionQuality: quality)
    }
}

// MARK: - UIKit Helpers
struct HiddenVolumeView: UIViewRepresentable {
    let engine: CamEngine
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.alpha = 0.01
        engine.volumeView = view
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        engine.volumeView = uiView
    }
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
