import Foundation
import Testing
@testable import DictateAppKit
import DictateCore

/// 1.29.23 (12-03 21:0x, dictation 21:06:18 `cleanup=skipped:network_-1004`, trace a5bf5baa):
/// a failed clean-up pasted "uh". Now: the local model only when its server answers, one Groq
/// retry, and a failed clean-up still drops standalone fillers. Drafted by Codex (lane L4), adapted.
@Suite("Cleanup failure drops fillers (1.29.23)")
struct A62824CleanupFillerTests {
    typealias Transport = CleanupNetworkRetryTests.Transport
    static let raw = "and then give, uh, GP, T 6.2, uh, the 4K fix, so it can investigate how to do it."

    @Test func cleanup_failure_still_drops_fillers() async {
        let groqT = Transport([.fail(.cannotConnectToHost), .fail(.cannotConnectToHost)])
        let localT = Transport([.fail(.cannotConnectToHost)])
        let (groq, local) = CleanupNetworkRetryTests.cleaners(groq: groqT, local: localT)
        let result = await AppController.cleanUp(Self.raw, groq: groq, local: local)
        let green = result.text == "and then give, GP, T 6.2, the 4K fix, so it can investigate how to do it."
            && result.label == "skipped:network_-1004 fillers_removed=2"
        print("P \(green ? "GREEN" : "RED") cleanup_failure_still_drops_fillers pasted=\"\(result.text)\" cleanup=\(result.label)")
        #expect(green)
        #expect(FillerPass.drop("Uh, so it, uh.").text == "so it.")
    }

    @Test func unreachable_local_not_tried() async {
        let groqT = Transport([.fail(.cannotConnectToHost), .fail(.cannotConnectToHost)])
        let localT = Transport([.ok("unexpected")])
        let (groq, local) = CleanupNetworkRetryTests.cleaners(groq: groqT, local: localT)
        let result = await AppController.$localReachableOverride.withValue({ false }) {
            await AppController.cleanUp("hello uh world", groq: groq, local: local)
        }
        let localCalls = await localT.requests.count
        print("P \(localCalls == 0 ? "GREEN" : "RED") unreachable_local_not_tried=\(localCalls == 0 ? 1 : 0) local_requests=\(localCalls) cleanup=\(result.label) pasted=\"\(result.text)\"")
        #expect(localCalls == 0 && result.text == "hello world" && result.label == "skipped:network_-1004 fillers_removed=1")
    }

    @Test func mentioned_fillers_in_quotes_kept() {
        let quoted = FillerPass.drop("Say \"uh, um\" and “erm, er”, uh, okay.")
        let words = FillerPass.drop("like you know so uhm er erm umbrella error")
        let green = quoted.text == "Say \"uh, um\" and “erm, er”, okay." && quoted.removed == 1
            && words.text == "like you know so umbrella error"
        print("P \(green ? "GREEN" : "RED") mentioned_fillers_in_quotes_kept=\(green ? 1 : 0) quoted=\"\(quoted.text)\" words=\"\(words.text)\"")
        #expect(green)
    }

    /// Fix pass (Codex read 2-4): whole tokens only, single curly quotes kept, a rejected local answer still loses fillers.
    @Test func filler_tokens_only_and_rejected_local() async {
        let tokens = FillerPass.drop("He said uh-huh, Er’s book, ‘um’ and UHM, uh, fine. I was in the ER. It works. Um. Next thing")
        let groqT = CleanupNetworkRetryTests.Transport([.fail(.cannotConnectToHost), .fail(.cannotConnectToHost)])
        let localT = CleanupNetworkRetryTests.Transport([.ok("x")])   // far shorter than the input: rejected by the ratio guard
        let (groq, local) = CleanupNetworkRetryTests.cleaners(groq: groqT, local: localT)
        let rejected = await AppController.cleanUp("Please, uh, send the invoice to the office today and tell them about the order.", groq: groq, local: local)
        let green = tokens.text == "He said uh-huh, Er’s book, ‘um’ and UHM, fine. I was in the ER. It works. Next thing" && tokens.removed == 2
            && rejected.text == "Please, send the invoice to the office today and tell them about the order."
            && rejected.label.hasPrefix("rejected:") && rejected.label.hasSuffix(" fillers_removed=1")
        print("P \(green ? "GREEN" : "RED") filler_tokens_only=\(green ? 1 : 0) tokens=\"\(tokens.text)\" rejected=\(rejected.label)")
        #expect(green)
    }

    @Test func normal_cleanup_unchanged() async {
        let groqT = Transport([.ok("Keep uh exactly here.")])
        let localT = Transport([])
        let (groq, local) = CleanupNetworkRetryTests.cleaners(groq: groqT, local: localT)
        let result = await AppController.cleanUp("Keep uh exactly here.", groq: groq, local: local)
        let green = result.text == "Keep uh exactly here." && result.label == "ok" && result.calls == 1
        print("P \(green ? "GREEN" : "RED") normal_cleanup_unchanged=\(green ? 1 : 0) cleanup=\(result.label)")
        #expect(green)
    }

    @Test func cloud_retry_once() async {
        let groqT = Transport([.fail(.networkConnectionLost), .ok("A clean result.")])
        let localT = Transport([])
        let (groq, local) = CleanupNetworkRetryTests.cleaners(groq: groqT, local: localT)
        let result = await AppController.$localReachableOverride.withValue({ false }) {
            await AppController.cleanUp("a clean result", groq: groq, local: local)
        }
        let requests = await groqT.requests
        #expect(result.text == "A clean result." && result.calls == 2 && requests.count == 2 && requests[1].timeoutInterval <= 1.5)
    }
}
