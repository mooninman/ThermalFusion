import Photos
import SwiftUI

struct ContentView: View {
    @StateObject private var alignment: AlignmentSettings
    @StateObject private var camera: DualCameraManager

    @State private var showCalibration = false
    @State private var showDiagnostics = false
    @State private var saveToast: String? = nil

    init() {
        let align = AlignmentSettings()
        _alignment = StateObject(wrappedValue: align)
        _camera = StateObject(wrappedValue: DualCameraManager(alignment: align))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Main Live Fused View with exact aspect-fit coordinate mapping
            GeometryReader { geo in
                ZStack {
                    if let img = camera.compositeImage {
                        let fit = aspectFitRect(imageSize: img.size, in: geo.size)
                        Image(uiImage: img)
                            .resizable()
                            .frame(width: fit.width, height: fit.height)
                            .contentShape(Rectangle())
                            .gesture(
                                SpatialTapGesture().onEnded { value in
                                    let nx = min(max(0, value.location.x / max(1, fit.width)), 1)
                                    let ny = min(max(0, value.location.y / max(1, fit.height)), 1)
                                    camera.tapPoint = CGPoint(x: nx, y: ny)
                                }
                            )
                            .overlay(temperatureOverlay(in: fit.size))
                            .position(x: fit.midX, y: fit.midY)
                    } else {
                        VStack(spacing: 12) {
                            ProgressView()
                                .tint(.orange)
                            Text(camera.statusText)
                                .font(.headline)
                                .foregroundColor(.white.opacity(0.85))
                            Text("將 InfiRay T2-Search 插入 iPad USB-C 即可開始")
                                .font(.subheadline)
                                .foregroundColor(.gray)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            // Right-side vertical palette temperature scale bar
            if camera.compositeImage != nil && camera.fusionMode != .visibleOnly {
                HStack {
                    Spacer()
                    colorScaleBar
                        .padding(.trailing, 14)
                }
                .allowsHitTesting(false)
            }

            // Top & Bottom HUD
            VStack {
                topBar

                if camera.isFrozen {
                    Text("已定格檢視（可點擊畫面測溫、切換色盤或拍照）")
                        .font(.caption.bold())
                        .foregroundColor(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.orange, in: Capsule())
                        .padding(.top, 4)
                }

                Spacer()

                if showCalibration {
                    calibrationPanel
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                bottomBar
            }

            // Save Confirmation Toast
            if let toast = saveToast {
                VStack {
                    Text(toast)
                        .font(.callout.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 80)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .sheet(isPresented: $showDiagnostics) {
            diagnosticsSheet
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
        }
    }

    private func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    private var colorScaleBar: some View {
        VStack(spacing: 6) {
            Text(camera.stats.hasRadiometricData ? String(format: "%.1f°", camera.stats.maxTempC) : "高")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.orange)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))

            RoundedRectangle(cornerRadius: 6)
                .fill(
                    LinearGradient(
                        stops: camera.palette.verticalGradientStops,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 12, height: 180)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(0.5), lineWidth: 1)
                )

            Text(camera.stats.hasRadiometricData ? String(format: "%.1f°", camera.stats.minTempC) : "低")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.cyan)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    @ViewBuilder
    private func temperatureOverlay(in size: CGSize) -> some View {
        ZStack {
            // Center crosshair
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(.white.opacity(0.85))
                .position(x: size.width / 2, y: size.height / 2)

            if camera.stats.hasRadiometricData {
                Text(String(format: "%.1f°C", camera.stats.centerTempC))
                    .font(.caption.monospacedDigit().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .foregroundColor(.white)
                    .position(x: size.width / 2, y: size.height / 2 - 22)

                markerView(
                    point: camera.stats.maxPoint,
                    size: size,
                    color: .red,
                    label: String(format: "MAX %.1f°C", camera.stats.maxTempC)
                )

                markerView(
                    point: camera.stats.minPoint,
                    size: size,
                    color: .cyan,
                    label: String(format: "MIN %.1f°C", camera.stats.minTempC)
                )

                if let tap = camera.tapPoint, let spotC = camera.stats.spotTempC {
                    markerView(
                        point: tap,
                        size: size,
                        color: .yellow,
                        label: String(format: "%.1f°C", spotC)
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func markerView(point: CGPoint, size: CGSize, color: Color, label: String) -> some View {
        let px = min(max(24, point.x * size.width), max(24, size.width - 24))
        let py = min(max(20, point.y * size.height), max(20, size.height - 20))
        return VStack(spacing: 2) {
            Circle()
                .stroke(color, lineWidth: 2)
                .frame(width: 14, height: 14)
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                .foregroundColor(color)
        }
        .position(x: px, y: py)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            // Tappable status pill -> opens diagnostics sheet
            Button {
                showDiagnostics = true
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(camera.externalCameraName != nil ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(camera.statusText)
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if !camera.frameInfo.isEmpty {
                        Text(camera.frameInfo)
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.gray)
                    }
                    if camera.diagnostics.lastError != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                    }
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundColor(.gray)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
            }

            Spacer()

            if camera.tapPoint != nil {
                Button {
                    camera.tapPoint = nil
                } label: {
                    Label("清除測點", systemImage: "xmark.circle.fill")
                        .font(.caption2.bold())
                        .foregroundColor(.yellow)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }

            if camera.stats.hasRadiometricData {
                Text(String(format: "%.1f° ~ %.1f°C", camera.stats.minTempC, camera.stats.maxTempC))
                    .font(.caption.monospacedDigit().bold())
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var calibrationPanel: some View {
        VStack(spacing: 10) {
            HStack {
                Text("雙鏡頭對齊校正（已自動記憶）")
                    .font(.subheadline.bold())
                Spacer()
                Button("重設") { alignment.reset() }
                    .font(.caption.bold())
                    .foregroundColor(.orange)
            }

            HStack(spacing: 16) {
                sliderRow("實景縮放", value: $alignment.visibleScale, range: 0.8...4.5, fmt: "%.2f×")
                sliderRow("X 偏移", value: $alignment.offsetX, range: -300...300, fmt: "%.0f")
                sliderRow("Y 偏移", value: $alignment.offsetY, range: -300...300, fmt: "%.0f")
            }

            HStack(spacing: 16) {
                if camera.fusionMode == .msx {
                    sliderRow("輪廓強度", value: $alignment.edgeIntensity, range: 1...15, fmt: "%.1f")
                    sliderRow("輪廓透明度", value: $alignment.edgeOpacity, range: 0.1...1.0, fmt: "%.0%%", percent: true)
                } else {
                    sliderRow("融合透明度", value: $alignment.blendOpacity, range: 0...1, fmt: "%.0%%", percent: true)
                }

                HStack(spacing: 8) {
                    Button {
                        alignment.thermalRotation = (alignment.thermalRotation + 90) % 360
                    } label: {
                        Label("\(alignment.thermalRotation)°", systemImage: "rotate.right")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.bordered)

                    Toggle("鏡像", isOn: $alignment.mirrorThermal)
                        .toggleStyle(.button)
                        .font(.caption.bold())
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, fmt: String, percent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption2).foregroundColor(.gray)
                Spacer()
                Text(String(format: fmt, percent ? value.wrappedValue * 100 : value.wrappedValue))
                    .font(.caption2.monospacedDigit())
            }
            Slider(value: value, in: range)
                .tint(.orange)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            // Fusion Modes
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FusionMode.allCases) { m in
                        Button {
                            camera.fusionMode = m
                        } label: {
                            Label(m.rawValue, systemImage: m.icon)
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(camera.fusionMode == m ? Color.orange : Color.white.opacity(0.12), in: Capsule())
                                .foregroundColor(camera.fusionMode == m ? .black : .white)
                        }
                    }
                }
            }

            // Palette Menu
            Menu {
                ForEach(ThermalPalette.allCases) { p in
                    Button {
                        camera.palette = p
                    } label: {
                        HStack {
                            Text(p.rawValue)
                            if camera.palette == p { Image(systemName: "checkmark") }
                        }
                    }
                }
            } label: {
                Label(camera.palette.rawValue, systemImage: "paintpalette.fill")
                    .font(.caption.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.15), in: Capsule())
            }

            // Torch toggle (for dark-room MSX visible edges)
            if camera.isTorchAvailable {
                Button {
                    camera.toggleTorch()
                } label: {
                    Image(systemName: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        .font(.body.bold())
                        .padding(9)
                        .background(camera.isTorchOn ? Color.yellow : Color.white.opacity(0.15), in: Circle())
                        .foregroundColor(camera.isTorchOn ? .black : .white)
                }
            }

            // Freeze-frame toggle
            Button {
                camera.toggleFreeze()
            } label: {
                Image(systemName: camera.isFrozen ? "play.fill" : "snowflake")
                    .font(.body.bold())
                    .padding(9)
                    .background(camera.isFrozen ? Color.orange : Color.white.opacity(0.15), in: Circle())
                    .foregroundColor(camera.isFrozen ? .black : .white)
            }

            // Calibration Toggle
            Button {
                withAnimation { showCalibration.toggle() }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.body.bold())
                    .padding(9)
                    .background(showCalibration ? Color.orange : Color.white.opacity(0.15), in: Circle())
                    .foregroundColor(showCalibration ? .black : .white)
            }

            // Capture Button
            Button(action: saveSnapshot) {
                Image(systemName: "camera.circle.fill")
                    .font(.system(size: 38))
                    .foregroundColor(.white)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private var diagnosticsSheet: some View {
        NavigationStack {
            List {
                Section("鏡頭與模式設定") {
                    Toggle("啟用雙鏡頭融合（外接熱像 + iPad 後鏡）", isOn: $alignment.preferMultiCam)
                        .onChange(of: alignment.preferMultiCam) { _, _ in
                            camera.reconfigureManually(resetMultiCamFallback: true)
                        }
                    Toggle("拍照時保留準星、溫度標記與色階條", isOn: $alignment.burnInHUD)
                    Button("重新偵測並重啟鏡頭") {
                        camera.reconfigureManually(resetMultiCamFallback: true)
                    }
                    .foregroundColor(.orange)
                }

                if let err = camera.diagnostics.lastError {
                    Section("最近提示 / 降級原因") {
                        Text(err)
                            .font(.footnote)
                            .foregroundColor(.yellow)
                    }
                }

                Section("即時串流診斷（v1.1.0）") {
                    diagRow("外接裝置", camera.diagnostics.externalName)
                    diagRow("目前 Session", camera.diagnostics.sessionMode)
                    diagRow("熱像解析度", camera.diagnostics.thermalResolution)
                    diagRow("熱像像素格式 (FourCC)", camera.diagnostics.thermalPixelFormat)
                    diagRow("iPad 後鏡解析度", camera.diagnostics.visibleResolution)
                    diagRow("畫面更新率", String(format: "%.1f fps", camera.diagnostics.fps))
                    diagRow("測溫數據（雙倍高度）", camera.stats.hasRadiometricData ? "已啟用 (°C)" : "未偵測到（純影像模式）")
                    diagRow("iPad 支援 MultiCam", camera.diagnostics.isMultiCamHardwareSupported ? "是" : "否")
                    diagRow("系統 MultiCam 組合", camera.diagnostics.multiCamSetsSummary)
                    if camera.diagnostics.hardwareCost > 0 {
                        diagRow("硬體負載 (Cost)", String(format: "%.2f / 1.00", camera.diagnostics.hardwareCost))
                    }
                }

                if !camera.diagnostics.externalFormats.isEmpty {
                    Section("外接裝置回報的所有 UVC 格式") {
                        ForEach(camera.diagnostics.externalFormats, id: \.self) { fmt in
                            Text(fmt)
                                .font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("鏡頭診斷與設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showDiagnostics = false }
                }
            }
        }
    }

    private func diagRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
        }
    }

    private func saveSnapshot() {
        guard let base = camera.compositeImage else { return }
        let finalImg: UIImage
        if alignment.burnInHUD {
            finalImg = ThermalProcessor.renderSnapshotWithHUD(
                baseImage: base,
                stats: camera.stats,
                tapPoint: camera.tapPoint,
                palette: camera.palette,
                mode: camera.fusionMode
            )
        } else {
            finalImg = base
        }

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                showToast("請允許相簿寫入權限")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: finalImg)
            }) { ok, _ in
                showToast(ok ? "已儲存融合照片至相簿" : "儲存失敗")
            }
        }
    }

    private func showToast(_ text: String) {
        DispatchQueue.main.async {
            withAnimation { saveToast = text }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                withAnimation { saveToast = nil }
            }
        }
    }
}
