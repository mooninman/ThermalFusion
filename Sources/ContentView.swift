import Photos
import SwiftUI

struct ContentView: View {
    @StateObject private var alignment: AlignmentSettings
    @StateObject private var camera: DualCameraManager

    @State private var showCalibration = false
    @State private var showDiagnostics = false
    @State private var saveToast: String? = nil

    // Direct touch drag/pinch alignment state while calibration drawer is open
    @State private var dragStartOffset: CGSize? = nil
    @State private var pinchStartScale: Double? = nil

    init() {
        let align = AlignmentSettings()
        _alignment = StateObject(wrappedValue: align)
        _camera = StateObject(wrappedValue: DualCameraManager(alignment: align))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Main Live Fused View (full unobstructed screen with exact 4:3 coordinate mapping)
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
                                    guard !showCalibration else { return }
                                    let nx = min(max(0, value.location.x / max(1, fit.width)), 1)
                                    let ny = min(max(0, value.location.y / max(1, fit.height)), 1)
                                    camera.tapPoint = CGPoint(x: nx, y: ny)
                                }
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 6)
                                    .onChanged { value in
                                        guard showCalibration else { return }
                                        if dragStartOffset == nil {
                                            dragStartOffset = CGSize(width: alignment.offsetX, height: alignment.offsetY)
                                        }
                                        if let start = dragStartOffset {
                                            let factor = 1280.0 / max(1.0, Double(fit.width))
                                            alignment.offsetX = min(max(-900, start.width + Double(value.translation.width) * factor), 900)
                                            alignment.offsetY = min(max(-900, start.height + Double(value.translation.height) * factor), 900)
                                        }
                                    }
                                    .onEnded { _ in dragStartOffset = nil }
                            )
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .onChanged { mag in
                                        guard showCalibration else { return }
                                        if pinchStartScale == nil {
                                            pinchStartScale = alignment.visibleScale
                                        }
                                        if let start = pinchStartScale {
                                            alignment.visibleScale = min(max(0.5, start * Double(mag)), 6.0)
                                        }
                                    }
                                    .onEnded { _ in pinchStartScale = nil }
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

            // Top & Bottom Floating HUD (no side bar compressing the thermal image)
            VStack(spacing: 6) {
                topBar

                if alignment.focusAssistEnabled && camera.compositeImage != nil {
                    focusAssistBar
                }

                if camera.isFrozen {
                    Text("已定格檢視（可點擊畫面測溫、切換色盤或拍照）")
                        .font(.caption.bold())
                        .foregroundColor(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.orange, in: Capsule())
                }

                Spacer()

                if showCalibration {
                    calibrationPanel
                        .padding(.horizontal, 16)
                        .padding(.bottom, 4)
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
                        .padding(.top, 95)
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

    // MARK: - Live Center / MAX / MIN / Tap Overlay

    @ViewBuilder
    private func temperatureOverlay(in size: CGSize) -> some View {
        ZStack {
            // Center crosshair (always shown)
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(.white.opacity(0.9))
                .shadow(color: .black.opacity(0.8), radius: 2)
                .position(x: size.width / 2, y: size.height / 2)

            if camera.stats.hasLiveTracking && camera.fusionMode != .visibleOnly {
                // Center temperature / heat readout
                Text(camera.stats.formatValue(camera.stats.centerTempC))
                    .font(.caption.monospacedDigit().bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .foregroundColor(.white)
                    .position(x: size.width / 2, y: size.height / 2 - 22)

                // Highest point (Red)
                markerView(
                    point: camera.stats.maxPoint,
                    size: size,
                    color: .red,
                    label: "MAX " + camera.stats.formatValue(camera.stats.maxTempC)
                )

                // Lowest point (Cyan)
                markerView(
                    point: camera.stats.minPoint,
                    size: size,
                    color: .cyan,
                    label: "MIN " + camera.stats.formatValue(camera.stats.minTempC)
                )

                // User Tap Spot (Yellow)
                if let tap = camera.tapPoint, let spotC = camera.stats.spotTempC {
                    markerView(
                        point: tap,
                        size: size,
                        color: .yellow,
                        label: camera.stats.formatValue(spotC)
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func markerView(point: CGPoint, size: CGSize, color: Color, label: String) -> some View {
        let px = min(max(36, point.x * size.width), max(36, size.width - 36))
        let py = min(max(22, point.y * size.height), max(22, size.height - 22))
        return VStack(spacing: 2) {
            Circle()
                .stroke(color, lineWidth: 2)
                .frame(width: 14, height: 14)
                .shadow(color: .black.opacity(0.8), radius: 1.5)
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                .foregroundColor(color)
        }
        .position(x: px, y: py)
    }

    // MARK: - Top Bar (Status Pill + Horizontal Color Scale Pill — zero side compression)

    private var topBar: some View {
        HStack(spacing: 8) {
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

            Spacer(minLength: 4)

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

            // Sleek horizontal palette color legend right inside the top bar
            if camera.compositeImage != nil && camera.fusionMode != .visibleOnly {
                HStack(spacing: 7) {
                    Text(camera.stats.hasLiveTracking ? camera.stats.formatCompact(camera.stats.minTempC) : "低")
                        .font(.caption2.monospacedDigit().bold())
                        .foregroundColor(.cyan)

                    RoundedRectangle(cornerRadius: 5)
                        .fill(
                            LinearGradient(
                                stops: camera.palette.horizontalGradientStops,
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: 96, height: 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.white.opacity(0.45), lineWidth: 0.8)
                        )

                    Text(camera.stats.hasLiveTracking ? camera.stats.formatCompact(camera.stats.maxTempC) : "高")
                        .font(.caption2.monospacedDigit().bold())
                        .foregroundColor(.orange)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    // MARK: - Manual Focus Sharpness & Peak Hold Meter

    private var focusAssistBar: some View {
        let ratio = min(max(0, camera.stats.focusRatio), 1)
        let inFocus = ratio >= 0.92 && camera.stats.focusPeak > 2.0
        return HStack(spacing: 10) {
            Image(systemName: "scope")
                .font(.caption.bold())
                .foregroundColor(inFocus ? .green : .orange)
            Text("手動對焦輔助")
                .font(.caption2.bold())
                .foregroundColor(.white)

            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                    Capsule()
                        .fill(inFocus ? Color.green : Color.orange)
                        .frame(width: max(4, g.size.width * ratio))
                    // Peak target marker at 95%
                    Rectangle()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: 2)
                        .offset(x: max(0, g.size.width * 0.95 - 1))
                }
            }
            .frame(width: 130, height: 8)

            Text(inFocus ? String(format: "%.0f%% ✓ 合焦", ratio * 100) : String(format: "%.0f%%", ratio * 100))
                .font(.caption2.monospacedDigit().bold())
                .foregroundColor(inFocus ? .green : .white)
                .frame(minWidth: 66, alignment: .leading)

            Button("重設峰值") {
                camera.resetFocusPeak()
            }
            .font(.caption2.bold())
            .foregroundColor(.orange)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    // MARK: - Calibration Panel (Expanded ±900 offset + 0.5x~6.0x zoom + DDE Sharpening + Touch Drag)

    private var calibrationPanel: some View {
        VStack(spacing: 10) {
            HStack {
                Text("雙鏡頭對齊與畫質增強（可直接單指拖動／雙指縮放對齊）")
                    .font(.caption.bold())
                Spacer()
                Button("重設") { alignment.reset() }
                    .font(.caption.bold())
                    .foregroundColor(.orange)
            }

            HStack(spacing: 14) {
                sliderRow("實景縮放", value: $alignment.visibleScale, range: 0.5...6.0, fmt: "%.2f×")
                sliderRow("X 偏移", value: $alignment.offsetX, range: -900...900, fmt: "%.0f")
                sliderRow("Y 偏移", value: $alignment.offsetY, range: -900...900, fmt: "%.0f")
            }

            HStack(spacing: 14) {
                sliderRow("插值銳化 (DDE)", value: $alignment.sharpenLevel, range: 0.0...2.0, fmt: "%.2f")
                if camera.fusionMode == .msx {
                    sliderRow("輪廓強度", value: $alignment.edgeIntensity, range: 1...15, fmt: "%.1f")
                    sliderRow("輪廓透明", value: $alignment.edgeOpacity, range: 0.1...1.0, fmt: "%.0%%", percent: true)
                } else {
                    sliderRow("融合透明度", value: $alignment.blendOpacity, range: 0...1, fmt: "%.0%%", percent: true)
                }

                HStack(spacing: 6) {
                    Button {
                        alignment.thermalRotation = (alignment.thermalRotation + 90) % 360
                    } label: {
                        Label("\(alignment.thermalRotation)°", systemImage: "rotate.right")
                            .font(.caption2.bold())
                    }
                    .buttonStyle(.bordered)

                    Toggle("鏡像", isOn: $alignment.mirrorThermal)
                        .toggleStyle(.button)
                        .font(.caption2.bold())
                }
            }
        }
        .padding(13)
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

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 8) {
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

            // Focus Peaking & Sharpness Meter Toggle
            Button {
                withAnimation {
                    alignment.focusAssistEnabled.toggle()
                    if alignment.focusAssistEnabled {
                        camera.resetFocusPeak()
                    }
                }
            } label: {
                Image(systemName: "scope")
                    .font(.body.bold())
                    .padding(9)
                    .background(alignment.focusAssistEnabled ? Color.green : Color.white.opacity(0.15), in: Circle())
                    .foregroundColor(alignment.focusAssistEnabled ? .black : .white)
            }

            // Torch toggle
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

    // MARK: - Diagnostics & Calibration Sheet

    private var diagnosticsSheet: some View {
        NavigationStack {
            List {
                Section("鏡頭與模式設定") {
                    Toggle("啟用雙鏡頭融合（外接熱像 + iPad 後鏡）", isOn: $alignment.preferMultiCam)
                        .onChange(of: alignment.preferMultiCam) { _, _ in
                            camera.reconfigureManually(resetMultiCamFallback: true)
                        }
                    Toggle("拍照時保留準星、測溫標記與色階條", isOn: $alignment.burnInHUD)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("溫度偏差微調（XTherm 校準）")
                            Spacer()
                            Text(String(format: "%+.1f°C", alignment.tempOffsetC))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.orange)
                        }
                        Slider(value: $alignment.tempOffsetC, in: -15...15, step: 0.5)
                            .tint(.orange)
                    }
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

                Section("即時串流與測溫診斷（InfiRay v1.2.0）") {
                    diagRow("外接裝置", camera.diagnostics.externalName)
                    diagRow("目前 Session", camera.diagnostics.sessionMode)
                    diagRow("熱像解析度", camera.diagnostics.thermalResolution)
                    diagRow("熱像像素格式 (FourCC)", camera.diagnostics.thermalPixelFormat)
                    diagRow("iPad 後鏡解析度", camera.diagnostics.visibleResolution)
                    diagRow("畫面更新率", String(format: "%.1f fps", camera.diagnostics.fps))
                    diagRow("測溫模式", camera.stats.hasRadiometricData ? "真實攝氏測溫 (°C)" : "相對熱度追點 (%)")
                    diagRow("iPad 支援 MultiCam", camera.diagnostics.isMultiCamHardwareSupported ? "是" : "否")
                    diagRow("系統 MultiCam 組合", camera.diagnostics.multiCamSetsSummary)
                    if camera.diagnostics.hardwareCost > 0 {
                        diagRow("硬體負載 (Cost)", String(format: "%.2f / 1.00", camera.diagnostics.hardwareCost))
                    }
                }

                Section("測溫 Telemetry 詳情") {
                    Text(camera.diagnostics.telemetryDetail)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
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
            .navigationTitle("InfiRay 鏡頭診斷與設定")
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
