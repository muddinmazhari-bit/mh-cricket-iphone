import AVFoundation
import CoreImage
import Photos
import UIKit
import VideoToolbox

/// Camera, graphics and sound become one picture here; it goes to the live video and to the recording.
final class Studio: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let width = 1280, height = 720
    let session = AVCaptureSession()
    var onState: ((String, Bool) -> Void)?
    var onOpen: (() -> Void)?
    var muted = false
    private(set) var liveSince: Date?, recordingSince: Date?
    var isLive: Bool { target != nil }
    var isRecording: Bool { recordingSince != nil }

    private let queue = DispatchQueue(label: "studio")
    private let videoOut = AVCaptureVideoDataOutput(), audioOut = AVCaptureAudioDataOutput()
    private var camera: AVCaptureDeviceInput?, position = AVCaptureDevice.Position.back
    private var angle = AVCaptureVideoOrientation.landscapeRight
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private let layerLock = NSLock()
    private var graphics: CIImage?

    private var encoder: VTCompressionSession?, forceKey = false, lastKey = CMTime.invalid
    private var converter: AVAudioConverter?, pcm: AVAudioFormat?, aacStart = CMTime.invalid, aacCount = 0, aacNext = CMTime.invalid
    private var zero = CMTime.invalid
    private var rtmp: Rtmp?, target: (address: String, key: String)?, tries = 0, turnNo = 0, bitrate = 3_000_000
    private var writer: AVAssetWriter?, wVideo: AVAssetWriterInput?, wAudio: AVAssetWriterInput?, adaptor: AVAssetWriterInputPixelBufferAdaptor?, wStarted = false
    private var stillTimer: DispatchSourceTimer?

    // MARK: camera

    func prepare(_ done: @escaping (String?) -> Void) {
        #if targetEnvironment(simulator)
        TestFeed.shared.start(queue, picture: { self.picture($0) }, sound: { self.sound($0) })
        done(nil)
        return
        #else
        ask(done)
        #endif
    }
    private func ask(_ done: @escaping (String?) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { cam in
            AVCaptureDevice.requestAccess(for: .audio) { mic in
                self.queue.async {
                    var why: String?
                    if cam { self.build(mic) } else { why = "Allow the camera in Settings" }
                    let said = why
                    DispatchQueue.main.async { done(said ?? (mic ? nil : "The microphone is off. Allow it in Settings")) }
                }
            }
        }
    }
    private func build(_ mic: Bool) {
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        addCamera()
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOut.alwaysDiscardsLateVideoFrames = true
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        if mic, let d = AVCaptureDevice.default(for: .audio), let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) {
            session.addInput(i)
            audioOut.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        }
        session.commitConfiguration()
        orient()
        session.startRunning()
    }
    private func addCamera() {
        if let c = camera { session.removeInput(c); camera = nil }
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position), let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) else { return }
        session.addInput(i)
        camera = i
        if (try? d.lockForConfiguration()) != nil {
            if d.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            d.unlockForConfiguration()
        }
    }
    private func orient() {
        guard let c = videoOut.connection(with: .video) else { return }
        if c.isVideoOrientationSupported { c.videoOrientation = angle }
        if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .standard }
    }
    func turn(_ o: UIInterfaceOrientation) { queue.async { self.angle = o == .landscapeLeft ? .landscapeLeft : .landscapeRight; self.orient() } }
    func flip() { queue.async { self.position = self.position == .back ? .front : .back; self.session.beginConfiguration(); self.addCamera(); self.session.commitConfiguration(); self.orient() } }
    func zoom(_ factor: CGFloat) -> CGFloat {
        guard let d = camera?.device, (try? d.lockForConfiguration()) != nil else { return 1 }
        let z = max(1, min(factor, min(8, d.activeFormat.videoMaxZoomFactor)))
        d.videoZoomFactor = z
        d.unlockForConfiguration()
        return z
    }
    func close() { stopLive(); queue.async { self.session.stopRunning() } }

    /// The newest picture of the graphics page, with a clear background.
    func show(_ image: CGImage) {
        let sx = CGFloat(Studio.width) / CGFloat(image.width), sy = CGFloat(Studio.height) / CGFloat(image.height)
        let i = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        layerLock.lock(); graphics = i; layerLock.unlock()
    }

    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput s: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOut { sound(s) } else { picture(s) }
    }
    private func picture(_ s: CMSampleBuffer) {
        guard isLive || isRecording, let src = CMSampleBufferGetImageBuffer(s), let dst = buffer() else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(s)
        var i = CIImage(cvPixelBuffer: src)
        let k = max(CGFloat(Studio.width) / i.extent.width, CGFloat(Studio.height) / i.extent.height)
        let box = CGRect(x: 0, y: 0, width: Studio.width, height: Studio.height)
        i = i.transformed(by: CGAffineTransform(scaleX: k, y: k))
        i = i.transformed(by: CGAffineTransform(translationX: (box.width - i.extent.width) / 2 - i.extent.minX, y: (box.height - i.extent.height) / 2 - i.extent.minY))
        layerLock.lock(); let g = graphics; layerLock.unlock()
        if let g = g { i = g.composited(over: i) }
        context.render(i, to: dst, bounds: box, colorSpace: CGColorSpaceCreateDeviceRGB())
        if isLive { encode(dst, t) }
        write(dst, t)
    }
    private func buffer() -> CVPixelBuffer? {
        if pool == nil {
            let a: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Studio.width, kCVPixelBufferHeightKey as String: Studio.height, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &pool)
        }
        guard let p = pool else { return nil }
        var b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, p, &b)
        return b
    }
    private func ms(_ t: CMTime) -> Int {
        if !zero.isValid { zero = t }
        return max(0, Int(CMTimeGetSeconds(CMTimeSubtract(t, zero)) * 1000))
    }

    // MARK: video encoder

    private func makeEncoder() {
        dropEncoder()
        var e: VTCompressionSession?
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(Studio.width), height: Int32(Studio.height), codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &e) == noErr, let v = e else { return }
        VTSessionSetProperty(v, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(v, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(v, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(v, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 30))
        VTSessionSetProperty(v, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTSessionSetProperty(v, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTCompressionSessionPrepareToEncodeFrames(v)
        encoder = v
        lastKey = .invalid
    }
    private func dropEncoder() { if let e = encoder { VTCompressionSessionInvalidate(e); encoder = nil } }
    private func encode(_ b: CVPixelBuffer, _ t: CMTime) {
        if encoder == nil { makeEncoder() }
        guard let e = encoder else { return }
        let time = ms(t)
        let key = forceKey || !lastKey.isValid || CMTimeGetSeconds(CMTimeSubtract(t, lastKey)) >= 2
        if key { lastKey = t; forceKey = false }
        let p = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let r = VTCompressionSessionEncodeFrame(e, imageBuffer: b, presentationTimeStamp: t, duration: .invalid, frameProperties: p, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let s = sample, CMSampleBufferDataIsReady(s) else { return }
            self?.queue.async { self?.encoded(s, time) }
        }
        if r != noErr { dropEncoder() }
    }
    private func encoded(_ s: CMSampleBuffer, _ time: Int) {
        guard let r = rtmp, let block = CMSampleBufferGetDataBuffer(s) else { return }
        let info = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]]
        let key = !((info?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if key, let f = CMSampleBufferGetFormatDescription(s), let h = header(f) { r.videoHeader = h }
        let n = CMBlockBufferGetDataLength(block)
        var d = Data(count: n)
        let ok = d.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) -> OSStatus in
            guard let a = p.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: a)
        }
        if ok == noErr { r.video(d, key: key, time: time) }
    }
    private func header(_ f: CMFormatDescription) -> Data? {
        func set(_ i: Int) -> Data? {
            var p: UnsafePointer<UInt8>?, n = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let a = p else { return nil }
            return Data(bytes: a, count: n)
        }
        guard let sps = set(0), let pps = set(1), sps.count > 3 else { return nil }
        var d = Data([1, sps[1], sps[2], sps[3], 0xFF, 0xE1])
        d.be16(UInt16(sps.count)); d.append(sps); d.append(1); d.be16(UInt16(pps.count)); d.append(pps)
        return d
    }

    // MARK: sound

    private func sound(_ s: CMSampleBuffer) {
        if muted { silence(s) }
        if isRecording, wStarted, let a = wAudio, a.isReadyForMoreMediaData { a.append(s) }
        guard isLive, let fd = CMSampleBufferGetFormatDescription(s), let sd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return }
        let n = AVAudioFrameCount(CMSampleBufferGetNumSamples(s))
        if n == 0 { return }
        if converter == nil || pcm?.sampleRate != sd.pointee.mSampleRate {
            guard let f = AVAudioFormat(streamDescription: sd) else { return }
            var o = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
            guard let of = AVAudioFormat(streamDescription: &o), let c = AVAudioConverter(from: f, to: of) else { return }
            c.bitRate = 96000
            converter = c
            pcm = f
            aacStart = .invalid
        }
        guard let c = converter, let f = pcm, let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: n) else { return }
        b.frameLength = n
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(s, at: 0, frameCount: Int32(n), into: b.mutableAudioBufferList) == noErr else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(s)
        // a gap in the sound starts the count again
        if !aacStart.isValid || abs(CMTimeGetSeconds(CMTimeSubtract(t, aacNext))) > 0.3 { aacStart = t; aacCount = 0 }
        aacNext = CMTimeAdd(t, CMTime(value: CMTimeValue(n), timescale: CMTimeScale(f.sampleRate)))
        rtmp?.audioHeader = Data([0x11, 0x88]) // AAC-LC, 48 kHz, one channel
        let given = Box(false)
        while true {
            let o = AVAudioCompressedBuffer(format: c.outputFormat, packetCapacity: 8, maximumPacketSize: max(c.maximumOutputPacketSize, 1536))
            var err: NSError?
            let r = c.convert(to: o, error: &err) { _, st in
                if given.v { st.pointee = .noDataNow; return nil }
                given.v = true
                st.pointee = .haveData
                return b
            }
            guard r != .error, o.packetCount > 0, let pd = o.packetDescriptions else { break }
            for i in 0..<Int(o.packetCount) {
                let p = pd[i]
                let d = Data(bytes: o.data.advanced(by: Int(p.mStartOffset)), count: Int(p.mDataByteSize))
                rtmp?.audio(d, time: ms(CMTimeAdd(aacStart, CMTime(value: CMTimeValue(aacCount * 1024), timescale: 48000))))
                aacCount += 1
            }
            if r != .haveData { break }
        }
    }
    private func silence(_ s: CMSampleBuffer) {
        guard let b = CMSampleBufferGetDataBuffer(s) else { return }
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: b, offsetIntoDestination: 0, dataLength: CMBlockBufferGetDataLength(b))
    }

    // MARK: live

    func goLive(address: String, key: String) {
        queue.async {
            self.target = (address, key)
            self.tries = 0
            self.connect()
        }
    }
    private func connect() {
        guard let t = target else { return }
        state(tries == 0 ? "Connecting" : "Connecting again", false)
        zero = .invalid
        aacStart = .invalid
        forceKey = true
        do {
            turnNo += 1
            let mine = turnNo
            let r = try Rtmp(address: t.address, key: t.key, onOpen: { [weak self] in
                self?.queue.async {
                    guard let self = self, self.turnNo == mine, self.target != nil || self.rtmp != nil else { return }
                    self.tries = 0
                    self.forceKey = true
                    let since = Date()
                    DispatchQueue.main.async { if self.liveSince == nil { self.liveSince = since }; self.onOpen?() }
                    self.state("LIVE", true)
                }
            }, onFail: { [weak self] why in
                self?.queue.async {
                    guard let self = self, self.turnNo == mine, self.target != nil || self.rtmp != nil else { return }
                    self.rtmp = nil
                    guard self.target != nil else { return }
                    if why.contains("refused") || self.tries >= 20 { self.target = nil; self.dropEncoder(); DispatchQueue.main.async { self.liveSince = nil }; self.state(why, false); return }
                    self.tries += 1
                    self.state(why + ". Connecting again", false)
                    self.queue.asyncAfter(deadline: .now() + min(8, Double(self.tries) * 2)) { if self.rtmp == nil { self.connect() } }
                }
            })
            rtmp = r
            r.start(width: Studio.width, height: Studio.height, bitrate: bitrate, rate: 48000)
        } catch let e as LiveError { target = nil; state(e.text, false) } catch { target = nil; state("Could not start", false) }
    }
    func stopLive() {
        queue.async {
            self.target = nil
            self.rtmp?.stop()
            self.rtmp = nil
            self.dropEncoder()
            DispatchQueue.main.async { self.liveSince = nil }
            self.state("", false)
        }
    }
    private func state(_ s: String, _ good: Bool) { DispatchQueue.main.async { self.onState?(s, good) } }
    var slow: Bool { (rtmp?.waiting ?? 0) > 500_000 }

    /// iOS stops the camera and the encoder in the background.
    func background(_ yes: Bool) {
        queue.async {
            self.stillTimer?.cancel()
            self.stillTimer = nil
            self.dropEncoder()
            self.forceKey = true
            guard yes, self.isLive else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in
                guard let self = self else { return }
                self.rtmp?.still(time: self.ms(CMClockGetTime(CMClockGetHostTimeClock())))
            }
            t.resume()
            self.stillTimer = t
        }
    }

    // MARK: recording

    func record(_ done: @escaping (String?) -> Void) {
        queue.async {
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("match-\(Int(Date().timeIntervalSince1970)).mp4")
            guard let w = try? AVAssetWriter(outputURL: u, fileType: .mp4) else { DispatchQueue.main.async { done("The recording could not start") }; return }
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Studio.width, AVVideoHeightKey: Studio.height, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000]])
            v.expectsMediaDataInRealTime = true
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000])
            a.expectsMediaDataInRealTime = true
            self.adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: nil)
            if w.canAdd(v) { w.add(v) }
            if w.canAdd(a) { w.add(a) }
            w.movieFragmentInterval = CMTime(value: 5, timescale: 1)
            self.wVideo = v
            self.wAudio = a
            self.writer = w
            self.wStarted = false
            let ok = w.startWriting()
            if ok { self.recordingSince = Date() } else { self.writer = nil }
            DispatchQueue.main.async { done(ok ? nil : "The recording could not start") }
        }
    }
    private func write(_ b: CVPixelBuffer, _ t: CMTime) {
        guard isRecording, let w = writer, w.status == .writing, let v = wVideo else { return }
        if !wStarted { w.startSession(atSourceTime: t); wStarted = true }
        if v.isReadyForMoreMediaData { adaptor?.append(b, withPresentationTime: t) }
    }
    func stopRecording(_ done: @escaping (String) -> Void) {
        queue.async {
            guard let w = self.writer, self.isRecording else { return }
            self.recordingSince = nil
            self.writer = nil
            guard self.wStarted, w.status == .writing else { w.cancelWriting(); DispatchQueue.main.async { done("Nothing was recorded") }; return }
            self.wVideo?.markAsFinished()
            self.wAudio?.markAsFinished()
            w.finishWriting {
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { s in
                    guard s == .authorized || s == .limited else { DispatchQueue.main.async { done("Allow Photos in Settings to save the video") }; return }
                    PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: w.outputURL) }) { ok, _ in
                        if ok { try? FileManager.default.removeItem(at: w.outputURL) }
                        DispatchQueue.main.async { done(ok ? "Saved in Photos" : "The video could not be saved") }
                    }
                }
            }
        }
    }
}
