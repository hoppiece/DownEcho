import Foundation
import Combine

// All UI and queue mutations are serialized on the main thread. Model I/O
// runs off the main actor and generation runs in the sandboxed XPC process.
final class Translation: ObservableObject {
    enum Phase: Equatable { case idle, checking, consent, downloading, ready, failed }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var received: Int64 = 0
    @Published private(set) var enabled = false
    @Published private(set) var target = TranslationTarget(rawValue: UserDefaults.standard.string(forKey: "translationTarget") ?? "") ?? .automatic
    @Published private(set) var error: String?
    @Published private(set) var changes = TranslationChanges()
    @Published var showSetup = false
    @Published var settingsSetup = false

    var canPresentSetup: Bool {
        !showSetup && !settingsSetup && phase != .checking && phase != .downloading
    }
    private(set) var pending = TranslationModels.all
    private(set) var results: [UUID: TranslationResult] = [:]
    private var weights: TranslationWeights?
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    private var connection: NSXPCConnection?
    private var plan = TranslationPlan()
    private var queue = TranslationQueue()
    private var activate = false
    private weak var studio: Studio?

    init(studio: Studio) { self.studio = studio }

    var consented: Bool { UserDefaults.standard.string(forKey: TranslationModels.key) == TranslationModels.receipt }
    var size: Int64 { pending.reduce(0) { $0 + $1.size } }

    func prepare(enable: Bool) {
        guard canPresentSetup else { return }
        settingsSetup = !enable
        activate = enable
        error = nil
        if weights != nil && consented { complete(); return }
        guard consented else {
            pending = TranslationModels.all
            phase = .consent
            showSetup = activate
            return
        }
        check(download: false)
    }

    // Only called by a deliberate click in the consent sheet.
    func install() { check(download: true) }

    private func check(download: Bool) {
        operation?.cancel()
        let token = UUID()
        generation = token
        phase = .checking
        error = nil
        received = 0
        operation = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let verified: TranslationWeights
                if let cached = try await TranslationWeights.open() {
                    verified = cached
                } else {
                    let files = try await TranslationModels.missing()
                    guard generation == token else { return }
                    pending = files
                    guard download else {
                        phase = .consent
                        showSetup = activate
                        return
                    }
                    phase = .downloading
                    let progress: @MainActor @Sendable (Int64) -> Void = { [weak self] count in
                        guard let self, self.generation == token else { return }
                        self.received = max(self.received, count)
                    }
                    try await TranslationModels.store.download(files) { count in
                        DispatchQueue.main.async { progress(count) }
                    }
                    guard generation == token else { return }
                    phase = .checking
                    guard let installed = try await TranslationWeights.open() else {
                        throw Problem(L("モデルの検証に失敗しました。もう一度ダウンロードしてください。"))
                    }
                    verified = installed
                }
                guard generation == token else { return }
                if download { UserDefaults.standard.set(TranslationModels.receipt, forKey: TranslationModels.key) }
                guard consented else { phase = .consent; showSetup = activate; return }
                weights = verified
                complete()
            } catch {
                guard generation == token else { return }
                let missing = (try? await TranslationModels.missing()) ?? TranslationModels.all
                guard generation == token else { return }
                pending = missing
                self.error = error.localizedDescription
                phase = .failed
                showSetup = activate
            }
        }
    }

    func cancelSetup() {
        generation = UUID()
        operation?.cancel()
        operation = nil
        activate = false
        showSetup = false
        settingsSetup = false
        phase = weights == nil ? .idle : .ready
        error = nil
    }

    private func complete() {
        phase = .ready
        if activate {
            showSetup = false
            enabled = true
            restart()
        }
        activate = false
    }

    func disable() {
        // The next activation gets a fresh file description, even if macOS
        // starts a new service while the old one is still unwinding.
        weights = nil
        cancelSetup()
        enabled = false
        reset()
    }

    func changeTarget(_ next: TranslationTarget) {
        guard target != next else { return }
        target = next
        UserDefaults.standard.set(next.rawValue, forKey: "translationTarget")
        restart()
    }

    func restart() {
        reset()
        if enabled { sync(from: 0, backfill: true) }
    }

    func reset() {
        plan = TranslationPlan()
        queue = TranslationQueue()
        if enabled {
            // Retain both warm models across language changes and new documents.
            // The worker clears the KV cache between individual requests.
            (connection?.remoteObjectProxy as? TranslationService)?.cancel()
        } else {
            connection?.invalidate()
            connection = nil
            studio?.statistics.translationMemory = 0
        }
        error = nil
        results.removeAll()
        changes.record(nil)
    }

    func sync(from change: Int, backfill: Bool = false) {
        guard enabled, let studio else { return }
        let delta = plan.update(studio.lines, from: change)
        var jobs = [Line]()
        var removed = delta.removed
        var dirty = Set<UUID>()
        for id in removed where results.removeValue(forKey: id) != nil { dirty.insert(id) }
        for row in delta.changed {
            if target.preserves(row.text) {
                // Also invalidate any in-flight draft in the opposite language.
                removed.append(row.id)
                results[row.id] = TranslationResult(source: row.text, text: row.text, draft: row.preview)
                dirty.insert(row.id)
                continue
            }
            jobs.append(row)
            if let last = results[row.id], !row.text.hasPrefix(last.source) || !last.draft || last.text == last.source {
                results[row.id] = nil
                dirty.insert(row.id)
            }
        }
        if !dirty.isEmpty { changes.record(batch: dirty) }
        let wasBusy = queue.active != nil
        queue.enqueue(jobs, target: target, removed: removed, backfill: backfill)
        if wasBusy && queue.active == nil {
            (connection?.remoteObjectProxy as? TranslationService)?.cancel()
        }
        pump()
    }

    private func pump() {
        guard enabled, let weights, let job = queue.next() else { return }
        if connection == nil {
            let service = Bundle.main.bundleIdentifier! + ".Translation"
            let c = NSXPCConnection(serviceName: service)
            c.remoteObjectInterface = NSXPCInterface(with: TranslationService.self)
            c.resume()
            connection = c
        }
        guard let connection else { return }
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.queue.finish(job) else { return }
                self.disable()
                self.error = L("翻訳サービスに接続できません。翻訳を再度オンにしてください。")
            }
        } as! TranslationService
        let pairs = job.context(in: plan.inputs, results: results)
        let context = (try? JSONEncoder().encode(pairs)) ?? Data("[]".utf8)
        proxy.translate(job.text, target: job.target.rawValue, draft: job.draft, context: context,
                        weights: job.draft ? weights.draft : weights.final) { [weak self] output, bytes in
            DispatchQueue.main.async {
                guard let self, self.queue.finish(job) else { return }
                self.studio?.statistics.translationMemory = bytes
                if let output, !output.isEmpty {
                    self.results[job.id] = TranslationResult(source: job.text, text: output, draft: job.draft)
                    self.changes.record(job.id)
                } else if !job.draft {
                    self.results[job.id] = nil
                    self.changes.record(job.id)
                    self.error = L("翻訳できない発話がありました。")
                }
                self.pump()
            }
        }
    }
}
