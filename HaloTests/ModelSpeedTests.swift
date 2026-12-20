import XCTest
@testable import Halo

final class ModelSpeedTests: XCTestCase {
    func testMedians() {
        let samples: [ModelSpeed.Sample] = [
            .init(modelID: "a", latency: 0.5, duration: 2.5, outputTokens: 100),   // 50 tok/s
            .init(modelID: "a", latency: 1.0, duration: 2.0, outputTokens: 100),   // 100 tok/s
            .init(modelID: "a", latency: 3.0, duration: 13.0, outputTokens: 100),  // 10 tok/s: a slow outlier
            .init(modelID: "a", latency: 0.1, duration: 0.2, outputTokens: 5),     // too short to time
            .init(modelID: "b", latency: 2.0, duration: 2.0, outputTokens: 50),    // no streaming time
        ]
        let speeds = ModelSpeed.medians(samples)
        let a = try! XCTUnwrap(speeds["a"])
        XCTAssertEqual(a.tokensPerSecond, 50, accuracy: 0.001)
        XCTAssertEqual(a.timeToFirstToken, 1.0, accuracy: 0.001)
        XCTAssertEqual(a.replies, 3)
        XCTAssertNil(speeds["b"])
        XCTAssertEqual(a.summary, "50 tok/s · 1.0s")
    }

    func testEvenCountMedian() {
        let speeds = ModelSpeed.medians([
            .init(modelID: "a", latency: 1, duration: 3, outputTokens: 100),  // 50 tok/s
            .init(modelID: "a", latency: 2, duration: 3, outputTokens: 100),  // 100 tok/s
        ])
        XCTAssertEqual(speeds["a"]?.tokensPerSecond ?? 0, 75, accuracy: 0.001)
        XCTAssertEqual(speeds["a"]?.timeToFirstToken ?? 0, 1.5, accuracy: 0.001)
    }

    func testSpeedOutlivesADeletedChat() {
        // The reply's chat is gone; its usage record still has the timing.
        let gone = UsageRecord(kind: .chat, modelID: "a", cost: 0, conversationID: nil, messageID: UUID(),
                               completionTokens: 1_400, reasoningTokens: 1_000)
        gone.latency = 9
        gone.duration = 11
        // A saved reply that's also on the log counts once.
        let kept = Message(role: .assistant, text: "answer", modelID: "b")
        kept.latency = 1
        kept.duration = 3
        kept.usage = Usage(completionTokens: 100)
        let keptRecord = UsageRecord(kind: .chat, modelID: "b", cost: 0, conversationID: nil, messageID: kept.id,
                                     completionTokens: 100)
        keptRecord.latency = 1
        keptRecord.duration = 3
        // A reply from before the log kept timings still counts.
        let older = Message(role: .assistant, text: "answer", modelID: "c")
        older.latency = 1
        older.duration = 2
        older.usage = Usage(completionTokens: 100)

        let samples = ModelSpeed.samples(records: [gone, keptRecord], messages: [kept, older])
        XCTAssertEqual(samples.map(\.modelID).sorted(), ["a", "b", "c"])
        let speeds = ModelSpeed.medians(samples)
        XCTAssertEqual(speeds["a"]?.tokensPerSecond ?? 0, 200, accuracy: 0.001)
        XCTAssertEqual(speeds["b"]?.tokensPerSecond ?? 0, 50, accuracy: 0.001)
        XCTAssertEqual(speeds["c"]?.tokensPerSecond ?? 0, 100, accuracy: 0.001)
    }

    func testThinkingIsLeftOutOfAReplysSpeed() {
        // Thought for 9s, then wrote 400 answer tokens in 2s: 200 tok/s, not 1,400 / 2.
        let m = Message(role: .assistant, text: "answer")
        m.reasoning = "thinking"
        m.latency = 9
        m.duration = 11
        m.usage = Usage(completionTokens: 1_400, completionTokensDetails: .init(reasoningTokens: 1_000))
        XCTAssertEqual(ModelSpeed.answerTokens(m), 400)
        XCTAssertEqual(ModelSpeed.tokensPerSecond(m) ?? 0, 200, accuracy: 0.001)

        // It thought but the provider didn't say for how long: no speed rather than a wrong one.
        m.usage = Usage(completionTokens: 1_400)
        XCTAssertNil(ModelSpeed.tokensPerSecond(m))

        // No thinking at all: every output token is the answer.
        m.reasoning = ""
        XCTAssertEqual(ModelSpeed.answerTokens(m), 1_400)
    }

    func testEffectiveStreamAndAnswerSpeed() {
        // A searched reply: 1,290 thinking + 1,053 answer tokens, the answer began at 5.41s, done at 6.06s.
        let m = Message(role: .assistant, text: "answer")
        m.reasoning = "thinking"
        m.firstDeltaLatency = 4.0
        m.latency = 5.41
        m.duration = 6.06
        m.usage = Usage(completionTokens: 2_343, completionTokensDetails: .init(reasoningTokens: 1_290))
        XCTAssertEqual(ModelSpeed.effectiveSpeed(m) ?? 0, 2_343 / 6.06, accuracy: 0.001)   // ~387
        XCTAssertEqual(ModelSpeed.streamSpeed(m) ?? 0, 2_343 / 2.06, accuracy: 0.001)      // ~1137
        XCTAssertEqual(ModelSpeed.tokensPerSecond(m) ?? 0, 1_053 / 0.65, accuracy: 0.01)   // ~1620

        // Saved before the first delta was kept: no stream speed, the others still work.
        m.firstDeltaLatency = nil
        XCTAssertNil(ModelSpeed.streamSpeed(m))
        XCTAssertNotNil(ModelSpeed.effectiveSpeed(m))

        // Too short a stretch to time: nothing rather than an absurd number.
        m.firstDeltaLatency = 6.03
        XCTAssertNil(ModelSpeed.streamSpeed(m))

        // Thought without streaming it: the first thing sent was the answer, so the thinking
        // isn't in the timed stretch (1,018 / 0.15s would read 6,800 tok/s).
        m.firstDeltaLatency = 1.57
        m.latency = 1.57
        m.duration = 1.72
        m.usage = Usage(completionTokens: 1_018, completionTokensDetails: .init(reasoningTokens: 788))
        XCTAssertNil(ModelSpeed.streamSpeed(m))
        XCTAssertEqual(ModelSpeed.tokensPerSecond(m) ?? 0, 230 / 0.15, accuracy: 0.01)
    }
}
