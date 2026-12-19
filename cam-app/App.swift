import SwiftUI
import AVFoundation
import AVKit
import CoreMedia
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

            // إبقاء عنصر الصوت داخل حدود الشاشة بشفافية معترف بها في iOS مع ألوان شفافة بالكامل
            HiddenVolumeView(engine: engine)
                .frame(width: 40, height: 40)
                .allowsHitTesting(false)

            // يجمع إيماءة الـ 3 أصابع + واجهة آبل الرسمية لأزرار الصوت/الكاميرا (iOS 17.2+)
            StealthInteractionView(
                isCaptureActive: !engine.showSettings,
                onThreeFingerHold: { engine.openSettings() },
                onHardwareCapture: { engine.triggerFromHardwareButton() }
            )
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

                Section("العدسة وجودة التصوير") {
                    Picker("العدسة المستخدمة", selection: $engine.selectedLens) {
                        Text("0.5x واسعة (الافتراضي)").tag("0.5x")
                        Text("1x رئيسية").tag("1x")
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Text("قدرة عدسة 0.5x بجهازك")
                        Spacer()
                        Text(engine.ultraWideFocusStatus)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.trailing)
                    }

                    HStack {
                        Text("دقة الإرسال")
                        Spacer()
                        Text("أصلية 100% + هزة فورية")
                            .foregroundColor(.secondary)
                    }
                }

                Section("قوة الهزة فور انتهاء اللقطة") {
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

                Section("إعدادات التشغيل") {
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
                    Button("تصوير وإرسال تجريبي الآن (\(engine.selectedLens))") {
                        engine.capturePhotoNow()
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
                    Text("طريقة التصوير: اضغط (+) أو (-) وثبّت يدك لحظة قصيرة حتى تشعر بالهزة ثم حرّك يدك فوراً.\nللرجوع لهذه الشاشة: المس الشاشة السوداء بـ 3 أصابع لمدة ثانيتين.")
                }
            }
            .navigationTitle("إعدادات SilentCam")
            .environment(\.layoutDirection, .rightToLeft)
        }
    }
}

// MARK: - Core Engine (Audited & Race-Free + Fast Haptic + Original Quality)
final class CamEngine: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var botToken: String {
        didSet { UserDefaults.standard.set(botToken, forKey: "sc_botToken") }
    }
    @Published var chatId: String {
        didSet { UserDefaults.standard.set(chatId, forKey: "sc_chatId") }
    }
    @Published var selectedLens: String {
        didSet {
            UserDefaults.standard.set(selectedLens, forKey: "sc_selectedLens")
            reconfigureForSelectedLens()
        }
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
    @Published var ultraWideFocusStatus: String = "جاري الفحص..."

    weak var volumeView: MPVolumeView?

    private let cameraQueue = DispatchQueue(label: "com.silentcam.camera", qos: .userInitiated)
    private let uploadQueue = DispatchQueue(label: "com.silentcam.upload", qos: .utility)

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var activeDevice: AVCaptureDevice?
    private var isConfigured: Bool = false
    private var isCapturing: Bool = false
    private var inFlightProcessingCount: Int = 0
    private var activeCaptureID = UUID()
    private var activeShutterUniqueID: Int64?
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
        self.selectedLens = ud.string(forKey: "sc_selectedLens") ?? "0.5x"
        self.hapticLevel = ud.object(forKey: "sc_hapticLevel") == nil ? 4 : ud.integer(forKey: "sc_hapticLevel")
        self.keepAliveEnabled = ud.object(forKey: "sc_keepAlive") == nil ? true : ud.bool(forKey: "sc_keepAlive")
        super.init()
    }

    func start() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateTelemetry()
        detectUltraWideCapability()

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
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSessionRuntimeError),
            name: AVCaptureSession.runtimeErrorNotification, object: session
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

    private func detectUltraWideCapability() {
        if let uw = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) {
            let hasAF = uw.isFocusModeSupported(.autoFocus) || uw.isFocusModeSupported(.continuousAutoFocus)
            DispatchQueue.main.async {
                self.ultraWideFocusStatus = hasAF ? "فوكس تلقائي ✅" : "فوكس ثابت ⚠️"
            }
        } else {
            DispatchQueue.main.async {
                self.ultraWideFocusStatus = "غير متوفرة (تستخدم 1x)"
            }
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
            self.prepareHaptics()
        }
    }

    @objc private func handleSessionRuntimeError() {
        cameraQueue.async { [weak self] in
            guard let self = self else { return }
            self.captureWatchdog?.cancel()
            self.isCapturing = false
            self.activeShutterUniqueID = nil
            self.isConfigured = false
            if self.session.isRunning { self.session.stopRunning() }
            if self.configureSessionIfNeeded() {
                DispatchQueue.main.async {
                    if !self.showSettings {
                        self.cameraQueue.async {
                            if !self.session.isRunning {
                                self.session.startRunning()
                                self.scheduleCameraSleep(after: 35.0)
                            }
                        }
                    }
                }
            }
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
            if UIScreen.main.brightness > 0.05 {
                self.savedBrightness = UIScreen.main.brightness
            }
            UIApplication.shared.isIdleTimerDisabled = true
            UIScreen.main.brightness = 0.0
            self.activateAudioSession()
            self.resetVolumeToMiddle()
            self.processQueue()
            self.cameraQueue.async {
                if self.configureSessionIfNeeded(), !self.session.isRunning {
                    self.session.startRunning()
                    self.scheduleCameraSleep(after: 35.0)
                }
            }
        }
    }

    // MARK: - Thread-Safe Hardware Trigger (iOS 17.2+ EventInteraction + Volume Fallback)
    func triggerFromHardwareButton() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.showSettings else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastTriggerTime) > 0.60 else {
                self.resetVolumeToMiddle()
                return
            }
            self.lastTriggerTime = now
            self.capturePhotoNow()
            self.resetVolumeToMiddle()
        }
    }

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
            self.resetVolumeToMiddle(force: true)
        }

        volumeObservation?.invalidate()
        volumeObservation = audio.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self = self, let newVal = change.newValue else { return }
            DispatchQueue.main.async {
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
    }

    private func resetVolumeToMiddle(force: Bool = false) {
        DispatchQueue.main.async {
            let current = AVAudioSession.sharedInstance().outputVolume
            guard force || abs(current - 0.5) > 0.02 else { return }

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

    // MARK: - Race-Free Smart Camera Engine (0.5x / 1x + Instant Shutter Haptic)
    private func reconfigureForSelectedLens() {
        cameraQueue.async { [weak self] in
            guard let self = self else { return }
            let wasRunning = self.session.isRunning
            if wasRunning { self.session.stopRunning() }
            self.isConfigured = false
            _ = self.configureSessionIfNeeded()
            if wasRunning && !self.showSettings {
                self.session.startRunning()
                self.scheduleCameraSleep(after: 35.0)
            }
        }
    }

    func capturePhotoNow() {
        cameraQueue.async { [weak self] in
            guard let self = self, !self.isCapturing else { return }
            self.isCapturing = true
            let captureToken = UUID()
            self.activeCaptureID = captureToken
            self.activeShutterUniqueID = nil
            self.warmHoldWorkItem?.cancel()

            // مؤقت أمان لفك القفل تلقائياً إذا حدثت أي مقاطعة غير متوقعة من النظام
            self.captureWatchdog?.cancel()
            let watchdog = DispatchWorkItem { [weak self] in
                guard let self = self, self.activeCaptureID == captureToken else { return }
                self.isCapturing = false
                self.activeShutterUniqueID = nil
            }
            self.captureWatchdog = watchdog
            self.cameraQueue.asyncAfter(deadline: .now() + 3.5, execute: watchdog)

            guard self.configureSessionIfNeeded(), let device = self.activeDevice else {
                self.captureWatchdog?.cancel()
                self.isCapturing = false
                return
            }

            var justStarted = false
            if !self.session.isRunning {
                self.session.startRunning()
                justStarted = true
            }

            self.ensureCenterNearContinuousFocus(on: device)

            if justStarted {
                // استيقاظ من السكون البارد: مهلة قصيرة لاستقرار الإضاءة والفوكس
                let initialSettle: TimeInterval = 0.42
                let focusDeadline = Date().addingTimeInterval(initialSettle + 0.65)
                self.cameraQueue.asyncAfter(deadline: .now() + initialSettle) {
                    self.waitForFocusAndFire(device: device, token: captureToken, checkExposure: true, deadline: focusDeadline)
                }
            } else {
                // الكاميرا دافئة وجاهزة أصلاً: مهلة 0.15 ثانية لامتصاص هزة ضغطة الزر ثم التقاط فوري
                let initialSettle: TimeInterval = 0.15
                let focusDeadline = Date().addingTimeInterval(initialSettle + 0.45)
                self.cameraQueue.asyncAfter(deadline: .now() + initialSettle) {
                    self.waitForFocusAndFire(device: device, token: captureToken, checkExposure: false, deadline: focusDeadline)
                }
            }
        }
    }

    private func ensureCenterNearContinuousFocus(on device: AVCaptureDevice) {
        let center = CGPoint(x: 0.5, y: 0.5)
        let needsUpdate =
            (device.isFocusModeSupported(.continuousAutoFocus) && device.focusMode != .continuousAutoFocus) ||
            (device.isAutoFocusRangeRestrictionSupported && device.autoFocusRangeRestriction != .near)

        guard needsUpdate else { return }

        do {
            try device.lockForConfiguration()
            if device.isAutoFocusRangeRestrictionSupported {
                device.autoFocusRangeRestriction = .near
            }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = center
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = center
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func waitForFocusAndFire(device: AVCaptureDevice, token: UUID, checkExposure: Bool, deadline: Date) {
        guard self.activeCaptureID == token, self.isCapturing else { return }

        let focusSettled = !device.isAdjustingFocus
        let exposureSettled = !checkExposure || !device.isAdjustingExposure

        if (focusSettled && exposureSettled) || Date() >= deadline {
            self.fireShutter(token: token)
        } else {
            self.cameraQueue.asyncAfter(deadline: .now() + 0.04) {
                self.waitForFocusAndFire(device: device, token: token, checkExposure: checkExposure, deadline: deadline)
            }
        }
    }

    private func configureSessionIfNeeded() -> Bool {
        if isConfigured && !session.inputs.isEmpty && !session.outputs.isEmpty && activeDevice != nil {
            return true
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .photo
        for input in session.inputs { session.removeInput(input) }

        let chosenDevice: AVCaptureDevice?
        if selectedLens == "1x" {
            chosenDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        } else {
            chosenDevice = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }

        guard let device = chosenDevice else { return false }

        do {
            try device.lockForConfiguration()
            if device.isAutoFocusRangeRestrictionSupported {
                device.autoFocusRangeRestriction = .near
            }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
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
        activeDevice = device
        activeLensTag = (device.deviceType == .builtInUltraWideCamera) ? "0.5x" : "1x"

        if session.outputs.isEmpty && session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }

        // تفعيل أقصى دقة أصلية رسمية في iOS 16+ للعدسة النشطة
        if let maxDim = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
            Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        }) {
            photoOutput.maxPhotoDimensions = maxDim
        }

        photoOutput.maxPhotoQualityPrioritization = .quality

        // ضبط تصحيح تشوّه الأطراف بما يتوافق مع العدسة النشطة فقط لمنع أي كراش عند التبديل لـ 1x
        photoOutput.isContentAwareDistortionCorrectionEnabled = photoOutput.isContentAwareDistortionCorrectionSupported

        isConfigured = true
        return true
    }

    private func fireShutter(token: UUID) {
        guard self.activeCaptureID == token, self.isCapturing else { return }
        guard self.session.isRunning,
              let conn = self.photoOutput.connection(with: .video),
              conn.isEnabled, conn.isActive else {
            self.captureWatchdog?.cancel()
            self.isCapturing = false
            self.activeShutterUniqueID = nil
            return
        }

        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        settings.flashMode = .off
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        settings.photoQualityPrioritization = .quality
        if photoOutput.isContentAwareDistortionCorrectionSupported && photoOutput.isContentAwareDistortionCorrectionEnabled {
            settings.isAutoContentAwareDistortionCorrectionEnabled = true
        }

        self.activeShutterUniqueID = settings.uniqueID
        self.inFlightProcessingCount += 1
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        AudioServicesDisposeSystemSoundID(1108)
    }

    // تُستدعى فور انتهاء التقاط الضوء في المستشعر — يمكنك تحريك يدك مباشرة بينما تكمل المعالجة في الخلفية
    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        playCaptureHaptic(forceTest: false)
        let uid = resolvedSettings.uniqueID
        cameraQueue.async { [weak self] in
            guard let self = self else { return }
            if self.activeShutterUniqueID == uid {
                self.captureWatchdog?.cancel()
                self.isCapturing = false
                self.activeShutterUniqueID = nil
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let data = photo.fileDataRepresentation() {
            savePhotoToQueue(data: data, lens: activeLensTag)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let uid = resolvedSettings.uniqueID
        cameraQueue.async { [weak self] in
            guard let self = self else { return }
            self.inFlightProcessingCount = max(0, self.inFlightProcessingCount - 1)

            // فك القفل فقط إذا كانت هذه هي نفس اللقطة النشطة ولم يُستدعَ didCapturePhotoFor بسبب خطأ
            if self.activeShutterUniqueID == uid {
                self.captureWatchdog?.cancel()
                self.isCapturing = false
                self.activeShutterUniqueID = nil
            }

            guard self.inFlightProcessingCount == 0, !self.isCapturing else { return }

            let thermal = ProcessInfo.processInfo.thermalState
            if thermal == .serious || thermal == .critical {
                if self.session.isRunning { self.session.stopRunning() }
            } else {
                self.scheduleCameraSleep(after: 35.0)
            }
        }
    }

    private func scheduleCameraSleep(after seconds: TimeInterval) {
        warmHoldWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isCapturing, self.inFlightProcessingCount == 0 else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
        warmHoldWorkItem = work
        cameraQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: - Adjustable Haptic Feedback (Levels 0 to 4)
    private func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        DispatchQueue.main.async {
            if self.hapticEngine == nil {
                self.hapticEngine = try? CHHapticEngine()
                self.hapticEngine?.resetHandler = { [weak self] in
                    try? self?.hapticEngine?.start()
                }
            }
            try? self.hapticEngine?.start()
        }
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
                } catch {
                    self.hapticEngine = nil
                }
            }

            let style: UIImpactFeedbackGenerator.FeedbackStyle = (level >= 3) ? .heavy : .medium
            let gen = UIImpactFeedbackGenerator(style: style)
            gen.impactOccurred(intensity: 1.0)
        }
    }

    // MARK: - Persistent Disk Queue (100% Original Quality + 429 Rate-Limit Aware)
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
            let caption = "#\(shotNum) | \(lens) | أصلية | 🔋\(self.currentBattery())% | 🌡️\(self.currentThermalArabic()) | طابور: \(remaining) | \(timeStr)"

            self.uploadDocument(token: token, chatId: chat, data: imgData, filename: "IMG_\(shotNum).jpg", caption: caption) { success, retryAfter in
                self.uploadQueue.async {
                    self.isUploading = false
                    if success {
                        try? FileManager.default.removeItem(at: nextFile)
                        self.updatePendingCount()
                        DispatchQueue.main.async { self.lastStatus = "تم إرسال #\(shotNum) ✅" }
                        self.processQueue()
                    } else {
                        let delay = retryAfter ?? 3.0
                        DispatchQueue.main.async {
                            if let wait = retryAfter {
                                self.lastStatus = "انتظار تليجرام (\(Int(wait))ث) #\(shotNum)..."
                            } else {
                                self.lastStatus = "إعادة محاولة #\(shotNum)..."
                            }
                        }
                        self.uploadQueue.asyncAfter(deadline: .now() + delay) {
                            self.processQueue()
                        }
                    }
                }
            }
        }
    }

    private func uploadDocument(token: String, chatId: String, data: Data, filename: String, caption: String, completion: @escaping (Bool, TimeInterval?) -> Void) {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/sendDocument") else {
            completion(false, nil)
            return
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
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
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 90
        let urlSession = URLSession(configuration: config)

        urlSession.uploadTask(with: request, from: body) { respData, _, _ in
            defer { urlSession.invalidateAndCancel() }
            if let respData = respData {
                if let text = String(data: respData, encoding: .utf8),
                   text.contains("\"ok\":true") && text.contains("message_id") {
                    completion(true, nil)
                    return
                }
                if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                   let code = json["error_code"] as? Int, code == 429,
                   let params = json["parameters"] as? [String: Any] {
                    if let wait = params["retry_after"] as? Double {
                        completion(false, wait + 1.0)
                        return
                    } else if let waitInt = params["retry_after"] as? Int {
                        completion(false, Double(waitInt) + 1.0)
                        return
                    }
                }
            }
            completion(false, nil)
        }.resume()
    }

    func sendTestMessage() {
        sendTextAlert("✅ SilentCam متصل وجاهز (\(selectedLens)) | 🔋\(currentBattery())% | 🌡️\(currentThermalArabic())")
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
}

// MARK: - UIKit Helpers
struct HiddenVolumeView: UIViewRepresentable {
    let engine: CamEngine
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        view.alpha = 0.02
        view.isUserInteractionEnabled = false
        for sub in view.subviews {
            if let slider = sub as? UISlider {
                slider.minimumTrackTintColor = .clear
                slider.maximumTrackTintColor = .clear
                slider.setThumbImage(UIImage(), for: .normal)
            }
        }
        engine.volumeView = view
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        engine.volumeView = uiView
    }
}

struct StealthInteractionView: UIViewRepresentable {
    let isCaptureActive: Bool
    let onThreeFingerHold: () -> Void
    let onHardwareCapture: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onThreeFingerHold: onThreeFingerHold, onHardwareCapture: onHardwareCapture)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear

        let gesture = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleThreeFinger(_:))
        )
        gesture.numberOfTouchesRequired = 3
        gesture.minimumPressDuration = 1.5
        view.addGestureRecognizer(gesture)

        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { event in
                if event.phase == .began {
                    context.coordinator.onHardwareCapture()
                }
            }
            interaction.isEnabled = isCaptureActive
            view.addInteraction(interaction)
            context.coordinator.captureInteraction = interaction
        }

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onThreeFingerHold = onThreeFingerHold
        context.coordinator.onHardwareCapture = onHardwareCapture

        if #available(iOS 17.2, *),
           let interaction = context.coordinator.captureInteraction as? AVCaptureEventInteraction {
            interaction.isEnabled = isCaptureActive
        }
    }

    final class Coordinator: NSObject {
        var onThreeFingerHold: () -> Void
        var onHardwareCapture: () -> Void
        var captureInteraction: AnyObject?

        init(onThreeFingerHold: @escaping () -> Void, onHardwareCapture: @escaping () -> Void) {
            self.onThreeFingerHold = onThreeFingerHold
            self.onHardwareCapture = onHardwareCapture
        }

        @objc func handleThreeFinger(_ sender: UILongPressGestureRecognizer) {
            if sender.state == .began {
                onThreeFingerHold()
            }
        }
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) {
        if let d = string.data(using: .utf8) { append(d) }
    }
}
