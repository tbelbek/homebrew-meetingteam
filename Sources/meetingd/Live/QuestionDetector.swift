import Foundation

/// Cheap, instant question test for the auto trigger (Turkish + English).
/// Precision matters as much as recall: every hit costs a Claude call. So:
/// - "?" anywhere is a question (Whisper usually writes it; it is no longer trimmed away);
/// - Turkish question particles as words, incl. person/tense forms (mısınız, muydu, mıyım);
/// - English wh-words / auxiliaries only at the START of a sentence ("I know how it works" is
///   not a question); Turkish interrogatives anywhere, minus exclamations ("Ne kadar güzel").
enum QuestionDetector {
    private static let particle = try! NSRegularExpression(pattern:
        #"(^|\s)(mı|mi|mu|mü)(sın|sin|sun|sün|sınız|siniz|sunuz|sünüz|yım|yim|yum|yüm|yız|yiz|yuz|yüz|dır|dir|dur|dür|ydı|ydi|ydu|ydü|ymış|ymiş|ymuş|ymüş)?(\s|$|[,.!])"#,
        options: [.caseInsensitive])
    /// English: a wh-word or an auxiliary + subject at the START of a sentence.
    private static let enOpener = try! NSRegularExpression(pattern:
        #"(^|[.!?]\s+)(what|who|whom|which|whose|"#
        // when/where/how/why open a question only with an auxiliary next ("When do we…"),
        // otherwise it's a clause ("When we deploy, the service…").
        + #"(when|where|how|why)('s|\s+(is|are|was|were|do|does|did|will|would|can|could|should|have|has|much|many|long|often)\b)|"#
        + #"(can|could|would|will|should|shall|is|are|was|were|do|does|did|have|has)\s+(we|you|i|it|this|that|they|he|she|there|the)\b)"#,
        options: [.caseInsensitive])
    /// Turkish: interrogatives sit anywhere ("Adresi neydi", "Bunu kim yapacak").
    private static let trWord = try! NSRegularExpression(pattern:
        #"(^|\s)(neden|niye|niçin|nasıl|kim|kime|kimin|kimi|hangi|hangisi|nerede|nereye|nereden|ne zaman|kaç|kaçta|neydi|nedir|ne oldu|ne durumda)(\s|$|[,.!])"#,
        options: [.caseInsensitive])
    /// Exclamations / fixed phrases that look like questions.
    private static let notQuestion = try! NSRegularExpression(pattern:
        #"^(ne kadar güzel|nasıl olsa|kim bilir)|\bneden ol|\bnasıl olsa\b"#, options: [.caseInsensitive])

    static func isQuestion(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = NSRange(t.startIndex..., in: t)
        if t.contains("?") { return true }
        if notQuestion.firstMatch(in: t, range: r) != nil { return false }
        return particle.firstMatch(in: t, range: r) != nil || enOpener.firstMatch(in: t, range: r) != nil
            || trWord.firstMatch(in: t, range: r) != nil
    }
}
