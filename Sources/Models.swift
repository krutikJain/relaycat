import Foundation

struct UsageWindow: Hashable {
    var usedPct: Double
    var resetsAt: Date?
    var probablyReset: Bool = false
    var leftPct: Double { max(0, min(100, 100 - usedPct)) }
}

struct UsageInfo: Hashable {
    var fiveHour: UsageWindow?
    var week: UsageWindow?
    var fable: UsageWindow?
    var takenAt: Date?
    var source: String
    var note: String?
}

struct UsageSample: Hashable {
    var t: Date
    var fiveHour: Double?
    var week: Double?
}

struct ChatRecord: Identifiable, Hashable {
    var id: String
    var title: String
    var lastActivity: Date
    var cwd: String?
    var archived: Bool
    var parentId: String?
    var path: URL
    var profileFolder: String
    // When the conversation itself last moved (a message sent or a turn finished), and how many turns it has.
    // lastActivity also moves for notifications, focus and background agents, so it can't say which copy is ahead.
    var lastTurn: Date = .distantPast
    var turns = 0
    var transcript: String?
    // Pinning, archiving and renaming don't move the conversation, so they need their own tie-break:
    // when the record file was last written. Copies keep the original's time, so this stays honest.
    var starred = false
    var modified: Date = .distantPast

    var looks: String { "\(starred)|\(archived)|\(title)" }

    // Copies of one chat in different profiles, ordered by how far the conversation got.
    func isBehind(_ other: ChatRecord) -> Bool {
        if lastTurn != other.lastTurn { return lastTurn < other.lastTurn }
        if turns != other.turns { return turns < other.turns }
        // Same point in the same conversation, but pinned, archived or renamed differently: the latest change wins.
        if transcript == other.transcript, looks != other.looks, modified != other.modified { return modified < other.modified }
        return lastActivity < other.lastActivity
    }

    // Whether `other` can replace this copy without losing any of the conversation.
    // Turn counts only grow, so a copy with fewer turns is an older or split-off version.
    func canBeReplaced(by other: ChatRecord) -> Bool {
        isBehind(other) && other.turns >= turns
    }

    // Ahead on one count and behind on the other: the two copies went separate ways.
    func diverged(from other: ChatRecord) -> Bool {
        isBehind(other) && other.turns < turns
    }

    var project: String {
        guard let cwd, !cwd.isEmpty else { return "" }
        if cwd.contains("/scratch-workspaces/") { return "No folder" }
        return (cwd as NSString).lastPathComponent
    }
}

struct Profile: Identifiable, Hashable {
    var id: String { folder }
    var folder: String
    var displayName: String
    var path: URL
    var colorKey: String?
    var shortcutApp: URL?
    var appByGraft = false
    var live: LiveUsage?
    var accountUuid: String?
    var orgUuid: String?
    var email: String?
    var fullName: String?
    var plan: String?
    var pids: [Int32] = []
    var usage: UsageInfo?
    var history: [UsageSample] = []
    var chats: [ChatRecord] = []
    var targetDir: URL?
    var ownChats: [String: ChatRecord] = [:]
    var separate = false
    var deletedChats: [String: Date] = [:]  // chat id -> when it was deleted here (Claude's deleted_ markers)
    var scheduledTasks: [ScheduledTaskInfo] = []
    var tasksReadable = true
    var keptApart: Set<String> = []    // chats made while this profile was separate; never shared

    var running: Bool { !pids.isEmpty }
    var signedIn: Bool { accountUuid != nil || email != nil }
    var onFreePlan: Bool { plan == "Free" }
    // Anthropic refused this profile's saved login (not just an expired one), so its numbers can't be checked.
    var loginRejected: Bool { live?.problem == UsageService.Problem.http(401, nil).text }
    var signInLine: String { email ?? (signedIn ? "Signed in" : "Not signed in") }
    var notesDir: URL { path.appendingPathComponent("side-session-notes") }
    var isMain: Bool { folder == "Claude" }

    var badge: String {
        if displayName == "Claude" { return "1" }
        if let n = displayName.split(separator: " ").last, Int(n) != nil, displayName.hasPrefix("Claude") { return String(n) }
        return String(displayName.prefix(1)).uppercased()
    }

    var roomLeft: Double? {
        let vals = [usage?.fiveHour?.leftPct, usage?.week?.leftPct].compactMap { $0 }
        return vals.min()
    }
}

struct Snapshot {
    var profiles: [Profile]
    var newest: [String: ChatRecord]
    var behindCounts: [String: Int]
    var deleted: [String: Date] = [:]       // chats deleted in any profile, and when
    var cliEmail: String?
    var cliAccount: String?
    var limitsCheckedAt: Date?
    var scannedAt: Date
    var signature: Int

    func profile(_ folder: String) -> Profile? { profiles.first { $0.folder == folder } }
    var runningProfiles: [Profile] { profiles.filter { $0.running } }
    var newestChat: ChatRecord? { newest.values.max { $0.lastActivity < $1.lastActivity } }
    func behind(_ p: Profile) -> Int { behindCounts[p.folder] ?? 0 }

    func sharesAccount(_ p: Profile) -> [Profile] {
        guard let a = p.accountUuid else { return [] }
        return profiles.filter { $0.folder != p.folder && $0.accountUuid == a }
    }

    var suggestion: Profile? {
        var seen = Set<String>()
        var pool: [Profile] = []
        for p in profiles.sorted(by: { ($0.running ? 0 : 1) < ($1.running ? 0 : 1) }) {
            guard p.roomLeft != nil, p.targetDir != nil else { continue }
            if p.plan == "API" || p.onFreePlan || p.loginRejected { continue }
            // Two orgs on one account have separate limits, so they count separately.
            let key = p.accountUuid.map { $0 + "/" + (p.orgUuid ?? "") } ?? p.folder
            if seen.contains(key) { continue }
            seen.insert(key); pool.append(p)
        }
        return pool.max { a, b in
            let ra = a.roomLeft ?? 0, rb = b.roomLeft ?? 0
            if ra != rb { return ra < rb }
            let wa = a.usage?.week?.leftPct ?? 0, wb = b.usage?.week?.leftPct ?? 0
            if wa != wb { return wa < wb }
            // On a tie, trust measured numbers over ones that only refilled on paper, then the freshest.
            let ga = a.usage?.week?.probablyReset == true, gb = b.usage?.week?.probablyReset == true
            if ga != gb { return ga }
            return (a.usage?.takenAt ?? .distantPast) < (b.usage?.takenAt ?? .distantPast)
        }
    }

    var onBestProfile: Bool {
        guard let s = suggestion else { return true }
        return runningProfiles.contains { $0.folder == s.folder || ($0.accountUuid != nil && $0.accountUuid == s.accountUuid) }
    }
}

enum SourceMode: Hashable {
    case newestEverywhere
    case profile(String)
}

struct BackupInfo: Identifiable, Hashable {
    var id: String { url.path }
    var url: URL
    var profileFolder: String
    var date: Date
    var chatCount: Int
    var sessionsDir: URL
    var notesDir: URL?
    var label: String?
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var kind: String
    var target: String
    var source: String
    var added: Int
    var updated: Int
    var notes: Int
    var quit: [String]
    var backup: String?
    var ok: Bool
    var message: String
}
