import Testing
#if canImport(NexusAI)
@testable import NexusAI
#else
@testable import VoiceCore
#endif

struct VoiceExitPhrasesTests {
    @Test(arguments: [
        "Stop.", "Goodbye", "bye", "That's all.", "that is all", "I'm done",
        "Okay, thanks. That's all.", "Thank you Nexus, goodbye!", "That's it for now",
        "We're done here", "ok stop", "Alright, I'm done for today.", "That\u{2019}ll be all, thanks",
        "Bye bye", "Talk to you later",
    ])
    func endsConversation(_ text: String) {
        #expect(VoiceExitPhrases.isExit(text), "\(text) should end the conversation")
    }

    @Test(arguments: [
        "", "Stop the timer", "What's the weather today", "I'm done with the report, what's next?",
        "That is all I need to know about the budget", "Remind me later to call the bank",
        "Don't stop", "Can you hang up the call with the vendor and email them instead",
        "Okay thanks okay thanks okay thanks okay thanks that's all",
    ])
    func keepsListening(_ text: String) {
        #expect(!VoiceExitPhrases.isExit(text), "\(text) should not end the conversation")
    }

    @Test func normalizeDropsApostrophesAndPunctuation() {
        #expect(VoiceExitPhrases.normalize("  That's   ALL, Nexus! ") == "thats all nexus")
        #expect(VoiceExitPhrases.normalize("I\u{2019}m done.") == "im done")
    }
}
