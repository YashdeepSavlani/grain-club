import SwiftUI
import Photos
import UIKit
import AVFoundation
import CoreVideo

enum CaptureMode { case photo, video }

/// Everything the camera screen shows and does.
final class CameraModel: ObservableObject {
    @Published var look: Look
    @Published var flashOn = false
    @Published var gridOn = false
    @Published var dateOn = false
    @Published var heartsOn = false
    @Published var ev: Double = 0
    @Published var zoom: Double = 1
    @Published var info = CameraInfo(zoomStops: [1, 2], minZoom: 1, maxZoom: 10, minBias: -8, maxBias: 8, front: false)
    @Published var focusPoint: CGPoint?          // 0...1 within the viewfinder
    @Published var focusVisible = false
    @Published var evDragging = false
    @Published var lastThumb: UIImage?
    @Published var developing = 0
    @Published var message: String?
    @Published var access: Bool?
    @Published var flashPulse = 0

    // video
    @Published var mode: CaptureMode = .photo
    @Published var recording = false
    @Published var recSeconds = 0
    // double exposure
    @Published var doubleOn = false { didSet { if !doubleOn { firstExposure = nil; ghost = nil } } }
    @Published var ghost: UIImage?
    // manual exposure
    @Published var proOpen = false
    @Published var manualOn = false { didSet { applyManual() } }
    @Published var isoT: Double = 0.35 { didSet { applyManual() } }       // 0...1 along the camera's ISO range
    @Published var shutterT: Double = 0.45 { didSet { applyManual() } }   // 0...1 along the shutter range
    // roll
    @Published var rollOpen = false

    let camera = CameraController()
    let renderer = FilmRenderer()
    var leakSeed = Float.random(in: 0..<1)

    private var msgWork: DispatchWorkItem?
    private var focusWork: DispatchWorkItem?
    private var dragStartEV: Double?
    private var pinching = false
    private var pinchStart: Double = 1
    private var stampKey = ""
    private var stampImage: UIImage?
    private var firstExposure: CGImage?
    private let rec = RecordingState()
    private var recTimer: Timer?
    private var micOK = false

    static let fallbackLook = Look(id: "plain", name: "Plain", tag: "No looks found", group: "FILM", ar: 1.5,
                                   sw: ["#888888", "#555555", "#222222"], p: [:])

    init() {
        let all = LookStore.all
        let saved = UserDefaults.standard.string(forKey: "look")
        look = all.first(where: { $0.id == saved }) ?? all.first(where: { $0.id == "ccd2000" }) ?? all.first ?? CameraModel.fallbackLook
        gridOn = UserDefaults.standard.bool(forKey: "grid")
        flashOn = look.flash ?? false
        dateOn = look.date?.on ?? false
        camera.onReady = { [weak self] info in
            guard let self = self else { return }
            self.info = info
            self.zoom = 1
            self.ev = 0
            self.focusVisible = false
            if self.manualOn { self.applyManual() }
        }
        camera.onControlZoom = { [weak self] z in self?.zoom = (z * 10).rounded() / 10 }
        let idx = all.firstIndex(where: { $0.id == look.id }) ?? 0
        camera.controlLooks = (all.map { $0.name }, idx, { [weak self] i in
            guard let self = self, i >= 0, i < LookStore.all.count, !self.recording else { return }
            self.select(LookStore.all[i])
        })
        camera.onVideoSample = { [weak self] sb in self?.recordFrame(sb) }
        camera.onAudioSample = { [weak self] sb in self?.rec.current()?.0.appendAudio(sb) }
    }

    // MARK: lifecycle

    func begin() {
        CameraController.requestAccess { [weak self] ok in
            self?.access = ok
            if ok { self?.camera.start() }
        }
        if renderer == nil { say("This iPhone could not start the film engine.") }
    }
    func resume() { if access == true { camera.start() } }
    func pause() {
        if recording { stopRecording() }
        camera.stop()
    }

    // MARK: looks and switches

    func select(_ l: Look) {
        guard l != look, !recording else { return }
        withAnimation(.easeOut(duration: 0.2)) { look = l }
        flashOn = l.flash ?? false
        dateOn = l.date?.on ?? false
        leakSeed = Float.random(in: 0..<1)
        UserDefaults.standard.set(l.id, forKey: "look")
        UISelectionFeedbackGenerator().selectionChanged()
    }
    func toggleGrid() { gridOn.toggle(); UserDefaults.standard.set(gridOn, forKey: "grid") }
    func flip() {
        guard !recording else { return }
        focusVisible = false
        camera.flip()
    }

    func setMode(_ m: CaptureMode) {
        guard m != mode, !recording else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { mode = m }
        UISelectionFeedbackGenerator().selectionChanged()
        if m == .video {
            doubleOn = false
            CameraController.requestMic { [weak self] ok in
                self?.micOK = ok
                if ok { self?.camera.setAudio(true) }
            }
        } else {
            camera.setAudio(false)
        }
    }

    func say(_ text: String, seconds: Double = 2.6) {
        withAnimation(.easeOut(duration: 0.2)) { message = text }
        msgWork?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(.easeIn(duration: 0.2)) { self?.message = nil } }
        msgWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    // MARK: exposure, focus, zoom

    var evText: String {
        let v = (ev * 10).rounded() / 10
        if v == 0 { return "0.0" }
        return (v > 0 ? "+" : "\u{2212}") + String(format: "%.1f", abs(v))
    }

    func setEV(_ v: Double) {
        let lo = max(-2, Double(info.minBias)), hi = min(2, Double(info.maxBias))
        let x = (min(max(v, lo), hi) * 10).rounded() / 10
        guard x != ev else { return }
        ev = x
        camera.setBias(Float(x))
    }
    func resetEV() { ev = 0; camera.setBias(0); focusVisible = false }

    var isoValue: Double {
        let a = Double(info.minISO), b = Double(max(info.maxISO, info.minISO + 1))
        return a * pow(b / a, isoT)
    }
    var shutterSeconds: Double {
        let a = info.minShutter, b = max(info.maxShutter, info.minShutter * 2)
        return a * pow(b / a, shutterT)
    }
    var isoText: String { "ISO \(Int(isoValue.rounded()))" }
    var shutterText: String {
        let s = shutterSeconds
        return s >= 0.3 ? String(format: "%.1fs", s) : "1/\(Int((1 / s).rounded()))"
    }
    private func applyManual() {
        if manualOn && info.manualSupported {
            camera.setManual(iso: Float(isoValue), shutter: shutterSeconds)
        } else {
            camera.setManual(iso: nil, shutter: nil)
            if ev != 0 { camera.setBias(Float(ev)) }
        }
    }

    private func holdFocusBox() {
        focusWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, !self.evDragging else { return }
            withAnimation(.easeOut(duration: 0.25)) { self.focusVisible = false }
        }
        focusWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: w)
    }

    /// One finger on the viewfinder: a tap focuses there, a slide up or down changes exposure.
    func drag(changed t: CGSize, at location: CGPoint, in size: CGSize) {
        if pinching || manualOn { return }
        if dragStartEV == nil { dragStartEV = ev }
        if !evDragging {
            guard abs(t.height) > 10, abs(t.height) > abs(t.width) else { return }
            evDragging = true
            if focusPoint == nil { focusPoint = CGPoint(x: 0.5, y: 0.5) }
            focusVisible = true
            focusWork?.cancel()
        }
        setEV((dragStartEV ?? 0) - Double(t.height) / 80)
    }

    func drag(ended t: CGSize, at location: CGPoint, in size: CGSize) {
        let wasDragging = evDragging
        evDragging = false
        dragStartEV = nil
        if wasDragging { holdFocusBox(); return }
        if pinching || abs(t.width) > 10 || abs(t.height) > 10 || size.width < 1 { return }
        if proOpen { withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { proOpen = false }; return }
        let u = min(max(location.x / size.width, 0), 1), v = min(max(location.y / size.height, 0), 1)
        focusPoint = CGPoint(x: u, y: v)
        focusVisible = true
        if !manualOn { ev = 0 }                  // a new point starts from zero, like the iPhone camera
        holdFocusBox()
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
        // map the viewfinder point to the camera frame, which is cropped to the look's shape
        var fx = Double(u), fy = Double(v)
        if let pb = camera.latestFrame() {
            let c = FilmRenderer.crop(srcW: Double(CVPixelBufferGetWidth(pb)), srcH: Double(CVPixelBufferGetHeight(pb)), aspect: look.displayAspect)
            fx = Double(c.z) + Double(u) * Double(c.x)
            fy = Double(c.w) + Double(v) * Double(c.y)
        }
        camera.focus(atFrameX: fx, y: fy, keepExposure: manualOn)
    }

    func pinch(changed scale: CGFloat) {
        if !pinching { pinching = true; pinchStart = zoom }
        setZoom(pinchStart * Double(scale), smooth: false)
    }
    func pinchEnded() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.pinching = false }
    }
    func setZoom(_ z: Double, smooth: Bool) {
        let x = (min(max(z, info.minZoom), info.maxZoom) * 10).rounded() / 10
        if x != zoom, smooth { UISelectionFeedbackGenerator().selectionChanged() }
        zoom = x
        camera.setZoom(x, smooth: smooth)
    }

    // MARK: date stamp preview

    func stampOverlay(size: CGSize) -> UIImage? {
        guard dateOn, mode == .photo, size.width > 1, size.height > 1 else { return nil }
        let style = look.date?.style ?? "seg", color = look.date?.color ?? "amber"
        let minute = Int(Date().timeIntervalSince1970 / 60)
        let key = "\(Int(size.width))x\(Int(size.height))-\(style)-\(color)-\(minute)"
        if key != stampKey || stampImage == nil {
            let scale: CGFloat = 2
            stampImage = DateStamp.overlay(size: CGSize(width: size.width * scale, height: size.height * scale), style: style, color: color)
            stampKey = key
        }
        return stampImage
    }

    // MARK: shutter

    func shoot() {
        if mode == .video { toggleRecording(); return }
        guard developing < 3, access == true else {
            if access != true { say("Grain Club needs the camera. Turn it on in Settings.") }
            return
        }
        guard let r = renderer else { say("This iPhone could not start the film engine."); return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        flashPulse += 1
        developing += 1
        let look = self.look, flash = flashOn, date = dateOn, leak = leakSeed, hearts = heartsOn
        let double = doubleOn, first = firstExposure
        let number = UserDefaults.standard.integer(forKey: "count") + 1
        camera.capture { [weak self] data in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let data = data, let img = UIImage(data: data), let shot = Develop.upright(img) else {
                    DispatchQueue.main.async { self?.developing -= 1; self?.say("That photo could not be taken. Try again.") }
                    return
                }
                // double exposure: keep the first frame and wait for the second
                if double && first == nil {
                    let g = UIImage(cgImage: shot).preparingThumbnail(of: CGSize(width: 600, height: 600 * CGFloat(shot.height) / CGFloat(max(shot.width, 1))))
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.developing -= 1
                        self.firstExposure = shot
                        withAnimation(.easeOut(duration: 0.3)) { self.ghost = g }
                        self.say("First exposure taken. Frame the second one.")
                    }
                    return
                }
                let source = (double ? first.map { Develop.blend($0, shot) } : nil) ?? shot
                guard let result = Develop.photo(source: source, renderer: r, look: look, flash: flash, hearts: hearts,
                                                 date: date, leak: leak, number: number) else {
                    DispatchQueue.main.async { self?.developing -= 1; self?.say("That photo could not be developed. Try again.") }
                    return
                }
                if let original = Develop.jpeg(source, quality: 0.9) {
                    RollStore.shared.add(RollItem(id: UUID().uuidString, date: Date(), lookId: look.id, flash: flash, hearts: hearts,
                                                  dateOn: date, leak: leak, number: number),
                                         original: original, preview: result.preview, thumb: result.thumbJPEG)
                }
                Library.save(result.jpeg) { ok in
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.developing -= 1
                        UserDefaults.standard.set(number, forKey: "count")
                        if double {
                            self.firstExposure = nil
                            withAnimation(.easeOut(duration: 0.3)) { self.ghost = nil }
                        }
                        if ok {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { self.lastThumb = result.thumb }
                        } else {
                            self.say("Allow Grain Club to add photos in Settings, then try again.", seconds: 4)
                        }
                    }
                }
            }
        }
    }

    // MARK: video

    func toggleRecording() {
        if recording { stopRecording(); return }
        guard access == true, renderer != nil else { say("Grain Club needs the camera. Turn it on in Settings."); return }
        let a = look.displayAspect
        let longSide = 1920.0
        let w = a >= 1 ? longSide : longSide * a, h = a >= 1 ? longSide / a : longSide
        let W = Int((w / 2).rounded()) * 2, H = Int((h / 2).rounded()) * 2
        guard let r = FilmRecorder(width: W, height: H, audio: micOK) else { say("Video recording could not start."); return }
        rec.begin(r, look: look, leak: leakSeed, hearts: heartsOn)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { recording = true }
        recSeconds = 0
        recTimer?.invalidate()
        recTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.recSeconds += 1
            if self.recSeconds >= 180 { self.stopRecording() }   // three minutes at most
        }
    }

    func stopRecording() {
        recTimer?.invalidate()
        recTimer = nil
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { recording = false }
        guard let r = rec.end() else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        developing += 1
        r.finish { [weak self] url in
            guard let url = url else {
                DispatchQueue.main.async { self?.developing -= 1; self?.say("That video could not be saved.") }
                return
            }
            let thumb = Develop.videoThumb(url)
            Library.saveVideo(url) { ok in
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.developing -= 1
                    if ok {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { self.lastThumb = thumb ?? self.lastThumb }
                        self.say("Video saved to Photos")
                    } else {
                        self.say("Allow Grain Club to add to Photos in Settings, then try again.", seconds: 4)
                    }
                }
            }
        }
    }

    var recText: String { String(format: "%d:%02d", recSeconds / 60, recSeconds % 60) }

    /// Called for every camera frame on the video queue; develops and writes it while recording.
    private func recordFrame(_ sb: CMSampleBuffer) {
        guard let cur = rec.current(), let fr = renderer, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let (r, look, leak, hearts) = cur
        let t = CMSampleBufferGetPresentationTimeStamp(sb)
        guard let out = r.nextBuffer(at: t), let src = fr.texture(from: pb), let dst = fr.target(from: out),
              let cmd = fr.queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst.0
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let crop = FilmRenderer.crop(srcW: Double(src.0.width), srcH: Double(src.0.height), aspect: Double(r.width) / Double(r.height))
        let u = FilmRenderer.uniforms(look: look, width: r.width, height: r.height, crop: crop, seed: Float.random(in: 0..<1),
                                      leakSeed: leak, flash: false, hearts: hearts, live: true)
        fr.encode(cmd, pass: pass, source: src.0, uniforms: u)
        cmd.commit()
        cmd.waitUntilCompleted()
        withExtendedLifetime((src.1, dst.1)) { r.append(out, at: t) }
    }

    // MARK: elsewhere

    func openPhotos() {
        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
    }
}

enum Develop {
    struct Result {
        let jpeg: Data
        let thumb: UIImage
        let thumbJPEG: Data
        let preview: Data
    }

    static func photo(source: CGImage, renderer: FilmRenderer, look: Look, flash: Bool, hearts: Bool,
                      date: Bool, leak: Float, number: Int) -> Result? {
        guard let film = renderer.develop(source, look: look, flash: flash, hearts: hearts, leakSeed: leak) else { return nil }
        var final = date ? DateStamp.apply(to: film, style: look.date?.style ?? "seg", color: look.date?.color ?? "amber") : film
        final = FilmFrame.apply(look.frame, to: final, number: number)
        let ui = UIImage(cgImage: final)
        guard let jpeg = ui.jpegData(compressionQuality: 0.92) else { return nil }
        let ratio = CGFloat(final.height) / CGFloat(max(final.width, 1))
        let thumb = ui.preparingThumbnail(of: CGSize(width: 240, height: 240 * ratio)) ?? ui
        let previewImg = ui.preparingThumbnail(of: CGSize(width: 1400, height: 1400 * ratio)) ?? ui
        return Result(jpeg: jpeg, thumb: thumb,
                      thumbJPEG: thumb.jpegData(compressionQuality: 0.8) ?? Data(),
                      preview: previewImg.jpegData(compressionQuality: 0.85) ?? jpeg)
    }

    /// Two exposures on one frame: the second is added over the first like light on film.
    static func blend(_ a: CGImage, _ b: CGImage) -> CGImage {
        let size = CGSize(width: a.width, height: a.height)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        fmt.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            let rect = CGRect(origin: .zero, size: size)
            UIImage(cgImage: a).draw(in: rect)
            UIImage(cgImage: b).draw(in: rect, blendMode: .screen, alpha: 0.85)
        }.cgImage ?? a
    }

    static func jpeg(_ cg: CGImage, quality: CGFloat) -> Data? { UIImage(cgImage: cg).jpegData(compressionQuality: quality) }

    /// The camera hands over photos with an orientation flag; the film engine needs the pixels upright.
    static func upright(_ img: UIImage) -> CGImage? {
        if img.imageOrientation == .up, let cg = img.cgImage { return cg }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        fmt.preferredRange = .standard
        return UIGraphicsImageRenderer(size: img.size, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: img.size))
        }.cgImage
    }

    static func videoThumb(_ url: URL) -> UIImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 240, height: 240)
        guard let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: cg)
    }
}

enum Library {
    private static func authorized(_ go: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in go(status == .authorized || status == .limited) }
    }
    static func save(_ jpeg: Data, done: @escaping (Bool) -> Void) {
        authorized { ok in
            guard ok else { done(false); return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: jpeg, options: nil)
            }, completionHandler: { ok, _ in done(ok) })
        }
    }
    static func saveVideo(_ url: URL, done: @escaping (Bool) -> Void) {
        authorized { ok in
            guard ok else { done(false); return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
            }, completionHandler: { ok, _ in done(ok) })
        }
    }
}
