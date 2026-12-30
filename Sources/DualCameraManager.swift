import AVFoundation
import CoreImage
import UIKit

final class DualCameraManager: NSObject, ObservableObject {
    @Published var compositeImage: UIImage?
    @Published var stats = TemperatureStats()
    @Published var statusText: String = "正在初始化鏡頭..."
    @Published var externalCameraName: String? = nil
    @Published var isMultiCamActive: Bool = false
    @Published var frameInfo: String = ""

    @Published var palette: ThermalPalette = .ironbow
    @Published var fusionMode: FusionMode = .msx
    @Published var tapPoint: CGPoint? = nil

    let alignment: AlignmentSettings
    private let processor = ThermalProcessor()

    private let sessionQueue = DispatchQueue(label: "com.custom.thermalfusion.session")
    private let videoQueue = DispatchQueue(label: "com.custom.thermalfusion.video")

    private var captureSession: AVCaptureSession?
    private weak var thermalOutput: AVCaptureVideoDataOutput?
    private weak var visibleOutput: AVCaptureVideoDataOutput?

    private var latestThermalBuffer: CVPixelBuffer?
    private var latestVisibleBuffer: CVPixelBuffer?
    private let bufferLock = NSLock()
    private var isRendering = false
    private var pendingReconfigure: DispatchWorkItem?

    init(alignment: AlignmentSettings) {
        self.alignment = alignment
        super.init()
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
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func start() {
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
            self?.captureSession?.stopRunning()
        }
    }

    @objc private func handleDeviceChange(_ notification: Notification) {
        // Debounce rapid USB/UVC connect/disconnect bursts during enumeration
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.pendingReconfigure?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.configureSession()
            }
            self.pendingReconfigure = item
            self.sessionQueue.asyncAfter(deadline: .now() + 0.45, execute: item)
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
        guard let old = captureSession else { return }
        captureSession = nil
        thermalOutput = nil
        visibleOutput = nil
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

    private func makeVideoOutput(isExternal: Bool) -> AVCaptureVideoDataOutput {
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        // For external UVC cameras, leave videoSettings nil so AVFoundation picks the native format safely.
        // For built-in rear camera, prefer 32BGRA for fast Core Image processing.
        if !isExternal {
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        }
        out.setSampleBufferDelegate(self, queue: videoQueue)
        return out
    }

    private func configureSession() {
        teardownCurrentSession()

        bufferLock.lock()
        latestThermalBuffer = nil
        latestVisibleBuffer = nil
        isRendering = false
        bufferLock.unlock()

        let external = discoverExternalCamera()
        let rear = discoverRearCamera()

        DispatchQueue.main.async {
            self.externalCameraName = external?.localizedName
        }

        // Prefer AVCaptureMultiCamSession when BOTH external UVC + rear camera are available
        if let ext = external, let back = rear, AVCaptureMultiCamSession.isMultiCamSupported {
            let multi = AVCaptureMultiCamSession()
            multi.beginConfiguration()

            var extAdded = false
            var backAdded = false

            // Fresh output instances per session to avoid "cannot be added to more than one session" crash
            let tOut = makeVideoOutput(isExternal: true)
            let vOut = makeVideoOutput(isExternal: false)

            if let extInput = try? AVCaptureDeviceInput(device: ext), multi.canAddInput(extInput) {
                multi.addInputWithNoConnections(extInput)
                if let port = extInput.ports(for: .video, sourceDeviceType: ext.deviceType, sourceDevicePosition: ext.position).first,
                   multi.canAddOutput(tOut) {
                    multi.addOutputWithNoConnections(tOut)
                    let conn = AVCaptureConnection(inputPorts: [port], output: tOut)
                    if multi.canAddConnection(conn) {
                        multi.addConnection(conn)
                        extAdded = true
                    }
                }
            }

            if let backInput = try? AVCaptureDeviceInput(device: back), multi.canAddInput(backInput) {
                multi.addInputWithNoConnections(backInput)
                if let port = backInput.ports(for: .video, sourceDeviceType: back.deviceType, sourceDevicePosition: back.position).first,
                   multi.canAddOutput(vOut) {
                    multi.addOutputWithNoConnections(vOut)
                    let conn = AVCaptureConnection(inputPorts: [port], output: vOut)
                    if multi.canAddConnection(conn) {
                        multi.addConnection(conn)
                        backAdded = true
                    }
                }
            }

            multi.commitConfiguration()
            if extAdded {
                thermalOutput = tOut
                visibleOutput = backAdded ? vOut : nil
                captureSession = multi
                multi.startRunning()
                DispatchQueue.main.async {
                    self.isMultiCamActive = backAdded
                    if backAdded {
                        self.statusText = "雙鏡頭融合中：\(ext.localizedName)"
                    } else {
                        self.statusText = "單鏡頭模式（外接）：\(ext.localizedName)"
                    }
                }
                return
            }
        }

        // Fallback: single camera (external UVC preferred, otherwise rear iPad camera)
        let chosen = external ?? rear
        guard let device = chosen else {
            DispatchQueue.main.async {
                self.statusText = "找不到可用鏡頭，請插入 InfiRay 熱成像儀"
            }
            return
        }

        let single = AVCaptureSession()
        single.beginConfiguration()
        var inputAdded = false
        var outputAdded = false

        if let input = try? AVCaptureDeviceInput(device: device), single.canAddInput(input) {
            single.addInput(input)
            inputAdded = true
        }

        let isExternal = (external != nil)
        let targetOutput = makeVideoOutput(isExternal: isExternal)

        if single.canAddOutput(targetOutput) {
            single.addOutput(targetOutput)
            outputAdded = true
        }
        single.commitConfiguration()

        if inputAdded && outputAdded {
            thermalOutput = isExternal ? targetOutput : nil
            visibleOutput = isExternal ? nil : targetOutput
            captureSession = single
            single.startRunning()
        }

        DispatchQueue.main.async {
            self.isMultiCamActive = false
            if let ext = external {
                self.statusText = inputAdded && outputAdded
                    ? "單鏡頭模式（外接）：\(ext.localizedName)"
                    : "外接鏡頭啟動失敗：\(ext.localizedName)"
            } else {
                self.statusText = "未偵測到外接 InfiRay，目前顯示 iPad 實景"
            }
        }
    }
}

extension DualCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        bufferLock.lock()
        guard output === thermalOutput || output === visibleOutput else {
            bufferLock.unlock()
            return
        }
        if output === thermalOutput {
            latestThermalBuffer = pb
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let info = "\(w)×\(h)"
            if frameInfo != info {
                DispatchQueue.main.async { self.frameInfo = info }
            }
        } else {
            latestVisibleBuffer = pb
        }
        if isRendering {
            bufferLock.unlock()
            return
        }
        isRendering = true
        let tb = latestThermalBuffer
        let vb = latestVisibleBuffer
        bufferLock.unlock()

        let currentPalette = palette
        let currentMode = fusionMode
        let currentTap = tapPoint

        let tempStats: TemperatureStats
        if let tb = tb {
            tempStats = processor.extractTemperatureStats(from: tb, tapNormalized: currentTap)
        } else {
            tempStats = TemperatureStats()
        }

        let img = processor.renderComposite(
            thermalBuffer: tb,
            visibleBuffer: vb,
            palette: currentPalette,
            mode: currentMode,
            alignment: alignment
        )

        bufferLock.lock()
        isRendering = false
        bufferLock.unlock()

        DispatchQueue.main.async {
            self.stats = tempStats
            if let img = img {
                self.compositeImage = img
            }
        }
    }
}
