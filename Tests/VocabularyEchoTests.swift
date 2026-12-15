import XCTest
@testable import MacTyper

final class VocabularyEchoTests: XCTestCase {
    private let vocab = ["Altegio", "Strapi", "Supabase", "EvoClinic", "Famaga", "BPMN", "CRM", "Gemini",
                         "Monte Carlo", "Evolution Clinic", "Evolution"]

    private func strip(_ s: String) -> String { VocabularyEcho.strip(s, vocabulary: vocab) }

    func testQuotedEchoAfterSpeechTruncatedMidTerm() {
        // Verbatim shape of a real leak (2026-10-02): a streaming interim
        // that stopped mid-term.
        XCTAssertEqual(
            strip("Before taking them to a WhatsApp link, let's ask for their phone number. 'Altegio', 'Strapi', 'Supabase', 'EvoClinic', 'Famaga', 'BPMN', 'CRM', 'Gem"),
            "Before taking them to a WhatsApp link, let's ask for their phone number.")
    }

    func testWholeTranscriptIsEcho() {
        XCTAssertEqual(strip("'Altegio', 'Strapi', 'Supabase'"), "")
        XCTAssertEqual(strip("\"Altegio\", \"Strapi\""), "")
        XCTAssertEqual(strip("Altegio, Strapi, Supabase, EvoClinic, Famaga."), "")
    }

    func testEchoInTheMiddle() {
        XCTAssertEqual(strip("First part. 'Altegio', 'Strapi', 'Supabase', then the rest."),
                       "First part. then the rest.")
    }

    func testMultiWordTermsAndCase() {
        XCTAssertEqual(strip("Done. 'monte carlo', 'Evolution Clinic', 'Evolution'"), "Done.")
    }

    func testNaturalSpeechKept() {
        let spoken = [
            "Sync the services from Altegio to Strapi and check the Supabase logs.",
            "We use Altegio, Strapi and Supabase.",
            "We use Altegio, Strapi, Supabase and Gemini.",
            "Strapi, Altegio, CRM, Supabase are all down.",  // not in vocabulary order
            "Hello, world, this is a test.",
            "Привет, проверьте, пожалуйста, что всё работает.",
        ]
        for s in spoken { XCTAssertEqual(strip(s), s) }
    }

    func testEmptyVocabularyIsNoop() {
        XCTAssertEqual(VocabularyEcho.strip("'Altegio', 'Strapi'", vocabulary: []), "'Altegio', 'Strapi'")
    }
}
