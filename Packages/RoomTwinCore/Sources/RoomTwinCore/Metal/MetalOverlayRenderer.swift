import CoreVideo
import Foundation
import Metal
import simd

public struct OverlayRenderConfig: Sendable {
    public var viewProjectionMatrix: simd_float4x4
    public var targetModelMatrix: simd_float4x4
    public var lineColor: SIMD4<Float>
    public var focusROINormalized: SIMD4<Float>  // (minX, minY, maxX, maxY)
    public var gravityRollRadians: Float
    public var toleranceState: Float  // 0=searching, 1=aligning, 2=locked
    public var uvCorners: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)

    public init(
        viewProjectionMatrix: simd_float4x4 = matrix_identity_float4x4,
        targetModelMatrix: simd_float4x4 = matrix_identity_float4x4,
        lineColor: SIMD4<Float> = SIMD4<Float>(0.15, 0.92, 0.55, 1.0),
        focusROINormalized: SIMD4<Float> = SIMD4<Float>(0.2, 0.2, 0.8, 0.8),
        gravityRollRadians: Float = 0,
        toleranceState: Float = 0,
        uvCorners: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) = (
            SIMD2<Float>(0, 1), SIMD2<Float>(1, 1), SIMD2<Float>(0, 0), SIMD2<Float>(1, 0)
        )
    ) {
        self.viewProjectionMatrix = viewProjectionMatrix
        self.targetModelMatrix = targetModelMatrix
        self.lineColor = lineColor
        self.focusROINormalized = focusROINormalized
        self.gravityRollRadians = gravityRollRadians
        self.toleranceState = toleranceState
        self.uvCorners = uvCorners
    }
}

private struct OverlayUniformsGPU {
    var viewProjection: simd_float4x4
    var modelMatrix: simd_float4x4
    var lineColor: SIMD4<Float>
    var roiRectNormalized: SIMD4<Float>
    var gravityHorizonY: Float
    var gravityRollRadians: Float
    var toleranceState: Float
    var _pad: Float
}

public enum MetalRendererError: Error, LocalizedError, Sendable {
    case metalUnavailable
    case commandQueueFailed
    case shaderLibraryMissing
    case textureCacheCreationFailed

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable: return "Metal device unavailable"
        case .commandQueueFailed: return "Failed to create Metal command queue"
        case .shaderLibraryMissing: return "Failed to load RoomTwinCore Metal shader library"
        case .textureCacheCreationFailed: return "Failed to create CVMetalTextureCache"
        }
    }
}

private final class CVMetalTextureRetainer: @unchecked Sendable {
    let textures: [CVMetalTexture]
    let cache: CVMetalTextureCache?
    init(textures: [CVMetalTexture], cache: CVMetalTextureCache?) {
        self.textures = textures
        self.cache = cache
    }
}

/// Cross-platform pure Metal renderer & GPU ROI quality gate (iOS + macOS shared).
public final class MetalOverlayRenderer: @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private let cameraPipeline: MTLRenderPipelineState
    private let placeholderPipeline: MTLRenderPipelineState
    private let depthOnlyPipeline: MTLRenderPipelineState?
    private let texturedQuadPipeline: MTLRenderPipelineState?
    private let wireframePipeline: MTLRenderPipelineState
    private let sharpnessPipeline: MTLComputePipelineState
    private let depthWriteState: MTLDepthStencilState?
    private let depthTestReadOnlyState: MTLDepthStencilState?
    private let depthDisabledState: MTLDepthStencilState?
    private let cubeVertexBuffer: MTLBuffer
    private let cubeVertexCount: Int
    private let sharpnessSumBuffer: MTLBuffer
    private let sharpnessCountBuffer: MTLBuffer
    private var textureCache: CVMetalTextureCache?

    public init(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        depthPixelFormat: MTLPixelFormat = .invalid
    ) throws {
        guard let dev = device else { throw MetalRendererError.metalUnavailable }
        self.device = dev
        guard let queue = dev.makeCommandQueue() else { throw MetalRendererError.commandQueueFailed }
        self.commandQueue = queue

        let library = try Self.loadShaderLibrary(device: dev)

        // Camera YCbCr pipeline
        let camDesc = MTLRenderPipelineDescriptor()
        camDesc.vertexFunction = library.makeFunction(name: "cameraQuadVertex")
        camDesc.fragmentFunction = library.makeFunction(name: "cameraYCbCrFragment")
        camDesc.colorAttachments[0].pixelFormat = pixelFormat
        camDesc.depthAttachmentPixelFormat = depthPixelFormat
        self.cameraPipeline = try dev.makeRenderPipelineState(descriptor: camDesc)

        // Placeholder background pipeline
        let phDesc = MTLRenderPipelineDescriptor()
        phDesc.vertexFunction = library.makeFunction(name: "cameraQuadVertex")
        phDesc.fragmentFunction = library.makeFunction(name: "cameraPlaceholderFragment")
        phDesc.colorAttachments[0].pixelFormat = pixelFormat
        phDesc.depthAttachmentPixelFormat = depthPixelFormat
        self.placeholderPipeline = try dev.makeRenderPipelineState(descriptor: phDesc)

        // Depth-only occlusion prepass pipeline (writes real LiDAR mesh surface depth without touching color)
        if depthPixelFormat != .invalid, let depthFn = library.makeFunction(name: "depthOnlyVertex") {
            let dDesc = MTLRenderPipelineDescriptor()
            dDesc.vertexFunction = depthFn
            dDesc.fragmentFunction = nil
            dDesc.colorAttachments[0].pixelFormat = pixelFormat
            dDesc.colorAttachments[0].writeMask = []
            dDesc.depthAttachmentPixelFormat = depthPixelFormat
            let dvDesc = MTLVertexDescriptor()
            dvDesc.attributes[0].format = .float3
            dvDesc.attributes[0].offset = 0
            dvDesc.attributes[0].bufferIndex = 0
            dvDesc.layouts[0].stride = MemoryLayout<SIMD3<Float>>.stride
            dDesc.vertexDescriptor = dvDesc
            self.depthOnlyPipeline = try dev.makeRenderPipelineState(descriptor: dDesc)

            let dsWrite = MTLDepthStencilDescriptor()
            dsWrite.depthCompareFunction = .lessEqual
            dsWrite.isDepthWriteEnabled = true
            self.depthWriteState = dev.makeDepthStencilState(descriptor: dsWrite)

            let dsRead = MTLDepthStencilDescriptor()
            dsRead.depthCompareFunction = .lessEqual
            dsRead.isDepthWriteEnabled = false
            self.depthTestReadOnlyState = dev.makeDepthStencilState(descriptor: dsRead)

            let dsOff = MTLDepthStencilDescriptor()
            dsOff.depthCompareFunction = .always
            dsOff.isDepthWriteEnabled = false
            self.depthDisabledState = dev.makeDepthStencilState(descriptor: dsOff)
        } else {
            self.depthOnlyPipeline = nil
            self.depthWriteState = nil
            self.depthTestReadOnlyState = nil
            self.depthDisabledState = nil
        }

        // 3D wireframe & point overlay pipeline (per-vertex colored)
        let wireDesc = MTLRenderPipelineDescriptor()
        wireDesc.vertexFunction = library.makeFunction(name: "wireframeVertex")
        wireDesc.fragmentFunction = library.makeFunction(name: "wireframeFragment")
        wireDesc.colorAttachments[0].pixelFormat = pixelFormat
        wireDesc.colorAttachments[0].isBlendingEnabled = true
        wireDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        wireDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        wireDesc.depthAttachmentPixelFormat = depthPixelFormat
        let vDesc = MTLVertexDescriptor()
        vDesc.attributes[0].format = .float3
        vDesc.attributes[0].offset = MemoryLayout<OverlayColoredVertex>.offset(of: \.position) ?? 0
        vDesc.attributes[0].bufferIndex = 0
        vDesc.attributes[1].format = .float4
        vDesc.attributes[1].offset = MemoryLayout<OverlayColoredVertex>.offset(of: \.color) ?? 16
        vDesc.attributes[1].bufferIndex = 0
        vDesc.layouts[0].stride = MemoryLayout<OverlayColoredVertex>.stride
        wireDesc.vertexDescriptor = vDesc
        self.wireframePipeline = try dev.makeRenderPipelineState(descriptor: wireDesc)

        // 3D textured quad pipeline for AR Placement (translucent & opaque baked furniture textures!)
        if let tVert = library.makeFunction(name: "texturedQuadVertex"),
            let tFrag = library.makeFunction(name: "texturedQuadFragment")
        {
            let tDesc = MTLRenderPipelineDescriptor()
            tDesc.vertexFunction = tVert
            tDesc.fragmentFunction = tFrag
            tDesc.colorAttachments[0].pixelFormat = pixelFormat
            tDesc.colorAttachments[0].isBlendingEnabled = true
            tDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            tDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            tDesc.depthAttachmentPixelFormat = depthPixelFormat
            let tvDesc = MTLVertexDescriptor()
            tvDesc.attributes[0].format = .float3
            tvDesc.attributes[0].offset = MemoryLayout<OverlayTexturedVertex>.offset(of: \.position) ?? 0
            tvDesc.attributes[0].bufferIndex = 0
            tvDesc.attributes[1].format = .float2
            tvDesc.attributes[1].offset = MemoryLayout<OverlayTexturedVertex>.offset(of: \.uv) ?? 16
            tvDesc.attributes[1].bufferIndex = 0
            tvDesc.layouts[0].stride = MemoryLayout<OverlayTexturedVertex>.stride
            tDesc.vertexDescriptor = tvDesc
            self.texturedQuadPipeline = try dev.makeRenderPipelineState(descriptor: tDesc)
        } else {
            self.texturedQuadPipeline = nil
        }

        // GPU Focus-ROI sharpness compute kernel
        guard let sharpFn = library.makeFunction(name: "roiSharpnessKernel") else {
            throw MetalRendererError.shaderLibraryMissing
        }
        self.sharpnessPipeline = try dev.makeComputePipelineState(function: sharpFn)

        // Unit wireframe cube edges (12 edges = 24 vertices) as fallback when no live primitive exists yet
        let verts = Self.makeUnitCubeLineVertices()
        self.cubeVertexCount = verts.count
        guard
            let vb = dev.makeBuffer(
                bytes: verts, length: verts.count * MemoryLayout<OverlayColoredVertex>.stride, options: .storageModeShared),
            let sb = dev.makeBuffer(length: MemoryLayout<UInt32>.stride, options: .storageModeShared),
            let cb = dev.makeBuffer(length: MemoryLayout<UInt32>.stride, options: .storageModeShared)
        else {
            throw MetalRendererError.commandQueueFailed
        }
        self.cubeVertexBuffer = vb
        self.sharpnessSumBuffer = sb
        self.sharpnessCountBuffer = cb

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        if status != kCVReturnSuccess || cache == nil {
            throw MetalRendererError.textureCacheCreationFailed
        }
        self.textureCache = cache
    }

    /// Computes zero-copy Focus-ROI sharpness score directly on the GPU luma plane.
    public func computeROISharpness(pixelBuffer: CVPixelBuffer, roiNormalized: SIMD4<Float>) -> Double? {
        guard let cache = textureCache,
            CVPixelBufferGetPlaneCount(pixelBuffer) >= 1
        else {
            return nil
        }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, width, height, 0, &cvTex
        )
        guard status == kCVReturnSuccess, let cvTex, let lumaTex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        return computeROISharpness(lumaTexture: lumaTex, roiNormalized: roiNormalized)
    }

    public func computeROISharpness(lumaTexture: MTLTexture, roiNormalized: SIMD4<Float>) -> Double? {
        sharpnessSumBuffer.contents().storeBytes(of: UInt32(0), as: UInt32.self)
        sharpnessCountBuffer.contents().storeBytes(of: UInt32(0), as: UInt32.self)

        guard let cmd = commandQueue.makeCommandBuffer(),
            let enc = cmd.makeComputeCommandEncoder()
        else {
            return nil
        }
        var roi = roiNormalized
        enc.setComputePipelineState(sharpnessPipeline)
        enc.setTexture(lumaTexture, index: 0)
        enc.setBytes(&roi, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        enc.setBuffer(sharpnessSumBuffer, offset: 0, index: 1)
        enc.setBuffer(sharpnessCountBuffer, offset: 0, index: 2)

        let tgSize = MTLSize(width: 16, height: 16, depth: 1)
        let gridSize = MTLSize(width: lumaTexture.width, height: lumaTexture.height, depth: 1)
        enc.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let sumFixed = sharpnessSumBuffer.contents().load(as: UInt32.self)
        let count = sharpnessCountBuffer.contents().load(as: UInt32.self)
        guard count > 0 else { return 0 }
        return Double(sumFixed) / (1024.0 * Double(count))
    }

    public func encodeFrame(
        into renderPassDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        pixelBuffer: CVPixelBuffer?,
        config: OverlayRenderConfig,
        liveGeometry: LiveOverlayGeometry? = nil
    ) {
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return
        }

        var uniforms = OverlayUniformsGPU(
            viewProjection: config.viewProjectionMatrix,
            modelMatrix: config.targetModelMatrix,
            lineColor: config.lineColor,
            roiRectNormalized: config.focusROINormalized,
            gravityHorizonY: 0.5,
            gravityRollRadians: config.gravityRollRadians,
            toleranceState: config.toleranceState,
            _pad: 0
        )
        var uvArray: [SIMD2<Float>] = [
            config.uvCorners.0,
            config.uvCorners.1,
            config.uvCorners.2,
            config.uvCorners.3,
        ]

        // 1. Background pass: zero-copy YCbCr camera frame if available (depth disabled)
        if let dsOff = depthDisabledState {
            encoder.setDepthStencilState(dsOff)
        }
        if let pb = pixelBuffer,
            let (yCV, cCV, yTex, cbcrTex) = makeYCbCrTextures(from: pb)
        {
            encoder.setRenderPipelineState(cameraPipeline)
            encoder.setVertexBytes(&uvArray, length: uvArray.count * MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.setFragmentTexture(yTex, index: 0)
            encoder.setFragmentTexture(cbcrTex, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            // Retain Core Video texture wrappers until the GPU finishes executing this command buffer.
            let retainer = CVMetalTextureRetainer(textures: [yCV, cCV], cache: textureCache)
            commandBuffer.addCompletedHandler { _ in
                if let cache = retainer.cache {
                    CVMetalTextureCacheFlush(cache, 0)
                }
                _ = retainer.textures
            }
        } else {
            encoder.setRenderPipelineState(placeholderPipeline)
            encoder.setVertexBytes(&uvArray, length: uvArray.count * MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        // 2. Hardware Depth-Only Occlusion Prepass: write real scanned LiDAR surface triangles into depth buffer
        if let liveGeometry,
            !liveGeometry.occluderTriangleVertices.isEmpty,
            let depthPipe = depthOnlyPipeline,
            let dsWrite = depthWriteState
        {
            var worldUniforms = uniforms
            worldUniforms.modelMatrix = matrix_identity_float4x4
            let byteLen = liveGeometry.occluderTriangleVertices.count * MemoryLayout<SIMD3<Float>>.stride
            if let occBuf = device.makeBuffer(bytes: liveGeometry.occluderTriangleVertices, length: byteLen, options: .storageModeShared) {
                encoder.setRenderPipelineState(depthPipe)
                encoder.setDepthStencilState(dsWrite)
                encoder.setVertexBuffer(occBuf, offset: 0, index: 0)
                encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: liveGeometry.occluderTriangleVertices.count)
            }
        }

        // 2b. 3D Textured Quad Pass (AR Placement translucent / opaque baked furniture textures, depth-tested!)
        if let liveGeometry, !liveGeometry.texturedFaceBatches.isEmpty, let texPipe = texturedQuadPipeline {
            var worldUniforms = uniforms
            worldUniforms.modelMatrix = matrix_identity_float4x4
            encoder.setRenderPipelineState(texPipe)
            encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)
            for batch in liveGeometry.texturedFaceBatches where !batch.vertices.isEmpty {
                if batch.alpha >= 0.99, let dsWrite = depthWriteState {
                    encoder.setDepthStencilState(dsWrite)
                } else if let dsRead = depthTestReadOnlyState, !liveGeometry.occluderTriangleVertices.isEmpty {
                    encoder.setDepthStencilState(dsRead)
                } else if let dsOff = depthDisabledState {
                    encoder.setDepthStencilState(dsOff)
                }
                let byteLen = batch.vertices.count * MemoryLayout<OverlayTexturedVertex>.stride
                if let vBuf = device.makeBuffer(bytes: batch.vertices, length: byteLen, options: .storageModeShared) {
                    var alphaVal = batch.alpha
                    encoder.setVertexBuffer(vBuf, offset: 0, index: 0)
                    encoder.setFragmentTexture(batch.texture, index: 0)
                    encoder.setFragmentBytes(&alphaVal, length: MemoryLayout<Float>.stride, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: batch.vertices.count)
                }
            }
        }

        // 3. 3D Live Geometry Overlay pass
        encoder.setRenderPipelineState(wireframePipeline)
        if let liveGeometry {
            var worldUniforms = uniforms
            worldUniforms.modelMatrix = matrix_identity_float4x4
            encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)

            // 3a. Depth-tested foreground surface & wireframe lines (occluded behind real walls/objects!)
            if !liveGeometry.lineVertices.isEmpty {
                if let dsRead = depthTestReadOnlyState, !liveGeometry.occluderTriangleVertices.isEmpty {
                    encoder.setDepthStencilState(dsRead)
                } else if let dsOff = depthDisabledState {
                    encoder.setDepthStencilState(dsOff)
                }
                let byteLen = liveGeometry.lineVertices.count * MemoryLayout<OverlayColoredVertex>.stride
                if let lineBuf = device.makeBuffer(bytes: liveGeometry.lineVertices, length: byteLen, options: .storageModeShared) {
                    encoder.setVertexBuffer(lineBuf, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: liveGeometry.lineVertices.count)
                }
            }

            // 3b. Always-visible UI guides (reticle, active ruler, selected parametric frame / dashed back lines)
            if !liveGeometry.overlayUnoccludedLineVertices.isEmpty {
                if let dsOff = depthDisabledState {
                    encoder.setDepthStencilState(dsOff)
                }
                let byteLen = liveGeometry.overlayUnoccludedLineVertices.count * MemoryLayout<OverlayColoredVertex>.stride
                if let uBuf = device.makeBuffer(
                    bytes: liveGeometry.overlayUnoccludedLineVertices, length: byteLen, options: .storageModeShared)
                {
                    encoder.setVertexBuffer(uBuf, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: liveGeometry.overlayUnoccludedLineVertices.count)
                }
            }

            // 3c. Optional anchor/debug points
            if !liveGeometry.pointVertices.isEmpty {
                if let dsOff = depthDisabledState {
                    encoder.setDepthStencilState(dsOff)
                }
                let byteLen = liveGeometry.pointVertices.count * MemoryLayout<OverlayColoredVertex>.stride
                if let ptBuf = device.makeBuffer(bytes: liveGeometry.pointVertices, length: byteLen, options: .storageModeShared) {
                    encoder.setVertexBuffer(ptBuf, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: liveGeometry.pointVertices.count)
                }
            }
        } else {
            if let dsOff = depthDisabledState {
                encoder.setDepthStencilState(dsOff)
            }
            encoder.setVertexBuffer(cubeVertexBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<OverlayUniformsGPU>.stride, index: 1)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: cubeVertexCount)
        }

        encoder.endEncoding()
    }

    /// Uploads a raw top-down RGBA8 pixel buffer into a sampled `MTLTexture` for AR Placement rendering.
    public func makeTexture(rgbaBytes: [UInt8], width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0, rgbaBytes.count >= width * height * 4 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgbaBytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * 4
                )
            }
        }
        return tex
    }

    private func makeYCbCrTextures(from pixelBuffer: CVPixelBuffer) -> (CVMetalTexture, CVMetalTexture, MTLTexture, MTLTexture)? {
        guard let cache = textureCache,
            CVPixelBufferGetPlaneCount(pixelBuffer) >= 2
        else {
            return nil
        }
        let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        var yCV: CVMetalTexture?
        var cCV: CVMetalTexture?
        let s0 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yCV)
        let s1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, cW, cH, 1, &cCV)
        guard s0 == kCVReturnSuccess, s1 == kCVReturnSuccess,
            let yCV, let cCV,
            let yTex = CVMetalTextureGetTexture(yCV),
            let cTex = CVMetalTextureGetTexture(cCV)
        else {
            return nil
        }
        return (yCV, cCV, yTex, cTex)
    }

    private static func loadShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let defaultLib = try? device.makeDefaultLibrary(bundle: Bundle.module) {
            return defaultLib
        }
        if let url = Bundle.module.url(forResource: "OverlayShaders", withExtension: "metal"),
            let source = try? String(contentsOf: url, encoding: .utf8)
        {
            return try device.makeLibrary(source: source, options: nil)
        }
        throw MetalRendererError.shaderLibraryMissing
    }

    private static func makeUnitCubeLineVertices() -> [OverlayColoredVertex] {
        let p: [SIMD3<Float>] = [
            SIMD3(-0.5, -0.5, -0.5), SIMD3(0.5, -0.5, -0.5),
            SIMD3(0.5, 0.5, -0.5), SIMD3(-0.5, 0.5, -0.5),
            SIMD3(-0.5, -0.5, 0.5), SIMD3(0.5, -0.5, 0.5),
            SIMD3(0.5, 0.5, 0.5), SIMD3(-0.5, 0.5, 0.5),
        ]
        let edges: [(Int, Int)] = [
            (0, 1), (1, 2), (2, 3), (3, 0),
            (4, 5), (5, 6), (6, 7), (7, 4),
            (0, 4), (1, 5), (2, 6), (3, 7),
        ]
        let col = SIMD4<Float>(0.75, 0.85, 0.95, 0.75)
        return edges.flatMap { [OverlayColoredVertex(position: p[$0.0], color: col), OverlayColoredVertex(position: p[$0.1], color: col)] }
    }
}
