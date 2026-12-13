import CoreVideo
import Metal
import VanishCore

/// Converts camera frames to the output format on the GPU in a single render pass.
///
/// The capture output delivers the camera's native bi-planar YCbCr, so AVFoundation does no colour
/// conversion of its own, and the result is a ready output-size BGRA frame: in the common case (person
/// visible, no virtual background) it goes to the virtual camera as is, without any Core Image work.
final class CameraConverter {
    /// Mirrors `CameraParams` in Camera.metal.
    struct Params {
        var uvOrigin: SIMD2<Float>
        var uvScale: SIMD2<Float>
        var yScaleBias: SIMD4<Float>
        var crCoeffs: SIMD4<Float>
        var cbCoeffs: SIMD4<Float>
    }

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?

    /// Pixel formats `convert` accepts.
    static let supportedFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    init?(device: MTLDevice, library: MTLLibrary? = nil) {
        guard let queue = device.makeCommandQueue(),
              let library = library ?? device.makeDefaultLibrary() else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "cameraVertex")
        d.fragmentFunction = library.makeFunction(name: "cameraFragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        self.queue = queue
        self.pipeline = pipeline
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    }

    /// Renders `frame` (aspect-filled, centre-cropped) into `output` (BGRA). Returns false when the frame
    /// is not in a supported format; the caller then falls back to Core Image.
    func convert(_ frame: CVPixelBuffer, into output: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(frame)
        guard Self.supportedFormats.contains(format), CVPixelBufferGetPlaneCount(frame) == 2,
              let cache = textureCache,
              let lumaRef = texture(frame, plane: 0, format: .r8Unorm, cache: cache),
              let chromaRef = texture(frame, plane: 1, format: .rg8Unorm, cache: cache),
              let outRef = texture(output, plane: nil, format: .bgra8Unorm, cache: cache),
              let luma = CVMetalTextureGetTexture(lumaRef),
              let chroma = CVMetalTextureGetTexture(chromaRef),
              let out = CVMetalTextureGetTexture(outRef),
              let cmd = queue.makeCommandBuffer() else { return false }
        // The CVMetalTexture wrappers must outlive the GPU work that reads/writes their textures.
        defer { withExtendedLifetime((lumaRef, chromaRef, outRef)) {} }

        let src = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        let dst = CGSize(width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        let crop = aspectFillRect(source: src, target: dst)
        var params = Self.colourParams(for: frame, fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        params.uvOrigin = SIMD2(Float(crop.minX / src.width), Float(crop.minY / src.height))
        params.uvScale = SIMD2(Float(crop.width / src.width), Float(crop.height / src.height))

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = out
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        enc.setFragmentBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        enc.setFragmentTexture(luma, index: 0)
        enc.setFragmentTexture(chroma, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.commit()
        // The frame goes to another process (the extension) right after: it must be complete.
        cmd.waitUntilCompleted()
        return cmd.status == .completed
    }

    /// Drops cached texture wrappers (and the IOSurfaces they keep alive) while the camera is off.
    func flushCaches() {
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    /// Range scaling and YCbCr→RGB matrix from the frame's attachments (BT.709 when untagged; BT.601 for SD).
    private static func colourParams(for frame: CVPixelBuffer, fullRange: Bool) -> Params {
        let matrix = CVBufferCopyAttachment(frame, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let is601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
            || (matrix == nil && CVPixelBufferGetHeight(frame) < 720)
        // Kr/Kb of the matrix → R = Y + a·Cr, G = Y − b·Cb − c·Cr, B = Y + d·Cb.
        let (kr, kb): (Float, Float) = is601 ? (0.299, 0.114) : (0.2126, 0.0722)
        let kg = 1 - kr - kb
        let a = 2 * (1 - kr), d = 2 * (1 - kb)
        let b = d * kb / kg, c = a * kr / kg
        let yScaleBias: SIMD4<Float> = fullRange
            ? SIMD4(1, 0, 1, -128.0 / 255.0)
            : SIMD4(255.0 / 219.0, -16.0 / 219.0, 255.0 / 224.0, -128.0 / 224.0)
        return Params(uvOrigin: .zero, uvScale: .one, yScaleBias: yScaleBias,
                      crCoeffs: SIMD4(a, -b, -c, 0), cbCoeffs: SIMD4(d, 0, 0, 0))
    }

    private func texture(_ pb: CVPixelBuffer, plane: Int?, format: MTLPixelFormat, cache: CVMetalTextureCache) -> CVMetalTexture? {
        let w = plane.map { CVPixelBufferGetWidthOfPlane(pb, $0) } ?? CVPixelBufferGetWidth(pb)
        let h = plane.map { CVPixelBufferGetHeightOfPlane(pb, $0) } ?? CVPixelBufferGetHeight(pb)
        var tex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, format, w, h, plane ?? 0, &tex)
        return tex
    }
}
