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
    private let thermalOutput = AVCaptureVideoDataOutput()
    private let visibleOutput = AVCaptureVideoDataOutput()

    private var latestThermalBuffer: CVPixelBuffer?
    private var latestVisibleBuffer: CVPixelBuffer?
    private let bufferLock = NSLock()
    private var isRendering = false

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
        sessionQueue.async { [weak self] in
            self?.configureSession()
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

    private func configureSession() {
        captureSession?.stopRunning()
        captureSession = nil

        let external = discoverExternalCamera()
        let rear = discoverRearCamera()

        DispatchQueue.main.async {
            self.externalCameraName = external?.localizedName
        }

        // Prefer AVCaptureMultiCamSession when BOTH external UVC + rear camera are available
        if let ext = external, let back = rear, AVCaptureMultiCamSession.isMultiCamSupported {
            let multi = AVCaptureMultiCamSession()
            multi.beginConfiguration()

            var ok = true
            if let extInput = try? AVCaptureDeviceInput(device: ext), multi.canAddInput(extInput) {
                multi.addInputWithNoConnections(extInput)
                if let port = extInput.ports(for: .video, sourceDeviceType: ext.deviceType, sourceDevicePosition: ext.position).first {
                    thermalOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8]
                    thermalOutput.alwaysDiscardsLateVideoFrames = true
                    thermalOutput.setSampleBufferDelegate(self, queue: videoQueue)
                    if multi.canAddOutput(thermalOutput) {
                        multi.addOutputWithNoConnections(thermalOutput)
                        let conn = AVCaptureConnection(inputPorts: [port], output: thermalOutput)
                        if multi.canAddConnection(conn) { multi.addConnection(conn) }
                    }
                }
            } else { ok = false }

            if let backInput = try? AVCaptureDeviceInput(device: back), multi.canAddInput(backInput) {
                multi.addInputWithNoConnections(backInput)
                if let port = backInput.ports(for: .video, sourceDeviceType: back.deviceType, sourceDevicePosition: back.position).first {
                    visibleOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    visibleOutput.alwaysDiscardsLateVideoFrames = true
                    visibleOutput.setSampleBufferDelegate(self, queue: videoQueue)
                    if multi.canAddOutput(visibleOutput) {
                        multi.addOutputWithNoConnections(visibleOutput)
                        let conn = AVCaptureConnection(inputPorts: [port], output: visibleOutput)
                        if multi.canAddConnection(conn) { multi.addConnection(conn) }
                    }
                }
            }

            multi.commitConfiguration()
            if ok {
                captureSession = multi
                multi.startRunning()
                DispatchQueue.main.async {
                    self.isMultiCamActive = true
                    self.statusText = "雙鏡頭融合中：\(ext.localizedName)"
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
        if let input = try? AVCaptureDeviceInput(device: device), single.canAddInput(input) {
            single.addInput(input)
        }
        let targetOutput = (external != nil) ? thermalOutput : visibleOutput
        targetOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: (external != nil) ? kCVPixelFormatType_422YpCbCr8 : kCVPixelFormatType_32BGRA
        ]
        targetOutput.alwaysDiscardsLateVideoFrames = true
        targetOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if single.canAddOutput(targetOutput) {
            single.addOutput(targetOutput)
        }
        single.commitConfiguration()
        captureSession = single
        single.startRunning()

        DispatchQueue.main.async {
            self.isMultiCamActive = false
            if let ext = external {
                self.statusText = "單鏡頭模式（外接）：\(ext.localizedName)"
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
