@testable import Freedom
import Foundation
import XCTest

/// A tab that shows what it is asked to, and answers as it is told.
@MainActor
final class Tab: PageHost {
    var document: PageDocument?
    var address: URL?
    var prompt: CorePrompt? { didSet { if let prompt { asked(prompt) } } }
    var heard: [PageEvent] = []
    var asked: (CorePrompt) -> Void = { XCTFail("nothing to ask: \($0.kind)") }

    init(_ url: String, _ navigation: Int) { load(url, navigation) }

    nonisolated deinit {}

    func load(_ url: String, _ navigation: Int) {
        address = URL(string: url)
        document = PageDocument(navigation: navigation, at: address)
    }

    func hear(_ event: PageEvent) { heard.append(event) }

    /// The user's answers to the next questions, one by one. Nothing may be
    /// asked after them.
    func answers(_ answers: (SwarmQuestion?) -> CorePrompt.Decision...) {
        take(answers) { if case .swarm(let question) = $0 { question } else { nil } }
    }

    func answersRadicle(_ answers: (RadicleQuestion?) -> CorePrompt.Decision...) {
        take(answers) { if case .radicle(let question) = $0 { question } else { nil } }
    }

    func answersNothing() { asked = { XCTFail("nothing to ask: \($0.kind)"); $0.decide(.closed(.closed)) } }

    private func take<Question>(
        _ answers: [(Question?) -> CorePrompt.Decision], _ question: @escaping (CorePrompt.Kind) -> Question?
    ) {
        var left = answers[...]
        asked = { prompt in
            guard let next = left.popFirst() else {
                XCTFail("asked too much: \(prompt.kind)")
                return prompt.decide(.closed(.closed))
            }
            prompt.decide(next(question(prompt.kind)))
        }
    }
}
