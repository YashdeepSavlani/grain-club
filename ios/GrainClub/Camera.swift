import Foundation
import AVFoundation
import UIKit

/// What the UI needs to know about the camera that is open.
struct CameraInfo {
    var zoomStops: [Double]      // shown as 0.5, 1, 2, 3 ...
    var minZoom: Double
    var maxZoom: Double
    var minBias: Float
    var maxBias: Float
    var front: Bool
    var minISO: Float = 50
    var maxISO: Float = 1600
    var minShutter: Double = 1.0 / 8000
    var maxShutter: Double = 1.0 / 4
    var manualSupported = false
}

/// Runs the iPhone camera: live frames for the viewfinder and video, full photos for developing,
/// microphone sound for video, and the real exposure, focus, zoom and Camera Control button.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCaptureAudioDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "club.grain.session")
    private let videoQueue = DispatchQueue(label: "club.grain.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "club.grain.audio", qos: .userInitiated)
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private let photoOut = AVCapturePhotoOutput()
    private var input: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var zoomBase: Double = 1          // device zoom factor that shows as 1x
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var photoHandlers: [Int64: (Data?) -> Void] = [:]
    private var configured = false
    private var controlsDelegate: AnyObject?
    private(set) var front = false

    /// Called on the main thread whenever a camera has been opened.
    var onReady: ((CameraInfo) -> Void)?
    /// Every camera frame, on the video queue (used while recording).
    var onVideoSample: ((CMSampleBuffer) -> Void)?
    /// Every microphone buffer, on the audio queue (used while recording).
    var onAudioSample: ((CMSampleBuffer) -> Void)?
    /// Zoom changed with the Camera Control button, as shown to the person (main thread).
    var onControlZoom: ((Double) -> Void)?
    /// Look names for the Camera Control button's picker, the current one, and what to do when one is picked.
    var controlLooks: (names: [String], index: Int, pick: (Int) -> Void)?

    func latestFrame() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    // MARK: start and stop

    static func requestAccess(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    static func requestMic(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    func start() {
        sessionQueue.async {
            if !self.configured { self.configure(front: self.front); self.configured = true }
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    func stop() {
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func flip() {
        sessionQueue.async {
            self.front.toggle()
            self.configure(front: self.front)
        }
    }

    /// Adds or removes the microphone; only needed while in video mode.
    func setAudio(_ on: Bool) {
        sessionQueue.async {
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            if on {
                guard self.audioInput == nil, let mic = AVCaptureDevice.default(for: .audio),
                      let inp = try? AVCaptureDeviceInput(device: mic), self.session.canAddInput(inp) else { return }
                self.session.addInput(inp)
                self.audioInput = inp
                if !self.session.outputs.contains(self.audioOut), self.session.canAddOutput(self.audioOut) {
                    self.audioOut.setSampleBufferDelegate(self, queue: self.audioQueue)
                    self.session.addOutput(self.audioOut)
                }
            } else if let inp = self.audioInput {
                self.session.removeInput(inp)
                self.audioInput = nil
            }
        }
    }

    private func pickDevice(front: Bool) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = front
            ? [.builtInTrueDepthCamera, .builtInWideAngleCamera]
            : [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: front ? .front : .back).devices
        for t in types { if let d = found.first(where: { $0.deviceType == t }) { return d } }
        return found.first
    }

    private func orient(_ connection: AVCaptureConnection?, mirror: Bool) {
        guard let c = connection else { return }
        if #available(iOS 17.0, *) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        } else if c.isVideoOrientationSupported {
            c.videoOrientation = .portrait
        }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = mirror
        }
    }

    private func configure(front: Bool) {
        session.beginConfiguration()
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        if let old = input { session.removeInput(old); input = nil }
        guard let d = pickDevice(front: front), let inp = try? AVCaptureDeviceInput(device: d), session.canAddInput(inp) else {
            session.commitConfiguration()
            return
        }
        session.addInput(inp)
        input = inp
        device = d
        if !session.outputs.contains(videoOut), session.canAddOutput(videoOut) {
            videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOut.alwaysDiscardsLateVideoFrames = true
            videoOut.setSampleBufferDelegate(self, queue: videoQueue)
            session.addOutput(videoOut)
        }
        if !session.outputs.contains(photoOut), session.canAddOutput(photoOut) {
            session.addOutput(photoOut)
            photoOut.maxPhotoQualityPrioritization = .quality
        }
        orient(videoOut.connection(with: .video), mirror: front)
        orient(photoOut.connection(with: .video), mirror: front)

        // which device zoom factor counts as 1x, and which lens stops to offer
        let switches = d.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
        let hasUltraWide = d.deviceType == .builtInTripleCamera || d.deviceType == .builtInDualWideCamera
        zoomBase = hasUltraWide ? (switches.first ?? 2) : 1
        if #available(iOS 18.0, *) { installControls(d) }
        session.commitConfiguration()

        var stops: [Double] = hasUltraWide ? [0.5, 1, 2] : [1, 2]
        if d.deviceType == .builtInTripleCamera, switches.count > 1 { stops.append((switches[1] / zoomBase).rounded()) }
        if d.deviceType == .builtInDualCamera, let t = switches.first, t / zoomBase > 2.2 { stops.append((t / zoomBase).rounded()) }
        stops = Array(Set(stops)).sorted()
        let minZ = Double(d.minAvailableVideoZoomFactor) / zoomBase
        let maxZ = min(Double(d.maxAvailableVideoZoomFactor), zoomBase * 15) / zoomBase
        do {
            try d.lockForConfiguration()
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.setExposureTargetBias(0, completionHandler: nil)
            d.videoZoomFactor = CGFloat(max(Double(d.minAvailableVideoZoomFactor), zoomBase))
            // as smooth a viewfinder as this camera mode allows, up to 60 frames a second
            let best = d.activeFormat.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
            let fps = Int32(min(60, best))
            if fps >= 30 { d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps) }
            d.unlockForConfiguration()
        } catch {}
        let fmt = d.activeFormat
        let info = CameraInfo(zoomStops: stops.filter { $0 >= minZ - 0.01 && $0 <= maxZ + 0.01 }, minZoom: minZ, maxZoom: maxZ,
                              minBias: d.minExposureTargetBias, maxBias: d.maxExposureTargetBias, front: front,
                              minISO: fmt.minISO, maxISO: fmt.maxISO,
                              minShutter: max(fmt.minExposureDuration.seconds, 1.0 / 8000),
                              maxShutter: min(fmt.maxExposureDuration.seconds, 0.25),
                              manualSupported: d.isExposureModeSupported(.custom))
        DispatchQueue.main.async { self.onReady?(info) }
    }

    /// The iPhone 16 Camera Control button: zoom, exposure and a look picker while Grain Club is open.
    @available(iOS 18.0, *)
    private func installControls(_ d: AVCaptureDevice) {
        guard session.supportsControls else { return }
        for c in session.controls { session.removeControl(c) }
        if controlsDelegate == nil {
            let cd = ControlsDelegate()
            controlsDelegate = cd
            session.setControlsDelegate(cd, queue: sessionQueue)
        }
        let base = zoomBase
        var list: [AVCaptureControl] = []
        list.append(AVCaptureSystemZoomSlider(device: d) { [weak self] f in
            let shown = Double(f) / base
            DispatchQueue.main.async { self?.onControlZoom?(shown) }
        })
        list.append(AVCaptureSystemExposureBiasSlider(device: d))
        if let looks = controlLooks, !looks.names.isEmpty {
            let picker = AVCaptureIndexPicker("Look", symbolName: "camera.filters", localizedIndexTitles: looks.names)
            picker.selectedIndex = min(max(looks.index, 0), looks.names.count - 1)
            let pick = looks.pick
            picker.setActionQueue(.main) { i in pick(i) }
            list.append(picker)
        }
        for c in list where session.canAddControl(c) { session.addControl(c) }
    }

    // MARK: controls

    /// Zoom as shown to the person: 0.5 is the ultra-wide lens, 1 the main lens.
    func setZoom(_ shown: Double, smooth: Bool) {
        sessionQueue.async {
            guard let d = self.device else { return }
            let f = CGFloat(min(max(shown * self.zoomBase, Double(d.minAvailableVideoZoomFactor)), min(Double(d.maxAvailableVideoZoomFactor), self.zoomBase * 15)))
            do {
                try d.lockForConfiguration()
                if smooth { d.ramp(toVideoZoomFactor: f, withRate: 12) } else { d.videoZoomFactor = f }
                d.unlockForConfiguration()
            } catch {}
        }
    }

    /// Exposure compensation in stops, as on the iPhone camera.
    func setBias(_ ev: Float) {
        sessionQueue.async {
            guard let d = self.device else { return }
            do {
                try d.lockForConfiguration()
                d.setExposureTargetBias(min(max(ev, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
                d.unlockForConfiguration()
            } catch {}
        }
    }

    /// Manual ISO and shutter speed (seconds). Pass nil for both to go back to automatic exposure.
    func setManual(iso: Float?, shutter: Double?) {
        sessionQueue.async {
            guard let d = self.device else { return }
            do { try d.lockForConfiguration() } catch { return }
            defer { d.unlockForConfiguration() }
            if iso == nil && shutter == nil {
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                return
            }
            guard d.isExposureModeSupported(.custom) else { return }
            let fmt = d.activeFormat
            let i = min(max(iso ?? d.iso, fmt.minISO), fmt.maxISO)
            let lo = fmt.minExposureDuration.seconds, hi = min(fmt.maxExposureDuration.seconds, 0.25)
            let s = min(max(shutter ?? d.exposureDuration.seconds, lo), hi)
            d.setExposureModeCustom(duration: CMTime(seconds: s, preferredTimescale: 1_000_000), iso: i, completionHandler: nil)
        }
    }

    /// Focus (and, unless exposure is manual, meter) at a point of the portrait frame (0...1, origin top left).
    func focus(atFrameX x: Double, y: Double, keepExposure: Bool) {
        sessionQueue.async {
            guard let d = self.device else { return }
            // the sensor is landscape; turn the portrait point back into sensor coordinates
            let pt = self.front ? CGPoint(x: y, y: x) : CGPoint(x: y, y: 1 - x)
            do {
                try d.lockForConfiguration()
                if d.isFocusPointOfInterestSupported {
                    d.focusPointOfInterest = pt
                    if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
                }
                if !keepExposure, d.isExposurePointOfInterestSupported {
                    d.exposurePointOfInterest = pt
                    if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                    d.setExposureTargetBias(0, completionHandler: nil)
                }
                d.unlockForConfiguration()
            } catch {}
        }
    }

    // MARK: photos

    func capture(_ done: @escaping (Data?) -> Void) {
        sessionQueue.async {
            guard self.session.isRunning else { done(nil); return }
            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .balanced
            self.orient(self.photoOut.connection(with: .video), mirror: self.front)
            self.lock.lock(); self.photoHandlers[settings.uniqueID] = done; self.lock.unlock()
            self.photoOut.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        lock.lock(); let h = photoHandlers.removeValue(forKey: photo.resolvedSettings.uniqueID); lock.unlock()
        h?(data)
    }

    // MARK: live frames and sound

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOut { onAudioSample?(sampleBuffer); return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock(); latest = pb; lock.unlock()
        onVideoSample?(sampleBuffer)
    }
}

@available(iOS 18.0, *)
private final class ControlsDelegate: NSObject, AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
