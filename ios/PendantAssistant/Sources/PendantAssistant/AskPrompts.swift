import Foundation

/// A starter prompt or a "Summarize…" template (design §2.3): a saved question with a default scope.
/// It runs through the same retrieval, citation and Private checks as a typed question
/// (`AskEngine.ask(_:scope:chatID:)`). Keeper's own wording.
public struct AskPrompt: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// A chip on an empty chat.
        case starter
        /// A template in the "Summarize…" chooser.
        case summary
    }

    public var id: String
    public var kind: Kind
    /// The chip or menu text.
    public var title: String
    /// The question the model is asked, shown as the owner's question.
    public var question: String
    /// The words retrieval searches for. A template's question ("Summarize…") holds few words the
    /// recordings would, so each names the words such talk usually holds.
    public var searchText: String
    public var scope: AskScope

    public init(id: String, kind: Kind, title: String, question: String, searchText: String, scope: AskScope) {
        self.id = id
        self.kind = kind
        self.title = title
        self.question = question
        self.searchText = searchText
        self.scope = scope
    }
}

public enum AskPrompts {
    /// Chips on an empty chat.
    public static let starters: [AskPrompt] = [
        AskPrompt(id: "agreed-this-week", kind: .starter, title: "What did I agree to this week?",
                  question: "What did I agree to this week?",
                  searchText: "agree agreed promise promised committed commit will ll", scope: AskScope(dates: .last7Days)),
        AskPrompt(id: "follow-ups", kind: .starter, title: "What should I follow up on?",
                  question: "What do I need to follow up on?",
                  searchText: "follow remind reminder send call email later tomorrow", scope: AskScope(dates: .last7Days)),
        AskPrompt(id: "plans-today", kind: .starter, title: "What plans came up today?",
                  question: "What plans came up today?",
                  searchText: "plan plans meet meeting tomorrow weekend schedule", scope: AskScope(dates: .today)),
        AskPrompt(id: "asked-of-me", kind: .starter, title: "Did anyone ask me for something?",
                  question: "Did anyone ask me for something recently?",
                  searchText: "ask asked request favor need send", scope: AskScope(dates: .last7Days)),
    ]

    /// The "Summarize…" chooser.
    public static let summaries: [AskPrompt] = [
        AskPrompt(id: "summary-questions", kind: .summary, title: "Questions I was asked today",
                  question: "Summarize the questions people asked me today.",
                  searchText: "question questions asked ask wondering", scope: AskScope(dates: .today)),
        AskPrompt(id: "summary-decision", kind: .summary, title: "Both sides of a recent decision",
                  question: "Summarize both sides of a decision I talked through recently, with the reasons for each.",
                  searchText: "decide decided decision choose option reason instead", scope: AskScope(dates: .last7Days)),
        AskPrompt(id: "summary-advice", kind: .summary, title: "Advice I received",
                  question: "Summarize the advice people gave me.",
                  searchText: "advice suggest suggested recommend try", scope: AskScope(dates: .last30Days)),
        AskPrompt(id: "summary-goals", kind: .summary, title: "My goals",
                  question: "Summarize the goals I talked about.",
                  searchText: "goal goals plan hope aim want", scope: AskScope(dates: .last30Days)),
        AskPrompt(id: "summary-wins", kind: .summary, title: "My wins",
                  question: "Summarize what went well for me recently.",
                  searchText: "finished done worked great win won success proud", scope: AskScope(dates: .last7Days)),
    ]

    public static var all: [AskPrompt] { starters + summaries }

    public static func prompt(id: String) -> AskPrompt? { all.first { $0.id == id } }
}
