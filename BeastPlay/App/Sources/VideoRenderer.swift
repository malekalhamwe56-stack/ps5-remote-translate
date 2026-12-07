// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreVideo
import MetalKit
import UIKit

/// Latest picture, written by the video threads and read by the renderer. With frame
/// generation on, the generated frame is handed out once, then the decoded one.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var middle: CVPixelBuffer?
    private var total = 0
    private var lastShown: ObjectIdentifier?
    private var shown = 0
    private var windowStart: CFTimeInterval = 0
    private var rate = 0

    func set(_ newBuffer: CVPixelBuffer, after generated: CVPixelBuffer? = nil) {
        lock.lock(); defer { lock.unlock() }
        buffer = newBuffer
        middle = generated
        total += 1
    }

    /// What the next draw should show. Also counts how many different pictures are drawn.
    func next() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        let picture = middle ?? buffer
        middle = nil
        guard let picture else { return nil }
        let now = CACurrentMediaTime()
        if now - windowStart >= 1 {
            rate = windowStart > 0 ? Int((Double(shown) / (now - windowStart)).rounded()) : 0
            shown = 0
            windowStart = now
        }
        if lastShown != ObjectIdentifier(picture) {
            lastShown = ObjectIdentifier(picture)
            shown += 1
        }
        return picture
    }

    /// Different pictures drawn by the app in the last full second.
    var shownPerSecond: Int {
        lock.lock(); defer { lock.unlock() }
        return CACurrentMediaTime() - windowStart < 2 ? rate : 0
    }

    var decodedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return total
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        buffer = nil
        middle = nil
        total = 0
        lastShown = nil
        windowStart = 0
        shown = 0
        rate = 0
    }
}

/// Must match `ChromaUniforms` in ChromaShader.metal (32 bytes).
struct ChromaUniforms {
    var redOffset: SIMD2<Float>
    var blueOffset: SIMD2<Float>
    var redRadial: Float
    var blueRadial: Float
    var filterMode: UInt32
    var compareMode: UInt32
}

/// Must match `GradeUniforms` in VideoShader.metal (16 floats).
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
}

final class RenderCore {
    static let shared: RenderCore? = RenderCore()
    static let outputFormat: MTLPixelFormat = .bgra8Unorm_srgb

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let videoPipeline: any MTLRenderPipelineState
    let chromaPipeline: any MTLRenderPipelineState
    let patternPipeline: any MTLRenderPipelineState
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
              let cache
        else { return nil }

        self.device = device
        self.queue = queue
        videoPipeline = video
        chromaPipeline = chroma
        patternPipeline = pattern
        textureCache = cache
    }
}

/// Holds objects the GPU still reads from.
private final class GPURetainer: @unchecked Sendable {
    let objects: [AnyObject]
    init(_ objects: [AnyObject]) { self.objects = objects }
}

/// Pass 1 converts, sharpens and grades the video at output size (or draws the calibration
/// pattern); pass 2 corrects the colour fringes.
final class VideoRenderer: NSObject, MTKViewDelegate {
    private let core: RenderCore
    private let model: AppModel
    private let applyCorrection: Bool
    private var corrected: (any MTLTexture)?   // sRGB view, read by pass 2
    private var raw: (any MTLTexture)?         // same memory, written by pass 1

    init(core: RenderCore, model: AppModel, applyCorrection: Bool) {
        self.core = core
        self.model = model
        self.applyCorrection = applyCorrection
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    private func ensureTarget(width: Int, height: Int) {
        if corrected?.width == width, corrected?.height == height { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderCore.outputFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead, .pixelFormatView]
        descriptor.storageMode = .private
        corrected = core.device.makeTexture(descriptor: descriptor)
        raw = corrected?.makeTextureView(pixelFormat: .bgra8Unorm)
    }

    private func planeTexture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, core.textureCache, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
            plane, &texture)
        return texture
    }

    func draw(in view: MTKView) {
        guard UIApplication.shared.applicationState != .background else { return }
        let width = Int(view.drawableSize.width)
        let height = Int(view.drawableSize.height)
        guard width > 0, height > 0 else { return }
        ensureTarget(width: width, height: height)

        guard let corrected, let raw,
              let screenPass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commands = core.queue.makeCommandBuffer()
        else { return }

        let videoPass = MTLRenderPassDescriptor()
        videoPass.colorAttachments[0].texture = raw
        videoPass.colorAttachments[0].loadAction = .clear
        videoPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        videoPass.colorAttachments[0].storeAction = .store

        guard let video = commands.makeRenderCommandEncoder(descriptor: videoPass) else { return }
        if applyCorrection && model.showPattern { // glasses only
            var size = SIMD2<Float>(Float(width), Float(height))
            video.setRenderPipelineState(core.patternPipeline)
            video.setFragmentBytes(&size, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            video.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        } else if let frame = model.frames.next(),
           let luma = planeTexture(frame, plane: 0, format: .r8Unorm),
           let chroma = planeTexture(frame, plane: 1, format: .rg8Unorm) {
            // Fit the picture without stretching; 1080p on a 1920x1200 panel stays 1:1.
            let sourceWidth = Double(CVPixelBufferGetWidth(frame))
            let sourceHeight = Double(CVPixelBufferGetHeight(frame))
            let scale = min(Double(width) / sourceWidth, Double(height) / sourceHeight)
            let fittedWidth = (sourceWidth * scale).rounded()
            let fittedHeight = (sourceHeight * scale).rounded()
            video.setViewport(MTLViewport(originX: ((Double(width) - fittedWidth) / 2).rounded(.down),
                                          originY: ((Double(height) - fittedHeight) / 2).rounded(.down),
                                          width: fittedWidth, height: fittedHeight, znear: 0, zfar: 1))
            video.setRenderPipelineState(core.videoPipeline)
            video.setFragmentTexture(CVMetalTextureGetTexture(luma), index: 0)
            video.setFragmentTexture(CVMetalTextureGetTexture(chroma), index: 1)
            var grade = model.gradeUniforms(upscaling: fittedWidth > sourceWidth + 0.5)
            video.setFragmentBytes(&grade, length: MemoryLayout<GradeUniforms>.stride, index: 0)
            video.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            // Keep the pixel buffer and its textures alive until the GPU is done.
            let retained = GPURetainer([frame, luma, chroma])
            commands.addCompletedHandler { @Sendable _ in _ = retained }
        }
        video.endEncoding()

        guard let output = commands.makeRenderCommandEncoder(descriptor: screenPass) else { return }
        var uniforms = model.uniforms(applyCorrection: applyCorrection)
        output.setRenderPipelineState(core.chromaPipeline)
        output.setFragmentTexture(corrected, index: 0)
        output.setFragmentBytes(&uniforms, length: MemoryLayout<ChromaUniforms>.stride, index: 0)
        output.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        output.endEncoding()

        commands.present(drawable)
        commands.commit()
    }
}
