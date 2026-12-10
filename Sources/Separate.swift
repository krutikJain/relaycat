import Foundation

// A profile can keep Claude Code apart from the others: its own settings, plugins, hooks, skills,
// memory and chat history. Relaycat starts that profile's Claude with CLAUDE_CONFIG_DIR pointing at a
// folder inside the profile, which the Code tab reads in place of ~/.claude. A marker file in that
// folder is the switch, so every way of opening the profile (Relaycat, its app in Applications) agrees.
enum SeparateSetup {
    static let folderName = "relaycat-claude-config"
    static let markerName = ".relaycat-separate"
    // What a separate profile starts with. settings.json and CLAUDE.md stay behind on purpose: they hold hooks,
    // plugins, environment variables and personal instructions, which is what "separate" keeps out.
    static let carried = ["skills", "agents", "commands", "output-styles"]
    static let keptApartName = ".relaycat-kept-apart"

    static func configDir(_ profileDir: String) -> String { (profileDir as NSString).appendingPathComponent(folderName) }

    static func isOn(_ profileDir: String) -> Bool {
        FileManager.default.fileExists(atPath: (configDir(profileDir) as NSString).appendingPathComponent(markerName))
    }

    // Extra arguments for /usr/bin/open, placed before --args.
    static func openArgs(_ profileDir: String, folder: String) -> [String] {
        guard folder != "Claude", isOn(profileDir) else { return [] }
        return ["--env", "CLAUDE_CONFIG_DIR=\(configDir(profileDir))"]
    }

    static func turnOn(profileDir: URL, copySetup: Bool, shared: URL) throws {
        let fm = FileManager.default
        let dir = profileDir.appendingPathComponent(folderName)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if copySetup {
            for item in carried {
                // Resolve a symlinked folder, so the copy is the profile's own and not a link back to the shared one.
                let src = shared.appendingPathComponent(item).resolvingSymlinksInPath(), dest = dir.appendingPathComponent(item)
                guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dest.path) else { continue }
                try? fm.copyItem(at: src, to: dest)
            }
        }
        try Data("Claude Code for this profile lives in this folder. Made by Relaycat.\n".utf8)
            .write(to: dir.appendingPathComponent(markerName))
    }

    // Turning it off removes the marker. What the profile saved while separate stays in the folder, and the chats
    // it made then are listed, so they are never copied to other profiles: their transcripts live only here.
    static func turnOff(profileDir: URL, keepApart: [String]) throws {
        let dir = profileDir.appendingPathComponent(folderName)
        let list = dir.appendingPathComponent(keptApartName)
        let ids = keptApart(profileDir.path).union(keepApart).sorted()
        if !ids.isEmpty { try Data((ids.joined(separator: "\n") + "\n").utf8).write(to: list) }
        let marker = dir.appendingPathComponent(markerName)
        if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
    }

    static func keptApart(_ profileDir: String) -> Set<String> {
        let url = URL(fileURLWithPath: configDir(profileDir)).appendingPathComponent(keptApartName)
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Set(s.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
    }

    // Chats whose transcript isn't in the shared Claude Code folder were made while this profile was separate.
    static func chatsMadeApart(_ p: Profile, sharedProjects: URL) -> [String] {
        let fm = FileManager.default
        var shared = Set<String>()
        for d in (try? fm.contentsOfDirectory(atPath: sharedProjects.path)) ?? [] {
            for f in (try? fm.contentsOfDirectory(atPath: sharedProjects.appendingPathComponent(d).path)) ?? [] where f.hasSuffix(".jsonl") {
                shared.insert(String(f.dropLast(6)))
            }
        }
        return p.ownChats.values.filter { c in c.transcript.map { !shared.contains($0) } ?? true }.map(\.id)
    }
}
