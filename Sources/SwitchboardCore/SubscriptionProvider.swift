import Foundation

public enum SubscriptionProvider: String, CaseIterable, Identifiable, Sendable {
    case claude
    case chatGPT
    case antigravity
    case grok
    case cursor

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .chatGPT: return "ChatGPT"
        case .antigravity: return "Antigravity"
        case .grok: return "Grok"
        case .cursor: return "Cursor"
        }
    }

    /// The official client whose login Switchboard saves and switches.
    public var cliName: String {
        switch self {
        case .claude: return "Claude Code"
        case .chatGPT: return "Codex"
        case .antigravity: return "Antigravity CLI"
        case .grok: return "Grok Build"
        case .cursor: return "Cursor Agent"
        }
    }

    public var restartNotice: String {
        switch self {
        case .claude: return "Restart open Claude Code sessions after switching."
        case .chatGPT: return "Close open Codex sessions before switching accounts."
        case .antigravity: return "Quit open agy sessions before switching accounts."
        case .grok: return "Close open Grok Build sessions before switching accounts."
        case .cursor: return "Quit open cursor-agent sessions before switching accounts."
        }
    }

    /// Shown after a successful switch.
    public var switchedNotice: String {
        switch self {
        case .claude: return "Restart open Claude Code sessions to use it."
        case .chatGPT: return "Start a new Codex session to use it."
        case .antigravity: return "Start a new agy session to use it."
        case .grok: return "Start a new Grok Build session to use it."
        case .cursor: return "Start a new cursor-agent session to use it."
        }
    }

    /// Claude and Codex draw the five-hour window inside the weekly bar, using a learned or assumed
    /// scale. Other providers report independent windows, so Switchboard never invents a scale for them.
    public var combinesFiveHourWithWeekly: Bool { self == .claude || self == .chatGPT }

    /// Claude and Codex plans have verified allowance multipliers. Other providers show the plan name.
    public var showsPlanName: Bool { !combinesFiveHourWithWeekly }

    /// Official sign-in can run in a private, isolated configuration without touching the current login.
    public var supportsIsolatedSignIn: Bool { self != .antigravity }

    public var hasCredits: Bool { self == .chatGPT || self == .grok }

    /// Shown when no login exists yet.
    public var signInPrompt: String {
        switch self {
        case .claude: return "Sign in with the official Claude Code CLI to add your first account."
        case .chatGPT: return "Sign in to Codex with your ChatGPT account to add your subscription."
        case .antigravity: return "Sign in to the Antigravity CLI with /login in agy, then save the login here."
        case .grok: return "Sign in to Grok Build with your Grok subscription account to add it."
        case .cursor: return "Sign in to Cursor Agent with cursor-agent login to add your subscription."
        }
    }

    /// For providers whose sign-in cannot run privately.
    public var addAnotherAccountHint: String {
        "To add another Google account, run agy, use /login to sign in, then choose Save current login. Save each account before signing into the next."
    }
}
