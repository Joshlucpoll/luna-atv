import AVFoundation
import LiveKitWebRTC
import UIKit

/// Shows WebRTC frames through AVSampleBufferDisplayLayer (works in the simulator, unlike
/// LKRTCMTLVideoView, and is tvOS's native path for low-latency video).
final class VideoLayerView: UIView, LKRTCVideoRenderer {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    // Fetched once on the main thread: renderFrame runs on WebRTC's decode thread and must not touch UIView.layer.
    private var renderer: AVSampleBufferVideoRenderer!
    private var format: CMVideoFormatDescription?  // only touched from the (single) attached track's frame thread
    var onSize: ((CGSize) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        renderer = displayLayer.sampleBufferRenderer
        backgroundColor = .black
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }

    func setSize(_ size: CGSize) { DispatchQueue.main.async { self.onSize?(size) } }

    func renderFrame(_ frame: LKRTCVideoFrame?) {
        // shortcut: only hardware-decoded CVPixelBuffer frames; software (I420) frames are skipped.
        guard let pixelBuffer = (frame?.buffer as? LKRTCCVPixelBuffer)?.pixelBuffer else { return }
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pixelBuffer) {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        // Show each frame as soon as it arrives; cloud gaming wants latency, not smoothing.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // After the background or the screensaver, VideoToolbox needs a flush to decode again (not only on failure).
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }
}
