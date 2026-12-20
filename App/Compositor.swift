import CoreVideo
import Metal
import MetalPerformanceShaders
import QuartzCore

/// Puts the person and the layers over a blurred or replaced background in one GPU command buffer.
final class Compositor {
    enum Background {
        /// Lens-style blur of the frame itself; `radius` is in output pixels.
        case blur(radius: Float)
        case media(CVPixelBuffer, radius: Float)
    }

    private struct Parameters {
        /// The part of the source that fills the output.
        var scale = SIMD2<Float>(1, 1)
        var offset = SIMD2<Float>(0, 0)
        var softness = SIMD2<Float>(0, 0)
        var lensRadius = SIMD2<Float>(0, 0)
        /// Left, top, width and height in the output, as shares of it.
        var area = SIMD4<Float>(0, 0, 1, 1)
        /// Light, warmth, color and sharpness.
        var tone = SIMD4<Float>(0, 0, 0, 0)
        var opacity: Float = 1
        var hidesPerson: UInt32 = 0
        var skin: Float = 0
    }

    private static let shrink = 4
    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let clean: MTLComputePipelineState
    private let polish: MTLComputePipelineState
    private let gather: MTLComputePipelineState
    private let lens: MTLComputePipelineState
    private let drawBackdrop: MTLRenderPipelineState
    private let drawMedia: MTLRenderPipelineState
    private let drawPerson: MTLRenderPipelineState
    private let noMask: MTLTexture
    private var cache: CVMetalTextureCache?
    private var small: [MTLTexture] = []
    /// The last two cleaned frames, the newest first, and the polished one.
    private var cleaned: [MTLTexture] = []
    private var polished: MTLTexture?
    private var lastPrepared = 0.0
    private var smooth: (sigma: Float, filter: MPSImageGaussianBlur)?

    init(device: MTLDevice) throws {
        self.device = device
        commands = device.makeCommandQueue()!
        // Compiled at launch so that building does not need Xcode's separate Metal toolchain.
        let library = try device.makeLibrary(source: Self.source, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            try device.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
        clean = try pipeline("clean")
        polish = try pipeline("polish")
        gather = try pipeline("gather")
        lens = try pipeline("lens")
        func drawing(_ name: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "corner")
            descriptor.fragmentFunction = library.makeFunction(name: name)
            let target = descriptor.colorAttachments[0]!
            target.pixelFormat = .bgra8Unorm_srgb
            target.isBlendingEnabled = true
            target.sourceRGBBlendFactor = .sourceAlpha
            target.destinationRGBBlendFactor = .oneMinusSourceAlpha
            target.sourceAlphaBlendFactor = .one
            target.destinationAlphaBlendFactor = .one
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        drawBackdrop = try drawing("backdrop")
        drawMedia = try drawing("media")
        drawPerson = try drawing("person")
        noMask = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false))!
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
    }

    /// Removes noise from the frame and touches it up. Starts the GPU and returns at once, so that this
    /// work runs while the mask is being made. Call before `render` for the same frame.
    func prepare(frame: CVPixelBuffer, touchUp: TouchUp) {
        guard let source = texture(frame, .bgra8Unorm_srgb), let buffer = commands.makeCommandBuffer() else { return }
        if cleaned.first?.width != source.metal.width || cleaned.first?.height != source.metal.height {
            cleaned = (0..<2).map { _ in makeTexture(width: source.metal.width, height: source.metal.height) }
            polished = makeTexture(width: source.metal.width, height: source.metal.height)
            lastPrepared = 0
        }
        guard let polished else { return }
        var parameters = Parameters()
        // After a pause there is no earlier frame to average with.
        let now = CACurrentMediaTime()
        parameters.opacity = now - lastPrepared < 0.3 ? 1 : 0
        lastPrepared = now
        if touchUp.isOn {
            parameters.tone = tone(touchUp)
            parameters.skin = Float(touchUp.skin)
        }
        run(clean, in: buffer, [source.metal, cleaned[0], cleaned[1]], &parameters)
        cleaned.swapAt(0, 1)
        run(polish, in: buffer, [cleaned[0], polished], &parameters)
        buffer.addCompletedHandler { _ in withExtendedLifetime(source.owner) {} }
        buffer.commit()
    }

    private func tone(_ touchUp: TouchUp) -> SIMD4<Float> {
        SIMD4(Float(touchUp.light), Float(touchUp.warmth), Float(touchUp.color), Float(touchUp.sharpness))
    }

    /// Returns once `output` is finished. `softness` is in output pixels. Layers are drawn in order.
    func render(frame: CVPixelBuffer, mask: CVPixelBuffer, background: Background, layers: [(layer: Layer, picture: CVPixelBuffer)], touchUp: TouchUp, softness: Float, to output: CVPixelBuffer) -> Bool {
        let size = SIMD2(Float(CVPixelBufferGetWidth(output)), Float(CVPixelBufferGetHeight(output)))
        guard let polished, let source = texture(frame, .bgra8Unorm_srgb), let coverage = texture(mask, .r16Float),
              let target = texture(output, .bgra8Unorm_srgb, usage: .renderTarget),
              let buffer = commands.makeCommandBuffer() else { return false }
        var held: [CVMetalTexture] = [source.owner, coverage.owner, target.owner]
        var person = Self.fill(source.metal, size)
        person.softness = person.scale / size * softness
        // The blurred room is lit like the person; a chosen picture keeps its own colors.
        var backdropParameters = Parameters()

        var backdrop: MTLTexture?, picture: MTLTexture?, pictureParameters = Parameters()
        switch background {
        case .blur(let radius):
            if touchUp.isOn { backdropParameters.tone = tone(touchUp) }
            backdrop = blur(source.metal, hiding: coverage.metal, person, radius: radius, size, in: buffer)
        case .media(let image, let radius):
            guard let image = texture(image, .bgra8Unorm_srgb) else { return false }
            held.append(image.owner)
            pictureParameters = Self.fill(image.metal, size)
            if radius > 0 {
                backdrop = blur(image.metal, hiding: nil, pictureParameters, radius: radius, size, in: buffer)
            } else {
                picture = image.metal
            }
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target.metal
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        func draw(_ pipeline: MTLRenderPipelineState, _ textures: [MTLTexture], _ parameters: Parameters) {
            var parameters = parameters
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTextures(textures, range: 0..<textures.count)
            encoder.setVertexBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
            encoder.setFragmentBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        func drawLayers(inFront: Bool) {
            for (layer, image) in layers where layer.inFront == inFront {
                guard let image = texture(image, .bgra8Unorm_srgb) else { continue }
                held.append(image.owner)
                var parameters = Parameters()
                let width = Float(layer.size)
                let height = width * size.x / size.y * Float(image.metal.height) / Float(image.metal.width)
                parameters.area = SIMD4(Float(layer.x) - width / 2, Float(layer.y) - height / 2, width, height)
                parameters.opacity = Float(layer.opacity)
                draw(drawMedia, [image.metal], parameters)
            }
        }
        if let backdrop { draw(drawBackdrop, [backdrop], backdropParameters) }
        if let picture { draw(drawMedia, [picture], pictureParameters) }
        drawLayers(inFront: false)
        draw(drawPerson, [polished, coverage.metal], person)
        drawLayers(inFront: true)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        withExtendedLifetime(held) {}
        return buffer.status == .completed
    }

    /// Aspect fill: the output shows the centered part of the source, in the source's 0...1 coordinates.
    private static func fill(_ source: MTLTexture, _ size: SIMD2<Float>) -> Parameters {
        let sourceAspect = Float(source.width) / Float(source.height), aspect = size.x / size.y
        var parameters = Parameters()
        parameters.scale = SIMD2(min(1, aspect / sourceAspect), min(1, sourceAspect / aspect))
        parameters.offset = (1 - parameters.scale) / 2
        return parameters
    }

    private func blur(_ source: MTLTexture, hiding mask: MTLTexture?, _ parameters: Parameters, radius: Float, _ size: SIMD2<Float>, in buffer: MTLCommandBuffer) -> MTLTexture {
        prepareSmallTextures(width: Int(size.x) / Self.shrink, height: Int(size.y) / Self.shrink)
        var parameters = parameters
        let smallRadius = radius / Float(Self.shrink)
        parameters.lensRadius = smallRadius / SIMD2(Float(small[0].width), Float(small[0].height))
        parameters.hidesPerson = mask == nil ? 0 : 1
        run(gather, in: buffer, [source, mask ?? noMask, small[0]], &parameters)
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
        return small[0]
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
        small = (0..<3).map { _ in makeTexture(width: width, height: height) }
    }

    private func makeTexture(width: Int, height: Int) -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)!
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
        float4 area;
        float4 tone;
        float opacity;
        uint hidesPerson;
        float skin;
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
            half weight = p.hidesPerson ? 1 - saturate(mask.sample(linear, at).r * 2) : 1;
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

    struct Corner {
        float4 position [[position]];
        float2 at;
    };

    vertex Corner corner(uint id [[vertex_id]], constant Parameters &p [[buffer(0)]]) {
        float2 at = float2(id & 1, id >> 1);
        float2 place = p.area.xy + at * p.area.zw;
        return { float4(place.x * 2 - 1, 1 - place.y * 2, 0, 1), at };
    }

    constant float3 lumaWeights = float3(0.2126, 0.7152, 0.0722);

    // Works on linear color.
    static float3 toned(float3 c, float4 tone) {
        float luma = max(dot(c, lumaWeights), 1e-4);
        // Lifts shadows and midtones; white stays white.
        c *= pow(luma, 1 / (1 + 0.7 * tone.x)) / luma;
        float3 warm = c * float3(1 + 0.16 * tone.y, 1, 1 - 0.2 * tone.y);
        c = warm * dot(c, lumaWeights) / max(dot(warm, lumaWeights), 1e-4);
        float now = dot(c, lumaWeights);
        // Pale colors gain the most. Already strong ones, as skin in warm light, would turn orange.
        float most = max3(c.r, c.g, c.b), strength = (most - min3(c.r, c.g, c.b)) / max(most, 1e-4);
        return saturate(now + (c - now) * (1 + tone.z * 0.8 * (1 - strength) * (1 - strength)));
    }

    // How likely a color is skin. Skin of every tone has a similar hue and differs mostly in brightness.
    static float skinness(float3 linear) {
        float3 c = sqrt(saturate(linear));
        float y = dot(c, float3(0.299, 0.587, 0.114));
        float cb = (c.b - y) * 0.564, cr = (c.r - y) * 0.713;
        float scale = 1 / max(y, 0.15);
        float2 away = (float2(cb, cr) * scale - float2(-0.13, 0.17)) / float2(0.13, 0.12);
        return 1 - smoothstep(0.7, 1.4, length(away));
    }

    // Averages what stands still over several frames, which removes camera noise without blurring.
    // Colors are stored as square roots, where noise is about equally strong in dark and bright areas.
    kernel void clean(texture2d<float> frame [[texture(0)]], texture2d<float> history [[texture(1)]],
                      texture2d<float, access::write> out [[texture(2)]],
                      constant Parameters &p [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
        float3 own = sqrt(frame.read(id).rgb);
        if (p.opacity == 0) { out.write(float4(own, 1), id); return; }
        int2 last = int2(out.get_width(), out.get_height()) - 1;
        float3 now = 0, before = 0, low = own, high = own;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) {
                uint2 at = uint2(clamp(int2(id) + int2(x, y), 0, last));
                float3 color = sqrt(frame.read(at).rgb);
                now += color;
                before += history.read(at).rgb;
                low = min(low, color);
                high = max(high, color);
            }
        }
        float3 change = abs(now - before) / 9;
        float moved = smoothstep(0.018, 0.05, max3(change.r, change.g, change.b));
        // The old color may not differ more than the neighbors do, or moving edges would leave a trail.
        float3 old = clamp(history.read(id).rgb, low - 0.01, high + 0.01);
        out.write(float4(mix(old, own, mix(0.2, 1.0, moved)), 1), id);
    }

    // Skin, sharpness, light and color, on the whole frame: the mask is not known yet.
    kernel void polish(texture2d<float> frame [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                       constant Parameters &p [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
        float2 at = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
        float3 own = frame.read(id).rgb;
        if (p.skin > 0 || p.tone.w > 0) {
            // One set of samples gives an average that stops at edges, for skin, and a plain one, for sharpness.
            float2 texel = 1 / float2(frame.get_width(), frame.get_height());
            float reach = frame.get_height() / 1080.0 * 13;
            float3 soft = own, near = own, wide = own;
            float softTotal = 1, nearTotal = 1;
            for (int i = 0; i < 32; i++) {
                float distance = sqrt((i + 0.5) / 32), angle = i * 2.39996323;
                float3 other = frame.sample(linear, at + float2(cos(angle), sin(angle)) * distance * reach * texel).rgb;
                float3 change = other - own;
                float weight = exp(-dot(change, change) * 90);
                soft += other * weight;
                softTotal += weight;
                wide += other;
                if (i < 6) { near += other; nearTotal += 1; }
            }
            soft /= softTotal;
            // Judged on the average, so single noisy pixels do not flicker in and out.
            float skin = skinness(wide * wide / (33 * 33));
            // A share of the texture stays: fully even skin looks like plastic.
            // Sharpening would also bring out camera noise, so the more of it, the more noise is averaged away first.
            float calm = max(p.skin * skin * 0.8, p.tone.w * 0.7);
            float3 smoothed = mix(own, soft, calm);
            // Fine detail, such as lashes and hair, and wider contrast, which gives a face its shape.
            // Both are measured on the averaged picture, where the noise is gone but edges remain.
            float fine = dot(soft - near / nearTotal, lumaWeights), shape = dot(soft - wide / 33, lumaWeights);
            float edge = smoothstep(0.012, 0.05, abs(shape));
            float detail = clamp(fine * 1.6, -0.1, 0.1) * edge + clamp(shape * 0.5, -0.06, 0.06) * mix(edge, 1, 0.3);
            smoothed += detail * p.tone.w * (1 - skin * 0.4);
            own = saturate(smoothed);
        }
        out.write(float4(toned(own * own, p.tone), 1), id);
    }

    fragment float4 backdrop(Corner in [[stage_in]], texture2d<float> blurred [[texture(0)]], constant Parameters &p [[buffer(0)]]) {
        float4 color = blurred.sample(linear, in.at);
        return float4(toned(color.rgb / max(color.a, 1e-3), p.tone), 1);
    }

    fragment float4 media(Corner in [[stage_in]], texture2d<float> picture [[texture(0)]], constant Parameters &p [[buffer(0)]]) {
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        float4 color = picture.sample(smooth, in.at * p.scale + p.offset);
        return float4(color.rgb / max(color.a, 1e-3), color.a * p.opacity);
    }

    fragment float4 person(Corner in [[stage_in]], texture2d<float> frame [[texture(0)]], texture2d<float> mask [[texture(1)]],
                           constant Parameters &p [[buffer(0)]]) {
        float2 at = in.at * p.scale + p.offset;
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
        float person = saturate((coverage / total - 0.25) / 0.65);
        float3 color = frame.sample(linear, at).rgb;
        return float4(color, person);
    }
    """
}
