import Foundation

// Scheduled tasks from the Code tab. What a task does lives in ~/.claude/scheduled-tasks/<id>/SKILL.md, which every
// profile shares. When and whether it runs lives in each profile, per account and org:
// claude-code-sessions/<account>/<org>/scheduled-tasks.json. So after a switch the schedule would stay behind in a
// Claude that's now closed. Relaycat moves each entry to the profile you switch to, exactly as Claude wrote it,
// and takes it out of the others so a task never runs twice when profiles are open side by side.

struct ScheduledTaskInfo: Hashable, Identifiable {
    var id: String
    var name: String
    var enabled: Bool
    var repeats: Bool
}

struct TaskMove: Hashable, Identifiable {
    var id: String
    var name: String
    var from: String          // profile folder it leaves
    var alreadyThere: Bool    // the target has its own copy, which stays; this one is only taken out
}

enum ScheduleText {
    // “Daily standup” / “A” and “B” / “A”, “B” and 2 more
    static func names(_ plan: SyncPlan) -> String {
        var seen = Set<String>(), names: [String] = []
        for m in plan.taskMoves where !m.alreadyThere && seen.insert(m.id).inserted { names.append("“\(m.name)”") }
        if names.count > 3 { return "\(names[0]), \(names[1]) and \(names.count - 2) more" }
        return Fmt.list(names)
    }

    // Moves the scheduled task “A” here, so it runs on Personal. / Moves 2 scheduled tasks here, so they run on Personal: “A” and “B”.
    static func sentence(_ plan: SyncPlan, to name: String, verb: String = "Moves") -> String {
        let n = plan.tasksMoving
        if n == 1 { return "\(verb) the scheduled task \(names(plan)) here, so it runs on \(name)." }
        return "\(verb) \(n) scheduled tasks here, so they run on \(name): \(names(plan))."
    }
}

enum ScheduledTasks {
    static let fileName = "scheduled-tasks.json"

    enum Contents {
        case missing
        case unreadable
        case tasks(top: [String: Any], list: [[String: Any]])
    }

    static func file(_ p: Profile) -> URL? { p.targetDir?.appendingPathComponent(fileName) }

    // Only a file shaped the way Claude writes it is touched. Anything else is left alone.
    static func read(_ url: URL) -> Contents {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size < 8 << 20,
              let d = try? Data(contentsOf: url),
              let top = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let list = top["scheduledTasks"] as? [[String: Any]],
              list.allSatisfy({ ($0["id"] as? String).map(Scanner.safeName) ?? false }) else { return .unreadable }
        return .tasks(top: top, list: list)
    }

    static func summaries(_ url: URL?) -> (tasks: [ScheduledTaskInfo], readable: Bool) {
        guard let url else { return ([], true) }
        switch read(url) {
        case .missing: return ([], true)
        case .unreadable: return ([], false)
        case .tasks(_, let list):
            return (list.compactMap { t in
                guard let id = t["id"] as? String else { return nil }
                let repeats = ["cronExpression", "recurrence", "schedule"].contains { t[$0] != nil && !(t[$0] is NSNull) }
                return ScheduledTaskInfo(id: id, name: (t["displayName"] as? String) ?? id,
                                         enabled: (t["enabled"] as? Bool) ?? true, repeats: repeats)
            }, true)
        }
    }

    static func write(top: [String: Any], list: [[String: Any]], to url: URL) throws {
        var top = top
        top["scheduledTasks"] = list
        let d = try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: url, options: .atomic)
    }

    static func moment(_ t: [String: Any]) -> Double {
        if let s = t["lastRunAt"] as? String, let d = Scanner.iso(s) { return d.timeIntervalSince1970 * 1000 }
        return (t["createdAt"] as? NSNumber)?.doubleValue ?? 0
    }

    // MARK: Backups

    // Copies schedule files into a backup, and notes where each came from so a restore can put it back.
    static func save(_ files: [(folder: String, url: URL)], into backup: URL) {
        let fm = FileManager.default
        let dir = backup.appendingPathComponent("tasks")
        var paths = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("paths.json")))) as? [String: String] ?? [:]
        for (folder, url) in files where fm.fileExists(atPath: url.path) && paths[folder] == nil {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if (try? fm.copyItem(at: url, to: dir.appendingPathComponent(folder + ".json"))) != nil { paths[folder] = url.path }
        }
        if !paths.isEmpty, let d = try? JSONSerialization.data(withJSONObject: paths, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("paths.json"))
        }
    }

    // The schedule files a backup holds, checked so a backup can only write a scheduled-tasks.json inside that
    // profile's own folder under Application Support.
    static func saved(in backup: URL, base: URL) -> [(folder: String, from: URL, to: URL)] {
        let dir = backup.appendingPathComponent("tasks")
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("paths.json")),
              let paths = (try? JSONSerialization.jsonObject(with: d)) as? [String: String] else { return [] }
        return paths.compactMap { folder, path in
            let to = URL(fileURLWithPath: path).standardizedFileURL
            let root = base.appendingPathComponent(folder).standardizedFileURL.path + "/"
            guard Scanner.safeName(folder), to.lastPathComponent == fileName, to.path.hasPrefix(root),
                  to.path.contains("/claude-code-sessions/") else { return nil }
            let from = dir.appendingPathComponent(folder + ".json")
            return FileManager.default.fileExists(atPath: from.path) ? (folder, from, to) : nil
        }
    }

    // MARK: Moving

    // Adds the moving tasks to the target, then takes them out of the profiles they left. Adding first means a
    // failure part way leaves a task in two places, never in none. Profiles that are open are skipped.
    @discardableResult
    static func move(_ plan: SyncPlan, snap: Snapshot, backup: URL?) throws -> Int {
        guard !plan.taskMoves.isEmpty, let t = snap.profile(plan.target), let tFile = file(t) else { return 0 }
        let running = Scanner.runningClaude()
        let sources = Set(plan.taskMoves.map(\.from)).compactMap { snap.profile($0) }
            .filter { running[$0.folder] == nil && file($0) != nil }
        if let backup { save([(t.folder, tFile)] + sources.map { ($0.folder, file($0)!) }, into: backup) }

        var top: [String: Any], list: [[String: Any]]
        switch read(tFile) {
        case .unreadable: return 0
        case .missing: top = [:]; list = []
        case .tasks(let a, let b): top = a; list = b
        }
        var taken: [(Profile, [String: Any], [[String: Any]])] = []
        var incoming: [String: [String: Any]] = [:]
        for p in sources {
            guard case .tasks(let st, let sl) = read(file(p)!) else { continue }
            let ids = Set(plan.taskMoves.filter { $0.from == p.folder }.map(\.id))
            for task in sl {
                guard let id = task["id"] as? String, ids.contains(id) else { continue }
                if incoming[id].map({ moment($0) < moment(task) }) ?? true { incoming[id] = task }
            }
            taken.append((p, st, sl.filter { !ids.contains(($0["id"] as? String) ?? "") }))
            if top.isEmpty { top = st }   // a new file starts with the same settings Claude keeps alongside
        }
        let have = Set(list.compactMap { $0["id"] as? String })
        let added = incoming.filter { !have.contains($0.key) }.sorted { $0.key < $1.key }.map(\.value)
        if !added.isEmpty || !FileManager.default.fileExists(atPath: tFile.path) {
            try write(top: top, list: list + added, to: tFile)
        }
        for (p, st, rest) in taken { try write(top: st, list: rest, to: file(p)!) }
        return added.count
    }
}
