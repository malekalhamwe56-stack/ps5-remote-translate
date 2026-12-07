// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreVideo
import MetalKit
import UIKit

/// Latest decoded picture, written by the network thread and read by the renderers.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var total = 0

    func set(_ newBuffer: CVPixelBuffer) {
        lock.lock(); defer { lock.unlock() }
        buffer = newBuffer
        total += 1
    }

    func latest() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    var decodedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return total
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        buffer = nil
        total = 0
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

final class RenderCore {
    static let shared: RenderCore? = RenderCore()
    static let outputFormat: MTLPixelFormat = .bgra8Unorm_srgb

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let videoPipeline: any MTLRenderPipelineState
    let chromaPipeline: any MTLRenderPipelineState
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
              let cache
        else { return nil }

        self.device = device
        self.queue = queue
        videoPipeline = video
        chromaPipeline = chroma
        textureCache = cache
    }
}

/// Holds objects the GPU still reads from.
private final class GPURetainer: @unchecked Sendable {
    let objects: [AnyObject]
    init(_ objects: [AnyObject]) { self.objects = objects }
}

/// Pass 1 converts the video to RGB at output size; pass 2 applies the colour correction.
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
        if let frame = model.frames.latest(),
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
