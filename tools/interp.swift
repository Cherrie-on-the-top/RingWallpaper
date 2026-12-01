// 两个子命令：
//   interp mids <in.raw> <宽> <高> <mids.raw>
//       in.raw：uint8 灰度 30fps 帧（stabilize.py 输出），首尾可无缝循环。
//       用 Apple ML 插帧（VTFrameRateConversion）在每对相邻帧 (i, i+1) 正中插一帧，
//       包括最后一帧 -> 第 0 帧这一对。插值帧按 uint8 顺序写入 mids.raw。
//   interp encode <宽> <高> <帧率> <out.mp4> [码率]
//       从 stdin 读 uint16 灰度帧（0..65535），编码成 10-bit HEVC（灰度在亮度平面，色度中性）。
import AVFoundation
import VideoToolbox

let args = CommandLine.arguments

func readExactly(_ fh: FileHandle, _ n: Int) -> Data? {
    var d = Data(capacity: n)
    while d.count < n {
        guard let chunk = try? fh.read(upToCount: n - d.count), !chunk.isEmpty else { return nil }
        d.append(chunk)
    }
    return d
}

// MARK: - mids

func runMids() throws {
    let inPath = args[2], W = Int(args[3])!, H = Int(args[4])!, outPath = args[5]
    let frameBytes = W * H
    let data = try Data(contentsOf: URL(fileURLWithPath: inPath), options: .alwaysMapped)
    precondition(data.count > 0 && data.count % frameBytes == 0, "输入大小 \(data.count) 不是 \(W)x\(H) 的整数倍：宽高是否写对？")
    let N = data.count / frameBytes
    print("输入 \(N) 帧 \(W)x\(H)")

    guard let config = VTFrameRateConversionConfiguration(
        frameWidth: W, frameHeight: H, usePrecomputedFlow: false,
        qualityPrioritization: .quality, revision: VTFrameRateConversionConfiguration.defaultRevision)
    else { fatalError("插帧不支持这个分辨率") }
    let processor = VTFrameProcessor()
    try processor.startSession(configuration: config)

    func makeBuffer(_ attrs: [String: Any]) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let r = CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &pb)
        precondition(r == kCVReturnSuccess, "CVPixelBufferCreate \(r)")
        return pb!
    }
    let half: [UInt16] = (0..<256).map { Float16(Float($0) / 255).bitPattern }
    let one = Float16(1).bitPattern
    func fill(_ pb: CVPixelBuffer, frame i: Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)!, stride = CVPixelBufferGetBytesPerRow(pb)
        data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            let s = src.bindMemory(to: UInt8.self).baseAddress! + i * frameBytes
            for y in 0..<H {
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                let srow = s + y * W
                for x in 0..<W {
                    let v = half[Int(srow[x])]
                    row[4 * x] = v; row[4 * x + 1] = v; row[4 * x + 2] = v; row[4 * x + 3] = one
                }
            }
        }
    }

    FileManager.default.createFile(atPath: outPath, contents: nil)
    let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
    var cur = makeBuffer(config.sourcePixelBufferAttributes), nxt = makeBuffer(config.sourcePixelBufferAttributes)
    let dst = makeBuffer(config.destinationPixelBufferAttributes)
    var row8 = [UInt8](repeating: 0, count: frameBytes)
    fill(cur, frame: 0)
    let t0 = Date()
    for i in 0..<N {
        fill(nxt, frame: (i + 1) % N)
        // 循环点那一对（最后一帧 -> 第 0 帧）在时间上接在最后一帧之后。
        let fA = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30))!
        let fB = VTFrameProcessorFrame(buffer: nxt, presentationTimeStamp: CMTime(value: CMTimeValue(i + 1), timescale: 30))!
        let fD = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: CMTime(value: CMTimeValue(2 * i + 1), timescale: 60))!
        let params = VTFrameRateConversionParameters(
            sourceFrame: fA, nextFrame: fB, opticalFlow: nil, interpolationPhase: [0.5],
            submissionMode: .sequential, destinationFrames: [fD])!
        // Swift 的 async 重载会在 GPU 写完前返回（输出全黑），必须用回调版本等它真正完成。
        let sem = DispatchSemaphore(value: 0)
        var procErr: Error?
        processor.process(parameters: params) { _, err in procErr = err; sem.signal() }
        sem.wait()
        if let procErr { fatalError("插帧失败：\(procErr)") }

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        let base = CVPixelBufferGetBaseAddress(dst)!, stride = CVPixelBufferGetBytesPerRow(dst)
        for y in 0..<H {
            let px = (base + y * stride).assumingMemoryBound(to: Float16.self)
            for x in 0..<W {
                let v = Float(px[4 * x] + px[4 * x + 1] + px[4 * x + 2]) / 3
                row8[y * W + x] = UInt8(min(max(v, 0), 1) * 255 + 0.5)
            }
        }
        CVPixelBufferUnlockBaseAddress(dst, .readOnly)
        try out.write(contentsOf: row8)
        swap(&cur, &nxt)
        if (i + 1) % 60 == 0 { print(String(format: "  %d/%d  %.1fs", i + 1, N, Date().timeIntervalSince(t0))) }
    }
    processor.endSession()
    try out.close()
    print("完成：\(N) 个插值帧 -> \(outPath)")
}

// MARK: - encode

func runEncode() throws {
    let W = Int(args[2])!, H = Int(args[3])!, fps = Int32(args[4])!, outURL = URL(fileURLWithPath: args[5])
    let bitrate = args.count > 6 ? Int(args[6])! : 100_000_000  // 可选第 6 个参数：码率（bit/s）
    try? FileManager.default.removeItem(at: outURL)
    let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc,
        AVVideoWidthKey: W, AVVideoHeightKey: H,
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ],
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: Int(fps),
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            AVVideoAllowFrameReorderingKey: true,
        ],
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ])
    writer.add(input)
    precondition(writer.startWriting(), "startWriting: \(String(describing: writer.error))")
    writer.startSession(atSourceTime: .zero)

    let stdin = FileHandle.standardInput
    var i: Int64 = 0
    while let frame = readExactly(stdin, W * H * 2) {
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
        let out = pb!
        CVPixelBufferLockBaseAddress(out, [])
        let yBase = CVPixelBufferGetBaseAddressOfPlane(out, 0)!, yStride = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        frame.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let s = raw.bindMemory(to: UInt16.self)
            for y in 0..<H {
                let row = (yBase + y * yStride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<W {
                    // 0..65535 -> 10-bit 视频范围 64..940，放在 16 位的高 10 位
                    row[x] = UInt16(64 + (UInt32(s[y * W + x]) * 876 + 32767) / 65535) << 6
                }
            }
        }
        let cBase = CVPixelBufferGetBaseAddressOfPlane(out, 1)!, cStride = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        for y in 0..<CVPixelBufferGetHeightOfPlane(out, 1) {
            let row = (cBase + y * cStride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<(2 * CVPixelBufferGetWidthOfPlane(out, 1)) { row[x] = 512 << 6 }
        }
        CVPixelBufferUnlockBaseAddress(out, [])
        while !input.isReadyForMoreMediaData { usleep(2000) }
        precondition(adaptor.append(out, withPresentationTime: CMTime(value: i, timescale: fps)),
                     "append: \(String(describing: writer.error))")
        i += 1
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    precondition(writer.status == .completed, "写入失败：\(String(describing: writer.error))")
    print("完成：\(i) 帧 \(fps)fps -> \(outURL.path)")
}

switch args.count > 1 ? args[1] : "" {
case "mids": try runMids()
case "encode": try runEncode()
default: print("用法：interp mids <in.raw> <宽> <高> <mids.raw> | interp encode <宽> <高> <帧率> <out.mp4>"); exit(2)
}
