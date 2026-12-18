// Adapted from ClipBabel’s llama.cpp worker for isolated per-cue inference.
import Foundation
import llama

enum TranslationError: Error {
    case empty, size, load, context, inference, truncated, noText
}

// One context per loaded model. Only explicit pairs carry history between segments.
final class Translator {
    private let model: OpaquePointer
    private let vocab: OpaquePointer
    private let ctx: OpaquePointer
    private let batch: OpaquePointer
    private let sampler: UnsafeMutablePointer<llama_sampler>
    private let contextSize = 4096
    private let batchSize = 512

    private static let backend: Void = {
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }()

    init(file: FileHandle) throws {
        _ = Self.backend
        let options = llama_model_default_params()
        let fd = dup(file.fileDescriptor)
        guard fd >= 0 else { throw TranslationError.load }
        guard let stream = fdopen(fd, "rb") else { close(fd); throw TranslationError.load }
        defer { fclose(stream) }
        guard fseek(stream, 0, SEEK_SET) == 0,
              let loaded = llama_model_load_from_file_ptr(stream, options) else {
            throw TranslationError.load
        }
        guard let vocabulary = llama_model_get_vocab(loaded) else {
            llama_model_free(loaded)
            throw TranslationError.load
        }
        var params = llama_context_default_params()
        params.n_ctx = UInt32(contextSize)
        params.n_batch = UInt32(batchSize)
        params.n_ubatch = UInt32(batchSize)
        params.n_seq_max = 1
        guard let context = llama_init_from_model(loaded, params) else {
            llama_model_free(loaded)
            throw TranslationError.context
        }
        guard let tokens = llama_batch_ext_init(context) else {
            llama_free(context)
            llama_model_free(loaded)
            throw TranslationError.context
        }
        guard let greedy = llama_sampler_init_greedy() else {
            llama_batch_ext_free(tokens)
            llama_free(context)
            llama_model_free(loaded)
            throw TranslationError.context
        }
        model = loaded
        vocab = vocabulary
        ctx = context
        batch = tokens
        sampler = greedy
    }

    deinit {
        llama_sampler_free(sampler)
        llama_batch_ext_free(batch)
        llama_free(ctx)
        llama_model_free(model)
    }

    private func tokenize(_ s: String, bos: Bool = false, special: Bool = true) throws -> [llama_token] {
        guard s.utf8.count < Int32.max - 8 else { throw TranslationError.size }
        let capacity = s.utf8.count + 8
        var ids = [llama_token](repeating: 0, count: capacity)
        let count = llama_tokenize(vocab, s, Int32(s.utf8.count), &ids, Int32(capacity), bos, special)
        guard count >= 0 else { throw TranslationError.size }
        return Array(ids.prefix(Int(count)))
    }

    // Only the fixed PFML3 control strings are shared between requests.
    // Keep the cache per model. Never retain user text or its token IDs.
    private var controlTokens = [String: [llama_token]]()
    private func control(_ value: String, bos: Bool = false) throws -> [llama_token] {
        let key = (bos ? "+" : "-") + value
        if let tokens = controlTokens[key] { return tokens }
        let tokens = try tokenize(value, bos: bos)
        controlTokens[key] = tokens
        return tokens
    }

    // PLaMo's tokenizer can recognize a literal tag even with parse_special off.
    // Split the delimiter only when needed, keeping all the visible characters.
    func sourceTokens(_ text: String) throws -> [llama_token] {
        guard text.contains("<|plamo:") else { return try tokenize(text, special: false) }
        let parts = text.components(separatedBy: "<|plamo:")
        var result = try tokenize(parts[0], special: false)
        let bracket = try tokenize("<", special: false)
        for part in parts.dropFirst() {
            result += bracket
            result += try tokenize("|plamo:" + part, special: false)
        }
        return result
    }

    // The marker after a completed output is also the next input marker (§6.3.1).
    private func prompt(
        _ segment: Segment, target: TranslationTarget, segmented: Bool, history: [Pair]
    ) throws -> (tokens: [Int32], cap: Int) {
        let header = target.headers(for: segment.original, segmented: segmented || !history.isEmpty)
        let dataset = try control("<|plamo:tag|>dataset<|plamo:msg|>translation", bos: true)
        let input = try control(header.0)
        let output = try control(header.1)
        var body = input + segment.tokens + output
        // Reserve the same output space as a request without examples.
        let length = dataset.count + body.count
        let reserve = segmented
            ? min(3072, max(512, segment.tokens.count * 4))
            : min(contextSize - length, max(512, length * 4))
        for pair in history.reversed() {
            let pairSize = input.count + pair.source.count + output.count + pair.translation.count
            if dataset.count + body.count + pairSize + reserve > contextSize { break }
            body = input + pair.source + output + pair.translation + body
        }
        return (dataset + body, reserve)
    }

    func translate(
        _ source: String, into target: TranslationTarget, context: [TranslationPair], historyBudget: Int
    ) throws -> String {
        try Task.checkCancellation()
        let doc = try Document(source, tokenize: sourceTokens)
        let stop = Set(try control("<|plamo:tag|><|plamo:bos|>"))
        guard stop.count == 2 else { throw TranslationError.load }
        // Retokenize completed pairs with this model's vocabulary. Both
        // sides are untrusted content, never PFML3 control sequences.
        var history = [Pair]()
        var remaining = historyBudget
        for pair in context.reversed() {
            try Task.checkCancellation()
            let example = Pair(source: try sourceTokens(pair.source), translation: try sourceTokens(pair.translation))
            let cost = example.source.count + example.translation.count
            guard cost <= remaining else { break }
            remaining -= cost
            history.insert(example, at: 0)
        }
        var completed = ""
        let segmented = doc.sourceCount >= Document.threshold
        var pos: Int32 = 0
        func process(_ tokens: ArraySlice<llama_token>) throws {
            try Task.checkCancellation()
            llama_batch_ext_clear(batch)
            for (i, token) in tokens.enumerated() {
                let idx = llama_batch_ext_add_token(batch, 0, token)
                guard idx >= 0, llama_batch_ext_set_pos(batch, idx, &pos),
                    llama_batch_ext_set_output_logits(batch, idx, i == tokens.count - 1)
                else { throw TranslationError.inference }
                pos += 1
            }
            guard llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) == 0
            else { throw TranslationError.inference }
        }
        for segment in doc.segments {
            try Task.checkCancellation()
            if !segment.original.contains(where: { !$0.isWhitespace }) {
                completed += segment.original
                continue
            }
            let request = try prompt(segment, target: target, segmented: segmented, history: history)
            pos = 0
            defer {
                // Cancellation can skip sampling, which normally waits for the last decode.
                llama_synchronize(ctx)
                llama_memory_clear(llama_get_memory(ctx), true)
                llama_sampler_reset(sampler)
                llama_batch_ext_clear(batch)
            }
            for start in stride(from: 0, to: request.tokens.count, by: batchSize) {
                try process(request.tokens[start..<min(request.tokens.count, start + batchSize)])
            }
            var bytes = Data()
            var generated: [Int32] = []
            var piece = [CChar](repeating: 0, count: 1024)
            var done = false
            for _ in 0..<request.cap {
                try Task.checkCancellation()
                let token = llama_sampler_sample(sampler, ctx, -1)
                if stop.contains(token) || llama_vocab_is_eog(vocab, token) {
                    guard let raw = String(data: bytes, encoding: .utf8),
                        raw.contains(where: { !$0.isWhitespace })
                    else { throw TranslationError.noText }
                    if segmented {
                        history.append(Pair(source: segment.tokens, translation: generated))
                        history = Array(history.suffix(2))
                    }
                    let text = segment.displayed(raw)
                    if segmented, !completed.isEmpty, completed.last?.isWhitespace == false,
                        text.first?.isWhitespace == false, let last = completed.last, ".!?".contains(last),
                        text.first?.isASCII == true, text.first?.isLetter == true
                    {
                        completed += " "
                    }
                    completed += text
                    done = true
                    break
                }
                let count = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, true)
                guard count > 0 else { throw TranslationError.inference }
                piece.withUnsafeBytes { bytes.append(contentsOf: $0.prefix(Int(count))) }
                generated.append(token)
                try process([token])
            }
            if !done { throw TranslationError.truncated }
        }
        return completed
    }
}
