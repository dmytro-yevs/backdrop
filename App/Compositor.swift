import CoreVideo
import Metal
import MetalPerformanceShaders

/// Puts the person over a blurred or replaced background in one GPU pass chain.
final class Compositor {
    enum Background {
        /// Lens-style blur of the frame itself; `radius` is in output pixels.
        case blur(radius: Float)
        case image(CVPixelBuffer)
    }

    private struct Parameters {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
        var softness: SIMD2<Float>
        var lensRadius: SIMD2<Float>
        var usesImage: UInt32
    }

    private static let shrink = 4
    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let gather: MTLComputePipelineState
    private let lens: MTLComputePipelineState
    private let composite: MTLComputePipelineState
    private var cache: CVMetalTextureCache?
    private var small: [MTLTexture] = []
    private var smooth: (sigma: Float, filter: MPSImageGaussianBlur)?

    init(device: MTLDevice) throws {
        self.device = device
        commands = device.makeCommandQueue()!
        // Compiled at launch so that building does not need Xcode's separate Metal toolchain.
        let library = try device.makeLibrary(source: Self.source, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        gather = try pipeline("gather")
        lens = try pipeline("lens")
        composite = try pipeline("composite")
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
    }

    /// Returns once `output` is finished. `softness` is in output pixels.
    func render(frame: CVPixelBuffer, mask: CVPixelBuffer, background: Background, softness: Float, to output: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(output), height = CVPixelBufferGetHeight(output)
        guard let source = texture(frame, .bgra8Unorm_srgb), let coverage = texture(mask, .r8Unorm),
              let target = texture(output, .bgra8Unorm, usage: .shaderWrite),
              let buffer = commands.makeCommandBuffer() else { return false }

        // Aspect fill: the output shows the centered part of the frame, in the frame's 0...1 coordinates.
        let frameAspect = Float(source.metal.width) / Float(source.metal.height), aspect = Float(width) / Float(height)
        let scale = SIMD2<Float>(min(1, aspect / frameAspect), min(1, frameAspect / aspect))
        let pixel = scale / SIMD2(Float(width), Float(height))
        var parameters = Parameters(scale: scale, offset: (1 - scale) / 2, softness: pixel * softness, lensRadius: .zero, usesImage: 0)

        var backdrop: MTLTexture
        var held: [CVMetalTexture] = [source.owner, coverage.owner, target.owner]
        switch background {
        case .image(let image):
            guard let picture = texture(image, .bgra8Unorm_srgb) else { return false }
            held.append(picture.owner)
            parameters.usesImage = 1
            backdrop = picture.metal
        case .blur(let radius):
            prepareSmallTextures(width: width / Self.shrink, height: height / Self.shrink)
            let smallRadius = radius / Float(Self.shrink)
            parameters.lensRadius = smallRadius / SIMD2(Float(small[0].width), Float(small[0].height))
            run(gather, in: buffer, [source.metal, coverage.metal, small[0]], &parameters)
            // Fills the gaps between lens samples, which grow with the radius.
            let sigma = max(0.6, smallRadius * 0.12)
            if smooth?.sigma != sigma {
                let filter = MPSImageGaussianBlur(device: device, sigma: sigma)
                filter.edgeMode = .clamp
                smooth = (sigma, filter)
            }
            smooth?.filter.encode(commandBuffer: buffer, sourceTexture: small[0], destinationTexture: small[1])
            run(lens, in: buffer, [small[1], small[2]], &parameters)
            smooth?.filter.encode(commandBuffer: buffer, sourceTexture: small[2], destinationTexture: small[0])
            backdrop = small[0]
        }
        run(composite, in: buffer, [source.metal, coverage.metal, backdrop, target.metal], &parameters)
        buffer.commit()
        buffer.waitUntilCompleted()
        withExtendedLifetime(held) {}
        return buffer.status == .completed
    }

    private func run(_ pipeline: MTLComputePipelineState, in buffer: MTLCommandBuffer, _ textures: [MTLTexture], _ parameters: inout Parameters) {
        guard let encoder = buffer.makeComputeCommandEncoder(), let output = textures.last else { return }
        encoder.setComputePipelineState(pipeline)
        encoder.setTextures(textures, range: 0..<textures.count)
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
        let group = MTLSize(width: pipeline.threadExecutionWidth, height: pipeline.maxTotalThreadsPerThreadgroup / pipeline.threadExecutionWidth, depth: 1)
        encoder.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1), threadsPerThreadgroup: group)
        encoder.endEncoding()
    }

    private func prepareSmallTextures(width: Int, height: Int) {
        guard small.first?.width != width || small.first?.height != height else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        small = (0..<3).map { _ in device.makeTexture(descriptor: descriptor)! }
    }

    private func texture(_ buffer: CVPixelBuffer, _ format: MTLPixelFormat, usage: MTLTextureUsage = .shaderRead) -> (metal: MTLTexture, owner: CVMetalTexture)? {
        guard let cache else { return nil }
        var owner: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, attributes, format, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &owner)
        guard let owner, let metal = CVMetalTextureGetTexture(owner) else { return nil }
        return (metal, owner)
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);

    struct Parameters {
        float2 scale;
        float2 offset;
        float2 softness;
        float2 lensRadius;
        uint usesImage;
    };

    // Shrinks the frame. Pixels that may belong to the person get no weight, so their color does not
    // spread into a halo around them.
    kernel void gather(texture2d<half> frame [[texture(0)]], texture2d<half> mask [[texture(1)]],
                       texture2d<half, access::write> out [[texture(2)]],
                       constant Parameters &p [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
        float2 size = float2(out.get_width(), out.get_height());
        half4 sum = 0;
        for (int i = 0; i < 4; i++) {
            float2 corner = float2(i & 1, i >> 1) * 0.5 + 0.25;
            float2 at = (float2(id) + corner) / size * p.scale + p.offset;
            half weight = 1 - saturate(mask.sample(linear, at).r * 2);
            sum += half4(frame.sample(linear, at).rgb * weight, weight);
        }
        out.write(sum / 4, id);
    }

    // Averages a disc, the way a lens spreads each point of an out-of-focus background.
    kernel void lens(texture2d<half> in [[texture(0)]], texture2d<half, access::write> out [[texture(1)]],
                     constant Parameters &p [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
        constexpr int count = 64;
        float2 at = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
        half4 sum = 0;
        for (int i = 0; i < count; i++) {
            float angle = i * 2.39996323;
            sum += in.sample(linear, at + sqrt((i + 0.5) / count) * float2(cos(angle), sin(angle)) * p.lensRadius);
        }
        out.write(sum / count, id);
    }

    static float3 encoded(float3 c) {
        return select(1.055 * pow(c, 1 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
    }

    kernel void composite(texture2d<half> frame [[texture(0)]], texture2d<half> mask [[texture(1)]],
                          texture2d<half> backdrop [[texture(2)]], texture2d<float, access::write> out [[texture(3)]],
                          constant Parameters &p [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
        float2 inOutput = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
        float2 at = inOutput * p.scale + p.offset;
        float coverage = mask.sample(linear, at).r, total = 1;
        float2 reach = p.softness * 2;
        float4 around = float4(mask.sample(linear, at + float2(reach.x, 0)).r, mask.sample(linear, at - float2(reach.x, 0)).r,
                               mask.sample(linear, at + float2(0, reach.y)).r, mask.sample(linear, at - float2(0, reach.y)).r);
        // Only the edge needs smoothing; inside the person and far from them the mask is flat.
        if (p.softness.x > 0 && any(abs(around - coverage) > 0.004)) {
            for (int i = 0; i < 16; i++) {
                float distance = 2 * sqrt((i + 0.5) / 16), angle = i * 2.39996323;
                float weight = exp(-distance * distance / 2);
                coverage += mask.sample(linear, at + float2(cos(angle), sin(angle)) * distance * p.softness).r * weight;
                total += weight;
            }
        }
        float person = saturate((coverage / total - 0.15) / 0.7);
        half4 behind = backdrop.sample(linear, inOutput);
        float3 background = p.usesImage ? float3(behind.rgb) : float3(behind.rgb) / max(float(behind.a), 1e-3);
        float3 color = mix(background, float3(frame.sample(linear, at).rgb), person);
        out.write(float4(encoded(saturate(color)), 1), id);
    }
    """
}
