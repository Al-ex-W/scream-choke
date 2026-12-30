import Foundation

public enum AskPhase: Equatable, Sendable {
    case idle
    case sending
    /// The thread may act without asking, so the question is held until the user changes that.
    case needsSupervised
    /// The agent is waiting for an approval or an answer that only T3 Code can show.
    case needsAnswer
    case answering
    case done
    case failed(String)
}

/// The one ongoing conversation behind the Ask panel.
@MainActor
public final class AskSession: ObservableObject {
    public struct Timing: Sendable {
        public var poll: Duration = .milliseconds(400)
        public var slowPoll: Duration = .milliseconds(1500)
        /// Polls at the fast rate before easing off.
        public var fastPolls = 40
        public var compactionDelay: Duration = .seconds(20)
        public init() {}
    }

    /// Compact well before any model's own limit, so it happens between questions and not during one.
    enum CompactAfter {
        static let questions = 25
        static let characters = 40_000
        /// Tool calls count as items and can be large, whatever the visible text adds up to.
        static let items = 150
    }

    @Published public private(set) var phase: AskPhase = .idle
    @Published public private(set) var question = ""
    @Published public private(set) var answer = ""
    @Published public private(set) var link: URL?

    private let client: T3ThreadClient
    private let defaults: UserDefaults
    private let timing: Timing
    private var askTask: Task<Void, Never>?
    private var compactionTask: Task<Void, Never>?
    /// Set once the question has been handed to T3 Code.
    private var isSent = false

    private enum Key {
        static let thread = "scream-choke.ask.threadId"
        static let questions = "scream-choke.ask.questionsSinceCompaction"
        static let characters = "scream-choke.ask.charactersSinceCompaction"
        static let items = "scream-choke.ask.itemsAtCompaction"
    }

    public init(client: T3ThreadClient, defaults: UserDefaults = .standard, timing: Timing = Timing()) {
        self.client = client
        self.defaults = defaults
        self.timing = timing
    }

    public func ask(_ text: String, model: AskModel) {
        askTask?.cancel()
        compactionTask?.cancel()
        question = text
        answer = ""
        phase = .sending
        isSent = false
        askTask = Task { [weak self] in
            do {
                try await self?.run(text, model: model)
            } catch is CancellationError {
                // A newer question or a dismissal took over.
            } catch {
                guard !Task.isCancelled else { return }
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// The panel was closed. A question T3 Code already has keeps running there; one still held
    /// here is dropped, so it can't surprise anyone later.
    public func dismiss() {
        guard !isSent else { return }
        askTask?.cancel()
        phase = .idle
    }

    // MARK: - Asking

    private func run(_ text: String, model: AskModel) async throws {
        var (thread, snapshot) = try await openThread(model: model)

        while true {
            try Task.checkCancellation()
            updateLink(snapshot)
            // A message sent now would be taken as the reply to whatever the agent is asking.
            if snapshot.needsAnswer {
                phase = .needsAnswer
            } else if snapshot.thread.runtimeMode == "full-access" {
                phase = .needsSupervised
            } else {
                let isCurrent = snapshot.thread.providerInstanceId == model.provider && snapshot.thread.model == model.slug
                if isCurrent { break }
                phase = .sending
                // Switching providers has to wait for the running turn.
                if !snapshot.isBusy {
                    try await client.configure(thread: thread, model: model)
                    break
                }
            }
            try await Task.sleep(for: timing.slowPoll)
            snapshot = try await client.show(thread: thread, messages: 1)
            thread = snapshot.thread.threadId
        }

        try Task.checkCancellation()
        phase = .sending
        isSent = true
        let run = try await client.send(thread: thread, message: AskPrompt.query(text))
        add(questions: 1, characters: text.count)
        try Task.checkCancellation()
        phase = .answering
        try await followAnswer(thread: thread, run: run)
    }

    private func openThread(model: AskModel) async throws -> (String, T3ThreadSnapshot) {
        if let saved = defaults.string(forKey: Key.thread) {
            do {
                let snapshot = try await client.show(thread: saved, messages: 1)
                if snapshot.thread.archived != true { return (saved, snapshot) }
            } catch T3ThreadError.threadMissing {
                // Deleted in T3 Code. Start over.
            }
        }
        try Task.checkCancellation()
        let created = try await client.start(message: AskPrompt.setup, title: AskPrompt.threadTitle, model: model)
        defaults.set(created, forKey: Key.thread)
        resetCounters(items: 0)
        return (created, try await client.show(thread: created, messages: 1))
    }

    private func followAnswer(thread: String, run: String) async throws {
        var polls = 0
        var idlePolls = 0
        while true {
            try await Task.sleep(for: polls < timing.fastPolls ? timing.poll : timing.slowPoll)
            polls += 1
            let snapshot = try await client.show(thread: thread, messages: 8)
            try Task.checkCancellation()
            updateLink(snapshot)

            // One turn can hold several messages; the last one is the answer.
            let latest = snapshot.messages.last { $0.role == "assistant" && $0.runId == run && !($0.text ?? "").isEmpty }
            if let text = latest?.text, text != answer { answer = text }

            if snapshot.needsAnswer {
                phase = .needsAnswer
                continue
            }
            if snapshot.isBusy {
                idlePolls = 0
                phase = .answering
                continue
            }
            // Idle on a different run means someone used the thread in T3 Code meanwhile. Allow a
            // few polls for our own run to be picked up first.
            idlePolls += 1
            guard snapshot.thread.latestRunId == run || idlePolls > 5 else { continue }
            if snapshot.thread.latestRunId == run, ["queued", "preparing", "starting", "running", "waiting"].contains(snapshot.thread.status) {
                continue
            }

            add(questions: 0, characters: answer.count)
            if snapshot.thread.latestRunId == run, snapshot.thread.status != "completed", snapshot.thread.status != "idle" {
                phase = .failed(snapshot.error ?? "T3 Code stopped before it finished answering.")
            } else if answer.isEmpty {
                phase = .failed("No answer came back. Open the thread in T3 Code to see why.")
            } else {
                phase = .done
            }
            scheduleCompaction(thread: thread, items: snapshot.thread.itemCount ?? 0)
            return
        }
    }

    private func updateLink(_ snapshot: T3ThreadSnapshot) {
        let new = snapshot.thread.link.flatMap(URL.init(string:))
        if new != link { link = new }
    }

    // MARK: - Compaction

    private func add(questions: Int, characters: Int) {
        defaults.set(defaults.integer(forKey: Key.questions) + questions, forKey: Key.questions)
        defaults.set(defaults.integer(forKey: Key.characters) + characters, forKey: Key.characters)
    }

    private func resetCounters(items: Int) {
        defaults.set(0, forKey: Key.questions)
        defaults.set(0, forKey: Key.characters)
        defaults.set(items, forKey: Key.items)
    }

    private func scheduleCompaction(thread: String, items: Int) {
        let isDue = defaults.integer(forKey: Key.questions) >= CompactAfter.questions
            || defaults.integer(forKey: Key.characters) >= CompactAfter.characters
            || items - defaults.integer(forKey: Key.items) >= CompactAfter.items
        guard isDue else { return }
        compactionTask?.cancel()
        compactionTask = Task { [weak self, client, timing] in
            // Leave room for a follow-up question, which cancels this until the next pause.
            try? await Task.sleep(for: timing.compactionDelay)
            guard !Task.isCancelled,
                  let snapshot = try? await client.show(thread: thread, messages: 1),
                  !snapshot.isBusy, !snapshot.needsAnswer, !Task.isCancelled,
                  (try? await client.send(thread: thread, message: "/compact")) != nil else { return }
            self?.resetCounters(items: snapshot.thread.itemCount ?? 0)
        }
    }
}
