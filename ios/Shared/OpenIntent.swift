import AppIntents

/// Opens Grain Club. Used by the Lock Screen and Control Center button.
@available(iOS 18.0, *)
struct OpenGrainClubIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Grain Club"
    static var description = IntentDescription("Opens Grain Club's camera.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult { .result() }
}
