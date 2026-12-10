import SwiftUI
import AppKit
import UserNotifications

// Things worth telling you about while Claude is open: the account running low while another has room,
// a chat in a folder that belongs to a different account, and a Claude update that reopened the wrong profile.

// MARK: Folder rules

struct FolderRule: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    var profile: String

    var name: String { (path as NSString).lastPathComponent }
    var shortPath: String { (path as NSString).abbreviatingWithTildeInPath }

    func covers(_ cwd: String) -> Bool {
        let base = path.hasSuffix("/") ? String(path.dropLast()) : path
        return cwd == base || cwd.hasPrefix(base + "/")
    }

    static func load() -> [FolderRule] {
        guard let d = UserDefaults.standard.data(forKey: "folderRules") else { return [] }
        return (try? JSONDecoder().decode([FolderRule].self, from: d)) ?? []
    }

    static func save(_ rules: [FolderRule]) {
        if let d = try? JSONEncoder().encode(rules) { UserDefaults.standard.set(d, forKey: "folderRules") }
    }

    // The most specific rule wins, so ~/work/personal-site can go elsewhere than ~/work.
    static func match(_ cwd: String?, in rules: [FolderRule]) -> FolderRule? {
        guard let cwd, !cwd.isEmpty else { return nil }
        return rules.filter { $0.covers(cwd) }.max { $0.path.count < $1.path.count }
    }
}

// MARK: Notices

struct UpdateMixup: Equatable {
    var missing: [String]          // profiles that were open before Claude updated
    var openedInstead: Bool        // the update reopened the main Claude, which wasn't open before
    var at: Date
}

enum PanelNoticeKind: Equatable {
    case update(UpdateMixup)
    case wrongFolder(chat: ChatRecord, rule: FolderRule, from: String, to: String)
    case lowRoom(from: String, to: String, why: String)

    var key: String {
        switch self {
        case .update(let u): return "update-\(u.at.timeIntervalSince1970)"
        case .wrongFolder(let c, _, let from, _): return "folder-\(c.id)-\(from)"
        case .lowRoom(let from, let to, let why): return "room-\(from)-\(to)-\(why)"
        }
    }
}

extension AppModel {
    // At most one notice at a time, the most urgent first.
    var notice: PanelNoticeKind? {
        guard let snap else { return nil }
        if let u = updateMixup, Date().timeIntervalSince(u.at) < 3600,
           u.missing.contains(where: { f in snap.profile(f)?.running == false }) {
            let n = PanelNoticeKind.update(u)
            if !dismissedNotices.contains(n.key) { return n }
        }
        if let n = wrongFolderNotice(snap), !dismissedNotices.contains(n.key) { return n }
        if let n = lowRoomNotice(snap), !dismissedNotices.contains(n.key) { return n }
        return nil
    }

    func wrongFolderNotice(_ snap: Snapshot) -> PanelNoticeKind? {
        guard !folderRules.isEmpty else { return nil }
        let recent = Date().addingTimeInterval(-15 * 60)
        for p in snap.runningProfiles {
            let active = p.ownChats.values.filter { $0.lastActivity > recent && !$0.archived }.sorted { $0.lastActivity > $1.lastActivity }
            for c in active {
                guard let rule = FolderRule.match(c.cwd, in: folderRules), rule.profile != p.folder,
                      let to = snap.profile(rule.profile), to.targetDir != nil else { continue }
                return .wrongFolder(chat: c, rule: rule, from: p.folder, to: to.folder)
            }
        }
        return nil
    }

    func lowRoomNotice(_ snap: Snapshot) -> PanelNoticeKind? {
        guard let from = openProfile, let to = snap.suggestion, to.folder != from.folder,
              !snap.onBestProfile, let room = to.roomLeft, room >= 25 else { return nil }
        let session = from.usage?.fiveHour?.leftPct, week = from.usage?.week?.leftPct
        let why: String
        if let w = week, w < 1 { why = "week" }
        else if let s = session, s < 1 { why = "session" }
        else if let s = session, s <= 10 { why = "low" }
        else { return nil }
        return .lowRoom(from: from.folder, to: to.folder, why: why)
    }

    func dismissNotice(_ n: PanelNoticeKind) {
        _ = withAnimation(.smooth) { dismissedNotices.insert(n.key) }
    }

    // Reopens the profiles an update closed, next to whatever is open. Nothing is closed here: when the update
    // opened the main Claude instead, the notice goes through the usual switch confirmation.
    func reopenAfterUpdate(_ u: UpdateMixup) {
        if demoBlocked() { return }
        let reopen = u.missing.compactMap { snap?.profile($0) }
        withAnimation(.smooth) { updateMixup = nil }
        for p in reopen { SyncEngine.open(p) }
        show("Reopened \(Fmt.list(reopen.map(\.displayName)))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refresh() }
    }

    // MARK: Watching for an update that reopened the wrong profile

    static var claudeVersion: String? {
        let plist = Scanner.claudeApp.appendingPathComponent("Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleVersion"] as? String)
    }

    func watchForUpdate(_ s: Snapshot) {
        let running = Set(s.runningProfiles.map(\.folder))
        guard let version = AppModel.claudeVersion else { return }
        if let seen = seenVersion, seen != version {
            let lost = seenRunning.subtracting(running).filter { $0 != "Claude" }
            if !lost.isEmpty {
                // Only say the update opened the main Claude if it started in the last few minutes, not one you opened earlier.
                let mainPid = s.profile("Claude")?.pids.first
                let mainIsNew = mainPid.flatMap { NSRunningApplication(processIdentifier: $0)?.launchDate }.map { Date().timeIntervalSince($0) < 180 } ?? false
                let u = UpdateMixup(missing: lost.sorted(), openedInstead: mainIsNew && !seenRunning.contains("Claude"), at: Date())
                withAnimation(.smooth) { updateMixup = u }
                let names = Fmt.list(lost.sorted().compactMap { s.profile($0)?.displayName })
                if notifyEnabled {
                    Notifier.post(id: PanelNoticeKind.update(u).key, title: "Claude updated and closed \(names)",
                                  body: "Open Relaycat in the menu bar to reopen \(lost.count == 1 ? "it" : "them").")
                }
            }
        }
        seenVersion = version
        seenRunning = running
    }

    // MARK: Notifications for what the panel would show

    func postNoticeIfNew() {
        guard let n = notice, notifyEnabled, let snap else { return }
        switch n {
        case .update: return    // posted when it happens
        case .wrongFolder(_, _, let from, let to):
            guard !notified.contains(n.key) else { return }
            notified.insert(n.key)
            // Notifications can show on the lock screen or a shared screen, so they leave out chat and folder names.
            let a = snap.profile(from)?.displayName ?? from, b = snap.profile(to)?.displayName ?? to
            Notifier.post(id: n.key, title: "A chat is open on \(a)", body: "Its folder goes with \(b). Click to switch.", switchTo: to)
        case .lowRoom(let from, let to, let why):
            guard !notified.contains(n.key) else { return }
            notified.insert(n.key)
            let a = snap.profile(from), b = snap.profile(to)
            let state = why == "week" ? "has used up its week" : why == "session" ? "has used up its session" : "is almost out of its session"
            Notifier.post(id: n.key, title: "\(a?.displayName ?? from) \(state)",
                          body: "\(b?.displayName ?? to) has \(Int(b?.roomLeft ?? 0))% left. Click to continue there.", switchTo: to)
        }
    }
}

// MARK: macOS notifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    nonisolated(unsafe) static var asked = false

    static func start() { UNUserNotificationCenter.current().delegate = shared }

    static func post(id: String, title: String, body: String, switchTo: String? = nil) {
        let center = UNUserNotificationCenter.current()
        let send = {
            let c = UNMutableNotificationContent()
            c.title = title; c.body = body
            if let switchTo { c.userInfo = ["switchTo": switchTo] }
            center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
        }
        center.getNotificationSettings { s in
            switch s.authorizationStatus {
            case .authorized, .provisional: send()
            case .notDetermined:
                guard !asked else { return }
                asked = true
                center.requestAuthorization(options: [.alert, .sound]) { ok, _ in if ok { send() } }
            default: break
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let target = response.notification.request.content.userInfo["switchTo"] as? String
        Task { @MainActor in
            AppLifecycle.showMainWindow()
            if let target { AppModel.shared.requestSwitch(target) }
        }
        done()
    }
}

// MARK: What a notice says, in the menu bar and the main window

struct NoticeCopy { var title: String; var message: String; var button: String }

extension PanelNoticeKind {
    // The account the notice wants you on, if it's a switch.
    var target: String? {
        switch self {
        case .update(let u): return u.openedInstead ? u.missing.first : nil
        case .wrongFolder(_, _, _, let to), .lowRoom(_, let to, _): return to
        }
    }

    var isWarning: Bool { if case .lowRoom = self { return false } else { return true } }

    func copy(_ snap: Snapshot) -> NoticeCopy {
        func name(_ f: String) -> String { snap.profile(f)?.displayName ?? f }
        switch self {
        case .update(let u):
            let names = Fmt.list(u.missing.map(name))
            if u.openedInstead {
                return NoticeCopy(title: "Claude updated and opened \(name("Claude"))",
                                  message: "It closed \(names). Switching back closes \(name("Claude")) first, after you confirm.",
                                  button: "Switch back to \(name(u.missing[0]))")
            }
            return NoticeCopy(title: "Claude updated and closed \(names)", message: "Reopen \(u.missing.count == 1 ? "it" : "them") to carry on.",
                              button: "Reopen \(names)")
        case .wrongFolder(let c, let rule, let from, let to):
            return NoticeCopy(title: "“\(c.title)” is on \(name(from))",
                              message: "Chats in \(rule.name) go with \(name(to)).",
                              button: "Switch to \(name(to))")
        case .lowRoom(let from, let to, let why):
            let state = why == "week" ? "week is used up" : why == "session" ? "session is used up" : "session is almost out"
            let left = Int(snap.profile(to)?.roomLeft ?? 0)
            let chats = snap.profile(to)?.separate == true ? "It keeps its own chats." : "Your chats come along."
            return NoticeCopy(title: "\(name(from))'s \(state)", message: "\(name(to)) has \(left)% left. \(chats)",
                              button: "Continue on \(name(to))")
        }
    }
}

// MARK: The notice in the menu bar panel

struct PanelNotice: View {
    @EnvironmentObject var m: AppModel
    let notice: PanelNoticeKind

    var body: some View {
        if let snap = m.snap {
            let c = notice.copy(snap)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title).font(.callout.weight(.semibold)).lineLimit(2)
                    Text(c.message).font(.callout).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(c.button, action: act)
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(m.working)
                    Button("Not now") { m.dismissNotice(notice) }.controlSize(.small)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((notice.isWarning ? Color.orange : Color.accentColor).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    func act() {
        if let to = notice.target { m.toggleQuickSwitch(to) }
        else if case .update(let u) = notice { m.reopenAfterUpdate(u) }
    }
}

// MARK: Settings: folders and accounts

struct FolderRulesSection: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        Section {
            ForEach($m.folderRules) { $rule in
                LabeledContent {
                    HStack(spacing: 6) {
                        Picker("Account", selection: $rule.profile) {
                            ForEach(m.snap?.profiles ?? []) { p in
                                Text(p.email.map { "\(p.displayName) · \($0)" } ?? p.displayName).tag(p.folder)
                            }
                            if m.snap?.profile(rule.profile) == nil { Text("Missing profile").tag(rule.profile) }
                        }
                        .labelsHidden().fixedSize()
                        Button { m.folderRules.removeAll { $0.id == rule.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove \(rule.name)")
                    }
                } label: {
                    Text(rule.shortPath).lineLimit(1).truncationMode(.head).help(rule.path)
                }
            }
            Button("Add folder…", action: add)
            Toggle("Notify me about wrong folders and low limits", isOn: $m.notifyEnabled)
        } header: {
            Text("Folders and accounts")
        } footer: {
            Text("When a chat in one of these folders is open on a different account, the menu bar offers to switch. Relaycat also offers to continue on the account with the most left when yours runs low.")
                .foregroundStyle(.secondary)
        }
    }

    func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose project folders. Chats in them should use one account."
        guard panel.runModal() == .OK else { return }
        let profile = m.openProfile?.folder ?? m.snap?.profiles.first?.folder ?? "Claude"
        for url in panel.urls where !m.folderRules.contains(where: { $0.path == url.path }) {
            m.folderRules.append(FolderRule(path: url.path, profile: profile))
        }
    }
}
