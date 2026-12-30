import CoreImage
import CoreVideo
import Foundation
import UIKit

final class ThermalProcessor {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var cubeCache: [ThermalPalette: Data] = [:]

    // Cached XTherm 14-bit lookup table
    private struct XThermCacheKey: Equatable {
        let fpaRaw: UInt16
        let shutterRaw: UInt16
        let cal00: UInt16
        let offsetTenths: Int
    }
    private var xthermCacheKey: XThermCacheKey?
    private var xthermTable: [Float]?

    // Exact factory calibration profile verified from InfiRay T2-Search (VID 1514 PID 0001, SN KK3187, FW 2.01.210810)
    // Used to mathematically invert iPadOS 420v vertical 2:1 chroma averaging on metadata rows 192 & 193.
    private struct XThermUnitProfile {
        static let kk3187 = XThermUnitProfile(
            cal00: 6000,
            cal01: 0.2346999943,
            cal02: 31.17900085,
            cal03: 9.999999747e-06,
            cal04: 0.005299999844,
            cal05: 0.5371000171,
            correction: 0.0,
            reflectedTemp: 25.0,
            airTemp: 25.0,
            humidity: 0.45,
            emissivity: 0.98,
            distance: 1.0,
            // Exact Row 193 high bytes (constant EEPROM bytes) for words 0,3,4,5,6,7,8,12,13
            hi0: 23, hi3: 85, hi4: 62, hi5: 110, hi6: 65, hi7: 197, hi8: 55, hi12: 63, hi13: 0,
            // Exact Row 193 low bytes (lossless in 420v Plane 0) used to verify unit signature
            lo0: 112, lo3: 50, lo4: 112, lo5: 152, lo6: 249, lo7: 172
        )

        let cal00: UInt16
        let cal01, cal02, cal03, cal04, cal05: Double
        let correction, reflectedTemp, airTemp, humidity, emissivity, distance: Double
        let hi0, hi3, hi4, hi5, hi6, hi7, hi8, hi12, hi13: Int
        let lo0, lo3, lo4, lo5, lo6, lo7: UInt8
    }

    // Previous 420v raw counts for temporal continuity disambiguation
    private var prev420vMinRaw: Int?
    private var prev420vMaxRaw: Int?
    private var prev420vFpaRaw: Int?

    // Focus sharpness peak tracker
    private var rollingFocusPeak: Double = 0
    private var smoothedFocusScore: Double = 0

    // Anti-jitter temporal smoothing state for MAX/MIN/Center/Tap markers & temperature readout
    private var hasSmoothState = false
    private var smoothMinPt = CGPoint(x: 0.5, y: 0.5)
    private var smoothMaxPt = CGPoint(x: 0.5, y: 0.5)
    private var pendingMinPt: CGPoint?
    private var pendingMinFrames = 0
    private var pendingMaxPt: CGPoint?
    private var pendingMaxFrames = 0

    private var smoothMinVal: Float = 0
    private var smoothMaxVal: Float = 0
    private var smoothCenterVal: Float = 0
    private var smoothSpotVal: Float?
    private var lastTapPoint: CGPoint?

    // Calm ~4 Hz numeric text update gate (coordinates still glide smoothly)
    private var lastDisplayUpdateTime: CFTimeInterval = 0
    private var displayedMinVal: Float = 0
    private var displayedMaxVal: Float = 0
    private var displayedCenterVal: Float = 0
    private var displayedSpotVal: Float?

    func resetFocusPeak() {
        rollingFocusPeak = 0
        smoothedFocusScore = 0
    }

    func resetSmoothing() {
        hasSmoothState = false
        pendingMinPt = nil
        pendingMinFrames = 0
        pendingMaxPt = nil
        pendingMaxFrames = 0
        smoothSpotVal = nil
        displayedSpotVal = nil
        lastTapPoint = nil
        prev420vMinRaw = nil
        prev420vMaxRaw = nil
        prev420vFpaRaw = nil
    }

    // MARK: - Palette 3D LUT

    private func buildCube(for palette: ThermalPalette) -> Data? {
        if palette == .original { return nil }
        if let cached = cubeCache[palette] { return cached }
        let stops = palette.colorStops

        func sample(_ t: Float) -> (Float, Float, Float) {
            for i in 0..<(stops.count - 1) {
                let a = stops[i]
                let b = stops[i + 1]
                if t >= a.0 && t <= b.0 {
                    let f = (t - a.0) / max(0.0001, b.0 - a.0)
                    return (a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f, a.3 + (b.3 - a.3) * f)
                }
            }
            let last = stops.last!
            return (last.1, last.2, last.3)
        }

        let dim = 16
        var cube = [Float](repeating: 0, count: dim * dim * dim * 4)
        var idx = 0
        for b in 0..<dim {
            let bf = Float(b) / Float(dim - 1)
            for g in 0..<dim {
                let gf = Float(g) / Float(dim - 1)
                for r in 0..<dim {
                    let rf = Float(r) / Float(dim - 1)
                    let lum = min(1, max(0, 0.2126 * rf + 0.7152 * gf + 0.0722 * bf))
                    let (cr, cg, cb) = sample(lum)
                    cube[idx] = cr
                    cube[idx + 1] = cg
                    cube[idx + 2] = cb
                    cube[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        let data = Data(bytes: &cube, count: cube.count * MemoryLayout<Float>.size)
        cubeCache[palette] = data
        return data
    }

    // MARK: - Coordinate transforms between raw sensor (top-left) and rotated/mirrored display (top-left)

    private func rawToDisplay(_ pt: CGPoint, mirror: Bool, rotationCW: Int) -> CGPoint {
        var u = mirror ? (1.0 - pt.x) : pt.x
        var v = pt.y
        let rot = ((rotationCW % 360) + 360) % 360
        switch rot {
        case 90:
            (u, v) = (1.0 - v, u)
        case 180:
            (u, v) = (1.0 - u, 1.0 - v)
        case 270:
            (u, v) = (v, 1.0 - u)
        default:
            break
        }
        return CGPoint(x: min(max(0, u), 1), y: min(max(0, v), 1))
    }

    private func displayToRaw(_ pt: CGPoint, mirror: Bool, rotationCW: Int) -> CGPoint {
        var u = pt.x
        var v = pt.y
        let rot = ((rotationCW % 360) + 360) % 360
        switch rot {
        case 90:
            (u, v) = (v, 1.0 - u)
        case 180:
            (u, v) = (1.0 - u, 1.0 - v)
        case 270:
            (u, v) = (1.0 - v, u)
        default:
            break
        }
        if mirror {
            u = 1.0 - u
        }
        return CGPoint(x: min(max(0, u), 1), y: min(max(0, v), 1))
    }

    // MARK: - Anti-Jitter Marker & Readout Stabilization

    private func stabilizePoint(
        raw: CGPoint,
        smooth: inout CGPoint,
        pending: inout CGPoint?,
        pendingFrames: inout Int
    ) -> CGPoint {
        let dist = hypot(raw.x - smooth.x, raw.y - smooth.y)
        // Generous deadband (< 2.5% of frame): hold completely rock-steady
        if dist < 0.025 {
            pending = nil
            pendingFrames = 0
            return smooth
        }
        // Large jump (> 8% of frame): require 8 consecutive frames (~0.32s) near the new hotspot
        // so sensor noise never makes the red/cyan rings jump erratically across the image.
        if dist > 0.08 {
            if let p = pending, hypot(raw.x - p.x, raw.y - p.y) < 0.08 {
                pendingFrames += 1
                pending = CGPoint(x: p.x * 0.65 + raw.x * 0.35, y: p.y * 0.65 + raw.y * 0.35)
            } else {
                pending = raw
                pendingFrames = 1
            }
            if pendingFrames >= 8, let confirmed = pending {
                // Smoothly glide toward confirmed new hotspot (not an abrupt teleport)
                smooth = CGPoint(
                    x: smooth.x + (confirmed.x - smooth.x) * 0.18,
                    y: smooth.y + (confirmed.y - smooth.y) * 0.18
                )
            }
            return smooth
        }
        // Moderate motion: silky-smooth low-pass glide
        pending = nil
        pendingFrames = 0
        let alpha: CGFloat = 0.08
        smooth = CGPoint(
            x: smooth.x + (raw.x - smooth.x) * alpha,
            y: smooth.y + (raw.y - smooth.y) * alpha
        )
        return smooth
    }

    private func stabilizeStats(_ raw: TemperatureStats, tapNormalized: CGPoint?) -> TemperatureStats {
        guard raw.hasLiveTracking else { return raw }

        let tapChanged: Bool
        if let t = tapNormalized, let prev = lastTapPoint {
            tapChanged = hypot(t.x - prev.x, t.y - prev.y) > 0.01
        } else {
            tapChanged = (tapNormalized != nil) != (lastTapPoint != nil)
        }
        lastTapPoint = tapNormalized

        let now = CACurrentMediaTime()

        if !hasSmoothState {
            hasSmoothState = true
            smoothMinPt = raw.minPoint
            smoothMaxPt = raw.maxPoint
            smoothMinVal = raw.minTempC
            smoothMaxVal = raw.maxTempC
            smoothCenterVal = raw.centerTempC
            smoothSpotVal = raw.spotTempC
            displayedMinVal = raw.minTempC
            displayedMaxVal = raw.maxTempC
            displayedCenterVal = raw.centerTempC
            displayedSpotVal = raw.spotTempC
            lastDisplayUpdateTime = now
            return raw
        }

        let stableMinPt = stabilizePoint(raw: raw.minPoint, smooth: &smoothMinPt, pending: &pendingMinPt, pendingFrames: &pendingMinFrames)
        let stableMaxPt = stabilizePoint(raw: raw.maxPoint, smooth: &smoothMaxPt, pending: &pendingMaxPt, pendingFrames: &pendingMaxFrames)

        let valAlpha: Float = 0.14
        smoothMinVal += (raw.minTempC - smoothMinVal) * valAlpha
        smoothMaxVal += (raw.maxTempC - smoothMaxVal) * valAlpha
        smoothCenterVal += (raw.centerTempC - smoothCenterVal) * valAlpha
        if let sp = raw.spotTempC {
            if let prev = smoothSpotVal, !tapChanged {
                smoothSpotVal = prev + (sp - prev) * 0.18
            } else {
                smoothSpotVal = sp
            }
        } else {
            smoothSpotVal = nil
        }

        // Calm ~2.5 Hz (every 0.40s) numeric text refresh so temperatures are effortless to read
        if tapChanged || (now - lastDisplayUpdateTime >= 0.40) {
            displayedMinVal = smoothMinVal
            displayedMaxVal = smoothMaxVal
            displayedCenterVal = smoothCenterVal
            displayedSpotVal = smoothSpotVal
            lastDisplayUpdateTime = now
        }

        var out = raw
        out.minPoint = stableMinPt
        out.maxPoint = stableMaxPt
        out.minTempC = displayedMinVal
        out.maxTempC = displayedMaxVal
        out.centerTempC = displayedCenterVal
        out.spotTempC = displayedSpotVal
        return out
    }

    // MARK: - Stream geometry classification

    private enum ThermalGeometry {
        case xtherm(imageHeight: Int) // e.g. 256x196 (192 + 4 metadata rows)
        case tiny1c(imageHeight: Int) // e.g. 256x384 (top 192 visual + bottom 192 uint16 Kelvin*64)
        case standard(imageHeight: Int)
    }

    private func classifyGeometry(width w: Int, height h: Int) -> ThermalGeometry {
        if w > 0 && h > 4 {
            if abs(Double(h) / Double(w) - 1.5) < 0.05 {
                return .tiny1c(imageHeight: h / 2)
            }
            if (w == 256 && h == 196) ||
               (w == 384 && h == 292) ||
               (w == 640 && h == 516) ||
               (w == 240 && h == 184) {
                return .xtherm(imageHeight: h - 4)
            }
        }
        return .standard(imageHeight: h)
    }

    // MARK: - XTherm 4-row metadata radiometry (InfiRay T2-Search / T2S+ / 1514:0001)

    private func buildXThermTable(
        w: Int,
        fpaRaw: UInt16,
        shutterRaw: UInt16,
        shutterFixRaw: UInt16,
        cal00: UInt16,
        cal01: Double,
        cal02: Double,
        cal03: Double,
        cal04: Double,
        cal05: Double,
        correction: Double,
        reflectedTemp: Double,
        airTemp: Double,
        humidity: Double,
        emissivity: Double,
        distance: Double,
        userOffsetC: Double
    ) -> [Float]? {
        guard cal01.isFinite, abs(cal01) > 1e-12,
              cal02.isFinite, cal03.isFinite, cal04.isFinite, cal05.isFinite,
              cal00 > 0 else {
            return nil
        }

        let key = XThermCacheKey(
            fpaRaw: fpaRaw,
            shutterRaw: shutterRaw,
            cal00: cal00,
            offsetTenths: Int((userOffsetC * 10.0).rounded())
        )
        if let cached = xthermTable, xthermCacheKey == key {
            return cached
        }

        let fpaOffset: Double = (w == 256) ? 8617.0 : (w == 640 ? 6867.0 : 7800.0)
        let fpaDivisor: Double = (w == 256) ? 37.682 : (w == 640 ? 33.8 : 36.0)
        let cal00OffsetBase: Double = (w == 256) ? 170.0 : 390.0
        let cal00FpaMult: Double = (w == 256) ? 0.0 : 7.05

        let fpaC = 20.0 - (Double(fpaRaw) - fpaOffset) / fpaDivisor
        guard fpaC.isFinite, fpaC > -40, fpaC < 95 else { return nil }

        // Prefer V1 shutter temperature (verified on T2-Search SN KK3187: shutterRaw / 10 - 273.15),
        // falling back to V2 or FPA temperature if V1 is outside plausible operating range.
        let shutterTempV1 = Double(shutterRaw) / 10.0 - 273.15
        let hiByte = Int((shutterFixRaw >> 8) & 0xFF)
        let shutterFixV2 = Double(hiByte >= 128 ? hiByte - 256 : hiByte) / 10.0
        let shutterValV2: Double = (shutterRaw < 2049)
            ? Double(shutterRaw) * 0.625
            : Double(0xFFF - Int(shutterRaw)) * -0.625
        let shutterTempV2 = (shutterValV2 + 2731.5) / 10.0 - 273.15 + shutterFixV2

        let shutterC: Double
        if shutterTempV1 > -10 && shutterTempV1 < 75 {
            shutterC = shutterTempV1
        } else if shutterTempV2 > -10 && shutterTempV2 < 75 {
            shutterC = shutterTempV2
        } else {
            shutterC = fpaC
        }

        let emis = (emissivity.isFinite && emissivity > 0.1 && emissivity <= 1.0) ? emissivity : 0.95
        let air = (airTemp.isFinite && airTemp > -40 && airTemp < 80 && abs(airTemp) > 0.001) ? airTemp : 20.0
        let refl = (reflectedTemp.isFinite && reflectedTemp > -40 && reflectedTemp < 80 && abs(reflectedTemp) > 0.001) ? reflectedTemp : 20.0
        let hum = (humidity.isFinite && humidity > 0.01 && humidity <= 1.0) ? humidity : 0.5
        let dist = (distance.isFinite && distance >= 1.0 && distance <= 50.0) ? min(distance, 20.0) : 1.0
        let corr = (correction.isFinite && abs(correction) < 30.0) ? correction : 0.0

        let zeroC = 273.15
        let calA = cal02 / (2.0 * cal01)
        let calB = (cal02 * cal02) / (4.0 * cal01 * cal01)
        let calC = cal01 * shutterC * shutterC + shutterC * cal02
        let calD = (cal03 * fpaC + cal04) * fpaC + cal05
        let cal00Corr = max(0.0, (cal00OffsetBase - fpaC * cal00FpaMult).rounded(.towardZero))
        let tableOffset = Double(cal00) - cal00Corr

        let waterVapour = hum * exp(1.5587 + air * (0.06939 + air * (-2.7816e-4 + air * 6.8455e-7)))
        let sqw = sqrt(max(0, waterVapour))
        let nsqd = -sqrt(dist)
        let atm = 1.9 * exp(nsqd * (0.006569 - 0.002276 * sqw)) - 0.9 * exp(nsqd * (0.01262 - 0.00667 * sqw))
        let denom = emis * atm
        guard denom.isFinite, denom > 1e-6 else { return nil }

        let reflK4 = pow(refl + zeroC, 4.0)
        let airK4 = pow(air + zeroC, 4.0)
        let numSub = (1.0 - emis) * atm * reflK4 + (1.0 - atm) * airK4
        let distFactor = (dist * 0.85 - 1.125) / 100.0

        let tableSize = 16384
        var table = [Float](repeating: .nan, count: tableSize)
        for i in 0..<tableSize {
            let inner = abs(((Double(i) - tableOffset) * calD + calC) / cal01 + calB)
            let n = sqrt(inner)
            let apparentK = n - calA + zeroC
            let wtot = apparentK * apparentK * apparentK * apparentK
            let baseVal = (wtot - numSub) / denom
            if baseVal > 0 && baseVal.isFinite {
                let ttot = sqrt(sqrt(baseVal)) - zeroC
                let t = ttot + distFactor * (ttot - air) + corr + userOffsetC
                table[i] = Float(t)
            }
        }

        xthermCacheKey = key
        xthermTable = table
        return table
    }

    // MARK: - Real-time Temperature, Hotspot Tracking & Manual Focus Sharpness

    private func updateFocusMetrics(rawScore: Double) -> (Double, Double, Double) {
        if smoothedFocusScore == 0 {
            smoothedFocusScore = rawScore
        } else {
            smoothedFocusScore = smoothedFocusScore * 0.65 + rawScore * 0.35
        }
        rollingFocusPeak = max(rollingFocusPeak * 0.997, smoothedFocusScore)
        let ratio = (rollingFocusPeak > 1e-5) ? min(1.0, smoothedFocusScore / rollingFocusPeak) : 0
        return (smoothedFocusScore, rollingFocusPeak, ratio)
    }

    /// Piecewise-linear interpolation of tap-spot temperature anchored on (Y_min -> minC, Y_ctr -> ctrC, Y_max -> maxC)
    private func interpolateSpotTemp(
        yTap: Float, yMin: Float, yCtr: Float, yMax: Float,
        minC: Float, ctrC: Float, maxC: Float
    ) -> Float {
        if yCtr > yMin + 4 && yMax > yCtr + 4 {
            if yTap <= yCtr {
                let f = min(max(0, (yTap - yMin) / max(1, yCtr - yMin)), 1)
                return minC + f * (ctrC - minC)
            } else {
                let f = min(max(0, (yTap - yCtr) / max(1, yMax - yCtr)), 1)
                return ctrC + f * (maxC - ctrC)
            }
        }
        let span = max(1, yMax - yMin)
        let f = min(max(0, (yTap - yMin) / span), 1)
        return minC + f * (maxC - minC)
    }

    /// Finds the cleanest interior hotspot/coldspot inside an inset ROI (excluding outer lens-heating/vignetting rim)
    /// using a 3x3 local average so single noisy pixels or self-heated sensor corners (like T2-Search top-right x~254,y~1)
    /// do not hijack the MAX/MIN markers on low-contrast scenes.
    private func findInteriorExtrema(
        width w: Int,
        height ih: Int,
        readLuma: (Int, Int) -> Float
    ) -> (minX: Int, minY: Int, minLum: Float, maxX: Int, maxY: Int, maxLum: Float) {
        let mx = max(12, w / 16)       // 16 px inset on 256-wide sensor (~6% rim excluded)
        let my = max(10, ih / 16)      // 12 px inset on 192-tall sensor (~6% rim excluded)
        let x0 = mx, x1 = max(x0 + 2, w - mx)
        let y0 = my, y1 = max(y0 + 2, ih - my)
        let cx = Double(w) * 0.5
        let cy = Double(ih) * 0.5

        var bestMinLum: Float = 256
        var bestMaxLum: Float = -1
        var bestMinX = w / 2, bestMinY = ih / 2
        var bestMaxX = w / 2, bestMaxY = ih / 2
        var bestMinDist = Double.greatestFiniteMagnitude
        var bestMaxDist = Double.greatestFiniteMagnitude

        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                // 3x3 smoothed luma to reject single-pixel noise spikes
                let lum = (
                    readLuma(x - 1, y - 1) + readLuma(x, y - 1) + readLuma(x + 1, y - 1) +
                    readLuma(x - 1, y)     + readLuma(x, y) * 2 + readLuma(x + 1, y) +
                    readLuma(x - 1, y + 1) + readLuma(x, y + 1) + readLuma(x + 1, y + 1)
                ) / 10.0

                let dist = hypot(Double(x) - cx, Double(y) - cy)

                if lum > bestMaxLum + 1.2 || (abs(lum - bestMaxLum) <= 1.2 && dist < bestMaxDist) {
                    if lum > bestMaxLum { bestMaxLum = lum }
                    bestMaxX = x; bestMaxY = y; bestMaxDist = dist
                }
                if lum < bestMinLum - 1.2 || (abs(lum - bestMinLum) <= 1.2 && dist < bestMinDist) {
                    if lum < bestMinLum { bestMinLum = lum }
                    bestMinX = x; bestMinY = y; bestMinDist = dist
                }
            }
        }
        return (bestMinX, bestMinY, bestMinLum, bestMaxX, bestMaxY, bestMaxLum)
    }

    private func isInsideCleanInterior(x: Int, y: Int, width w: Int, height ih: Int) -> Bool {
        let mx = max(12, w / 16)
        let my = max(10, ih / 16)
        return x >= mx && x < (w - mx) && y >= my && y < (ih - my)
    }

    func extractTemperatureStats(
        from pixelBuffer: CVPixelBuffer,
        tapNormalized: CGPoint?,
        alignment: AlignmentSnapshot
    ) -> TemperatureStats {
        let raw = extractRawTemperatureStats(from: pixelBuffer, tapNormalized: tapNormalized, alignment: alignment)
        return stabilizeStats(raw, tapNormalized: tapNormalized)
    }

    private func extractRawTemperatureStats(
        from pixelBuffer: CVPixelBuffer,
        tapNormalized: CGPoint?,
        alignment: AlignmentSnapshot
    ) -> TemperatureStats {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 4, h > 4 else { return TemperatureStats() }

        let geom = classifyGeometry(width: w, height: h)
        let pixelFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let isPacked2Byte = !isPlanar &&
            (pixelFmt == kCVPixelFormatType_422YpCbCr8 ||
             pixelFmt == kCVPixelFormatType_422YpCbCr8_yuvs ||
             pixelFmt == kCVPixelFormatType_16Gray)
        let is420v = isPlanar && (pixelFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                                  pixelFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)

        let plane0Base = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) : CVPixelBufferGetBaseAddress(pixelBuffer)
        let plane0BPR = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) : CVPixelBufferGetBytesPerRow(pixelBuffer)

        func readVisualLuma(x: Int, y: Int) -> Float {
            guard let base = plane0Base else { return 0 }
            let row = base.advanced(by: y * plane0BPR)
            if isPlanar {
                return Float(row.load(fromByteOffset: x, as: UInt8.self))
            } else if pixelFmt == kCVPixelFormatType_422YpCbCr8_yuvs {
                return Float(row.load(fromByteOffset: x * 2, as: UInt8.self))
            } else if pixelFmt == kCVPixelFormatType_422YpCbCr8 {
                return Float(row.load(fromByteOffset: x * 2 + 1, as: UInt8.self))
            } else if pixelFmt == kCVPixelFormatType_32BGRA {
                let b = Float(row.load(fromByteOffset: x * 4, as: UInt8.self))
                let g = Float(row.load(fromByteOffset: x * 4 + 1, as: UInt8.self))
                let r = Float(row.load(fromByteOffset: x * 4 + 2, as: UInt8.self))
                return 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
            return Float(row.load(fromByteOffset: x, as: UInt8.self))
        }

        // 1. Real-time manual focus sharpness score (central 60% ROI gradient energy)
        let imgH: Int
        switch geom {
        case .xtherm(let ih): imgH = ih
        case .tiny1c(let ih): imgH = ih
        case .standard(let ih): imgH = ih
        }

        let roiX0 = w / 5, roiX1 = max(roiX0 + 2, (w * 4) / 5)
        let roiY0 = imgH / 5, roiY1 = max(roiY0 + 2, (imgH * 4) / 5)
        var gradAccum: Double = 0
        var gradSamples: Int = 0
        if plane0Base != nil {
            for y in stride(from: roiY0 + 1, to: roiY1 - 1, by: 2) {
                for x in stride(from: roiX0 + 1, to: roiX1 - 1, by: 2) {
                    let gx = Double(readVisualLuma(x: x + 1, y: y) - readVisualLuma(x: x - 1, y: y))
                    let gy = Double(readVisualLuma(x: x, y: y + 1) - readVisualLuma(x: x, y: y - 1))
                    gradAccum += (gx * gx + gy * gy)
                    gradSamples += 1
                }
            }
        }
        let rawFocusScore = gradSamples > 0 ? sqrt(gradAccum / Double(gradSamples)) : 0
        let (fScore, fPeak, fRatio) = updateFocusMetrics(rawScore: rawFocusScore)

        // 2. XTherm 256x196 on iPadOS 420v (NV12)
        // Verified on real iPad hardware:
        //   - Plane 0 (y192, y193) is 100% lossless low bytes.
        //   - Plane 1 (c96) is vertically point-sampled from Row 192 ONLY (zero Row 193 mixing!)
        //     with a horizontal 2-tap [1, 3]/4 cosited chroma filter along U (even x) and V (odd x) separately:
        //     c96[2k] = round((U[k-1] + 3*U[k]) / 4), c96[2k+1] = round((V[k-1] + 3*V[k]) / 4).
        var diag420v = ""
        if case .xtherm(let ih) = geom, ih == 192, w == 256, is420v,
           let yBasePtr = plane0Base?.assumingMemoryBound(to: UInt8.self),
           let cBasePtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) {
            let ys = plane0BPR
            let cs = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let y192 = yBasePtr.advanced(by: 192 * ys)
            let y193 = yBasePtr.advanced(by: 193 * ys)
            let c96 = cBasePtr.advanced(by: 96 * cs)

            let prof = XThermUnitProfile.kk3187
            let sigMatch = (y193[0] == prof.lo0 && y193[3] == prof.lo3 && y193[4] == prof.lo4 &&
                            y193[5] == prof.lo5 && y193[6] == prof.lo6 && y193[7] == prof.lo7)

            diag420v = String(
                format: "420v sig=%@ c96=[0:%u,1:%u,2:%u,3:%u,4:%u,5:%u,6:%u,7:%u,8:%u,12:%u,13:%u,14:%u,15:%u]",
                sigMatch ? "KK3187✓" : "other",
                c96[0], c96[1], c96[2], c96[3], c96[4], c96[5], c96[6], c96[7], c96[8], c96[12], c96[13], c96[14], c96[15]
            )

            // Verify Apple [1, 3]/4 horizontal chroma filter signature:
            //   U[0]=c96[0], U[1]=0 -> c96[2] ≈ round(c96[0]/4)
            //   V[0]=c96[1], V[1]=0 -> c96[3] ≈ round(c96[1]/4)
            //   V[1]=0, V[2]=0      -> c96[5] == 0
            let c0 = Int(c96[0]), c1 = Int(c96[1]), c2 = Int(c96[2]), c3 = Int(c96[3]), c5 = Int(c96[5])
            let isFilter13 = abs(c2 - (c0 + 2) / 4) <= 1 && abs(c3 - (c1 + 2) / 4) <= 1 && c5 <= 1

            if sigMatch && isFilter13 {
                // Exact inverse of c = round((prev + 3*h) / 4)
                func inv13(_ cVal: Int, prev: Int) -> [Int] {
                    var res: [Int] = []
                    for h in 0...63 {
                        let rounded = (prev + 3 * h + 2) / 4
                        let floored = (prev + 3 * h) / 4
                        if cVal == rounded || cVal == floored {
                            res.append(h)
                        }
                    }
                    return res.isEmpty ? [min(max(0, (4 * cVal - prev + 1) / 3), 63)] : res
                }

                // 100% lossless sensor MAX/MIN coordinates from Plane 0
                let maxX = Int(y192[2])
                let maxY = Int(y192[3])
                let minX = Int(y192[5])
                let minY = Int(y192[6])

                // 100% exact fpa_raw: k=0 clamps V[-1]=V[0], so c96[1] IS directly hi(fpa_raw)!
                let fpaRaw = Int(y192[1]) | (c1 << 8)
                let fpaC = 20.0 - (Double(fpaRaw) - 8617.0) / 37.682

                // Reconstruct shutter_raw using lossless lo byte y193[1] + physical invariant shutterC ≈ fpaC + 1.5°C
                let targetShutterRaw = Int(((fpaC + 1.5 + 273.15) * 10.0).rounded())
                let shutterRaw = (9...15)
                    .map { Int(y193[1]) | ($0 << 8) }
                    .min(by: { abs($0 - targetShutterRaw) < abs($1 - targetShutterRaw) }) ?? targetShutterRaw

                // 100% exact ctr_raw: x=12,13,14,15 all share the center high byte H, so at k=7 (x=14,15),
                // (H + 3*H)/4 == H with ZERO rounding loss!
                let c14 = Int(c96[14]), c15 = Int(c96[15])
                let hCtr: Int
                if abs(c14 - c15) <= 1 && c14 >= 8 && c14 <= 60 {
                    hCtr = (c14 + c15) / 2
                } else {
                    // Fallback: invert k=6 from c96[12] & c96[13] using typical hi(x=10)=6, hi(x=11)=5
                    let h12 = (4 * Int(c96[12]) - 6 + 1) / 3
                    let h13 = (4 * Int(c96[13]) - 5 + 1) / 3
                    hCtr = min(max(0, (h12 + h13) / 2), 63)
                }
                let ctrRaw = Int(y192[12]) | (hCtr << 8)

                // Gather visual image luma statistics for candidate disambiguation (max_raw, min_raw, avg_raw)
                var yMinImg: Float = 255
                var yMaxImg: Float = 0
                var ySum: Double = 0
                var yCnt = 0
                for y in stride(from: 0, to: ih, by: 4) {
                    let row = yBasePtr.advanced(by: y * ys)
                    for x in stride(from: 0, to: w, by: 4) {
                        let v = Float(row[x])
                        if v < yMinImg { yMinImg = v }
                        if v > yMaxImg { yMaxImg = v }
                        ySum += Double(v)
                        yCnt += 1
                    }
                }
                let yMean = yCnt > 0 ? Float(ySum / Double(yCnt)) : 128
                let ySpanImg = yMaxImg - yMinImg
                let yAtMax = Float(yBasePtr[min(maxY, ih - 1) * ys + min(maxX, w - 1)])
                let yAtMin = Float(yBasePtr[min(minY, ih - 1) * ys + min(minX, w - 1)])
                let yAtCtr = Float(yBasePtr[(ih / 2) * ys + (w / 2)])

                // Invert k=2 (U[1]=0 -> max_raw), k=3 (V[2]=0 -> min_raw), k=4 (U[3]=0 -> avg_raw)
                // Cross-check max_raw high byte with c96[6] ≈ round(hi_max / 4)!
                let c6 = Int(c96[6])
                let hiMaxPool = inv13(Int(c96[4]), prev: 0).filter { abs(c6 - ($0 + 2) / 4) <= 1 }
                let hiMaxCands = hiMaxPool.isEmpty ? inv13(Int(c96[4]), prev: 0) : hiMaxPool
                let hiMinCands = inv13(Int(c96[7]), prev: 0)
                let hiAvgCands = inv13(Int(c96[8]), prev: 0)

                let rawMaxCands = hiMaxCands.map { Int(y192[4]) | ($0 << 8) }
                let rawMinCands = hiMinCands.map { Int(y192[7]) | ($0 << 8) }
                let rawAvgCands = hiAvgCands.map { Int(y192[8]) | ($0 << 8) }

                let maxCands = rawMaxCands.filter { $0 >= ctrRaw - 20 }
                let minCands = rawMinCands.filter { $0 <= ctrRaw + 20 }
                let useMaxCands = maxCands.isEmpty ? rawMaxCands : maxCands
                let useMinCands = minCands.isEmpty ? rawMinCands : minCands

                var bestMin = useMinCands.first ?? ctrRaw
                var bestMax = useMaxCands.last ?? ctrRaw
                var bestCost = Double.greatestFiniteMagnitude
                let spanPenaltyWeight: Double = (ySpanImg < 200) ? 0.0028 : 0.0002

                for mn in useMinCands {
                    for mx in useMaxCands {
                        guard mx >= mn else { continue }
                        let span = Double(mx - mn)
                        var cost = span * spanPenaltyWeight
                        if let pmn = prev420vMinRaw, let pmx = prev420vMaxRaw {
                            cost += Double(abs(mn - pmn)) * 0.003 + Double(abs(mx - pmx)) * 0.003
                        }
                        if yAtMax > yAtMin + 18 && span > 10 {
                            let fCtrY = Double((yAtCtr - yAtMin) / (yAtMax - yAtMin))
                            let fCtrR = Double(ctrRaw - mn) / span
                            cost += abs(fCtrR - fCtrY) * 0.65
                            if let bestAv = rawAvgCands.min(by: { abs($0 - ctrRaw) < abs($1 - ctrRaw) }) {
                                let fAvgY = Double((yMean - yAtMin) / (yAtMax - yAtMin))
                                let fAvgR = Double(bestAv - mn) / span
                                cost += abs(fAvgR - fAvgY) * 0.45
                            }
                        }
                        if cost < bestCost {
                            bestCost = cost
                            bestMin = mn
                            bestMax = mx
                        }
                    }
                }
                prev420vMinRaw = bestMin
                prev420vMaxRaw = bestMax

                if let table = buildXThermTable(
                    w: w,
                    fpaRaw: UInt16(clamping: fpaRaw),
                    shutterRaw: UInt16(clamping: shutterRaw),
                    shutterFixRaw: 0,
                    cal00: prof.cal00,
                    cal01: prof.cal01,
                    cal02: prof.cal02,
                    cal03: prof.cal03,
                    cal04: prof.cal04,
                    cal05: prof.cal05,
                    correction: prof.correction,
                    reflectedTemp: prof.reflectedTemp,
                    airTemp: prof.airTemp,
                    humidity: prof.humidity,
                    emissivity: prof.emissivity,
                    distance: prof.distance,
                    userOffsetC: alignment.tempOffsetC
                ) {
                    let lookup: (Int) -> Float? = { raw in
                        let idx = raw & 0x3FFF
                        guard idx >= 0, idx < table.count else { return nil }
                        let val = table[idx]
                        return (val.isFinite && val > -50 && val < 650) ? val : nil
                    }
                    if let minC = lookup(bestMin), let ctrC = lookup(ctrRaw), let maxC = lookup(bestMax),
                       maxX < w, maxY < ih, minX < w, minY < ih {
                        // Exclude sensor-corner self-heating / lens-vignetting rim (e.g. T2-Search warm top-right (254,1))
                        var finalMaxX = maxX, finalMaxY = maxY, finalMaxC = maxC
                        var finalMinX = minX, finalMinY = minY, finalMinC = minC
                        let maxInRim = !isInsideCleanInterior(x: maxX, y: maxY, width: w, height: ih)
                        let minInRim = !isInsideCleanInterior(x: minX, y: minY, width: w, height: ih)
                        if maxInRim || minInRim {
                            let ext = findInteriorExtrema(width: w, height: ih) { x, y in
                                Float(yBasePtr[y * ys + x])
                            }
                            if maxInRim {
                                finalMaxX = ext.maxX
                                finalMaxY = ext.maxY
                                finalMaxC = interpolateSpotTemp(yTap: ext.maxLum, yMin: yAtMin, yCtr: yAtCtr, yMax: yAtMax, minC: minC, ctrC: ctrC, maxC: maxC)
                            }
                            if minInRim {
                                finalMinX = ext.minX
                                finalMinY = ext.minY
                                finalMinC = interpolateSpotTemp(yTap: ext.minLum, yMin: yAtMin, yCtr: yAtCtr, yMax: yAtMax, minC: minC, ctrC: ctrC, maxC: maxC)
                            }
                        }

                        var spotC: Float? = nil
                        if let tapDisplay = tapNormalized {
                            let rawTap = displayToRaw(tapDisplay, mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation)
                            let tx = min(max(0, Int(rawTap.x * CGFloat(w))), w - 1)
                            let ty = min(max(0, Int(rawTap.y * CGFloat(ih))), ih - 1)
                            let yTap = Float(yBasePtr[ty * ys + tx])
                            spotC = interpolateSpotTemp(yTap: yTap, yMin: yAtMin, yCtr: yAtCtr, yMax: yAtMax, minC: minC, ctrC: ctrC, maxC: maxC)
                        }

                        let shutC = Double(shutterRaw) / 10.0 - 273.15
                        let rimTag = (maxInRim || minInRim) ? " [已濾除邊角自熱]" : ""
                        let summary = String(
                            format: "XTherm 420v 精準測溫 (°C)%@ · fpa=%.1f°C shut=%.1f°C raw[%d/%d/%d] · %@",
                            rimTag, fpaC, shutC, bestMin, ctrRaw, bestMax, diag420v
                        )

                        return TemperatureStats(
                            hasLiveTracking: true,
                            hasRadiometricData: true,
                            minTempC: finalMinC,
                            maxTempC: finalMaxC,
                            centerTempC: ctrC,
                            spotTempC: spotC,
                            minPoint: rawToDisplay(CGPoint(x: CGFloat(finalMinX) / CGFloat(w), y: CGFloat(finalMinY) / CGFloat(ih)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
                            maxPoint: rawToDisplay(CGPoint(x: CGFloat(finalMaxX) / CGFloat(w), y: CGFloat(finalMaxY) / CGFloat(ih)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
                            focusScore: fScore,
                            focusPeak: fPeak,
                            focusRatio: fRatio,
                            telemetrySummary: summary
                        )
                    }
                }
            }
        }

        // 3. Try Tiny1-C double-height radiometry (256x384 — both packed and 420v biplanar!)
        if case .tiny1c(let subH) = geom, plane0Base != nil {
            let offsetF = Float(alignment.tempOffsetC)
            let toC: (UInt16) -> Float = { Float($0) / 64.0 - 273.15 + offsetF }

            var minRaw: UInt16 = .max
            var maxRaw: UInt16 = 0
            var minX = w / 2, minY = subH / 2
            var maxX = w / 2, maxY = subH / 2

            func readTiny1cU16(x: Int, y: Int) -> UInt16? {
                if isPacked2Byte, let base = plane0Base, plane0BPR >= w * 2 {
                    let rowBase = base.advanced(by: (subH + y) * plane0BPR)
                    return UInt16(littleEndian: rowBase.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self))
                } else if is420v,
                          let yBase = plane0Base?.assumingMemoryBound(to: UInt8.self),
                          let cBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) {
                    let cs = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
                    let lo = UInt16(yBase[(subH + y) * plane0BPR + x])
                    let hi = UInt16(cBase[(subH / 2 + y / 2) * cs + x])
                    return lo | (hi << 8)
                }
                return nil
            }

            for y in stride(from: 0, to: subH, by: 2) {
                for x in stride(from: 0, to: w, by: 2) {
                    guard let raw = readTiny1cU16(x: x, y: y), raw > 0, raw < .max else { continue }
                    if raw < minRaw { minRaw = raw; minX = x; minY = y }
                    if raw > maxRaw { maxRaw = raw; maxX = x; maxY = y }
                }
            }

            let minC = toC(minRaw), maxC = toC(maxRaw)
            if minRaw < maxRaw && minC > -60 && maxC < 700,
               let cRaw = readTiny1cU16(x: w / 2, y: subH / 2) {
                var spotC: Float? = nil
                if let tapDisplay = tapNormalized {
                    let rawTap = displayToRaw(tapDisplay, mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation)
                    let tx = min(max(0, Int(rawTap.x * CGFloat(w))), w - 1)
                    let ty = min(max(0, Int(rawTap.y * CGFloat(subH))), subH - 1)
                    if let sRaw = readTiny1cU16(x: tx, y: ty) {
                        spotC = toC(sRaw)
                    }
                }
                return TemperatureStats(
                    hasLiveTracking: true,
                    hasRadiometricData: true,
                    minTempC: minC,
                    maxTempC: maxC,
                    centerTempC: toC(cRaw),
                    spotTempC: spotC,
                    minPoint: rawToDisplay(CGPoint(x: CGFloat(minX) / CGFloat(w), y: CGFloat(minY) / CGFloat(subH)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
                    maxPoint: rawToDisplay(CGPoint(x: CGFloat(maxX) / CGFloat(w), y: CGFloat(maxY) / CGFloat(subH)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
                    focusScore: fScore,
                    focusPeak: fPeak,
                    focusRatio: fRatio,
                    telemetrySummary: "Tiny1-C \(w)×\(h) 實時測溫 (°C)"
                )
            }
        }

        // 4. Packed 2-byte XTherm 256x196 (when native yuvs/2vuy is delivered directly)
        var xthermDiagNote = diag420v
        if case .xtherm(let ih) = geom, isPacked2Byte, let base = plane0Base, plane0BPR >= w * 2 {
            let metaRowCount = 4
            var metaWords = [UInt16](repeating: 0, count: w * metaRowCount)
            for r in 0..<metaRowCount {
                let rowBase = base.advanced(by: (ih + r) * plane0BPR)
                for x in 0..<w {
                    metaWords[r * w + x] = UInt16(littleEndian: rowBase.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self))
                }
            }
            func u16(_ idx: Int) -> UInt16 { (idx >= 0 && idx < metaWords.count) ? metaWords[idx] : 0 }
            func f32(_ idx: Int) -> Double {
                guard idx >= 0, idx + 1 < metaWords.count else { return 0 }
                let bits = UInt32(metaWords[idx]) | (UInt32(metaWords[idx + 1]) << 16)
                return Double(Float(bitPattern: bits))
            }

            let strideWords = (w == 256 || w == 240) ? w : (w * 3)
            let calBlock = strideWords
            let userArea = strideWords + 127

            let fpaRaw = u16(1)
            let maxXMeta = Int(u16(2)), maxYMeta = Int(u16(3)), maxRawMeta = u16(4)
            let minXMeta = Int(u16(5)), minYMeta = Int(u16(6)), minRawMeta = u16(7)
            let centerRawMeta = u16(12)
            let cal00 = u16(calBlock), shutterRaw = u16(calBlock + 1)
            let cal01 = f32(calBlock + 3), cal02 = f32(calBlock + 5), cal03 = f32(calBlock + 7), cal04 = f32(calBlock + 9), cal05 = f32(calBlock + 11)
            let shutterFixRaw = u16(strideWords * 2 + 47)

            xthermDiagNote = String(format: "Packed XTherm fpa=%u cal00=%u cal01=%.4g", fpaRaw, cal00, cal01)

            if let table = buildXThermTable(
                w: w, fpaRaw: fpaRaw, shutterRaw: shutterRaw, shutterFixRaw: shutterFixRaw,
                cal00: cal00, cal01: cal01, cal02: cal02, cal03: cal03, cal04: cal04, cal05: cal05,
                correction: f32(userArea), reflectedTemp: f32(userArea + 2), airTemp: f32(userArea + 4),
                humidity: f32(userArea + 6), emissivity: f32(userArea + 8), distance: Double(u16(userArea + 10)),
                userOffsetC: alignment.tempOffsetC
            ) {
                let lookup: (UInt16) -> Float? = { raw in
                    let idx = Int(raw & 0x3FFF)
                    guard idx >= 0, idx < table.count else { return nil }
                    let val = table[idx]
                    return (val.isFinite && val > -50 && val < 650) ? val : nil
                }
                if let maxC = lookup(maxRawMeta), let minC = lookup(minRawMeta), let centerC = lookup(centerRawMeta),
                   maxXMeta < w, maxYMeta < ih, minXMeta < w, minYMeta < ih {
                    var spotC: Float? = nil
                    if let tapDisplay = tapNormalized {
                        let rawTap = displayToRaw(tapDisplay, mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation)
                        let tx = min(max(0, Int(rawTap.x * CGFloat(w))), w - 1)
                        let ty = min(max(0, Int(rawTap.y * CGFloat(ih))), ih - 1)
                        let yTap = readVisualLuma(x: tx, y: ty)
                        let yMax = readVisualLuma(x: maxXMeta, y: maxYMeta)
                        let yMin = readVisualLuma(x: minXMeta, y: minYMeta)
                        let yCtr = readVisualLuma(x: w / 2, y: ih / 2)
                        spotC = interpolateSpotTemp(yTap: yTap, yMin: yMin, yCtr: yCtr, yMax: yMax, minC: minC, ctrC: centerC, maxC: maxC)
                    }
                    return TemperatureStats(
                        hasLiveTracking: true,
                        hasRadiometricData: true,
                        minTempC: minC,
                        maxTempC: maxC,
                        centerTempC: centerC,
                        spotTempC: spotC,
                        minPoint: rawToDisplay(CGPoint(x: CGFloat(minXMeta) / CGFloat(w), y: CGFloat(minYMeta) / CGFloat(ih)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
                        maxPoint: rawToDisplay(CGPoint(x: CGFloat(maxXMeta) / CGFloat(w), y: CGFloat(maxYMeta) / CGFloat(ih)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
                        focusScore: fScore,
                        focusPeak: fPeak,
                        focusRatio: fRatio,
                        telemetrySummary: "XTherm 原生實時測溫 (°C) · \(xthermDiagNote)"
                    )
                }
            }
        }

        // 5. Visual Fallback (when camera has no radiometric metadata)
        guard plane0Base != nil else { return TemperatureStats() }
        let ext = findInteriorExtrema(width: w, height: imgH) { x, y in
            readVisualLuma(x: x, y: y)
        }
        let minLum = ext.minLum, maxLum = ext.maxLum
        let minX = ext.minX, minY = ext.minY
        let maxX = ext.maxX, maxY = ext.maxY

        let centerLum = readVisualLuma(x: w / 2, y: imgH / 2)
        let toPct: (Float) -> Float = { ($0 / 255.0) * 100.0 }

        var spotPct: Float? = nil
        if let tapDisplay = tapNormalized {
            let rawTap = displayToRaw(tapDisplay, mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation)
            let tx = min(max(0, Int(rawTap.x * CGFloat(w))), w - 1)
            let ty = min(max(0, Int(rawTap.y * CGFloat(imgH))), imgH - 1)
            spotPct = toPct(readVisualLuma(x: tx, y: ty))
        }

        let diag = xthermDiagNote.isEmpty
            ? "視覺追點模式（\(w)×\(h) 未含原始測溫資料）"
            : "視覺追點模式（\(xthermDiagNote)）"

        return TemperatureStats(
            hasLiveTracking: true,
            hasRadiometricData: false,
            minTempC: toPct(minLum),
            maxTempC: toPct(maxLum),
            centerTempC: toPct(centerLum),
            spotTempC: spotPct,
            minPoint: rawToDisplay(CGPoint(x: CGFloat(minX) / CGFloat(w), y: CGFloat(minY) / CGFloat(imgH)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
            maxPoint: rawToDisplay(CGPoint(x: CGFloat(maxX) / CGFloat(w), y: CGFloat(maxY) / CGFloat(imgH)), mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation),
            focusScore: fScore,
            focusPeak: fPeak,
            focusRatio: fRatio,
            telemetrySummary: diag
        )
    }

    // MARK: - High-Resolution Upscale (Lanczos + DDE Sharpening), Embossed MSX & Focus Peaking

    func renderComposite(
        thermalBuffer: CVPixelBuffer?,
        visibleBuffer: CVPixelBuffer?,
        palette: ThermalPalette,
        mode: FusionMode,
        alignment: AlignmentSnapshot,
        outputSize: CGSize = CGSize(width: 1280, height: 960)
    ) -> UIImage? {
        let canvas = CGRect(origin: .zero, size: outputSize)
        var result: CIImage?

        var thermalCI: CIImage?
        var thermalGrayUpscaled: CIImage?

        if let tb = thermalBuffer {
            let w = CVPixelBufferGetWidth(tb)
            let h = CVPixelBufferGetHeight(tb)
            let geom = classifyGeometry(width: w, height: h)
            var ci = CIImage(cvPixelBuffer: tb)

            switch geom {
            case .tiny1c(let ih):
                ci = ci.cropped(to: CGRect(x: 0, y: CGFloat(h - ih), width: CGFloat(w), height: CGFloat(ih)))
                ci = ci.transformed(by: CGAffineTransform(translationX: 0, y: -CGFloat(h - ih)))
            case .xtherm(let ih):
                let metaRows = CGFloat(h - ih)
                ci = ci.cropped(to: CGRect(x: 0, y: metaRows, width: CGFloat(w), height: CGFloat(ih)))
                ci = ci.transformed(by: CGAffineTransform(translationX: 0, y: -metaRows))
            case .standard:
                break
            }

            if alignment.mirrorThermal {
                ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -ci.extent.width, y: 0))
            }
            let rot = ((alignment.thermalRotation % 360) + 360) % 360
            if rot != 0 {
                let rad = -CGFloat(rot) * .pi / 180.0
                ci = ci.transformed(by: CGAffineTransform(rotationAngle: rad))
                ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
            }

            var upscaled = lanczosAspectFill(ci, into: canvas)

            if alignment.sharpenLevel > 0.02 {
                upscaled = upscaled
                    .clampedToExtent()
                    .applyingFilter("CINoiseReduction", parameters: [
                        "inputNoiseLevel": 0.015,
                        "inputSharpness": 0.45
                    ])
                    .applyingFilter("CIUnsharpMask", parameters: [
                        kCIInputRadiusKey: 1.8,
                        kCIInputIntensityKey: CGFloat(alignment.sharpenLevel)
                    ])
                    .cropped(to: canvas)
            }

            thermalGrayUpscaled = upscaled

            var colored = upscaled
            if let cubeData = buildCube(for: palette),
               let filter = CIFilter(name: "CIColorCube") {
                filter.setValue(16, forKey: "inputCubeDimension")
                filter.setValue(cubeData, forKey: "inputCubeData")
                filter.setValue(upscaled, forKey: kCIInputImageKey)
                if let out = filter.outputImage {
                    colored = out
                }
            }
            thermalCI = colored.cropped(to: canvas)
        }

        var visibleCI: CIImage?
        if let vb = visibleBuffer {
            let ci = CIImage(cvPixelBuffer: vb)
            let base = fitAspectFill(ci, into: canvas)
            let scale = CGFloat(alignment.visibleScale)
            let dx = CGFloat(alignment.offsetX)
            let dy = CGFloat(-alignment.offsetY)
            let center = CGPoint(x: canvas.midX, y: canvas.midY)
            let tx = CGAffineTransform(translationX: center.x + dx, y: center.y + dy)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -center.x, y: -center.y)
            visibleCI = base.transformed(by: tx).cropped(to: canvas)
        }

        switch mode {
        case .thermalOnly:
            result = thermalCI ?? visibleCI
        case .visibleOnly:
            result = visibleCI ?? thermalCI
        case .blend:
            if let t = thermalCI, let v = visibleCI {
                result = t.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: v,
                    kCIInputTimeKey: CGFloat(1.0 - alignment.blendOpacity)
                ]).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        case .msx:
            if let t = thermalCI, let v = visibleCI {
                let k = CGFloat(alignment.edgeIntensity) * 0.28
                let weights: [CGFloat] = [
                    -k, -k,  0,
                    -k,  0,  k,
                     0,  k,  k
                ]
                let gray = v
                    .applyingFilter("CIColorControls", parameters: [
                        kCIInputSaturationKey: 0.0,
                        kCIInputContrastKey: 1.25
                    ])
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [
                        kCIInputRadiusKey: 0.65
                    ])
                    .applyingFilter("CIConvolution3X3", parameters: [
                        "inputWeights": CIVector(values: weights, count: 9),
                        "inputBias": 0.5
                    ])
                    .cropped(to: canvas)

                let hardLit = gray.applyingFilter("CIHardLightBlendMode", parameters: [
                    kCIInputBackgroundImageKey: t
                ]).cropped(to: canvas)

                result = t.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: hardLit,
                    kCIInputTimeKey: CGFloat(alignment.edgeOpacity)
                ]).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        case .pip:
            if let t = thermalCI, let v = visibleCI {
                let pipRect = CGRect(
                    x: canvas.width * 0.66,
                    y: canvas.height * 0.66,
                    width: canvas.width * 0.30,
                    height: canvas.height * 0.30
                )
                let scaledV = fitAspectFill(v, into: pipRect)
                result = scaledV.composited(over: t).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        }

        if alignment.focusAssistEnabled, let baseImg = result, let tGray = thermalGrayUpscaled, mode != .visibleOnly {
            let peaking = tGray
                .clampedToExtent()
                .applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 5.5])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.0, y: 0.0, z: 0.0, w: 0.0),
                    "inputGVector": CIVector(x: 1.4, y: 1.4, z: 1.4, w: 0.0),
                    "inputBVector": CIVector(x: 0.2, y: 0.2, z: 0.2, w: 0.0),
                    "inputAVector": CIVector(x: 1.4, y: 1.4, z: 1.4, w: 0.0),
                    "inputBiasVector": CIVector(x: 0.0, y: -0.42, z: -0.1, w: -0.42)
                ])
                .applyingFilter("CIColorClamp", parameters: [
                    "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputMaxComponents": CIVector(x: 0.15, y: 0.95, z: 0.25, w: 0.90)
                ])
                .cropped(to: canvas)
            result = peaking.composited(over: baseImg).cropped(to: canvas)
        }

        guard let finalCI = result,
              let cgImage = ciContext.createCGImage(finalCI, from: canvas) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Burns crosshair, live temperature markers, and top-right horizontal color bar into snapshot.
    static func renderSnapshotWithHUD(
        baseImage: UIImage,
        stats: TemperatureStats,
        tapPoint: CGPoint?,
        palette: ThermalPalette,
        mode: FusionMode
    ) -> UIImage {
        let size = baseImage.size
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            baseImage.draw(in: CGRect(origin: .zero, size: size))

            let cx = size.width / 2
            let cy = size.height / 2
            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.9).cgColor)
            cg.setLineWidth(2.5)
            cg.move(to: CGPoint(x: cx - 16, y: cy))
            cg.addLine(to: CGPoint(x: cx + 16, y: cy))
            cg.move(to: CGPoint(x: cx, y: cy - 16))
            cg.addLine(to: CGPoint(x: cx, y: cy + 16))
            cg.strokePath()

            func drawTag(_ text: String, at pt: CGPoint, color: UIColor, circle: Bool) {
                if circle {
                    cg.setStrokeColor(color.cgColor)
                    cg.setLineWidth(3)
                    cg.strokeEllipse(in: CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20))
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 20, weight: .bold),
                    .foregroundColor: color
                ]
                let ns = text as NSString
                let textSize = ns.size(withAttributes: attrs)
                let box = CGRect(
                    x: min(max(8, pt.x - textSize.width / 2 - 8), size.width - textSize.width - 24),
                    y: min(max(8, pt.y + (circle ? 14 : -textSize.height - 22)), size.height - textSize.height - 16),
                    width: textSize.width + 16,
                    height: textSize.height + 8
                )
                let path = UIBezierPath(roundedRect: box, cornerRadius: 8)
                UIColor.black.withAlphaComponent(0.72).setFill()
                path.fill()
                ns.draw(at: CGPoint(x: box.minX + 8, y: box.minY + 4), withAttributes: attrs)
            }

            if stats.hasLiveTracking {
                drawTag(stats.formatValue(stats.centerTempC), at: CGPoint(x: cx, y: cy), color: .white, circle: false)
                drawTag(
                    "MAX " + stats.formatValue(stats.maxTempC),
                    at: CGPoint(x: stats.maxPoint.x * size.width, y: stats.maxPoint.y * size.height),
                    color: .systemRed,
                    circle: true
                )
                drawTag(
                    "MIN " + stats.formatValue(stats.minTempC),
                    at: CGPoint(x: stats.minPoint.x * size.width, y: stats.minPoint.y * size.height),
                    color: .cyan,
                    circle: true
                )
                if let tap = tapPoint, let spotC = stats.spotTempC {
                    drawTag(
                        stats.formatValue(spotC),
                        at: CGPoint(x: tap.x * size.width, y: tap.y * size.height),
                        color: .systemYellow,
                        circle: true
                    )
                }
            }

            if mode != .visibleOnly {
                let pillRect = CGRect(x: size.width - 340, y: 20, width: 320, height: 38)
                UIColor.black.withAlphaComponent(0.68).setFill()
                UIBezierPath(roundedRect: pillRect, cornerRadius: 19).fill()

                let barRect = CGRect(x: pillRect.minX + 86, y: pillRect.midY - 7, width: 148, height: 14)
                let stops = palette.colorStops
                let cgColors = stops.map { UIColor(red: CGFloat($0.1), green: CGFloat($0.2), blue: CGFloat($0.3), alpha: 1).cgColor } as CFArray
                let locations: [CGFloat] = stops.map { CGFloat($0.0) }
                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cgColors, locations: locations) {
                    cg.saveGState()
                    UIBezierPath(roundedRect: barRect, cornerRadius: 7).addClip()
                    cg.drawLinearGradient(grad, start: CGPoint(x: barRect.minX, y: barRect.midY), end: CGPoint(x: barRect.maxX, y: barRect.midY), options: [])
                    cg.restoreGState()
                }
                UIColor.white.withAlphaComponent(0.55).setStroke()
                let border = UIBezierPath(roundedRect: barRect, cornerRadius: 7)
                border.lineWidth = 1.2
                border.stroke()

                let minStr = (stats.hasLiveTracking ? stats.formatCompact(stats.minTempC) : "低") as NSString
                let maxStr = (stats.hasLiveTracking ? stats.formatCompact(stats.maxTempC) : "高") as NSString
                minStr.draw(at: CGPoint(x: pillRect.minX + 14, y: pillRect.midY - 10), withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
                    .foregroundColor: UIColor.cyan
                ])
                maxStr.draw(at: CGPoint(x: barRect.maxX + 10, y: pillRect.midY - 10), withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .bold),
                    .foregroundColor: UIColor.systemOrange
                ])
            }
        }
    }

    private func lanczosAspectFill(_ image: CIImage, into target: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0 else { return image }
        let scale = max(target.width / src.width, target.height / src.height)
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1.0
        ])
        let sExt = scaled.extent
        let dx = target.midX - sExt.midX
        let dy = target.midY - sExt.midY
        return scaled
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .cropped(to: target)
    }

    private func fitAspectFill(_ image: CIImage, into target: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0 else { return image }
        let scale = max(target.width / src.width, target.height / src.height)
        let dx = target.midX - (src.midX * scale)
        let dy = target.midY - (src.midY * scale)
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .cropped(to: target)
    }
}
