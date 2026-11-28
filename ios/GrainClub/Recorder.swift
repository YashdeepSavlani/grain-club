import Foundation
import AVFoundation
import CoreVideo

/// Writes the film-developed camera frames and microphone sound to a movie file.
final class FilmRecorder {
    let url: URL
    let width: Int
    let height: Int
    private let writer: AVAssetWriter
    private let videoIn: AVAssetWriterInput
    private let audioIn: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let lock = NSLock()
    private var started = false
    private var finishing = false
    private var startTime = CMTime.zero

    init?(width: Int, height: Int, audio: Bool) {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("grainclub-\(UUID().uuidString).mov")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        writer = w
        self.width = width
        self.height = height
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000]
        ]
        videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoIn.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        guard w.canAdd(videoIn) else { return nil }
        w.add(videoIn)
        if audio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 128_000
            ])
            a.expectsMediaDataInRealTime = true
            if w.canAdd(a) { w.add(a); audioIn = a } else { audioIn = nil }
        } else {
            audioIn = nil
        }
        guard w.startWriting() else { return nil }
    }

    /// A blank frame to draw the next picture into, or nil when the writer is busy or done.
    func nextBuffer(at time: CMTime) -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        guard !finishing, writer.status == .writing else { return nil }
        if !started { writer.startSession(atSourceTime: time); started = true; startTime = time }
        guard videoIn.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    func append(_ buffer: CVPixelBuffer, at time: CMTime) {
        lock.lock(); defer { lock.unlock() }
        guard started, !finishing, writer.status == .writing, videoIn.isReadyForMoreMediaData else { return }
        adaptor.append(buffer, withPresentationTime: time)
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard started, !finishing, writer.status == .writing, let a = audioIn, a.isReadyForMoreMediaData else { return }
        if CMSampleBufferGetPresentationTimeStamp(sample) < startTime { return }
        a.append(sample)
    }

    func finish(_ done: @escaping (URL?) -> Void) {
        lock.lock()
        finishing = true
        let wasStarted = started
        lock.unlock()
        guard wasStarted, writer.status == .writing else {
            writer.cancelWriting()
            done(nil)
            return
        }
        videoIn.markAsFinished()
        audioIn?.markAsFinished()
        writer.finishWriting { [writer, url] in
            done(writer.status == .completed ? url : nil)
        }
    }
}

/// What is being recorded right now, shared between the main thread and the camera queues.
final class RecordingState {
    private let lock = NSLock()
    private var recorder: FilmRecorder?
    private var look: Look?
    private var leak: Float = 0
    private var hearts = false

    func begin(_ r: FilmRecorder, look: Look, leak: Float, hearts: Bool) {
        lock.lock(); recorder = r; self.look = look; self.leak = leak; self.hearts = hearts; lock.unlock()
    }
    func end() -> FilmRecorder? {
        lock.lock(); defer { lock.unlock() }
        let r = recorder
        recorder = nil
        return r
    }
    func current() -> (FilmRecorder, Look, Float, Bool)? {
        lock.lock(); defer { lock.unlock() }
        guard let r = recorder, let l = look else { return nil }
        return (r, l, leak, hearts)
    }
}
