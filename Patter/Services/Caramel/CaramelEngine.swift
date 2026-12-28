import Foundation
import MLX

/// Errors thrown while loading or running the Caramel-2 voice model.
enum CaramelError: Error, LocalizedError {
    case tokenizer(String)
    case weightMissing(String)
    case voiceMissing(String)
    case textTooLong
    case noAudio

    var errorDescription: String? {
        switch self {
        case .tokenizer(let why): "Caramel tokenizer failed: \(why)"
        case .weightMissing(let key): "Caramel model is missing weight '\(key)'."
        case .voiceMissing(let name): "Caramel voice '\(name)' is missing from voices.safetensors."
        case .textTooLong: "Caramel text is too long for one take."
        case .noAudio: "Caramel produced no audio."
        }
    }
}

/// Caramel-2 speech engine on MLX Swift.
///
/// Port of the upstream Apache-2.0 reference (naklecha/caramel-2 `caramel.py`,
/// Apache 2.0) against the 8-bit MLX weights published by ThinkOff
/// (`ThinkOff/Caramel-2-8bit-iPhone`, Apache 2.0). The weights already have
/// fused QKV / gate-up projections and 8-bit affine quantization (group 64),
/// so this engine loads them as-is and runs a single-take, 7-step streaming
/// configuration like the reference `stream()` path.
///
/// Not `Sendable`: instantiate inside one actor (see `CaramelSynthesizer`).
final class CaramelEngine {

    // MARK: - Model geometry (config.json baked in; the 8-bit repo has none)

    static let sampleRate = 48_000
    static let patchSize = 4
    static let featDim = 64
    static let hidden = 2048
    static let heads = 16
    static let kvHeads = 2
    static let headDim = 128
    static let rmsEps: Float = 1e-5
    static let baseLayers = 14
    static let residualLayers = 4
    static let encoderLayers = 12
    static let encoderHidden = 1024
    static let flowLayers = 12
    static let flowHidden = 1024
    static let qDim = heads * headDim          // 2048
    static let kvDim = kvHeads * headDim       // 256
    static let fsqScale: Float = 9
    static let quantGroup = 64
    static let quantBits = 8
    static let lmMaxPos = 8192                 // config.json max_length
    static let localMaxPos = 64                // encoder / flow RoPE cache length
    static let vocoderRates = [8, 6, 5, 2, 2, 2]
    static let voiceNames = ["caramel-2-female", "caramel-2-male"]
    static let defaultFlowSteps = 7

    /// RoPE scaling factors from config.json (short == long in the release).
    static let ropeShortFactor: [Float] = [
        0.99779972, 1.0146583, 1.034968, 1.0594292,
        1.0888815, 1.1243301, 1.1669771, 1.2182568,
        1.2798772, 1.3538667, 1.4426259, 1.5489853,
        1.6762658, 1.8283408, 2.0096956, 2.2254789,
        2.4815364, 2.7844159, 3.1413289, 3.5600478,
        4.0487194, 4.6155695, 5.2684819, 6.0144386,
        6.85883, 7.8046683, 8.8517687, 9.9960049,
        11.228766, 12.536758, 13.902258, 15.303885,
        16.717838, 18.119465, 19.484965, 20.792957,
        22.025718, 23.169954, 24.217055, 25.162893,
        26.007284, 26.753241, 27.406153, 27.973003,
        28.461675, 28.880394, 29.237307, 29.540186,
        29.796244, 30.012027, 30.193382, 30.345457,
        30.472737, 30.579097, 30.667856, 30.741846,
        30.803466, 30.854746, 30.897393, 30.932841,
        30.962294, 30.986755, 31.007065, 31.023923,
    ]

    // MARK: - State

    private struct RopeTable {
        let cos: MLXArray   // [cacheLen, headDim] float32
        let sin: MLXArray
    }

    private struct VoiceProfile {
        let bk: [MLXArray]  // per base layer: [1, kvHeads, prefixLen, headDim]
        let bv: [MLXArray]
        let rk: [MLXArray]  // per residual layer
        let rv: [MLXArray]
        let prefixLen: Int
    }

    private struct Schedule {
        let tSpan: [Float]
        let dt: [Float]
        let weight: [Float]
        let zero: Int
    }

    private let tokenizer: CaramelTokenizer
    private let weights: [String: MLXArray]
    private let voices: [String: VoiceProfile]
    private let vocoder: CaramelVocoder
    private let lmRope: RopeTable
    private let localRope: RopeTable

    // MARK: - Load

    init(modelDirectory: URL) throws {
        let tokenizer = try CaramelTokenizer(tokenizerJSON: modelDirectory.appendingPathComponent("tokenizer.json"))

        let weightsURL = modelDirectory.appendingPathComponent("model.safetensors")
        let loaded = try MLX.loadArrays(url: weightsURL)
        for key in Self.requiredWeightKeys() where loaded[key] == nil {
            throw CaramelError.weightMissing(key)
        }

        let voiceArrays = try MLX.loadArrays(url: modelDirectory.appendingPathComponent("voices.safetensors"))
        var voices = [String: VoiceProfile]()
        for name in Self.voiceNames {
            // Cast to bf16 so the prompt KV caches match the model dtype
            // when concatenated with new keys (upstream does the same).
            let bkAll = try Self.voiceTensor(voiceArrays, "\(name).bk").asType(.bfloat16)
            let bvAll = try Self.voiceTensor(voiceArrays, "\(name).bv").asType(.bfloat16)
            let rkAll = try Self.voiceTensor(voiceArrays, "\(name).rk").asType(.bfloat16)
            let rvAll = try Self.voiceTensor(voiceArrays, "\(name).rv").asType(.bfloat16)
            let prefixLen = bkAll.dim(3)
            guard bkAll.dim(0) == Self.baseLayers, rkAll.dim(0) == Self.residualLayers else {
                throw CaramelError.voiceMissing(name)
            }
            voices[name] = VoiceProfile(
                bk: Self.layerSlices(bkAll, count: Self.baseLayers),
                bv: Self.layerSlices(bvAll, count: Self.baseLayers),
                rk: Self.layerSlices(rkAll, count: Self.residualLayers),
                rv: Self.layerSlices(rvAll, count: Self.residualLayers),
                prefixLen: prefixLen
            )
        }

        self.tokenizer = tokenizer
        self.weights = loaded
        self.voices = voices
        self.vocoder = try CaramelVocoder(url: modelDirectory.appendingPathComponent("vocoder.safetensors"))
        self.lmRope = Self.makeRopeTable(cacheLen: Self.lmMaxPos)
        self.localRope = Self.makeRopeTable(cacheLen: Self.localMaxPos)
    }

    private static func voiceTensor(_ arrays: [String: MLXArray], _ key: String) throws -> MLXArray {
        guard let array = arrays[key] else { throw CaramelError.voiceMissing(key) }
        return array
    }

    /// Splits a stacked voice tensor [layers, 1, kvHeads, prefixLen, headDim]
    /// into per-layer [1, kvHeads, prefixLen, headDim] slices.
    private static func layerSlices(_ tensor: MLXArray, count: Int) -> [MLXArray] {
        (0..<count).map { i in
            tensor.take(MLXArray([Int32(i)]), axis: 0).squeezed(axis: 0)
        }
    }

    private static func requiredWeightKeys() -> [String] {
        var keys: [String] = []
        func appendStack(_ prefix: String, layers: Int) {
            for i in 0..<layers {
                let base = "\(prefix).layers.\(i)"
                keys.append("\(base).input_layernorm.weight")
                keys.append("\(base).post_attention_layernorm.weight")
                for proj in ["self_attn.qkv_proj", "self_attn.o_proj", "mlp.gate_up_proj", "mlp.down_proj"] {
                    keys.append("\(base).\(proj).weight")
                    keys.append("\(base).\(proj).scales")
                    keys.append("\(base).\(proj).biases")
                }
            }
            keys.append("\(prefix).norm.weight")
        }
        appendStack("base_lm", layers: baseLayers)
        appendStack("residual_lm", layers: residualLayers)
        appendStack("feat_encoder.encoder", layers: encoderLayers)
        appendStack("estimator.decoder", layers: flowLayers)

        keys += ["base_lm.embed_tokens.weight", "base_lm.embed_tokens.scales", "base_lm.embed_tokens.biases"]
        for quantized in ["enc_to_lm_proj", "fusion_concat_proj", "stop_proj"] {
            keys += ["\(quantized).weight", "\(quantized).scales", "\(quantized).biases", "\(quantized).bias"]
        }
        keys.append("stop_head.weight")
        keys += ["feat_encoder.special_token", "feat_encoder.in_proj.weight", "feat_encoder.in_proj.bias"]
        for plain in [
            "estimator.in_proj", "estimator.cond_proj", "estimator.out_proj",
            "estimator.time_mlp.linear_1", "estimator.time_mlp.linear_2",
            "estimator.delta_time_mlp.linear_1", "estimator.delta_time_mlp.linear_2",
            "lm_to_dit_proj", "res_to_dit_proj",
            "fsq_layer.in_proj", "fsq_layer.out_proj",
        ] {
            keys.append("\(plain).weight")
            keys.append("\(plain).bias")
        }
        return keys
    }

    // MARK: - Rope

    private static func makeRopeTable(cacheLen: Int) -> RopeTable {
        let half = headDim / 2
        var invFreq = [Float](repeating: 0, count: half)
        for k in 0..<half {
            invFreq[k] = 1.0 / powf(10_000, Float(2 * k) / Float(headDim))
        }
        var cosValues = [Float](repeating: 0, count: cacheLen * headDim)
        var sinValues = [Float](repeating: 0, count: cacheLen * headDim)
        for pos in 0..<cacheLen {
            for k in 0..<half {
                let angle = (Float(pos) / ropeShortFactor[k]) * invFreq[k]
                let c = cosf(angle)
                let s = sinf(angle)
                cosValues[pos * headDim + k] = c
                cosValues[pos * headDim + half + k] = c
                sinValues[pos * headDim + k] = s
                sinValues[pos * headDim + half + k] = s
            }
        }
        return RopeTable(
            cos: MLXArray(cosValues, [cacheLen, headDim]),
            sin: MLXArray(sinValues, [cacheLen, headDim])
        )
    }

    private static func indexArray(_ range: Range<Int>) -> MLXArray {
        MLXArray(range.map { Int32($0) })
    }

    /// Rows `offset ..< offset + length` reshaped for attention broadcast: [1, 1, length, headDim].
    private func ropeSlice(_ table: RopeTable, offset: Int, length: Int) -> (MLXArray, MLXArray) {
        let idx = Self.indexArray(offset..<(offset + length))
        let c = table.cos.take(idx, axis: 0).reshaped(1, 1, length, Self.headDim)
        let s = table.sin.take(idx, axis: 0).reshaped(1, 1, length, Self.headDim)
        return (c, s)
    }

    private func rotateHalf(_ x: MLXArray) -> MLXArray {
        let halves = x.split(parts: 2, axis: -1)
        return concatenated([halves[1] * MLXArray(Float(-1), dtype: x.dtype), halves[0]], axis: -1)
    }

    private func applyRope(_ q: MLXArray, _ k: MLXArray, cos: MLXArray, sin: MLXArray) -> (MLXArray, MLXArray) {
        let dtype = q.dtype
        let qf = q.asType(.float32)
        let kf = k.asType(.float32)
        let qr = (qf * cos) + (rotateHalf(qf) * sin)
        let kr = (kf * cos) + (rotateHalf(kf) * sin)
        return (qr.asType(dtype), kr.asType(dtype))
    }

    // MARK: - Layer primitives

    private func tensor(_ key: String) -> MLXArray {
        // Keys are validated in init().
        weights[key]!
    }

    private func quantLinear(_ x: MLXArray, _ prefix: String, bias: Bool = false) -> MLXArray {
        let y = quantizedMM(
            x,
            tensor(prefix + ".weight"),
            scales: tensor(prefix + ".scales"),
            biases: tensor(prefix + ".biases"),
            transpose: true,
            groupSize: Self.quantGroup,
            bits: Self.quantBits
        )
        return bias ? y + tensor(prefix + ".bias") : y
    }

    private func linear(_ x: MLXArray, _ prefix: String, bias: Bool = true) -> MLXArray {
        let y = x.matmul(tensor(prefix + ".weight").transposed())
        return bias ? y + tensor(prefix + ".bias") : y
    }

    private func silu(_ x: MLXArray) -> MLXArray {
        x * sigmoid(x)
    }

    private func embed(_ ids: MLXArray) -> MLXArray {
        // ids: [T] int32 -> [T, hidden] bf16 (gather rows, then dequantize).
        let w = tensor("base_lm.embed_tokens.weight").take(ids, axis: 0)
        let s = tensor("base_lm.embed_tokens.scales").take(ids, axis: 0)
        let b = tensor("base_lm.embed_tokens.biases").take(ids, axis: 0)
        return dequantized(w, scales: s, biases: b, groupSize: Self.quantGroup, bits: Self.quantBits, dtype: .bfloat16)
    }

    private func fsq(_ x: MLXArray) -> MLXArray {
        let h = tanh(linear(x, "fsq_layer.in_proj"))
        let scale = MLXArray(Self.fsqScale, dtype: h.dtype)
        let quantized = (h * scale).round() / scale
        return linear(quantized, "fsq_layer.out_proj")
    }

    // MARK: - Attention / Transformer stack

    private func causalMask(queryLength: Int, keyLength: Int, pastLength: Int) -> MLXArray {
        var values = [Float](repeating: 0, count: queryLength * keyLength)
        for qi in 0..<queryLength {
            let limit = pastLength + qi
            if limit + 1 < keyLength {
                for ki in (limit + 1)..<keyLength {
                    values[qi * keyLength + ki] = -1e9
                }
            }
        }
        return MLXArray(values, [1, 1, queryLength, keyLength])
    }

    private func attention(q: MLXArray, k: MLXArray, v: MLXArray, pastLength: Int, causal: Bool) -> MLXArray {
        // q: [B, heads, Lq, D]; k/v: [B, kvHeads, Lk, D]
        let batch = q.dim(0)
        let qHeads = q.dim(1)
        let qLength = q.dim(2)
        let kvHeads = k.dim(1)
        let kLength = k.dim(2)
        let dim = q.dim(3)
        let group = qHeads / kvHeads

        var kk = k
        var vv = v
        if group > 1 {
            let expandedShape = [batch, kvHeads, group, kLength, dim]
            kk = broadcast(k.expandedDimensions(axis: 2), to: expandedShape).reshaped(batch, qHeads, kLength, dim)
            vv = broadcast(v.expandedDimensions(axis: 2), to: expandedShape).reshaped(batch, qHeads, kLength, dim)
        }

        let scale = MLXArray(Float(1.0) / sqrtf(Float(dim)), dtype: .float32)
        var scores = q.asType(.float32).matmul(kk.asType(.float32).transposed(0, 1, 3, 2)) * scale
        if causal {
            scores = scores + causalMask(queryLength: qLength, keyLength: kLength, pastLength: pastLength)
        }
        let probs = softmax(scores, axis: -1).asType(vv.dtype)
        return probs.matmul(vv).asType(q.dtype)
    }

    /// Runs one transformer stack for the given tokens. Pass `pastK`/`pastV`
    /// (per-layer [B, kvHeads, L, headDim]) to extend a KV cache; the returned
    /// caches include the past plus the new tokens. `causal` adds a causal
    /// mask over the new tokens when the new sequence is longer than one token.
    private func runStack(
        _ input: MLXArray,
        prefix: String,
        layers: Int,
        causal: Bool,
        ropeCos: MLXArray?,
        ropeSin: MLXArray?,
        pastK: [MLXArray]?,
        pastV: [MLXArray]?
    ) -> (MLXArray, [MLXArray], [MLXArray]) {
        var x = input
        var newK = [MLXArray]()
        var newV = [MLXArray]()
        newK.reserveCapacity(layers)
        newV.reserveCapacity(layers)
        let batch = x.dim(0)
        let length = x.dim(1)

        for i in 0..<layers {
            let base = "\(prefix).layers.\(i)"
            let h = rmsNorm(x, weight: tensor("\(base).input_layernorm.weight"), eps: Self.rmsEps)
            let qkv = quantLinear(h, "\(base).self_attn.qkv_proj")
            let parts = qkv.split(indices: [Self.qDim, Self.qDim + Self.kvDim], axis: -1)
            var q = parts[0].reshaped(batch, length, Self.heads, Self.headDim).transposed(0, 2, 1, 3)
            var k = parts[1].reshaped(batch, length, Self.kvHeads, Self.headDim).transposed(0, 2, 1, 3)
            let v = parts[2].reshaped(batch, length, Self.kvHeads, Self.headDim).transposed(0, 2, 1, 3)

            if let ropeCos, let ropeSin {
                (q, k) = applyRope(q, k, cos: ropeCos, sin: ropeSin)
            }

            var kAll = k
            var vAll = v
            if let pastK, let pastV {
                kAll = concatenated([pastK[i], kAll], axis: 2)
                vAll = concatenated([pastV[i], vAll], axis: 2)
            }
            newK.append(kAll)
            newV.append(vAll)

            let pastLength = pastK?[i].dim(2) ?? 0
            let merged = attention(q: q, k: kAll, v: vAll, pastLength: pastLength, causal: causal)
            let projected = quantLinear(
                merged.transposed(0, 2, 1, 3).reshaped(batch, length, Self.qDim),
                "\(base).self_attn.o_proj"
            )
            x = x + projected

            let h2 = rmsNorm(x, weight: tensor("\(base).post_attention_layernorm.weight"), eps: Self.rmsEps)
            let gateUp = quantLinear(h2, "\(base).mlp.gate_up_proj")
            let halves = gateUp.split(parts: 2, axis: -1)
            let activated = silu(halves[0]) * halves[1]
            x = x + quantLinear(activated, "\(base).mlp.down_proj")
        }

        let normalized = rmsNorm(x, weight: tensor("\(prefix).norm.weight"), eps: Self.rmsEps)
        return (normalized, newK, newV)
    }

    // MARK: - Flow matching estimator

    private func timeEmbedding(_ value: Float) -> MLXArray {
        let half = Self.flowHidden / 2
        var values = [Float](repeating: 0, count: Self.flowHidden)
        let logBase = logf(10_000) / Float(half - 1)
        for k in 0..<half {
            let freq = expf(-Float(k) * logBase)
            let angle = 1_000 * value * freq
            values[k] = sinf(angle)
            values[half + k] = cosf(angle)
        }
        return MLXArray(values, [1, Self.flowHidden]).asType(.bfloat16)
    }

    private func timeMLP(_ x: MLXArray, prefix: String) -> MLXArray {
        linear(silu(linear(x, prefix + ".linear_1")), prefix + ".linear_2")
    }

    private func makeTimeTable(_ schedule: Schedule) -> [MLXArray] {
        let delta = timeMLP(timeEmbedding(0), prefix: "estimator.delta_time_mlp")
        return (0..<schedule.dt.count).map { j in
            timeMLP(timeEmbedding(schedule.tSpan[j]), prefix: "estimator.time_mlp") + delta
        }
    }

    /// Guidance schedule matched to the reference `cosine125_180` schedule.
    private static func guidanceSchedule(steps: Int) -> Schedule {
        var t = [Float](repeating: 0, count: steps + 1)
        for i in 0...steps {
            let raw = 1.0 - Float(i) / Float(steps)
            t[i] = 2 * raw - 1 + cosf(Float.pi / 2 * raw)
        }
        var dt = [Float](repeating: 0, count: steps)
        for i in 0..<steps { dt[i] = t[i] - t[i + 1] }
        let zero = max(1, Int(Double(steps + 1) * 0.04))
        let span = steps - zero
        let low: Float = 1.25
        let high: Float = 1.80
        var weight = [Float](repeating: 0, count: zero)
        for i in 0..<span {
            var u = Float(i) / Float(max(1, span - 1))
            u = (1 - cosf(Float.pi * u)) / 2
            weight.append(low + (high - low) * u)
        }
        return Schedule(tSpan: t, dt: dt, weight: weight, zero: zero)
    }

    private func velocity(x: MLXArray, bothMu: MLXArray, tEmb: MLXArray, bothCond: MLXArray) -> MLXArray {
        let xp = linear(x, "estimator.in_proj")   // [1, patch, flowHidden]

        // Sequence: [mu (2), time (1), cond (4), x proj × 2 (8)] = 11 tokens per batch row.
        let tailCount = xp.dim(1)
        let seq = concatenated([
            bothMu,
            broadcast(tEmb, to: [2, 1, Self.flowHidden]),
            bothCond,
            concatenated([xp, xp], axis: 0),
        ], axis: 1)

        let (ropeCos, ropeSin) = ropeSlice(localRope, offset: 0, length: seq.dim(1))
        let (hidden, _, _) = runStack(
            seq,
            prefix: "estimator.decoder",
            layers: Self.flowLayers,
            causal: false,
            ropeCos: ropeCos,
            ropeSin: ropeSin,
            pastK: nil,
            pastV: nil
        )

        // Keep only the velocity tokens (the final `tailCount` positions of each row).
        let total = seq.dim(1)
        let out = hidden.take(Self.indexArray((total - tailCount)..<total), axis: 1)
        return linear(out, "estimator.out_proj")
    }

    private func flowStep(
        x: MLXArray,
        bothMu: MLXArray,
        tEmb: MLXArray,
        bothCond: MLXArray,
        weight: Float,
        dt: Float
    ) -> MLXArray {
        let vel = velocity(x: x, bothMu: bothMu, tEmb: tEmb, bothCond: bothCond)   // [2, patch, featDim]
        let positive = vel.take(MLXArray([Int32(0)]), axis: 0)                      // [1, patch, featDim]
        let negative = vel.take(MLXArray([Int32(1)]), axis: 0)

        // Classifier-free guidance with the reference's norm-rescaled negative branch.
        let pf = positive.reshaped(1, -1).asType(.float32)
        let nf = negative.reshaped(1, -1).asType(.float32)
        let dot = (pf * nf).sum(axis: 1, keepDims: true)
        let norm = (nf * nf).sum(axis: 1, keepDims: true) + MLXArray(Float(1e-8), dtype: .float32)
        let st = (dot / norm).reshaped(1, 1, 1)
        let base = negative * st.asType(negative.dtype)
        let w = MLXArray(weight, dtype: .float32)
        let guided = base + ((positive - base).asType(.float32) * w).asType(positive.dtype)
        let dtScalar = MLXArray(dt, dtype: x.dtype)
        return x - dtScalar * guided
    }

    // MARK: - Feature encoder (latent patch -> LLM embedding)

    private func encodePatch(_ latent: MLXArray) -> MLXArray {
        // latent: [1, patchSize, featDim]
        let projected = linear(latent, "feat_encoder.in_proj")                       // [1, patch, 1024]
        let cls = tensor("feat_encoder.special_token").reshaped(1, 1, 1, Self.encoderHidden)
        let tokens = concatenated([cls, projected.expandedDimensions(axis: 0)], axis: 2) // [1, 1, 5, 1024]
        let sequence = tokens.reshaped(1, tokens.dim(2), Self.encoderHidden)

        let (ropeCos, ropeSin) = ropeSlice(localRope, offset: 0, length: sequence.dim(1))
        let (encoded, _, _) = runStack(
            sequence,
            prefix: "feat_encoder.encoder",
            layers: Self.encoderLayers,
            causal: false,
            ropeCos: ropeCos,
            ropeSin: ropeSin,
            pastK: nil,
            pastV: nil
        )
        let pooled = encoded.take(MLXArray([Int32(0)]), axis: 1).reshaped(1, 1, Self.encoderHidden)
        return quantLinear(pooled, "enc_to_lm_proj", bias: true)                    // [1, 1, 2048]
    }

    /// Forces evaluation after each patch so the lazy graph does not grow
    /// without bound across autoregressive steps.
    private func evaluateState(
        lmH: MLXArray, resH: MLXArray, prefixCond: MLXArray,
        baseK: [MLXArray], baseV: [MLXArray], resK: [MLXArray], resV: [MLXArray]
    ) {
        var arrays: [MLXArray] = [lmH, resH, prefixCond]
        arrays.append(contentsOf: baseK)
        arrays.append(contentsOf: baseV)
        arrays.append(contentsOf: resK)
        arrays.append(contentsOf: resV)
        MLX.eval(arrays)
    }

    private func predictedStop(_ lmH: MLXArray) -> Int {
        let hidden = silu(quantLinear(lmH, "stop_proj", bias: true))
        let logits = hidden.matmul(tensor("stop_head.weight").transposed())
        return Int(logits.argMax(axis: -1).item(Int32.self))
    }

    // MARK: - Synthesis

    /// Renders `script` in one take with the streaming configuration (7 flow
    /// steps, one take, 48 kHz). `tone` prepends the upstream style hint to
    /// the prompt text. Returns mastered mono samples.
    func synthesize(script: String, voice: String, tone: CaramelTone = .normal, seed: UInt64 = 697, steps: Int = CaramelEngine.defaultFlowSteps) throws -> [Float] {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CaramelError.noAudio }
        guard let profile = voices[voice] else { throw CaramelError.voiceMissing(voice) }

        let promptText = tone.promptPrefix + trimmed
        let textIds = tokenizer.encodePrompt(promptText)
        let textLength = textIds.count
        let prefixLength = profile.prefixLen + textLength

        var cap = min(4096, 6 * (textLength - 1) + 10)
        var cacheLength = 512
        while cacheLength < prefixLength + cap + 4 { cacheLength *= 2 }
        cacheLength = min(cacheLength, Self.lmMaxPos)
        guard prefixLength + 2 <= cacheLength else { throw CaramelError.textTooLong }
        cap = min(cap, max(1, cacheLength - prefixLength - 1))

        // 1. Prefix prefill: text tokens through base LM and residual LM,
        //    extending the voice-prompt KV caches.
        let textEmbedding = embed(MLXArray(textIds.map { Int32($0) })).expandedDimensions(axis: 0)   // [1, T, 2048]
        let (lmCos, lmSin) = ropeSlice(lmRope, offset: profile.prefixLen, length: textLength)
        let (encOut, baseKInit, baseVInit) = runStack(
            textEmbedding,
            prefix: "base_lm",
            layers: Self.baseLayers,
            causal: true,
            ropeCos: lmCos,
            ropeSin: lmSin,
            pastK: profile.bk,
            pastV: profile.bv
        )
        let lastIndex = MLXArray([Int32(textLength - 1)])
        var lmH = encOut.take(lastIndex, axis: 1)                                   // [1, 1, 2048]

        let zeros = MLXArray.zeros([1, textLength, Self.hidden], dtype: .bfloat16)
        let resIn = quantLinear(concatenated([encOut, zeros], axis: -1), "fusion_concat_proj", bias: true)
        let (resOut, resKInit, resVInit) = runStack(
            resIn,
            prefix: "residual_lm",
            layers: Self.residualLayers,
            causal: true,
            ropeCos: nil,
            ropeSin: nil,
            pastK: profile.rk,
            pastV: profile.rv
        )
        var resH = resOut.take(lastIndex, axis: 1)                                  // [1, 1, 2048]

        var baseK = baseKInit, baseV = baseVInit
        var resK = resKInit, resV = resVInit
        var prefixCond = MLXArray.zeros([1, Self.patchSize, Self.featDim], dtype: .bfloat16)

        // 2. Patch autoregressive loop: flow-matching denoise -> feature encoder
        //    -> LM step -> FSQ bottleneck -> residual LM.
        let schedule = Self.guidanceSchedule(steps: steps)
        let timeTable = makeTimeTable(schedule)
        var rng = CaramelRNG(seed: seed)
        var patches: [MLXArray] = []
        patches.reserveCapacity(cap)

        evaluateState(lmH: lmH, resH: resH, prefixCond: prefixCond, baseK: baseK, baseV: baseV, resK: resK, resV: resV)

        for i in 0..<cap {
            let muLeft = linear(lmH, "lm_to_dit_proj")
            let muRight = linear(resH, "res_to_dit_proj")
            let mu = concatenated([muLeft, muRight], axis: -1).reshaped(1, 2, Self.flowHidden)
            let muZeros = MLXArray.zeros([1, 2, Self.flowHidden], dtype: mu.dtype)
            let bothMu = concatenated([mu, muZeros], axis: 0)                       // [2, 2, flowHidden]

            let cond = linear(prefixCond, "estimator.cond_proj")                    // [1, patch, flowHidden]
            let bothCond = concatenated([cond, cond], axis: 0)                      // [2, patch, flowHidden]

            var x = rng.nextNoise(shape: [1, Self.patchSize, Self.featDim])
            for j in schedule.zero..<steps {
                x = flowStep(
                    x: x,
                    bothMu: bothMu,
                    tEmb: timeTable[j],
                    bothCond: bothCond,
                    weight: schedule.weight[j],
                    dt: schedule.dt[j]
                )
            }
            let pred = x

            let stop = predictedStop(lmH)
            let emb = encodePatch(pred)                                             // [1, 1, 2048]

            let position = prefixLength + i
            let (stepCos, stepSin) = ropeSlice(lmRope, offset: position, length: 1)
            let (nlm, nextBaseK, nextBaseV) = runStack(
                emb,
                prefix: "base_lm",
                layers: Self.baseLayers,
                causal: false,
                ropeCos: stepCos,
                ropeSin: stepSin,
                pastK: baseK,
                pastV: baseV
            )
            let nlmQ = fsq(nlm)                                                     // [1, 1, 2048]

            let residualIn = quantLinear(concatenated([nlmQ, emb], axis: -1), "fusion_concat_proj", bias: true)
            let (nres, nextResK, nextResV) = runStack(
                residualIn,
                prefix: "residual_lm",
                layers: Self.residualLayers,
                causal: false,
                ropeCos: nil,
                ropeSin: nil,
                pastK: resK,
                pastV: resV
            )

            lmH = nlmQ
            resH = nres
            baseK = nextBaseK
            baseV = nextBaseV
            resK = nextResK
            resV = nextResV
            prefixCond = pred
            patches.append(pred)

            evaluateState(lmH: lmH, resH: resH, prefixCond: prefixCond, baseK: baseK, baseV: baseV, resK: resK, resV: resV)

            if i > 2 && stop == 1 { break }
        }

        guard !patches.isEmpty else { throw CaramelError.noAudio }

        // 3. Decode every latent patch to 48 kHz audio.
        let latents = concatenated(patches, axis: 1)                                // [1, patches*4, 64]
        let samples = vocoder.decode(latents)
        guard !samples.isEmpty else { throw CaramelError.noAudio }
        return Self.master(samples)
    }

    /// Light-weight mastering: the reference applies biquad EQ, an opus round
    /// trip and -16 LUFS loudness normalisation. For DJ segments we only
    /// peak-normalise, so the voice sits at a predictable level next to music.
    private static func master(_ samples: [Float], targetPeak: Float = 0.85) -> [Float] {
        var peak: Float = 0
        for s in samples { peak = max(peak, abs(s)) }
        guard peak > 0.001 else { return samples }
        let gain = targetPeak / peak
        return samples.map { $0 * gain }
    }
}

// MARK: - Vocoder

/// Convolutional audio decoder for Caramel-2 latents (48 kHz mono).
/// Mirrors `CaramelVocoder.decode` in caramel.py without the streaming
/// convolution state (full-utterance decode).
final class CaramelVocoder {

    private let w: [String: MLXArray]

    init(url: URL) throws {
        let loaded = try MLX.loadArrays(url: url)
        var converted = [String: MLXArray]()
        converted.reserveCapacity(loaded.count)
        for (key, value) in loaded { converted[key] = value.asType(.float32) }
        for key in Self.requiredKeys() where converted[key] == nil {
            throw CaramelError.weightMissing("vocoder.\(key)")
        }
        self.w = converted
    }

    private static func requiredKeys() -> [String] {
        var keys = ["in0.w", "in0.b", "in1.w", "in1.b", "out.a", "out.w", "out.b"]
        for i in 0..<CaramelEngine.vocoderRates.count {
            let block = "b\(i)"
            keys += ["\(block).sr_scale", "\(block).sr_bias", "\(block).up_a", "\(block).up_w", "\(block).up_b"]
            for j in 0..<3 {
                let unit = "\(block).r\(j)"
                keys += ["\(unit).a0", "\(unit).w1", "\(unit).b1", "\(unit).a2", "\(unit).w3", "\(unit).b3"]
            }
        }
        return keys
    }

    private func tensor(_ key: String) -> MLXArray { w[key]! }

    private func snake(_ x: MLXArray, _ a: MLXArray) -> MLXArray {
        let s = a * x
        let sine = s.sin()
        let one = MLXArray(Float(1), dtype: .float32)
        let eps = MLXArray(Float(1e-9), dtype: .float32)
        return x + (one / (a + eps)) * (sine * sine)
    }

    private func padLeft(_ x: MLXArray, _ pad: Int) -> MLXArray {
        guard pad > 0 else { return x }
        let zeros = MLXArray.zeros([x.dim(0), pad, x.dim(2)], dtype: x.dtype)
        return concatenated([zeros, x], axis: 1)
    }

    private func causalConv(_ x: MLXArray, _ weight: MLXArray, _ bias: MLXArray, pad: Int, dilation: Int = 1, groups: Int = 1) -> MLXArray {
        conv1d(padLeft(x, pad), weight, stride: 1, padding: 0, dilation: dilation, groups: groups) + bias
    }

    func decode(_ latents: MLXArray) -> [Float] {
        let in0Weight = tensor("in0.w")
        var x = causalConv(latents.asType(.float32), in0Weight, tensor("in0.b"), pad: 6, groups: in0Weight.dim(0))
        x = causalConv(x, tensor("in1.w"), tensor("in1.b"), pad: 0)

        for (blockIndex, stride) in CaramelEngine.vocoderRates.enumerated() {
            let block = "b\(blockIndex)"
            let pad = (stride + 1) / 2
            let trim = pad * 2 - (stride % 2)

            x = snake(x * tensor("\(block).sr_scale") + tensor("\(block).sr_bias"), tensor("\(block).up_a"))
            x = convTransposed1d(x, tensor("\(block).up_w"), stride: stride, padding: 0)
            if trim > 0 {
                let keep = x.dim(1) - trim
                x = x.take(MLXArray((0..<keep).map { Int32($0) }), axis: 1)
            }
            x = x + tensor("\(block).up_b")

            for unitIndex in 0..<3 {
                let unit = "\(block).r\(unitIndex)"
                let dilation = [1, 3, 9][unitIndex]
                let groups = tensor("\(unit).w1").dim(0)
                let y = causalConv(snake(x, tensor("\(unit).a0")), tensor("\(unit).w1"), tensor("\(unit).b1"), pad: 6 * dilation, dilation: dilation, groups: groups)
                let inner = causalConv(snake(y, tensor("\(unit).a2")), tensor("\(unit).w3"), tensor("\(unit).b3"), pad: 0)
                x = x + inner
            }
        }

        x = tanh(causalConv(snake(x, tensor("out.a")), tensor("out.w"), tensor("out.b"), pad: 6))
        return x.asArray(Float.self)
    }
}

// MARK: - Deterministic noise

/// SplitMix64 + Box–Muller Gaussian noise. MLX's own RNG differs by
/// implementation; any fixed seed produces a valid take.
struct CaramelRNG {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &+ 0x9E37_79B9_7F4A_7C15
    }

    private mutating func nextUInt64() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private mutating func nextUniform() -> Double {
        let u = Double(nextUInt64() >> 11) * (1.0 / 9_007_199_254_740_992.0)
        return max(u, 1e-12)
    }

    private mutating func nextNormal() -> Float {
        let u1 = nextUniform()
        let u2 = nextUniform()
        let radius = (-2.0 * log(u1)).squareRoot()
        return Float(radius * cos(2.0 * Double.pi * u2))
    }

    mutating func nextNoise(shape: [Int]) -> MLXArray {
        let count = shape.reduce(1, *)
        var values = [Float]()
        values.reserveCapacity(count)
        for _ in 0..<count { values.append(nextNormal()) }
        return MLXArray(values, shape).asType(.bfloat16)
    }
}
