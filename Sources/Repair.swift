import Foundation

// A quiet check-up for damage older versions of Relaycat could leave behind, run in the background:
//
// 1. Messages in the wrong place. Claude reads a chat's messages from ~/.claude/projects/<its folder>/<id>.jsonl.
//    If a copy of a chat points at a folder that doesn't have them, but they exist under another folder, they're
//    copied to where Claude looks. Files are only added, never overwritten or moved.
// 2. A broken copy next to a working one. If the messages can't be found anywhere under this copy's ID, but another
//    profile has a copy of the same chat that works, that copy replaces the broken one, after a backup.
// 3. Deleted chats that came back. A chat deleted in one profile gets its deleted_ marker in the others.
//
// Only profiles whose Claude is closed are touched, and only their current account's chats. Chats whose messages
// are gone everywhere are left alone: Claude itself offers to archive or delete them.
enum Repair {
    struct Fix: Hashable {
        enum Kind: String { case messages, record, deleted }
        var kind: Kind
        var profile: String
        var title: String
    }

    struct Report {
        var fixes: [Fix] = []
        var unfixable: [(profile: String, title: String)] = []
        var isEmpty: Bool { fixes.isEmpty }
        var summary: String {
            let n = { (k: Fix.Kind) in fixes.filter { $0.kind == k }.count }
            var parts: [String] = []
            if n(.messages) + n(.record) > 0 { parts.append("brought back the messages of \(Fmt.plural(n(.messages) + n(.record), "chat"))") }
            if n(.deleted) > 0 { parts.append("hid \(Fmt.plural(n(.deleted), "deleted chat")) that had come back") }
            return parts.isEmpty ? "Nothing to fix" : "Fixed chats left by an older version: " + parts.joined(separator: ", ") + "."
        }
    }

    // Every transcript under ~/.claude/projects, by session ID, newest first.
    static func transcripts(_ projectsDir: URL) -> [String: [URL]] {
        let fm = FileManager.default
        var out: [String: [(URL, Date)]] = [:]
        for d in (try? fm.contentsOfDirectory(atPath: projectsDir.path)) ?? [] {
            let dir = projectsDir.appendingPathComponent(d)
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".jsonl") {
                let u = dir.appendingPathComponent(f)
                out[String(f.dropLast(6)), default: []].append((u, SyncEngine.mtime(u)))
            }
        }
        return out.mapValues { $0.sorted { $0.1 > $1.1 }.map(\.0) }
    }

    struct Facts { var cwd: String; var cli: String }

    // Only judge a chat's messages missing when Relaycat can find them for most chats. If it can't, Claude keeps
    // them somewhere Relaycat isn't looking (a custom CLAUDE_CONFIG_DIR, or a newer Claude), and it does nothing.
    static func lookingInTheRightPlace(_ snap: Snapshot, _ index: [String: [URL]]) -> Bool {
        var total = 0, found = 0
        for p in snap.profiles where !p.separate {
            for c in p.ownChats.values where c.turns > 0 {
                guard let t = c.transcript else { continue }
                total += 1
                if index[t] != nil { found += 1 }
            }
        }
        return total > 0 && Double(found) >= Double(total) * 0.6
    }

    static func facts(_ c: ChatRecord) -> Facts? {
        guard let d = try? Data(contentsOf: c.path),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let cwd = j["cwd"] as? String, !cwd.isEmpty, let cli = j["cliSessionId"] as? String, Scanner.safeName(cli) else { return nil }
        return Facts(cwd: cwd, cli: cli)
    }

    static func expected(_ f: Facts, _ projectsDir: URL) -> URL {
        projectsDir.appendingPathComponent(Relocator.encode(f.cwd)).appendingPathComponent(f.cli + ".jsonl")
    }

    // Looks, and with fix: true repairs. A dry run reports what it would do and changes nothing.
    static func run(scanner: Scanner, snap: Snapshot, fix: Bool) -> Report {
        let fm = FileManager.default
        var report = Report()
        let projects = scanner.projectsDir
        let index = transcripts(projects)
        let trustMessages = lookingInTheRightPlace(snap, index)
        let running = scanner.isCopy ? [:] : Scanner.runningClaude()

        // Which copy of each chat can open its messages, so a broken copy can borrow a working one.
        var working: [String: ChatRecord] = [:]
        for p in snap.profiles where !p.separate {
            for c in p.ownChats.values {
                guard let f = facts(c), fm.fileExists(atPath: expected(f, projects).path) else { continue }
                if working[c.id].map({ $0.isBehind(c) }) ?? true { working[c.id] = c }
            }
        }

        for p in snap.profiles where !p.separate && running[p.folder] == nil {
            guard let dir = p.targetDir else { continue }
            var backedUp = false
            func backup() {
                guard fix, !backedUp else { return }
                backedUp = true
                _ = try? SyncEngine.makeBackup(p, label: "Before Relaycat's check-up")
            }
            for c in p.ownChats.values.sorted(by: { $0.lastActivity > $1.lastActivity }) where !p.keptApart.contains(c.id) {
                // 3. Deleted elsewhere after its last turn, still showing here.
                if p.deletedChats[c.id] == nil, let at = snap.deleted[c.id], at >= c.lastTurn,
                   let from = snap.profiles.first(where: { !$0.separate && $0.deletedChats[c.id] == at }), let fdir = from.targetDir {
                    let marker = "deleted_" + c.id.dropFirst(6)
                    if fix { backup(); try? fm.copyItem(at: fdir.appendingPathComponent(marker), to: dir.appendingPathComponent(marker)) }
                    report.fixes.append(Fix(kind: .deleted, profile: p.folder, title: c.title))
                    continue
                }
                if p.deletedChats[c.id] != nil { continue }
                guard trustMessages, c.turns > 0, let f = facts(c) else { continue }
                let want = expected(f, projects)
                if fm.fileExists(atPath: want.path) { continue }

                // 1. The messages exist, just under another folder.
                if let src = index[f.cli]?.first {
                    if fix {
                        // A "No folder" chat also needs its scratch folder; any other missing folder is the user's to restore.
                        let folder = URL(fileURLWithPath: f.cwd).standardizedFileURL.path
                        if folder.hasPrefix(scanner.base.appendingPathComponent(p.folder).path + "/scratch-workspaces/"),
                           !f.cwd.contains("/../"), !fm.fileExists(atPath: folder) {
                            try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
                        }
                        _ = Relocator.merge(src, into: want)
                        let side = src.deletingPathExtension()       // the session's folder of subagent and tool files
                        if fm.fileExists(atPath: side.path) { _ = Relocator.merge(side, into: want.deletingPathExtension()) }
                    }
                    report.fixes.append(Fix(kind: .messages, profile: p.folder, title: c.title))
                    continue
                }
                // 2. Another profile has a copy of this chat that opens.
                if let good = working[c.id], good.profileFolder != p.folder,
                   let text = try? String(contentsOf: good.path, encoding: .utf8) {
                    if fix {
                        backup()
                        _ = try? Relocator.install(recordText: text, to: c.path, base: scanner.base, target: p, projectsDir: projects)
                        if let m = try? good.path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                            try? fm.setAttributes([.modificationDate: m], ofItemAtPath: c.path.path)
                        }
                    }
                    report.fixes.append(Fix(kind: .record, profile: p.folder, title: c.title))
                    continue
                }
                report.unfixable.append((p.folder, c.title))
            }
        }
        return report
    }

    // Chats whose messages are gone everywhere: a switch doesn't spread them to more profiles.
    static func lostChats(_ snap: Snapshot, projectsDir: URL) -> Set<String> {
        let index = transcripts(projectsDir)
        guard lookingInTheRightPlace(snap, index) else { return [] }
        var lost = Set<String>(), fine = Set<String>()
        for p in snap.profiles where !p.separate {
            for c in p.ownChats.values where c.turns > 0 {
                guard let f = facts(c) else { continue }
                if index[f.cli] != nil { fine.insert(c.id) } else { lost.insert(c.id) }
            }
        }
        return lost.subtracting(fine)
    }
}
