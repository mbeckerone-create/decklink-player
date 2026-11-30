import AVFoundation
import MediaToolbox
import DeckLinkBridge

/// Pulls decoded audio out of AVPlayer with an MTAudioProcessingTap, converts it to
/// 48 kHz / 16-bit / stereo, and hands it to the DeckLink output as embedded audio.
/// Can also silence the Mac's own audio output.
final class AudioTapProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var _output: DLOutput?
    private var _monitorLocally = true

    var output: DLOutput? {
        get { lock.withLock { _output } }
        set { lock.withLock { _output = newValue } }
    }

    var monitorLocally: Bool {
        get { lock.withLock { _monitorLocally } }
        set { lock.withLock { _monitorLocally = newValue } }
    }

    // Audio-thread state.
    fileprivate var format = AudioStreamBasicDescription()
    private var resamplePosition: Double = 0
    private var lastLeft: Float = 0
    private var lastRight: Float = 0
    private var scratch: [Int16] = []

    fileprivate func prepare(format: AudioStreamBasicDescription) {
        self.format = format
        resamplePosition = 0
        lastLeft = 0
        lastRight = 0
    }

    func makeAudioMix(for track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: tapInit,
            finalize: tapFinalize,
            prepare: tapPrepare,
            unprepare: nil,
            process: tapProcess)

        var unmanagedTap: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                kMTAudioProcessingTapCreationFlag_PostEffects, &unmanagedTap)
        guard status == noErr, let tap = unmanagedTap?.takeRetainedValue() else {
            Unmanaged.passUnretained(self).release()
            return nil
        }

        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }

    fileprivate func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        defer {
            if !monitorLocally {
                for buffer in buffers where buffer.mData != nil {
                    memset(buffer.mData, 0, Int(buffer.mDataByteSize))
                }
            }
        }

        guard frameCount > 0, let output, output.isRunning else { return }
        guard format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else { return }

        let channels = Int(format.mChannelsPerFrame)
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0

        // Resolve left/right sample accessors.
        let left: (Int) -> Float
        let right: (Int) -> Float
        if nonInterleaved {
            guard let l = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
            let r = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) ?? l : l
            left = { l[$0] }
            right = { r[$0] }
        } else {
            guard let p = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
            let stride = max(channels, 1)
            let rOffset = channels > 1 ? 1 : 0
            left = { p[$0 * stride] }
            right = { p[$0 * stride + rOffset] }
        }

        // Linear resample to 48 kHz (a no-op copy when the source is already 48 kHz).
        let step = format.mSampleRate / 48_000.0
        let estimated = Int(Double(frameCount) / step) + 4
        if scratch.count < estimated * 2 { scratch = [Int16](repeating: 0, count: estimated * 2) }

        var produced = 0
        var pos = resamplePosition
        let last = frameCount - 1
        scratch.withUnsafeMutableBufferPointer { out in
            while pos <= Double(last) && produced < estimated {
                let i0 = Int(pos.rounded(.down))
                let frac = Float(pos - Double(i0))
                let l0 = i0 < 0 ? lastLeft : left(i0)
                let r0 = i0 < 0 ? lastRight : right(i0)
                let l1 = left(min(i0 + 1, last))
                let r1 = right(min(i0 + 1, last))
                out[produced * 2] = toInt16(l0 + (l1 - l0) * frac)
                out[produced * 2 + 1] = toInt16(r0 + (r1 - r0) * frac)
                produced += 1
                pos += step
            }
            output.writeAudioSamples(out.baseAddress!, frameCount: UInt32(produced))
        }
        resamplePosition = pos - Double(frameCount)
        lastLeft = left(last)
        lastRight = right(last)
    }
}

@inline(__always)
private func toInt16(_ x: Float) -> Int16 {
    Int16(max(-1, min(1, x)) * 32767)
}

private func processor(_ tap: MTAudioProcessingTap) -> AudioTapProcessor {
    Unmanaged<AudioTapProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
}

private let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    Unmanaged<AudioTapProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, format in
    processor(tap).prepare(format: format.pointee)
}

private let tapProcess: MTAudioProcessingTapProcessCallback = { tap, frames, _, bufferList, framesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, nil, framesOut)
    guard status == noErr else { return }
    processor(tap).process(bufferList, frameCount: Int(framesOut.pointee))
}
