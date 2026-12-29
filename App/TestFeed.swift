#if targetEnvironment(simulator)
import AVFoundation

/// The simulator has no camera: a moving pattern and a tone stand in for it in the automatic test.
final class TestFeed {
    static let shared = TestFeed()
    private var timer: DispatchSourceTimer?, n = 0, samples = 0

    func start(_ queue: DispatchQueue, picture: @escaping (CMSampleBuffer) -> Void, sound: @escaping (CMSampleBuffer) -> Void) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let zero = CMClockGetTime(CMClockGetHostTimeClock())
        t.schedule(deadline: .now(), repeating: 1.0 / 30)
        t.setEventHandler { [self] in
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if let s = image(now) { picture(s) }
            n += 1
            while CMTimeAdd(zero, CMTime(value: CMTimeValue(samples), timescale: 44100)) < now {
                if let s = tone(CMTimeAdd(zero, CMTime(value: CMTimeValue(samples), timescale: 44100))) { sound(s) }
                samples += 1024
            }
        }
        t.resume()
        timer = t
    }
    private func image(_ time: CMTime) -> CMSampleBuffer? {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &b)
        guard let p = b else { return nil }
        CVPixelBufferLockBaseAddress(p, [])
        let row = CVPixelBufferGetBytesPerRow(p), a = CVPixelBufferGetBaseAddress(p)!
        for y in 0..<720 { memset(a + y * row, Int32(40 + ((y + n * 4) / 90 % 2) * 60), 1280 * 4) }
        CVPixelBufferUnlockBaseAddress(p, [])
        var f: CMVideoFormatDescription?, s: CMSampleBuffer?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: p, formatDescriptionOut: &f)
        guard let d = f else { return nil }
        var i = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: p, formatDescription: d, sampleTiming: &i, sampleBufferOut: &s)
        return s
    }
    private func tone(_ time: CMTime) -> CMSampleBuffer? {
        guard let f = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 1, interleaved: true), let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 1024), let c = b.int16ChannelData else { return nil }
        b.frameLength = 1024
        for i in 0..<1024 { c[0][i] = Int16(9000 * sin(Double(samples + i) * 440 * 2 * Double.pi / 44100)) }
        var s: CMSampleBuffer?, i = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44100), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: f.formatDescription, sampleCount: 1024, sampleTimingEntryCount: 1, sampleTimingArray: &i, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &s)
        guard let o = s else { return nil }
        CMSampleBufferSetDataBufferFromAudioBufferList(o, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: b.audioBufferList)
        return o
    }
}
#endif
