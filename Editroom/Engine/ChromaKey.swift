import CoreImage
import Metal

/// Cuts one colour out of a layer — the green (or blue) screen of a shot — so what's under the clip
/// shows through: the frame is drawn into a Metal texture, the colour is made transparent there by a
/// compute kernel, and the result is drawn on with its alpha. It runs per layer at compose time (like
/// the upscaler), so playback, the scrub strip and an export all show the same keyed picture.
final class ChromaKeyFilter: @unchecked Sendable {
    static let shared = ChromaKeyFilter()

    /// The kernel's arguments, in its order.
    private struct Params {
        var keyCb: Float
        var keyCr: Float
        var tolerance: Float
        var softness: Float
        var spill: Float
        var inverted: Float
    }

    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private let lock = NSLock()
    private var pipeline: MTLComputePipelineState?
    private var triedToBuild = false
    /// Textures by layer and size, reused frame to frame. A layer's output is read when the frame is
    /// drawn, before the next frame asks for it again (frames are drawn one at a time).
    private var textures: [String: MTLTexture] = [:]

    /// `image` with `key`'s colour made transparent. `slot` keeps layers drawn in the same frame apart.
    /// Nil when there's no Metal or the kernel couldn't be built: the caller then draws the layer whole.
    func apply(_ image: CIImage, key: ForkChromaKey, slot: Int, context: CIContext) -> CIImage? {
        guard let queue else { return nil }
        let e = image.extent
        let w = Int(e.width.rounded()), h = Int(e.height.rounded())
        guard w > 1, h > 1 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let state = pipelineState() else { return nil }
        guard let input = texture("\(slot)-in-\(w)x\(h)", w, h, usage: [.shaderRead, .renderTarget, .shaderWrite]),
              let output = texture("\(slot)-out-\(w)x\(h)", w, h, usage: [.shaderWrite, .shaderRead]),
              let buffer = queue.makeCommandBuffer() else { return nil }

        // Drawn in exactly as the compositor has it (no colour conversion); the kernel's chroma maths
        // and the key colour are then the same values the picture was made of.
        let space = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let moved = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        context.render(moved, to: input, commandBuffer: buffer,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: space)

        var params = Params(keyCb: Float(key.chroma.x), keyCr: Float(key.chroma.y),
                            tolerance: Float(key.tolerance), softness: Float(key.softness),
                            spill: Float(key.spill), inverted: key.inverted ? 1 : 0)
        guard let encoder = buffer.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(state)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let tile = MTLSize(width: 8, height: 8, depth: 1)
        encoder.dispatchThreadgroups(MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: tile)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        guard buffer.status == .completed,
              let out = CIImage(mtlTexture: output, options: [.colorSpace: NSNull()]) else { return nil }
        // Core Image writes and reads the texture the same way round, so it comes back the way it went.
        return out.transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
    }

    /// Lets go of the textures and the kernel (after an export).
    func purge() {
        lock.lock()
        textures.removeAll()
        pipeline = nil
        triedToBuild = false
        lock.unlock()
    }

    private func pipelineState() -> MTLComputePipelineState? {
        if let pipeline { return pipeline }
        guard !triedToBuild, let device else { return nil }
        triedToBuild = true
        // Written out at runtime rather than compiled into the bundle: plain Metal shading language,
        // no toolchain beyond the OS compiler, and it can't drift from the app target's settings.
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct KeyParams {
            float keyCb; float keyCr; float tolerance; float softness; float spill; float inverted;
        };
        kernel void chroma_key(texture2d<float, access::read>  src [[texture(0)]],
                               texture2d<float, access::write> dst [[texture(1)]],
                               constant KeyParams& p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
            float4 c = src.read(gid);
            float3 rgb = c.rgb / max(c.a, 1e-4);
            // ITU-R BT.709 chroma, on the picture's own (gamma) scale, so the comparison is
            // against colour and not brightness: shadows and highlights of the screen key alike.
            float cb = 0.5 - 0.168736 * rgb.r - 0.331264 * rgb.g + 0.5 * rgb.b;
            float cr = 0.5 + 0.5 * rgb.r - 0.418688 * rgb.g - 0.081312 * rgb.b;
            float d = distance(float2(cb, cr), float2(p.keyCb, p.keyCr));
            // Further from the key colour than the tolerance means the subject: kept whole.
            // Right on it means the screen: fully transparent; between, a soft edge.
            float kept = smoothstep(p.tolerance, p.tolerance + max(p.softness, 1e-4), d);
            if (p.inverted > 0.5) { kept = 1.0 - kept; }
            float alpha = kept * c.a;
            // Spill: pull the brightest channel toward the other two, so the screen's coloured
            // light on the subject (green on hair, blue on a shoulder) goes with the background.
            if (p.spill > 0.0) {
                if (rgb.g >= rgb.r && rgb.g >= rgb.b) {
                    rgb.g = mix(rgb.g, min(rgb.g, (rgb.r + rgb.b) * 0.5), p.spill);
                } else if (rgb.b >= rgb.r && rgb.b >= rgb.g) {
                    rgb.b = mix(rgb.b, min(rgb.b, (rgb.r + rgb.g) * 0.5), p.spill);
                }
            }
            rgb = clamp(rgb, 0.0, 1.0);
            dst.write(float4(rgb * alpha, alpha), gid);
        }
        """
        guard let library = try? device.makeLibrary(source: source, options: nil) else { return nil }
        guard let fn = library.makeFunction(name: "chroma_key"),
              let state = try? device.makeComputePipelineState(function: fn) else { return nil }
        pipeline = state
        return state
    }

    private func texture(_ key: String, _ w: Int, _ h: Int, usage: MTLTextureUsage) -> MTLTexture? {
        if let t = textures[key] { return t }
        guard let device else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        if textures.count > 24 { textures.removeAll() }
        textures[key] = t
        return t
    }
}
