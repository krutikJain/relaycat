import Foundation
import AppKit
import Darwin

struct PlannedCopy: Identifiable, Hashable {
    enum Kind: String { case added, updated }
    var id: String
    var title: String
    var from: String
    var src: URL
    var dest: URL
    var kind: Kind
    var lastActivity: Date
}

struct PlannedNote: Hashable { var src: URL; var dest: URL }

struct SyncPlan {
    var target: String
    var targetName: String
    var targetDir: URL
    var mode: SourceMode
    var copies: [PlannedCopy] = []
    var alreadyCurrent = 0
    var keptNewer: [String] = []
    var keptDiverged: [String] = []
    var notes: [PlannedNote] = []
    var missingParents: [String] = []
    var toQuit: [Profile] = []
    var recentlyActive: [ChatRecord] = []
    var newest: ChatRecord?
    var totalAfter = 0
    var relinks = 0
    // The target keeps Claude Code apart, so no chats move in or out.
    var separate = false
    // Chats deleted in another profile: their deleted_ marker is carried here so they disappear here too.
    var deletions: [(id: String, title: String, marker: URL)] = []
    // Scheduled tasks that move to the target, and why some can't.
    var taskMoves: [TaskMove] = []
    var taskProblem: String?
    var tasksMoving: Int { Set(taskMoves.filter { !$0.alreadyThere }.map(\.id)).count }

    var added: Int { copies.filter { $0.kind == .added }.count }
    var updated: Int { copies.filter { $0.kind == .updated }.count }
}

struct SyncOptions {
    var quitOthers = true
    var openAfter = true
    var dryRun = false
}

enum SwitchStep: Int, CaseIterable, Comparable {
    case close, backup, copy, open
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

struct SyncResult {
    var plan: SyncPlan
    var backup: URL?
    var quit: QuitReport
    var opened: Bool
    var openedRunning: Bool
}

enum SyncError: LocalizedError {
    case noTarget(String)
    case io(String)
    var errorDescription: String? {
        switch self {
        case .noTarget(let n): return "\(n) isn't signed in yet, so there's nowhere to put the chats. Open it, sign in, then try again."
        case .io(let m): return m
        }
    }
}

enum SyncEngine {
    static let fm = FileManager.default

    static func plan(_ snap: Snapshot, target: String, mode: SourceMode, projectsDir: URL? = nil) throws -> SyncPlan {
        // Chats whose messages are gone everywhere aren't copied to more profiles: they'd only open to an error.
        let lost = projectsDir.map { Repair.lostChats(snap, projectsDir: $0) } ?? []
        guard let t = snap.profile(target) else { throw SyncError.noTarget(target) }
        guard let tDir = t.targetDir else { throw SyncError.noTarget(t.displayName) }
        var plan = SyncPlan(target: target, targetName: t.displayName, targetDir: tDir, mode: mode)

        var sources: [Profile]
        switch mode {
        case .newestEverywhere: sources = snap.profiles
        case .profile(let f): sources = snap.profiles.filter { $0.folder == f || $0.folder == target }
        }
        // A separate profile's chats point at transcripts in its own Claude Code folder, so they can't be shared.
        sources = sources.filter { !$0.separate }
        if t.separate { plan.separate = true; sources = [] }
        var best: [String: ChatRecord] = [:]
        for p in sources {
            var pool = p.chats
            if case .profile = mode, p.folder == target { pool = Array(t.ownChats.values) }
            for c in pool where !p.keptApart.contains(c.id) && !lost.contains(c.id) && !(snap.deleted[c.id].map { $0 >= c.lastTurn } ?? false)
                && (best[c.id].map({ $0.isBehind(c) }) ?? true) { best[c.id] = c }
        }
        plan.newest = best.values.max { $0.lastActivity < $1.lastActivity }

        for (sid, b) in best {
            let dest = tDir.appendingPathComponent(sid + ".json")
            if b.path.standardizedFileURL.path == dest.standardizedFileURL.path { plan.alreadyCurrent += 1; continue }
            if let mine = t.ownChats[sid] {
                if mine.diverged(from: b) { plan.keptDiverged.append(mine.title); continue }
                if !mine.canBeReplaced(by: b) { plan.alreadyCurrent += 1; continue }
                plan.copies.append(PlannedCopy(id: sid, title: b.title, from: b.profileFolder, src: b.path, dest: dest, kind: .updated, lastActivity: b.lastActivity))
            } else {
                plan.copies.append(PlannedCopy(id: sid, title: b.title, from: b.profileFolder, src: b.path, dest: dest, kind: .added, lastActivity: b.lastActivity))
            }
        }
        if case .profile(let f) = mode {
            for (sid, mine) in t.ownChats {
                if let theirs = snap.profile(f)?.chats.filter({ $0.id == sid }).max(by: { $0.isBehind($1) }),
                   theirs.isBehind(mine), !plan.keptDiverged.contains(mine.title) { plan.keptNewer.append(mine.title) }
            }
        }
        plan.copies.sort { $0.lastActivity > $1.lastActivity }

        if !t.separate {
            // A chat deleted elsewhere after its last turn: carry the marker, unless this profile already has one.
            for (id, mine) in t.ownChats where t.deletedChats[id] == nil {
                guard let at = snap.deleted[id], at >= mine.lastTurn,
                      let from = snap.profiles.first(where: { !$0.separate && $0.deletedChats[id] == at }),
                      let dir = from.targetDir else { continue }
                plan.deletions.append((id, mine.title, dir.appendingPathComponent("deleted_" + id.dropFirst(6))))
            }
            // Scheduled tasks follow you: every task in the profiles you leave moves here.
            if !t.tasksReadable {
                plan.taskProblem = "\(t.displayName)'s scheduled tasks are in a format Relaycat doesn't know, so none move."
            } else {
                let mine = Set(t.scheduledTasks.map(\.id))
                for p in sources where p.folder != target && !p.separate && p.targetDir != nil {
                    if !p.tasksReadable { plan.taskProblem = "\(p.displayName)'s scheduled tasks are in a format Relaycat doesn't know, so they stay there."; continue }
                    for task in p.scheduledTasks {
                        plan.taskMoves.append(TaskMove(id: task.id, name: task.name, from: p.folder, alreadyThere: mine.contains(task.id)))
                    }
                }
            }
        }

        for p in sources where p.folder != target {
            for sid in best.keys {
                let dir = p.notesDir.appendingPathComponent(sid)
                guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey]) else { continue }
                for case let src as URL in en {
                    guard (try? src.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                    let rel = String(src.path.dropFirst(p.notesDir.path.count + 1))
                    let dest = t.notesDir.appendingPathComponent(rel)
                    let sm = mtime(src), dm = fm.fileExists(atPath: dest.path) ? mtime(dest) : .distantPast
                    guard sm > dm else { continue }
                    if let i = plan.notes.firstIndex(where: { $0.dest == dest }) {
                        if sm > mtime(plan.notes[i].src) { plan.notes[i] = PlannedNote(src: src, dest: dest) }
                    } else {
                        plan.notes.append(PlannedNote(src: src, dest: dest))
                    }
                }
            }
        }

        var after = Set(t.ownChats.keys); best.keys.forEach { after.insert($0) }
        plan.totalAfter = after.count
        for sid in after {
            let rec = best[sid] ?? t.ownChats[sid]
            if let parent = rec?.parentId, !after.contains(parent) { plan.missingParents.append(rec?.title ?? sid) }
        }

        plan.relinks = Relocator.brokenLinks(t, base: t.path.deletingLastPathComponent())

        plan.toQuit = snap.runningProfiles
        let cutoff = Date().addingTimeInterval(-180)
        let runningFolders = Set(plan.toQuit.map(\.folder))
        plan.recentlyActive = snap.newest.values.filter { $0.lastActivity > cutoff && runningFolders.contains($0.profileFolder) }
            .sorted { $0.lastActivity > $1.lastActivity }
        return plan
    }

    static func run(scanner: Scanner, target: String, mode: SourceMode, options: SyncOptions,
                    progress: @escaping (SwitchStep, String) -> Void) throws -> SyncResult {
        var snap = scanner.scan()
        var report = QuitReport()
        if !options.dryRun && !scanner.isCopy {
            let toClose = options.quitOthers ? snap.runningProfiles : snap.runningProfiles.filter { $0.folder == target }
            if !toClose.isEmpty {
                progress(.close, "Closing \(toClose.map(\.displayName).joined(separator: " and "))")
                report = try QuitHelper.quit(toClose.map { QuitTarget(name: $0.displayName, pids: $0.pids) }) { progress(.close, $0) }
                Thread.sleep(forTimeInterval: 0.6)
                snap = scanner.scan()
            }
        }

        let plan = try plan(snap, target: target, mode: mode, projectsDir: scanner.projectsDir)
        if options.dryRun { return SyncResult(plan: plan, backup: nil, quit: report, opened: false, openedRunning: false) }
        guard let t = snap.profile(target) else { throw SyncError.noTarget(target) }

        progress(.backup, "Backing up \(t.displayName)'s chats")
        let label: String
        switch mode {
        case .newestEverywhere: label = "Before switching to \(t.displayName)"
        case .profile(let f): label = "Before copying chats from \(snap.profile(f)?.displayName ?? f)"
        }
        let backup = try makeBackup(t, label: label)

        progress(.copy, plan.copies.isEmpty ? "Chats are already up to date" : "Copying \(plan.copies.count) chats")
        try fm.createDirectory(at: plan.targetDir, withIntermediateDirectories: true)
        for n in plan.notes {
            try fm.createDirectory(at: n.dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try replace(n.dest, with: n.src)
        }
        for c in plan.copies {
            guard let text = try? String(contentsOf: c.src, encoding: .utf8) else { throw SyncError.io("Couldn't read \(c.title).") }
            try Relocator.install(recordText: text, to: c.dest, base: scanner.base, target: t, projectsDir: scanner.projectsDir)
        }
        if !plan.separate, let fresh = scanner.scan().profile(target) {
            _ = try Relocator.repair(fresh, base: scanner.base, projectsDir: scanner.projectsDir)
        }
        // A copy keeps the original's time, so a pin or rename made later anywhere still counts as newer.
        for c in plan.copies {
            if let m = try? c.src.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                try? fm.setAttributes([.modificationDate: m], ofItemAtPath: c.dest.path)
            }
        }
        for d in plan.deletions {
            let dest = plan.targetDir.appendingPathComponent(d.marker.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: d.marker, to: dest) }
        }
        if !plan.taskMoves.isEmpty {
            progress(.copy, "Moving \(Fmt.plural(plan.tasksMoving, "scheduled task"))")
            try ScheduledTasks.move(plan, snap: scanner.scan(), backup: backup)
        }

        var opened = false, nowRunning = false
        if options.openAfter && !scanner.isCopy {
            progress(.open, "Opening \(t.displayName)")
            open(t)
            opened = true
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.5)
                if Scanner.runningClaude()[t.folder] != nil { nowRunning = true; break }
            }
        }
        return SyncResult(plan: plan, backup: backup, quit: report, opened: opened, openedRunning: nowRunning)
    }

    static func restore(scanner: Scanner, backup: BackupInfo, openAfter: Bool, step: @escaping (String) -> Void) throws -> URL {
        var snap = scanner.scan()
        guard let p = snap.profile(backup.profileFolder) else { throw SyncError.noTarget(backup.profileFolder) }
        if p.running && !scanner.isCopy {
            step("Closing \(p.displayName)")
            _ = try QuitHelper.quit([QuitTarget(name: p.displayName, pids: p.pids)], step: step)
            snap = scanner.scan()
        }
        guard let t = snap.profile(backup.profileFolder), let dir = t.targetDir else { throw SyncError.noTarget(p.displayName) }
        step("Backing up what's there now")
        let safety = try makeBackup(t, label: "Before restoring the backup from \(backup.date.formatted(date: .abbreviated, time: .shortened))")
        step("Putting back \(backup.chatCount) chats")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func ours(_ f: String) -> Bool { (f.hasPrefix("local_") && f.hasSuffix(".json")) || f.hasPrefix("deleted_") }
        // Deleted markers are only reset from backups that saved them. Older backups didn't, so markers stay as they are.
        let manifest = (try? JSONSerialization.jsonObject(with: Data(contentsOf: backup.url.appendingPathComponent("relaycat.json")))) as? [String: Any]
        let hasMarkers = (manifest?["savesDeletedMarkers"] as? Bool) == true
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where ours(f) && (hasMarkers || !f.hasPrefix("deleted_")) {
            try fm.removeItem(at: dir.appendingPathComponent(f))
        }
        for f in (try? fm.contentsOfDirectory(atPath: backup.sessionsDir.path)) ?? [] where ours(f) {
            try fm.copyItem(at: backup.sessionsDir.appendingPathComponent(f), to: dir.appendingPathComponent(f))
        }
        // Scheduled tasks go back where they were, in every profile the switch touched that's closed now.
        let saved = ScheduledTasks.saved(in: backup.url, base: scanner.base)
        if !saved.isEmpty {
            let running = Scanner.runningClaude()
            let closed = saved.filter { running[$0.folder] == nil || $0.folder == t.folder }
            ScheduledTasks.save(closed.map { ($0.folder, $0.to) }, into: safety)
            for s in closed {
                step("Putting back \(snap.profile(s.folder)?.displayName ?? s.folder)'s scheduled tasks")
                try fm.createDirectory(at: s.to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try replace(s.to, with: s.from)
            }
            let skipped = saved.filter { running[$0.folder] != nil && $0.folder != t.folder }
            if !skipped.isEmpty { step("Left the scheduled tasks of open profiles as they are: \(Fmt.list(skipped.map { snap.profile($0.folder)?.displayName ?? $0.folder }))") }
        }
        if let notes = backup.notesDir, let en = fm.enumerator(at: notes, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let src as URL in en where (try? src.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                let rel = String(src.path.dropFirst(notes.path.count + 1))
                let dest = t.notesDir.appendingPathComponent(rel)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try replace(dest, with: src)
            }
        }
        if openAfter && !scanner.isCopy { step("Opening \(t.displayName)"); open(t) }
        return safety
    }

    // MARK: Pieces

    // Opens a profile, or brings it forward if it's already open. Starting a second Claude on the same
    // profile folder lets both write to one data folder, which can corrupt the profile.
    @discardableResult
    static func open(_ p: Profile) -> Bool { open(folder: p.folder, dir: p.path.path) }

    @discardableResult
    static func open(folder: String, dir: String) -> Bool {
        if let pid = Scanner.runningClaude()[folder]?.first, let app = NSRunningApplication(processIdentifier: pid) {
            app.unhide()
            app.activate(options: [.activateAllWindows])
            return false
        }
        var args = ["-na", Scanner.claudeApp.path] + SeparateSetup.openArgs(dir, folder: folder)
        if folder != "Claude" { args += ["--args", "--user-data-dir=\(dir)"] }
        Scanner.shell("/usr/bin/open", args)
        return true
    }

    static func makeBackup(_ t: Profile, label: String) throws -> URL {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"; fmt.locale = Locale(identifier: "en_US_POSIX")
        var url = t.path.appendingPathComponent("sync-backup-" + fmt.string(from: Date()))
        var n = 2
        while fm.fileExists(atPath: url.path) { url = t.path.appendingPathComponent("sync-backup-\(fmt.string(from: Date()))-\(n)"); n += 1 }
        let sessions = url.appendingPathComponent("sessions")
        try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        if let dir = t.targetDir {
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where (f.hasPrefix("local_") && f.hasSuffix(".json")) || f.hasPrefix("deleted_") {
                try fm.copyItem(at: dir.appendingPathComponent(f), to: sessions.appendingPathComponent(f))
            }
            ScheduledTasks.save([(t.folder, dir.appendingPathComponent(ScheduledTasks.fileName))], into: url)
        }
        if fm.fileExists(atPath: t.notesDir.path) {
            try fm.copyItem(at: t.notesDir, to: url.appendingPathComponent("notes"))
        }
        let manifest: [String: Any] = ["label": label, "createdAt": ISO8601DateFormatter().string(from: Date()),
                                       "profile": t.folder, "targetDir": t.targetDir?.path ?? "", "savesDeletedMarkers": true]
        if let d = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
            try? d.write(to: url.appendingPathComponent("relaycat.json"))
        }
        return url
    }

    static func replace(_ dest: URL, with src: URL) throws {
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).relaycat-tmp")
        try? fm.removeItem(at: tmp)
        do {
            try fm.copyItem(at: src, to: tmp)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dest)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncError.io("Couldn't copy \(src.lastPathComponent): \(error.localizedDescription)")
        }
    }

    static func mtime(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

enum HistoryStore {
    static var url: URL {
        let dir = Scanner.settingsFolder(in: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }
    static func load() -> [HistoryEntry] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([HistoryEntry].self, from: d)) ?? []
    }
    static func append(_ e: HistoryEntry) {
        var all = load(); all.insert(e, at: 0)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(Array(all.prefix(500))) { try? d.write(to: url, options: .atomic) }
    }
}
