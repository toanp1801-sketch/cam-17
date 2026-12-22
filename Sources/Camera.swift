import AVFoundation
import CoreImage
import HaishinKit
import Photos

enum Layout: CaseIterable { case pip, split }

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureMultiCamSession()
    let queue = DispatchQueue(label: "camera")
    let size = CGSize(width: 1080, height: 1920)
    var onPreview: ((CGImage) -> Void)?
    var onMessage: ((String) -> Void)?
    var layout = Layout.pip
    var swapped = false
    var micOn = true

    private let back = AVCaptureVideoDataOutput()
    private let front = AVCaptureVideoDataOutput()
    private let mic = AVCaptureAudioDataOutput()
    private let context = CIContext()
    private var frontImage: CIImage?
    private var pool: CVPixelBufferPool?

    private var writer: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?
    private var audioIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var started = false

    private let connection = RTMPConnection()
    private lazy var stream = RTMPStream(connection: connection)
    private var streamKey = ""
    private var live = false

    func start() {
        guard AVCaptureMultiCamSession.isMultiCamSupported else {
            onMessage?("Máy này không hỗ trợ quay 2 camera cùng lúc"); return
        }
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(size.width),
            kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ] as CFDictionary, &pool)
        try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .allowBluetooth])
        try? AVAudioSession.sharedInstance().setActive(true)
        queue.async {
            self.session.beginConfiguration()
            let ok = self.addCamera(.back, self.back) && self.addCamera(.front, self.front)
            if let device = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input), self.session.canAddOutput(self.mic) {
                self.session.addInput(input)
                self.session.addOutput(self.mic)
                self.mic.setSampleBufferDelegate(self, queue: self.queue)
            }
            self.session.commitConfiguration()
            if ok { self.session.startRunning() } else { self.onMessage?("Không mở được camera") }
        }
    }

    private func addCamera(_ position: AVCaptureDevice.Position, _ output: AVCaptureVideoDataOutput) -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input), session.canAddOutput(output) else { return false }
        session.addInputWithNoConnections(input)
        session.addOutputWithNoConnections(output)
        if let format = device.formats.first(where: {
            $0.isMultiCamSupported && CMVideoFormatDescriptionGetDimensions($0.formatDescription).width == 1920
        }), (try? device.lockForConfiguration()) != nil {
            device.activeFormat = format
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
        }
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType, sourceDevicePosition: position).first else { return false }
        let link = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(link) else { return false }
        session.addConnection(link)
        link.videoOrientation = .portrait
        if position == .front {
            link.automaticallyAdjustsVideoMirroring = false
            link.isVideoMirrored = true
        }
        return true
    }

    private func fill(_ image: CIImage, _ rect: CGRect) -> CIImage {
        let e = image.extent
        let s = max(rect.width / e.width, rect.height / e.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let moved = scaled.transformed(by: CGAffineTransform(translationX: rect.midX - scaled.extent.midX, y: rect.midY - scaled.extent.midY))
        return moved.cropped(to: rect)
    }

    private func compose(_ a: CIImage, _ b: CIImage) -> CIImage {
        let main = swapped ? b : a
        let other = swapped ? a : b
        let full = CGRect(origin: .zero, size: size)
        switch layout {
        case .pip:
            let small = CGRect(x: size.width - 390, y: size.height - 700, width: 350, height: 500)
            return fill(other, small).composited(over: fill(main, full))
        case .split:
            let half = size.height / 2
            let top = CGRect(x: 0, y: half, width: size.width, height: half)
            let bottom = CGRect(x: 0, y: 0, width: size.width, height: half)
            return fill(main, top).composited(over: fill(other, bottom))
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from: AVCaptureConnection) {
        if output === mic {
            guard micOn else { return }
            if live { stream.append(sample) }
            if started, audioIn?.isReadyForMoreMediaData == true { audioIn?.append(sample) }
            return
        }
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        if output === front { frontImage = CIImage(cvPixelBuffer: pixels); return }
        guard let second = frontImage, let pool = pool else { return }

        var target: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target)
        guard let frame = target else { return }
        context.render(compose(CIImage(cvPixelBuffer: pixels), second), to: frame)
        let time = CMSampleBufferGetPresentationTimeStamp(sample)

        if let writer = writer {
            if !started, writer.startWriting() {
                writer.startSession(atSourceTime: time)
                started = true
            }
            if started, videoIn?.isReadyForMoreMediaData == true {
                adaptor?.append(frame, withPresentationTime: time)
            }
        }
        if live, let out = wrap(frame, time) { stream.append(out) }
        if let preview = context.createCGImage(CIImage(cvPixelBuffer: frame), from: CGRect(origin: .zero, size: size)) {
            DispatchQueue.main.async { self.onPreview?(preview) }
        }
    }

    private func wrap(_ pixels: CVPixelBuffer, _ time: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format = format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &result)
        return result
    }

    func setRecording(_ on: Bool) {
        queue.async {
            if on {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
                guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
                let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: Int(self.size.width),
                    AVVideoHeightKey: Int(self.size.height)])
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000])
                v.expectsMediaDataInRealTime = true
                a.expectsMediaDataInRealTime = true
                w.add(v); w.add(a)
                self.adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: nil)
                self.videoIn = v; self.audioIn = a; self.writer = w
            } else {
                guard let w = self.writer else { return }
                let wasStarted = self.started
                self.writer = nil; self.started = false
                guard wasStarted else { return }
                self.videoIn?.markAsFinished(); self.audioIn?.markAsFinished()
                w.finishWriting {
                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: w.outputURL)
                    }) { ok, _ in self.onMessage?(ok ? "Đã lưu vào Ảnh" : "Không lưu được video") }
                }
            }
        }
    }

    func startLive(url: String, key: String) {
        streamKey = key
        stream.videoSettings.videoSize = CGSize(width: 720, height: 1280)
        stream.videoSettings.bitRate = 2_500_000
        connection.addEventListener(.rtmpStatus, selector: #selector(status), observer: self)
        connection.connect(url)
    }

    func stopLive() {
        queue.async { self.live = false }
        connection.removeEventListener(.rtmpStatus, selector: #selector(status), observer: self)
        stream.close()
        connection.close()
    }

    @objc private func status(_ note: Notification) {
        let event = Event.from(note)
        guard let data = event.data as? ASObject, let code = data["code"] as? String else { return }
        if code == RTMPConnection.Code.connectSuccess.rawValue {
            stream.publish(streamKey)
            queue.async { self.live = true }
            onMessage?("Đang live")
        } else if code == RTMPConnection.Code.connectFailed.rawValue || code == RTMPConnection.Code.connectClosed.rawValue {
            queue.async { self.live = false }
            onMessage?("Mất kết nối live")
        }
    }
}
