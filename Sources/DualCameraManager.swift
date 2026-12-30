import AVFoundation
import Combine
import CoreImage
import UIKit

final class DualCameraManager: NSObject, ObservableObject {
    @Published var compositeImage: UIImage?
    @Published var stats = TemperatureStats()
    @Published var statusText: String = "正在初始化鏡頭..."
    @Published var externalCameraName: String? = nil
    @Published var isMultiCamActive: Bool = false
    @Published var frameInfo: String = ""
    @Published var diagnostics = DiagnosticInfo()
    @Published var isFrozen: Bool = false
    @Published var isTorchOn: Bool = false
    @Published var isTorchAvailable: Bool = false

    @Published var palette: ThermalPalette = .ironbow {
        didSet { syncRenderState(); triggerReRenderIfFrozen() }
    }
    @Published var fusionMode: FusionMode = .msx {
        didSet { syncRenderState(); triggerReRenderIfFrozen() }
    }
    @Published var tapPoint: CGPoint? = nil {
        didSet { syncRenderState(); triggerReRenderIfFrozen() }
    }

    let alignment: AlignmentSettings
    private let processor = ThermalProcessor()

    private let sessionQueue = DispatchQueue(label: "com.custom.thermalfusion.session")
    private let videoQueue = DispatchQueue(label: "com.custom.thermalfusion.video")
    private let renderQueue = DispatchQueue(label: "com.custom.thermalfusion.render", qos: .userInteractive)

    private var captureSession: AVCaptureSession?
    private weak var thermalOutput: AVCaptureVideoDataOutput?
    private weak var visibleOutput: AVCaptureVideoDataOutput?
    private weak var visibleConnection: AVCaptureConnection?
    private var rearDevice: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    private let stateLock = NSLock()
    private var latestThermalBuffer: CVPixelBuffer?
    private var latestVisibleBuffer: CVPixelBuffer?
    private var isRendering = false
    private var currentPaletteSnap: ThermalPalette = .ironbow
    private var currentModeSnap: FusionMode = .msx
    private var currentTapSnap: CGPoint? = nil
    private var currentFrozenSnap: Bool = false
    private var currentAlignSnap: AlignmentSnapshot

    private var pendingReconfigure: DispatchWorkItem?
    private var multiCamWatchdog: DispatchWorkItem?
    private var thermalFramesReceivedInSession: Int = 0
    private var multiCamFailedOnceForCurrentDevice = false
    private var lastThermalInfo: String = ""
    private var lastVisibleRes: String = ""
    private var lastTelemetryDetail: String = ""
    private var cancellables = Set<AnyCancellable>()

    private var fpsFrameCount: Int = 0
    private var fpsLastTimestamp: CFTimeInterval = CACurrentMediaTime()

    init(alignment: AlignmentSettings) {
        self.alignment = alignment
        self.currentAlignSnap = alignment.snapshot()
        super.init()

        alignment.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.syncRenderState()
                    self.triggerReRenderIfFrozen()
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeviceChange),
            name: .AVCaptureDeviceWasConnected,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeviceChange),
            name: .AVCaptureDeviceWasDisconnected,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionRuntimeError),
            name: .AVCaptureSessionRuntimeError,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        rotationObservation?.invalidate()
    }

    private func syncRenderState() {
        let snap = alignment.snapshot()
        let pal = palette
        let mode = fusionMode
        let tap = tapPoint
        let frozen = isFrozen
        stateLock.lock()
        currentAlignSnap = snap
        currentPaletteSnap = pal
        currentModeSnap = mode
        currentTapSnap = tap
        currentFrozenSnap = frozen
        stateLock.unlock()
    }

    func toggleFreeze() {
        isFrozen.toggle()
        syncRenderState()
    }

    func resetFocusPeak() {
        renderQueue.async { [weak self] in
            self?.processor.resetFocusPeak()
        }
    }

    func toggleTorch() {
        sessionQueue.async { [weak self] in
            guard let self, let dev = self.rearDevice, dev.hasTorch, dev.isTorchAvailable else {
                DispatchQueue.main.async { self?.isTorchOn = false }
                return
            }
            do {
                try dev.lockForConfiguration()
                if dev.torchMode == .on {
                    dev.torchMode = .off
                } else {
                    try dev.setTorchModeOn(level: 0.5)
                }
                let nowOn = (dev.torchMode == .on)
                dev.unlockForConfiguration()
                DispatchQueue.main.async { self.isTorchOn = nowOn }
            } catch {
                DispatchQueue.main.async { self.isTorchOn = false }
            }
        }
    }

    func reconfigureManually(resetMultiCamFallback: Bool = true) {
        syncRenderState()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if resetMultiCamFallback {
                self.multiCamFailedOnceForCurrentDevice = false
            }
            self.configureSession()
        }
    }

    func start() {
        syncRenderState()
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            if granted {
                self.sessionQueue.async { self.configureSession() }
            } else {
                DispatchQueue.main.async {
                    self.statusText = "請在系統設定允許相機權限"
                }
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.multiCamWatchdog?.cancel()
            self.pendingReconfigure?.cancel()
            self.teardownCurrentSession()
        }
    }

    @objc private func handleDeviceChange(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.multiCamFailedOnceForCurrentDevice = false
            self.pendingReconfigure?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.configureSession()
            }
            self.pendingReconfigure = item
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5, execute: item)
        }
    }

    @objc private func handleSessionRuntimeError(_ notification: Notification) {
        guard let err = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError else { return }
        let msg = "AVCaptureSession 執行錯誤 (\(err.code)): \(err.localizedDescription)"
        sessionQueue.async { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                self.diagnostics.lastError = msg
            }
            if self.captureSession is AVCaptureMultiCamSession, self.discoverExternalCamera() != nil {
                self.multiCamFailedOnceForCurrentDevice = true
                self.configureSession()
            }
        }
    }

    private func discoverExternalCamera() -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.first
    }

    private func discoverRearCamera() -> AVCaptureDevice? {
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private func teardownCurrentSession() {
        multiCamWatchdog?.cancel()
        multiCamWatchdog = nil
        rotationObservation?.invalidate()
        rotationObservation = nil
        rotationCoordinator = nil
        visibleConnection = nil

        if let dev = rearDevice, dev.hasTorch, dev.torchMode == .on {
            try? dev.lockForConfiguration()
            dev.torchMode = .off
            dev.unlockForConfiguration()
            DispatchQueue.main.async { self.isTorchOn = false }
        }

        guard let old = captureSession else { return }
        captureSession = nil
        thermalOutput = nil
        visibleOutput = nil

        _ = TFCatchObjCException {
            if old.isRunning {
                old.stopRunning()
            }
            old.beginConfiguration()
            for output in old.outputs {
                if let vOut = output as? AVCaptureVideoDataOutput {
                    vOut.setSampleBufferDelegate(nil, queue: nil)
                }
                old.removeOutput(output)
            }
            for input in old.inputs {
                old.removeInput(input)
            }
            old.commitConfiguration()
        }
    }

    private func makeVideoOutput(isExternal: Bool) -> AVCaptureVideoDataOutput {
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        if !isExternal {
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        } else {
            // Keep empty initially so adding to session never throws; native yuvs/2vuy is negotiated safely after attach.
            out.videoSettings = [:]
        }
        out.setSampleBufferDelegate(self, queue: videoQueue)
        return out
    }

    /// After an external UVC output is attached, request native YUY2 ('yuvs' or '2vuy') ONLY if
    /// iPadOS explicitly lists it in availableVideoPixelFormatTypes, preserving raw 16-bit metadata rows.
    private func preferNativeYUV422IfAvailable(on output: AVCaptureVideoDataOutput) {
        let avail = output.availableVideoPixelFormatTypes
        let preferred: [OSType] = [
            kCVPixelFormatType_422YpCbCr8_yuvs,
            kCVPixelFormatType_422YpCbCr8
        ]
        if let chosen = preferred.first(where: { avail.contains($0) }) {
            _ = TFCatchObjCException {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: chosen]
            }
        }
    }

    private func formatFourCC(_ code: OSType) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        let chars = bytes.map { (b) -> Character in
            (b >= 32 && b <= 126) ? Character(UnicodeScalar(b)) : "?"
        }
        return String(chars)
    }

    private func describeFormats(for device: AVCaptureDevice) -> [String] {
        var list: [String] = []
        for fmt in device.formats {
            let desc = fmt.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let maxFPS = fmt.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            let mc = fmt.isMultiCamSupported ? "MC" : "-"
            let line = "\(dims.width)×\(dims.height) \(formatFourCC(subType)) \(Int(maxFPS))fps [\(mc)]"
            if !list.contains(line) {
                list.append(line)
            }
        }
        return list
    }

    /// Prefers InfiRay radiometric formats: XTherm 256x196 (192 + 4 metadata rows) or Tiny1-C 256x384,
    /// favoring native 'yuvs' (YUY2) so metadata bytes stay intact.
    private func configurePreferredExternalFormat(_ device: AVCaptureDevice, forMultiCam: Bool) {
        let pool = forMultiCam ? device.formats.filter { $0.isMultiCamSupported } : device.formats
        let usable = pool.isEmpty ? device.formats : pool

        func score(_ fmt: AVCaptureDevice.Format) -> Int {
            let desc = fmt.formatDescription
            let d = CMVideoFormatDescriptionGetDimensions(desc)
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            var s = 0
            if (d.width == 256 && d.height == 196) || (d.width == 384 && d.height == 292) || (d.width == 640 && d.height == 516) {
                s += 100 // XTherm 4-row metadata
            } else if d.width > 0 && abs(Double(d.height) / Double(d.width) - 1.5) < 0.05 {
                s += 90 // Tiny1-C double-height
            }
            if sub == kCVPixelFormatType_422YpCbCr8_yuvs || sub == kCVPixelFormatType_422YpCbCr8 {
                s += 20
            }
            return s
        }

        guard let best = usable.max(by: { score($0) < score($1) }), score(best) > 0 else { return }
        _ = TFCatchObjCException {
            do {
                try device.lockForConfiguration()
                device.activeFormat = best
                device.unlockForConfiguration()
            } catch {}
        }
    }

    private func configureLightweightRearMultiCamFormat(_ device: AVCaptureDevice) {
        let mcFormats = device.formats.filter { $0.isMultiCamSupported }
        guard !mcFormats.isEmpty else { return }
        let preferred = mcFormats
            .filter { fmt in
                let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                return d.width >= 960 && d.width <= 1920 && d.height <= 1080
            }
            .min { a, b in
                let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                return abs(Int(da.width) - 1280) < abs(Int(db.width) - 1280)
            } ?? mcFormats.first

        guard let chosen = preferred else { return }
        _ = TFCatchObjCException {
            do {
                try device.lockForConfiguration()
                device.activeFormat = chosen
                device.unlockForConfiguration()
            } catch {}
        }
    }

    private func setupRearRotationCoordinator(device: AVCaptureDevice, connection: AVCaptureConnection) {
        visibleConnection = connection
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator

        let applyAngle: (CGFloat) -> Void = { [weak self] angle in
            self?.sessionQueue.async {
                guard let conn = self?.visibleConnection else { return }
                if conn.isVideoRotationAngleSupported(angle) {
                    conn.videoRotationAngle = angle
                }
            }
        }

        applyAngle(coordinator.videoRotationAngleForHorizonLevelCapture)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { _, change in
            if let angle = change.newValue {
                applyAngle(angle)
            }
        }
    }

    private func configureSession() {
        teardownCurrentSession()

        stateLock.lock()
        latestThermalBuffer = nil
        latestVisibleBuffer = nil
        thermalFramesReceivedInSession = 0
        lastThermalInfo = ""
        lastVisibleRes = ""
        lastTelemetryDetail = ""
        stateLock.unlock()

        renderQueue.async { [weak self] in
            self?.processor.resetSmoothing()
        }

        let external = discoverExternalCamera()
        let rear = discoverRearCamera()
        self.rearDevice = rear

        let extFormats = external.map { describeFormats(for: $0) } ?? []
        let multiCamSupported = AVCaptureMultiCamSession.isMultiCamSupported

        let multiDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        )
        let sets = multiDiscovery.supportedMultiCamDeviceSets
        let pairExplicitlyListed: Bool
        if let ext = external, let back = rear {
            pairExplicitlyListed = sets.contains { $0.contains(ext) && $0.contains(back) }
        } else {
            pairExplicitlyListed = false
        }
        let setsSummary = "共 \(sets.count) 組（含外接+後鏡：\(pairExplicitlyListed ? "是" : "否")）"

        DispatchQueue.main.async {
            self.externalCameraName = external?.localizedName
            self.isTorchAvailable = rear?.hasTorch ?? false
            self.diagnostics.externalName = external?.localizedName ?? "未偵測到"
            self.diagnostics.externalFormats = extFormats
            self.diagnostics.isMultiCamHardwareSupported = multiCamSupported
            self.diagnostics.multiCamSetsSummary = setsSummary
        }

        stateLock.lock()
        let preferMC = currentAlignSnap.preferMultiCam
        stateLock.unlock()
        let wantMultiCam = preferMC && !multiCamFailedOnceForCurrentDevice

        if let ext = external, let back = rear, multiCamSupported, wantMultiCam {
            if tryStartMultiCam(external: ext, rear: back) {
                return
            }
        }

        startSingleCamera(external: external, rear: rear)
    }

    private func tryStartMultiCam(external ext: AVCaptureDevice, rear back: AVCaptureDevice) -> Bool {
        var succeeded = false
        var hwCost: Float = 0
        var pressureCost: Float = 0
        var backAdded = false
        var createdSession: AVCaptureMultiCamSession?
        var createdThermalOut: AVCaptureVideoDataOutput?
        var createdVisibleOut: AVCaptureVideoDataOutput?
        var createdVisibleConn: AVCaptureConnection?

        let objcException = TFCatchObjCException {
            let multi = AVCaptureMultiCamSession()
            multi.beginConfiguration()

            var extAdded = false
            let tOut = self.makeVideoOutput(isExternal: true)
            let vOut = self.makeVideoOutput(isExternal: false)

            if let extInput = try? AVCaptureDeviceInput(device: ext), multi.canAddInput(extInput) {
                multi.addInputWithNoConnections(extInput)
                self.configurePreferredExternalFormat(ext, forMultiCam: true)
                let port = extInput.ports(for: .video, sourceDeviceType: ext.deviceType, sourceDevicePosition: ext.position).first
                    ?? extInput.ports(for: .video, sourceDeviceType: nil, sourceDevicePosition: .unspecified).first
                if let port, multi.canAddOutput(tOut) {
                    multi.addOutputWithNoConnections(tOut)
                    let conn = AVCaptureConnection(inputPorts: [port], output: tOut)
                    if multi.canAddConnection(conn) {
                        multi.addConnection(conn)
                        self.preferNativeYUV422IfAvailable(on: tOut)
                        extAdded = true
                    }
                }
            }

            if extAdded, let backInput = try? AVCaptureDeviceInput(device: back), multi.canAddInput(backInput) {
                multi.addInputWithNoConnections(backInput)
                self.configureLightweightRearMultiCamFormat(back)
                if let port = backInput.ports(for: .video, sourceDeviceType: back.deviceType, sourceDevicePosition: back.position).first,
                   multi.canAddOutput(vOut) {
                    multi.addOutputWithNoConnections(vOut)
                    let conn = AVCaptureConnection(inputPorts: [port], output: vOut)
                    if multi.canAddConnection(conn) {
                        multi.addConnection(conn)
                        backAdded = true
                        createdVisibleConn = conn
                    }
                }
            }

            multi.commitConfiguration()

            hwCost = multi.hardwareCost
            pressureCost = multi.systemPressureCost

            if extAdded && backAdded && hwCost <= 1.0 {
                multi.startRunning()
                createdSession = multi
                createdThermalOut = tOut
                createdVisibleOut = vOut
                succeeded = true
            } else {
                multi.beginConfiguration()
                for o in multi.outputs { multi.removeOutput(o) }
                for i in multi.inputs { multi.removeInput(i) }
                multi.commitConfiguration()
            }
        }

        if objcException != nil || !succeeded {
            let reason = objcException
                ?? (hwCost > 1.0 ? String(format: "雙鏡頭硬體負載超標 (hardwareCost=%.2f)", hwCost) : "此 iPad 不支援外接 UVC 與後鏡頭同時雙開")
            multiCamFailedOnceForCurrentDevice = true
            DispatchQueue.main.async {
                self.diagnostics.lastError = "雙鏡頭降級原因：\(reason)"
                self.diagnostics.hardwareCost = hwCost
                self.diagnostics.systemPressureCost = pressureCost
            }
            return false
        }

        thermalOutput = createdThermalOut
        visibleOutput = createdVisibleOut
        captureSession = createdSession
        if let vConn = createdVisibleConn {
            setupRearRotationCoordinator(device: back, connection: vConn)
        }

        DispatchQueue.main.async {
            self.isMultiCamActive = true
            self.statusText = "雙鏡頭融合：\(ext.localizedName)"
            self.diagnostics.sessionMode = "AVCaptureMultiCamSession（雙鏡頭融合）"
            self.diagnostics.hardwareCost = hwCost
            self.diagnostics.systemPressureCost = pressureCost
            self.diagnostics.lastError = nil
        }

        let wd = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let count = self.thermalFramesReceivedInSession
            self.stateLock.unlock()
            if count == 0, self.captureSession is AVCaptureMultiCamSession, self.discoverExternalCamera() != nil {
                self.multiCamFailedOnceForCurrentDevice = true
                DispatchQueue.main.async {
                    self.diagnostics.lastError = "雙鏡頭模式下 2.5 秒內未收到熱像影格，已自動切換為單鏡頭模式"
                }
                self.configureSession()
            }
        }
        multiCamWatchdog = wd
        sessionQueue.asyncAfter(deadline: .now() + 2.5, execute: wd)
        return true
    }

    private func startSingleCamera(external: AVCaptureDevice?, rear: AVCaptureDevice?) {
        let chosen = external ?? rear
        guard let device = chosen else {
            DispatchQueue.main.async {
                self.statusText = "找不到可用鏡頭，請插入 InfiRay 熱成像儀"
                self.diagnostics.sessionMode = "無可用鏡頭"
            }
            return
        }

        let isExternal = (external != nil)
        var inputAdded = false
        var outputAdded = false
        var createdSession: AVCaptureSession?
        var createdOut: AVCaptureVideoDataOutput?
        var createdVisibleConn: AVCaptureConnection?

        let objcException = TFCatchObjCException {
            let single = AVCaptureSession()
            single.beginConfiguration()

            if let input = try? AVCaptureDeviceInput(device: device), single.canAddInput(input) {
                single.addInput(input)
                inputAdded = true
                if isExternal {
                    self.configurePreferredExternalFormat(device, forMultiCam: false)
                }
            }

            let targetOutput = self.makeVideoOutput(isExternal: isExternal)
            if single.canAddOutput(targetOutput) {
                single.addOutput(targetOutput)
                if isExternal {
                    self.preferNativeYUV422IfAvailable(on: targetOutput)
                }
                outputAdded = true
            }

            single.commitConfiguration()

            if inputAdded && outputAdded {
                if !isExternal {
                    createdVisibleConn = targetOutput.connection(with: .video)
                }
                single.startRunning()
                createdSession = single
                createdOut = targetOutput
            }
        }

        let ok = (objcException == nil)
        if ok && inputAdded && outputAdded {
            thermalOutput = isExternal ? createdOut : nil
            visibleOutput = isExternal ? nil : createdOut
            captureSession = createdSession
            if !isExternal, let vConn = createdVisibleConn, let back = rear {
                setupRearRotationCoordinator(device: back, connection: vConn)
            }
        }

        DispatchQueue.main.async {
            self.isMultiCamActive = false
            if let err = objcException {
                self.diagnostics.lastError = "單鏡頭錯誤：\(err)"
            }
            if let ext = external {
                self.statusText = (ok && inputAdded && outputAdded)
                    ? "單鏡頭模式：\(ext.localizedName)"
                    : "外接鏡頭啟動失敗：\(ext.localizedName)"
                self.diagnostics.sessionMode = "AVCaptureSession（僅外接熱像儀）"
            } else {
                self.statusText = "未偵測到 InfiRay（顯示 iPad 實景）"
                self.diagnostics.sessionMode = "AVCaptureSession（僅 iPad 後鏡頭）"
            }
        }
    }

    private func triggerReRenderIfFrozen() {
        stateLock.lock()
        let frozen = currentFrozenSnap
        let tb = latestThermalBuffer
        let vb = latestVisibleBuffer
        let pal = currentPaletteSnap
        let mode = currentModeSnap
        let tap = currentTapSnap
        let align = currentAlignSnap
        stateLock.unlock()

        guard frozen, (tb != nil || vb != nil) else { return }
        renderQueue.async { [weak self] in
            guard let self else { return }
            let tempStats: TemperatureStats = tb.map {
                self.processor.extractTemperatureStats(from: $0, tapNormalized: tap, alignment: align)
            } ?? TemperatureStats()
            let img = self.processor.renderComposite(
                thermalBuffer: tb,
                visibleBuffer: vb,
                palette: pal,
                mode: mode,
                alignment: align
            )
            DispatchQueue.main.async {
                self.stats = tempStats
                if let img { self.compositeImage = img }
            }
        }
    }
}

extension DualCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        stateLock.lock()
        guard output === thermalOutput || output === visibleOutput else {
            stateLock.unlock()
            return
        }
        if currentFrozenSnap {
            stateLock.unlock()
            return
        }

        let isThermal = (output === thermalOutput)
        if isThermal {
            latestThermalBuffer = pb
            thermalFramesReceivedInSession += 1
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let fourCC = formatFourCC(CVPixelBufferGetPixelFormatType(pb))
            let info = "\(w)×\(h) · \(fourCC)"
            if lastThermalInfo != info {
                lastThermalInfo = info
                DispatchQueue.main.async {
                    self.frameInfo = info
                    self.diagnostics.thermalResolution = "\(w)×\(h)"
                    self.diagnostics.thermalPixelFormat = fourCC
                }
            }
        } else {
            latestVisibleBuffer = pb
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let visRes = "\(w)×\(h)"
            if lastVisibleRes != visRes {
                lastVisibleRes = visRes
                DispatchQueue.main.async {
                    self.diagnostics.visibleResolution = visRes
                }
            }
        }

        if isRendering {
            stateLock.unlock()
            return
        }
        isRendering = true
        let tb = latestThermalBuffer
        let vb = latestVisibleBuffer
        let pal = currentPaletteSnap
        let mode = currentModeSnap
        let tap = currentTapSnap
        let align = currentAlignSnap
        stateLock.unlock()

        renderQueue.async { [weak self] in
            guard let self else { return }
            let tempStats: TemperatureStats
            if let tb = tb {
                tempStats = self.processor.extractTemperatureStats(from: tb, tapNormalized: tap, alignment: align)
            } else {
                tempStats = TemperatureStats()
            }

            let img = self.processor.renderComposite(
                thermalBuffer: tb,
                visibleBuffer: vb,
                palette: pal,
                mode: mode,
                alignment: align
            )

            self.fpsFrameCount += 1
            let now = CACurrentMediaTime()
            var reportedFPS: Double? = nil
            if now - self.fpsLastTimestamp >= 1.0 {
                reportedFPS = Double(self.fpsFrameCount) / (now - self.fpsLastTimestamp)
                self.fpsFrameCount = 0
                self.fpsLastTimestamp = now
            }

            self.stateLock.lock()
            let telemetryChanged = (self.lastTelemetryDetail != tempStats.telemetrySummary)
            if telemetryChanged { self.lastTelemetryDetail = tempStats.telemetrySummary }
            self.isRendering = false
            self.stateLock.unlock()

            DispatchQueue.main.async {
                self.stats = tempStats
                if let img = img {
                    self.compositeImage = img
                }
                if let fps = reportedFPS {
                    self.diagnostics.fps = fps
                }
                if telemetryChanged {
                    self.diagnostics.telemetryDetail = tempStats.telemetrySummary
                }
            }
        }
    }
}
