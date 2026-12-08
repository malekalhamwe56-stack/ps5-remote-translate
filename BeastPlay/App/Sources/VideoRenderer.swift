// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreVideo
import MetalFX
import MetalKit
import UIKit

/// Pictures waiting to be drawn, written by the video threads and read by the renderer.
/// Without frame generation the newest picture wins. With it, pictures are drawn one after
/// another at the rate they were made for, so a late or early arrival does not skip any.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CVPixelBuffer] = []
    private var current: CVPixelBuffer?
    private var rate = 0.0      // pictures a second the queue was made for; 0 means no pacing
    private var held = 0        // draws since the current picture first appeared
    private var total = 0
    private var changes = 0
    private var lastChange = 0  // `changes` as of the last draw
    private var dropped = 0
    private var windowStart: CFTimeInterval = 0
    private var windowDraws = 0
    private var windowShown = 0
    private var drawRate = 0
    private var shownRate = 0

    func add(_ pictures: [CVPixelBuffer], rate newRate: Double, slots: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let newest = pictures.last else { return }
        total += 1
        rate = newRate
        if newRate <= 0 {
            waiting.removeAll()
            current = newest
            changes += 1
            return
        }
        waiting.append(contentsOf: pictures)
        // Never let delay build up: beyond two spare pictures, jump to the newest frame's worth.
        if waiting.count > slots + 2 {
            let excess = waiting.count - slots
            waiting.removeFirst(excess)
            dropped += excess
        }
    }

    /// What the next draw should show. Call once per draw.
    func next() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        if now - windowStart >= 1 {
            let seconds = now - windowStart
            let usable = windowStart > 0 && seconds < 2
            drawRate = usable ? Int((Double(windowDraws) / seconds).rounded()) : 0
            shownRate = usable ? Int((Double(windowShown) / seconds).rounded()) : 0
            windowDraws = 0
            windowShown = 0
            windowStart = now
        }
        windowDraws += 1
        held += 1
        if rate > 0 && !waiting.isEmpty {
            let screen = drawRate > 0 ? Double(drawRate) : 120
            let hold = max(1, Int((screen / rate).rounded()))
            if current == nil || held >= hold {
                // A screen slower than the pictures takes every second (or fourth) one, evenly.
                let step = min(max(1, Int((rate / screen).rounded())), waiting.count)
                current = waiting[step - 1]
                waiting.removeFirst(step)
                changes += 1
            }
        }
        if changes != lastChange {
            lastChange = changes
            held = 0
            windowShown += 1
        }
        return current
    }

    /// Changes whenever the picture to draw changes (pooled buffers get reused).
    var serial: Int {
        lock.lock(); defer { lock.unlock() }
        return lastChange
    }

    /// Different pictures drawn by the app in the last full second.
    var shownPerSecond: Int {
        lock.lock(); defer { lock.unlock() }
        return CACurrentMediaTime() - windowStart < 2 ? shownRate : 0
    }

    /// How often the screen was drawn in the last full second.
    var drawsPerSecond: Int {
        lock.lock(); defer { lock.unlock() }
        return CACurrentMediaTime() - windowStart < 2 ? drawRate : 0
    }

    /// Pictures thrown away to keep the delay short.
    var droppedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return dropped
    }

    var decodedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return total
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        waiting.removeAll()
        current = nil
        rate = 0
        held = 0
        total = 0
        changes = 0
        lastChange = 0
        dropped = 0
        windowStart = 0
        windowDraws = 0
        windowShown = 0
        drawRate = 0
        shownRate = 0
    }
}

/// Must match `ChromaUniforms` in ChromaShader.metal (96 bytes).
struct ChromaUniforms {
    var redOffset: SIMD2<Float>
    var blueOffset: SIMD2<Float>
    var redRadial: Float
    var blueRadial: Float
    var filterMode: UInt32
    var compareMode: UInt32
    var redTop: SIMD2<Float>
    var redBottom: SIMD2<Float>
    var redLeft: SIMD2<Float>
    var redRight: SIMD2<Float>
    var blueTop: SIMD2<Float>
    var blueBottom: SIMD2<Float>
    var blueLeft: SIMD2<Float>
    var blueRight: SIMD2<Float>
}

/// Must match `EdgeUniforms` in ChromaShader.metal (32 bytes).
struct EdgeUniforms {
    var picture: SIMD4<Float>
    var strength: Float
    var width: Float
    var sideStrength: Float
    var sideWidth: Float
}

/// Must match `GradeUniforms` in VideoShader.metal (18 floats).
struct GradeUniforms {
    var exposure: Float
    var contrast: Float
    var saturation: Float
    var vibrance: Float
    var temperature: Float
    var tint: Float
    var shadows: Float
    var highlights: Float
    var gamma: Float
    var black: Float
    var gainR: Float
    var gainG: Float
    var gainB: Float
    var hue: Float
    var sharpness: Float
    var upscaling: Float
    var clarity: Float
    var split: Float
}

final class RenderCore {
    static let shared: RenderCore? = RenderCore()
    static let outputFormat: MTLPixelFormat = .bgra8Unorm_srgb
    static let hdrFormat: MTLPixelFormat = .bgr10a2Unorm // holds PQ values

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let videoPipeline: any MTLRenderPipelineState
    let chromaPipeline: any MTLRenderPipelineState
    let patternPipeline: any MTLRenderPipelineState
    let resamplePipeline: any MTLRenderPipelineState
    let tonemapPipeline: any MTLRenderPipelineState
    let hdrVideoPipeline: any MTLRenderPipelineState
    let hdrChromaPipeline: any MTLRenderPipelineState
    let textureCache: CVMetalTextureCache

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary()
        else { return nil }

        func pipeline(_ vertex: String, _ fragment: String, _ format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = format
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard let video = pipeline("video_vertex", "video_fragment", .bgra8Unorm),
              let chroma = pipeline("chroma_vertex", "chroma_fragment", Self.outputFormat),
              let pattern = pipeline("video_vertex", "pattern_fragment", .bgra8Unorm),
              let resample = pipeline("video_vertex", "resample_fragment", .bgra8Unorm),
              let tonemap = pipeline("video_vertex", "tonemap_fragment", .bgra8Unorm),
              let hdrVideo = pipeline("video_vertex", "hdr_fragment", Self.hdrFormat),
              let hdrChroma = pipeline("chroma_vertex", "chroma_fragment", Self.hdrFormat),
              let cache
        else { return nil }

        self.device = device
        self.queue = queue
        videoPipeline = video
        chromaPipeline = chroma
        patternPipeline = pattern
        resamplePipeline = resample
        tonemapPipeline = tonemap
        hdrVideoPipeline = hdrVideo
        hdrChromaPipeline = hdrChroma
        textureCache = cache
    }
}

/// Holds objects the GPU still reads from.
private final class GPURetainer: @unchecked Sendable {
    let objects: [AnyObject]
    init(_ objects: [AnyObject]) { self.objects = objects }
}

/// Experimental: the converted picture is enlarged by Apple's MetalFX spatial scaler (not a
/// machine-learning model) to 3840x2160, and the screen pass then shrinks it to the screen.
private final class Supersampler {
    private let input: any MTLTexture
    private let scaler: any MTLFXSpatialScaler
    let output: any MTLTexture
    private var done: (ObjectIdentifier, Int)?

    init?(device: any MTLDevice, width: Int, height: Int) {
        // 1080p becomes 3840x2160; smaller streams are doubled.
        let factor = height >= 1080 ? 3840.0 / Double(width) : 2.0
        let outputWidth = Int((Double(width) * factor).rounded())
        let outputHeight = Int((Double(height) * factor).rounded())
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = width
        descriptor.inputHeight = height
        descriptor.outputWidth = outputWidth
        descriptor.outputHeight = outputHeight
        descriptor.colorTextureFormat = .bgra8Unorm
        descriptor.outputTextureFormat = .bgra8Unorm
        descriptor.colorProcessingMode = .perceptual
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device),
              let scaler = descriptor.makeSpatialScaler(device: device)
        else { return nil }

        func texture(_ w: Int, _ h: Int, _ usage: MTLTextureUsage) -> (any MTLTexture)? {
            let texture = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            texture.usage = usage
            texture.storageMode = .private
            return device.makeTexture(descriptor: texture)
        }
        guard let input = texture(width, height, scaler.colorTextureUsage.union([.renderTarget, .shaderRead])),
              let output = texture(outputWidth, outputHeight, scaler.outputTextureUsage.union(.shaderRead))
        else { return nil }
        self.scaler = scaler
        self.input = input
        self.output = output
    }

    func matches(width: Int, height: Int) -> Bool {
        input.width == width && input.height == height
    }

    /// Converts and enlarges a picture once; drawing the same one again reuses the result.
    func encode(_ commands: any MTLCommandBuffer, picture: ObjectIdentifier, count: Int,
                convert: (any MTLRenderCommandEncoder) -> Void) -> Bool {
        if let done, done == (picture, count) { return true }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = input
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
        convert(encoder)
        encoder.endEncoding()
        scaler.colorTexture = input
        scaler.outputTexture = output
        scaler.inputContentWidth = input.width
        scaler.inputContentHeight = input.height
        scaler.encode(commandBuffer: commands)
        done = (picture, count)
        return true
    }
}

/// Pass 1 converts, sharpens and grades the video at output size (or draws the calibration
/// pattern); pass 2 corrects the colour fringes.
final class VideoRenderer: NSObject, MTKViewDelegate {
    private let core: RenderCore
    private let model: AppModel
    private let applyCorrection: Bool
    private var corrected: (any MTLTexture)?   // sRGB view, read by pass 2
    private var raw: (any MTLTexture)?         // same memory, written by pass 1
    private var supersampler: Supersampler?

    init(core: RenderCore, model: AppModel, applyCorrection: Bool) {
        self.core = core
        self.model = model
        self.applyCorrection = applyCorrection
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    private func ensureTarget(width: Int, height: Int, hdr: Bool) {
        let format = hdr ? RenderCore.hdrFormat : RenderCore.outputFormat
        if let corrected, corrected.width == width, corrected.height == height,
           corrected.pixelFormat == format { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead, .pixelFormatView]
        descriptor.storageMode = .private
        corrected = core.device.makeTexture(descriptor: descriptor)
        raw = hdr ? corrected : corrected?.makeTextureView(pixelFormat: .bgra8Unorm)
    }

    /// Switches the view's layer between ordinary output and HDR10 (PQ) output.
    private func configure(_ view: MTKView, hdr: Bool) {
        let format = hdr ? RenderCore.hdrFormat : RenderCore.outputFormat
        if view.colorPixelFormat == format { return }
        view.colorPixelFormat = format
        guard let layer = view.layer as? CAMetalLayer else { return }
        layer.wantsExtendedDynamicRangeContent = hdr
        layer.colorspace = hdr ? CGColorSpace(name: CGColorSpace.itur_2100_PQ) : nil
        // Assumes a 1000-nit master; lets the system roll off what the screen cannot reach.
        layer.edrMetadata = hdr && CAEDRMetadata.isAvailable
            ? CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 100)
            : nil
    }

    private func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        let planar = CVPixelBufferIsPlanar(buffer)
        CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, core.textureCache, buffer, nil, format,
            planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer),
            planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer),
            plane, &texture)
        return texture
    }

    func draw(in view: MTKView) {
        guard UIApplication.shared.applicationState != .background else { return }
        let width = Int(view.drawableSize.width)
        let height = Int(view.drawableSize.height)
        guard width > 0, height > 0 else { return }

        // The picture decides the output format, so look at it before asking for a drawable.
        let pattern = applyCorrection && model.showPattern // glasses only
        let frame = pattern ? nil : model.frames.next()
        let tenBit = frame.map {
            CVPixelBufferGetPixelFormatType($0) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        } ?? false
        let transfer = frame.flatMap { CVBufferCopyAttachment($0, kCVImageBufferTransferFunctionKey, nil) } as? String
        let pq = tenBit && transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        let headroom = view.window?.windowScene?.screen.potentialEDRHeadroom ?? 1
        let hdrOutput = pq && headroom > 1.5 && !model.showOriginal
        // The in-app browser's pictures are already RGB; the stream's are brightness and colour.
        let rgb = frame.map { CVPixelBufferGetPixelFormatType($0) == kCVPixelFormatType_32BGRA } ?? false
        if rgb {
            model.pictureText = "صورة المتصفح"
        } else if frame != nil {
            let source = pq ? "10-bit HDR10 (PQ)" : tenBit ? "10-bit دون PQ" : "8-bit SDR"
            let shown = hdrOutput ? "معروض HDR" : pq ? "محوّل إلى SDR" : "معروض SDR"
            model.pictureText = "الوارد \(source)، \(shown)، هامش الشاشة \(String(format: "%.1f", Double(headroom)))"
        }
        configure(view, hdr: hdrOutput)
        ensureTarget(width: width, height: height, hdr: hdrOutput)

        guard let corrected, let raw,
              let screenPass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = core.queue.makeCommandBuffer()
        else { return }

        let whole = rgb ? frame.flatMap { planeTexture($0, plane: 0, format: .bgra8Unorm) } : nil
        let luma = rgb ? nil : frame.flatMap { planeTexture($0, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm) }
        let chroma = rgb ? nil : frame.flatMap { planeTexture($0, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm) }

        func convert(_ encoder: any MTLRenderCommandEncoder, upscaling: Bool) {
            guard let luma, let chroma else { return }
            encoder.setRenderPipelineState(hdrOutput ? core.hdrVideoPipeline
                                           : pq ? core.tonemapPipeline : core.videoPipeline)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(luma), index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(chroma), index: 1)
            var grade = model.gradeUniforms(upscaling: upscaling)
            encoder.setFragmentBytes(&grade, length: MemoryLayout<GradeUniforms>.stride, index: 0)
            var scale: Float = tenBit ? 65535.0 / 65280.0 : 1
            encoder.setFragmentBytes(&scale, length: MemoryLayout<Float>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        var enlarged: (any MTLTexture)?
        if model.supersample && tenBit {
            model.supersampleText = "لا يعمل مع بث HDR (10-bit)"
        } else if model.supersample && !model.showOriginal, let frame, luma != nil, chroma != nil {
            let sourceWidth = CVPixelBufferGetWidth(frame)
            let sourceHeight = CVPixelBufferGetHeight(frame)
            if supersampler?.matches(width: sourceWidth, height: sourceHeight) != true {
                supersampler = Supersampler(device: core.device, width: sourceWidth, height: sourceHeight)
            }
            if let supersampler,
               supersampler.encode(commands, picture: ObjectIdentifier(frame), count: model.frames.serial,
                                   convert: { convert($0, upscaling: false) }) {
                enlarged = supersampler.output
                model.supersampleText = "عالج \(supersampler.output.width)×\(supersampler.output.height)، وعرض على \(width)×\(height)"
            } else {
                model.supersampleText = "المكبّر غير متاح"
            }
        } else if !model.supersample {
            supersampler = nil
        }

        let videoPass = MTLRenderPassDescriptor()
        videoPass.colorAttachments[0].texture = raw
        videoPass.colorAttachments[0].loadAction = .clear
        videoPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        videoPass.colorAttachments[0].storeAction = .store

        // The two glow options act on the glasses only, and "show original" switches them off.
        let edgeOptions = applyCorrection && !model.showOriginal
        var picture = SIMD4<Float>(0, 0, Float(width), Float(height))

        guard let video = commands.makeRenderCommandEncoder(descriptor: videoPass) else { return }
        if pattern {
            var size = SIMD2<Float>(Float(width), Float(height))
            video.setRenderPipelineState(core.patternPipeline)
            video.setFragmentBytes(&size, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            video.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        } else if let frame, whole != nil || (luma != nil && chroma != nil) {
            // Fit the picture without stretching; 1080p on a 1920x1200 panel stays 1:1.
            let sourceWidth = Double(CVPixelBufferGetWidth(frame))
            let sourceHeight = Double(CVPixelBufferGetHeight(frame))
            let shrink = edgeOptions ? model.pictureShrink : 0
            let scale = min(Double(width) / sourceWidth, Double(height) / sourceHeight) * (1 - shrink)
            let fittedWidth = (sourceWidth * scale).rounded()
            let fittedHeight = (sourceHeight * scale).rounded()
            let originX = ((Double(width) - fittedWidth) / 2).rounded(.down)
            let originY = ((Double(height) - fittedHeight) / 2).rounded(.down)
            picture = SIMD4<Float>(Float(originX), Float(originY),
                                   Float(originX + fittedWidth), Float(originY + fittedHeight))
            video.setViewport(MTLViewport(originX: originX, originY: originY,
                                          width: fittedWidth, height: fittedHeight, znear: 0, zfar: 1))
            if let whole {
                video.setRenderPipelineState(core.resamplePipeline)
                video.setFragmentTexture(CVMetalTextureGetTexture(whole), index: 0)
                video.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            } else if let enlarged {
                video.setRenderPipelineState(core.resamplePipeline)
                video.setFragmentTexture(enlarged, index: 0)
                video.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            } else {
                convert(video, upscaling: fittedWidth > sourceWidth + 0.5)
            }
            // Keep the pixel buffer and its textures alive until the GPU is done.
            var held: [AnyObject] = [frame]
            for texture in [whole, luma, chroma] {
                if let texture { held.append(texture) }
            }
            let retained = GPURetainer(held)
            commands.addCompletedHandler { @Sendable _ in _ = retained }
        }
        video.endEncoding()

        guard let output = commands.makeRenderCommandEncoder(descriptor: screenPass) else { return }
        var uniforms = model.uniforms(applyCorrection: applyCorrection)
        output.setRenderPipelineState(hdrOutput ? core.hdrChromaPipeline : core.chromaPipeline)
        output.setFragmentTexture(corrected, index: 0)
        output.setFragmentBytes(&uniforms, length: MemoryLayout<ChromaUniforms>.stride, index: 0)
        var edge = EdgeUniforms(picture: picture,
                                strength: edgeOptions ? Float(model.edgeBlue) : 0,
                                width: Float(model.edgeWidth) * (picture.z - picture.x),
                                sideStrength: edgeOptions ? Float(model.edgeBlueSides) : 0,
                                sideWidth: Float(model.edgeWidthSides) * (picture.z - picture.x))
        output.setFragmentBytes(&edge, length: MemoryLayout<EdgeUniforms>.stride, index: 1)
        output.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        output.endEncoding()

        commands.present(drawable)
        commands.commit()
    }
}
