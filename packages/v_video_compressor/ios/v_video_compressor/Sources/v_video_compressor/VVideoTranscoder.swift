import AVFoundation
import Foundation
import VideoToolbox

/// Exports a video as a `VVideoTranscodePlan` says, with a reader and a writer:
/// H.264 at the plan's frame and bitrate, the picture laid upright, and the
/// sound copied, encoded again as AAC-LC or left out. The header of the MP4 is
/// written first, as the preset export writes it.
final class VVideoTranscoder {
    enum TranscodeError: LocalizedError {
        case cancelled
        case noVideoTrack
        case cannotRead(String)
        case cannotWrite(String)

        var errorDescription: String? {
            switch self {
            case .cancelled: return "Compression was cancelled"
            case .noVideoTrack: return "No video track found"
            case let .cannotRead(reason): return "Video cannot be read: \(reason)"
            case let .cannotWrite(reason): return "Video cannot be written: \(reason)"
            }
        }
    }

    private let asset: AVAsset
    private let plan: VVideoTranscodePlan
    private let outputURL: URL

    private let videoQueue = DispatchQueue(label: "v_video_compressor.transcode.video")
    private let audioQueue = DispatchQueue(label: "v_video_compressor.transcode.audio")
    private let lock = NSLock()
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private var progressValue: Float = 0
    private var cancelled = false

    init(asset: AVAsset, plan: VVideoTranscodePlan, outputURL: URL) {
        self.asset = asset
        self.plan = plan
        self.outputURL = outputURL
    }

    /// How far the export is, 0 to 1, by the time of the last picture written.
    var progress: Float {
        lock.lock()
        defer { lock.unlock() }
        return progressValue
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Stops the export; `start`'s completion is then called with
    /// `TranscodeError.cancelled` and no file is left.
    func cancel() {
        lock.lock()
        cancelled = true
        let reader = self.reader
        lock.unlock()
        // The pending reads return nothing after this, which ends both tracks.
        reader?.cancelReading()
    }

    /// Runs the export. `completion` is called once, on the main queue.
    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        let finish: (Result<Void, Error>) -> Void = { result in
            if case .failure = result {
                try? FileManager.default.removeItem(at: self.outputURL)
            }
            DispatchQueue.main.async { completion(result) }
        }

        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            finish(.failure(TranscodeError.noVideoTrack))
            return
        }

        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            finish(.failure(error))
            return
        }
        writer.shouldOptimizeForNetworkUse = true

        let videoOutput = makeVideoOutput(track: videoTrack)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings())
        videoInput.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            finish(.failure(TranscodeError.cannotWrite("the video settings were refused")))
            return
        }
        reader.add(videoOutput)
        writer.add(videoInput)

        var audioPair: (AVAssetReaderOutput, AVAssetWriterInput)?
        do {
            audioPair = try makeAudio(reader: reader, writer: writer)
        } catch {
            finish(.failure(error))
            return
        }

        lock.lock()
        self.reader = reader
        self.writer = writer
        let cancelledBeforeStart = cancelled
        lock.unlock()
        if cancelledBeforeStart {
            finish(.failure(TranscodeError.cancelled))
            return
        }

        guard reader.startReading() else {
            finish(.failure(TranscodeError.cannotRead(reader.error?.localizedDescription ?? "unknown")))
            return
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            finish(.failure(TranscodeError.cannotWrite(writer.error?.localizedDescription ?? "unknown")))
            return
        }
        writer.startSession(atSourceTime: .zero)

        let duration = CMTimeGetSeconds(asset.duration)
        let tracks = DispatchGroup()
        pump(from: videoOutput, to: videoInput, reader: reader, on: videoQueue, group: tracks) { sample in
            guard duration.isFinite, duration > 0 else { return }
            let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            guard time.isFinite else { return }
            self.lock.lock()
            self.progressValue = Float(max(0, min(1, time / duration)))
            self.lock.unlock()
        }
        if let (audioOutput, audioInput) = audioPair {
            pump(from: audioOutput, to: audioInput, reader: reader, on: audioQueue, group: tracks, each: nil)
        }

        tracks.notify(queue: videoQueue) {
            if self.isCancelled {
                writer.cancelWriting()
                finish(.failure(TranscodeError.cancelled))
            } else if reader.status == .failed {
                writer.cancelWriting()
                finish(.failure(TranscodeError.cannotRead(reader.error?.localizedDescription ?? "unknown")))
            } else if writer.status == .failed {
                finish(.failure(TranscodeError.cannotWrite(writer.error?.localizedDescription ?? "unknown")))
            } else {
                writer.finishWriting {
                    if writer.status == .completed {
                        finish(.success(()))
                    } else {
                        finish(.failure(TranscodeError.cannotWrite(writer.error?.localizedDescription ?? "unknown")))
                    }
                }
            }
        }
    }

    // MARK: - Video

    /// The frames as a player would show them, rendered into the plan's frame.
    /// The composition is what turns the pixels upright and what brings a
    /// wide-gamut or HDR source down to the BT.709 the output declares.
    private func makeVideoOutput(track: AVAssetTrack) -> AVAssetReaderOutput {
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: plan.width, height: plan.height)
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(plan.frameRate))
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: asset.duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(plan.transform, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]

        let output = AVAssetReaderVideoCompositionOutput(
            videoTracks: [track],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
        )
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        return output
    }

    /// How far above the asked bitrate any one second of the video may go.
    /// The average bitrate alone is a wish to the encoder: at the low rates
    /// of a message with a size limit it came out 20 to 50 % over. With this
    /// ceiling on every second the whole file lands on the asked rate.
    private static let peakOverAverage = 1.5

    private func videoSettings() -> [String: Any] {
        let bytesASecond = Double(plan.videoBitrate) / 8
        return [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: plan.videoBitrate,
                // [bytes, seconds]: no more than so many bytes in any such window.
                kVTCompressionPropertyKey_DataRateLimits as String: [
                    Int(bytesASecond * Self.peakOverAverage), 1,
                ],
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: plan.frameRate,
            ],
        ]
    }

    // MARK: - Audio

    private func makeAudio(
        reader: AVAssetReader,
        writer: AVAssetWriter
    ) throws -> (AVAssetReaderOutput, AVAssetWriterInput)? {
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { return nil }

        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        switch plan.audio {
        case .none:
            return nil

        case .passthrough:
            let track = audioTracks[0]
            output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let hint = track.formatDescriptions.first.map { $0 as! CMFormatDescription }
            input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)

        case let .encode(bitrate, sampleRate, channels):
            // The mix output decodes every sound track into one PCM stream at
            // the asked sample rate and channels, mixing down where it must.
            let mix = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            )
            output = mix
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
            input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: Self.encodableBitrate(bitrate, sampleRate: sampleRate, channels: channels),
                    AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
                ]
            )
        }

        input.expectsMediaDataInRealTime = false
        guard reader.canAdd(output), writer.canAdd(input) else {
            throw TranscodeError.cannotWrite("the audio settings were refused")
        }
        reader.add(output)
        writer.add(input)
        return (output, input)
    }

    /// The bitrate the AAC encoder takes at this sample rate and channel
    /// count that is nearest to the asked one from below, or its lowest. An
    /// encoder given a rate outside its list fails the whole export.
    static func encodableBitrate(_ asked: Int, sampleRate: Int, channels: Int) -> Int {
        guard
            let pcm = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(sampleRate),
                channels: AVAudioChannelCount(channels),
                interleaved: true
            ),
            let aac = AVAudioFormat(settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
            ]),
            let rates = AVAudioConverter(from: pcm, to: aac)?.applicableEncodeBitRates?.map({ $0.intValue }),
            !rates.isEmpty
        else {
            return asked
        }
        return rates.filter { $0 <= asked }.max() ?? rates.min() ?? asked
    }

    // MARK: - Pump

    /// Moves one track's samples from the reader to the writer for as long as
    /// the writer asks, and leaves `group` when the track has ended, failed or
    /// been cancelled.
    private func pump(
        from output: AVAssetReaderOutput,
        to input: AVAssetWriterInput,
        reader: AVAssetReader,
        on queue: DispatchQueue,
        group: DispatchGroup,
        each: ((CMSampleBuffer) -> Void)?
    ) {
        group.enter()
        var ended = false
        input.requestMediaDataWhenReady(on: queue) {
            guard !ended else { return }
            while input.isReadyForMoreMediaData {
                guard !self.isCancelled,
                      reader.status == .reading,
                      let sample = output.copyNextSampleBuffer() else {
                    ended = true
                    break
                }
                each?(sample)
                if !input.append(sample) {
                    // The writer has failed: nothing more can be written.
                    reader.cancelReading()
                    ended = true
                    break
                }
            }
            if ended {
                input.markAsFinished()
                group.leave()
            }
        }
    }
}
