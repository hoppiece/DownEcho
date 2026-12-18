import Foundation
import os

// One serial executor for both sizes. The ASR runtime and llama.cpp each
// contain a ggml backend, so keep their Metal and C state in separate processes.
private actor Worker {
    private static let queue = DispatchSerialQueue(label: "local.downecho.translation", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { Self.queue.asUnownedSerialExecutor() }
    private var engines: [Bool: Translator] = [:]

    func run(_ text: String, target: TranslationTarget, draft: Bool, context: [TranslationPair],
             weights: FileHandle) throws -> String {
        try Task.checkCancellation()
        if engines[draft] == nil {
            engines[draft] = try Translator(file: weights)
        }
        try Task.checkCancellation()
        return try engines[draft]!.translate(text, into: target, context: context,
                                             historyBudget: draft ? 192 : 384)
    }
}

private final class Session: NSObject, TranslationService, @unchecked Sendable {
    private let worker = Worker()
    private let current = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    func translate(_ text: String, target: String, draft: Bool, context: Data, weights: FileHandle,
                   reply: @escaping (String?, UInt64) -> Void) {
        guard let language = TranslationTarget(rawValue: target), text.utf8.count <= 65_536,
              let pairs = TranslationPair.decode(context) else {
            reply(nil, 0)
            return
        }
        current.withLock { task in
            task?.cancel()
            task = Task { [worker] in
                let translated: String?
                do {
                    translated = try await worker.run(text, target: language, draft: draft, context: pairs, weights: weights)
                }
                catch {
                    #if TRANSLATION_TESTS
                    translated = "Test error: " + String(describing: error)
                    #else
                    translated = nil
                    #endif
                }
                var info = mach_task_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
                _ = withUnsafeMutablePointer(to: &info) { ptr in
                    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                    }
                }
                reply(translated, info.resident_size)
            }
        }
    }

    func cancel() { current.withLock { $0?.cancel(); $0 = nil } }
}

@main
private final class Service: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let host = String(Bundle.main.bundleIdentifier!.dropLast(".Translation".count))
        connection.setCodeSigningRequirement("identifier \"\(host)\"")
        let session = Session()
        connection.exportedInterface = NSXPCInterface(with: TranslationService.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.cancel() }
        connection.interruptionHandler = { session.cancel() }
        connection.resume()
        return true
    }
    static func main() {
        let delegate = Service()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        withExtendedLifetime(delegate) { listener.resume() }
    }
}
