import SwiftUI

struct SwitchSheet: View {
    @EnvironmentObject var m: AppModel
    @Environment(\.dismiss) var dismiss
    let request: SwitchRequest

    enum Phase: Equatable { case review, running, done, failed }
    enum StepState: Equatable { case waiting, active, done, skipped, failed }

    @State private var mode: SourceMode = .newestEverywhere
    @State private var openAfter = true
    @State private var plan: SyncPlan?
    @State private var planError: String?
    @State private var phase: Phase = .review
    @State private var current: SwitchStep?
    @State private var liveText: [SwitchStep: String] = [:]
    @State private var result: SyncResult?
    @State private var failure: String?
    @State private var showChats = false

    var target: Profile? { m.snap?.profile(request.target) }
    var name: String { target?.displayName ?? request.target }
    var onlyTargetOpen: Bool { m.snap?.runningProfiles.map(\.folder) == [request.target] }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if let e = planError {
                Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                // Every section stays in every phase, so the sheet keeps one size from review to done.
                sourcePicker
                steps
                if let plan { warnings(plan) }
                if phase == .failed, let failure {
                    Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            footer
        }
        .padding(DS.xxl)
        .frame(width: DS.sheetWidth)
        .animation(.smooth(duration: 0.3), value: phase)
        .animation(.smooth(duration: 0.3), value: current)
        .onAppear {
            mode = request.mode
            openAfter = m.openAfterSwitch
            rebuild()
            #if DEBUG
            // Screenshot hook: run the demo switch so each phase can be captured.
            if m.isDemo, ProcessInfo.processInfo.environment["RELAYCAT_SHEET_RUN"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { start() }
            }
            #endif
        }
        .onChange(of: mode) { _, _ in rebuild() }
        .interactiveDismissDisabled(phase == .running)
    }

    func rebuild() {
        guard let snap = m.snap else { return }
        do { plan = try SyncEngine.plan(snap, target: request.target, mode: mode, projectsDir: m.scanner.projectsDir); planError = nil }
        catch { plan = nil; planError = error.localizedDescription }
    }

    // MARK: Header

    @ViewBuilder var header: some View {
        HStack(spacing: 14) {
            ZStack {
                if let t = target { Avatar(p: t, size: 44) }
                if phase == .done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, .green)
                        .offset(x: 16, y: 16)
                        .transition(.scale.combined(with: .opacity))
                        .symbolEffect(.bounce, value: phase == .done)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title2.weight(.semibold))
                    .contentTransition(.opacity)
                Text(subtitle).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            SwitchMochi(phase: phase)
        }
    }

    var title: String {
        switch phase {
        case .done: return (result?.opened ?? true) ? "You're on \(name)" : "\(name) is up to date"
        case .failed: return "Couldn't switch"
        case .running: return onlyTargetOpen ? "Updating \(name)…" : "Switching to \(name)…"
        case .review: return onlyTargetOpen ? "Update \(name)" : "Switch to \(name)"
        }
    }

    var subtitle: String {
        [target?.email, target?.plan].compactMap { $0 }.joined(separator: ", ")
    }

    var sourcePicker: some View {
        Picker("Take chats from", selection: $mode) {
            Text("Wherever they're newest").tag(SourceMode.newestEverywhere)
            Divider()
            ForEach((m.snap?.profiles ?? []).filter { $0.folder != request.target }) { p in
                Text("\(p.displayName) only").tag(SourceMode.profile(p.folder))
            }
        }
        .disabled(phase != .review)
    }

    // MARK: Steps

    @ViewBuilder var steps: some View {
        if let plan {
            VStack(alignment: .leading, spacing: 14) {
                stepRow(.close, title: closeTitle(plan), detail: liveText[.close] ?? closeDetail(plan))
                stepRow(.backup, title: "Back up \(name)'s chats", detail: liveText[.backup] ?? "So you can undo this from Backups.")
                VStack(alignment: .leading, spacing: 6) {
                    stepRow(.copy, title: copyTitle(plan), detail: liveText[.copy] ?? copyDetail(plan))
                    if !plan.copies.isEmpty {
                        DisclosureGroup(isExpanded: $showChats) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(plan.copies.prefix(40)) { c in
                                    HStack(spacing: 8) {
                                        Text(c.kind == .added ? "New" : "Newer")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(c.kind == .added ? Color.accentColor : Color.secondary)
                                            .frame(width: 38, alignment: .leading)
                                        Text(c.title).lineLimit(1)
                                        Spacer(minLength: 6)
                                        Text("from \(m.snap?.profile(c.from)?.displayName ?? c.from)")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text(showChats ? "Hide the list" : "Show which chats").font(.callout)
                        }
                        .padding(.leading, 34)
                        .disabled(phase == .running)
                    }
                }
                HStack(alignment: .top, spacing: 12) {
                    icon(.open)
                    VStack(alignment: .leading, spacing: 2) {
                        if phase == .review {
                            Toggle("Open \(name) afterwards", isOn: $openAfter)
                                .toggleStyle(.checkbox)
                        } else {
                            Text(openAfter ? "Open \(name)" : "Leave \(name) closed")
                        }
                        Text(liveText[.open] ?? " ").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
    }

    func stepRow(_ s: SwitchStep, title: String, detail: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            icon(s)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail ?? " ").font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2...4)
                    .frame(minHeight: 32, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
        }
    }

    func state(_ s: SwitchStep) -> StepState {
        switch phase {
        case .review: return .waiting
        case .done:
            if s == .close && (result?.quit.closed.isEmpty ?? true) { return .skipped }
            if s == .open && !openAfter { return .skipped }
            return .done
        case .running, .failed:
            guard let c = current else { return phase == .failed ? .failed : .waiting }
            if s < c { return (s == .close && liveText[.close] == nil) ? .skipped : .done }
            if s == c { return phase == .failed ? .failed : .active }
            return .waiting
        }
    }

    @ViewBuilder func icon(_ s: SwitchStep) -> some View {
        let st = state(s)
        ZStack {
            switch st {
            case .waiting:
                Image(systemName: "\(s.rawValue + 1).circle").foregroundStyle(.secondary)
            case .active:
                ProgressView().controlSize(.small)
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            case .skipped:
                Image(systemName: "minus.circle").foregroundStyle(.tertiary)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            }
        }
        .font(.system(size: 17))
        .frame(width: 22, height: 20)
        .animation(.spring(duration: 0.35, bounce: 0.4), value: st)
    }

    func closeTitle(_ p: SyncPlan) -> String {
        let names = p.toQuit.map(\.displayName)
        if names.isEmpty { return "Nothing to close" }
        if names == [p.targetName] { return "Close \(p.targetName) for a moment" }
        return "Close \(Fmt.list(names))"
    }

    func closeDetail(_ p: SyncPlan) -> String {
        if p.toQuit.isEmpty { return "No Claude window is open." }
        if let busy = p.recentlyActive.first {
            return "“\(busy.title)” was busy \(Fmt.ago(busy.lastActivity)). Anything still running there stops."
        }
        if m.quitPolicy == .quitAnyway {
            return m.hasAccess ? "If Claude asks “Quit anyway?”, Relaycat answers yes." : "If Claude asks “Quit anyway?”, Relaycat closes it by force."
        }
        return "If Claude asks “Quit anyway?”, you answer it in Claude."
    }

    func copyTitle(_ p: SyncPlan) -> String {
        if p.separate { return "\(p.targetName) keeps its own chats, so none are copied" }
        if p.copies.isEmpty { return p.relinks > 0 ? "Fix \(Fmt.plural(p.relinks, "chat")) that depend on other profiles" : "Chats are already up to date" }
        var parts: [String] = []
        if p.added > 0 { parts.append("\(p.added) new") }
        if p.updated > 0 { parts.append("\(p.updated) updated") }
        return "Copy \(Fmt.list(parts)) \(p.copies.count == 1 ? "chat" : "chats")"
    }

    func copyDetail(_ p: SyncPlan) -> String {
        var s = "\(name) will have \(Fmt.plural(p.totalAfter, "chat"))"
        if !p.notes.isEmpty { s += ", plus \(Fmt.plural(p.notes.count, "note")) that go with them" }
        s += "."
        if p.tasksMoving > 0 { s += " " + ScheduleText.sentence(p, to: name, verb: "Also moves") }
        if let problem = p.taskProblem { s += " \(problem)" }
        if !p.deletions.isEmpty { s += " \(Fmt.plural(p.deletions.count, "chat")) you deleted in another profile \(p.deletions.count == 1 ? "is" : "are") removed here too." }
        if p.relinks > 0 {
            s += " \(Fmt.plural(p.relinks, "chat")) here still \(p.relinks == 1 ? "uses" : "use") files kept in another profile. Those files get copied in, so \(p.relinks == 1 ? "it keeps" : "they keep") working if that profile is deleted."
        }
        return s
    }

    @ViewBuilder func warnings(_ p: SyncPlan) -> some View {
        if !p.keptDiverged.isEmpty {
            Text(p.keptDiverged.count == 1
                 ? "“\(p.keptDiverged[0])” went further in \(name) than in the other copy, so it stays as it is."
                 : "\(Fmt.plural(p.keptDiverged.count, "chat")) went further in \(name) than in the other copies, so they stay as they are.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !p.keptNewer.isEmpty {
            Text("\(Fmt.plural(p.keptNewer.count, "chat")) in \(name) \(p.keptNewer.count == 1 ? "is" : "are") newer than that copy, so \(p.keptNewer.count == 1 ? "it stays" : "they stay") as \(p.keptNewer.count == 1 ? "it is" : "they are").")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !m.hasAccess && m.quitPolicy == .quitAnyway && !p.toQuit.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Allow Accessibility access to close Claude cleanly instead of by force.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Allow…") { m.askForAccess() }.controlSize(.small)
            }
        }
    }

    // MARK: Footer

    @ViewBuilder var footer: some View {
        HStack {
            if phase == .done, let b = result?.backup {
                Button("Show backup") { NSWorkspace.shared.activateFileViewerSelecting([b]) }.buttonStyle(.link)
            }
            Spacer()
            switch phase {
            case .review:
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(primaryLabel) { start() }
                    .keyboardShortcut(.defaultAction)
                    .primaryAction()
                    .disabled(plan == nil)
            case .running:
                Text("Keep this open until it finishes.").font(.callout).foregroundStyle(.secondary)
                Button("Done") {}.primaryAction().hidden()
            case .done, .failed:
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).primaryAction()
            }
        }
    }

    var primaryLabel: String {
        guard let plan else { return "Switch" }
        if onlyTargetOpen { return plan.copies.isEmpty && plan.notes.isEmpty && plan.relinks == 0 ? "Reopen" : "Update" }
        return "Switch"
    }

    // MARK: Run

    func simulate() {
        withAnimation { phase = .running; current = .close }
        let steps: [(SwitchStep, String, Double)] = [(.close, "Closing the open Claude", 0.2), (.backup, "Backing up chats", 1.4),
                                                     (.copy, "Copying chats", 2.4), (.open, "Opening \(name)", 3.4)]
        for (s, text, delay) in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { withAnimation(.smooth) { current = s; liveText[s] = text } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.4) {
            liveText[.close] = "Closed the open Claude."; liveText[.backup] = "Saved a backup."
            liveText[.copy] = "Copied the newer chats."; liveText[.open] = "\(name) is open."
            withAnimation(.spring(duration: 0.45, bounce: 0.3)) { phase = .done }
            Haptic.done()
        }
    }

    func start() {
        if m.isDemo { simulate(); return }
        m.openAfterSwitch = openAfter
        Haptic.tick()
        withAnimation { phase = .running; current = .close }
        m.performSwitch(target: request.target, mode: mode, openAfter: openAfter,
                        onStep: { step, text in withAnimation(.smooth) { current = step; liveText[step] = text } },
                        onFinish: { outcome in
                            switch outcome {
                            case .success(let r):
                                var closeText: String? = nil
                                if !r.quit.answeredPrompt.isEmpty { closeText = "Answered “Quit anyway” for \(Fmt.list(r.quit.answeredPrompt))." }
                                else if !r.quit.forced.isEmpty { closeText = "Closed \(Fmt.list(r.quit.forced)) by force." }
                                else if !r.quit.closed.isEmpty { closeText = "Closed \(Fmt.list(r.quit.closed))." }
                                if let closeText { liveText[.close] = closeText }
                                liveText[.backup] = r.backup.map { "Saved as \($0.lastPathComponent)." }
                                liveText[.copy] = r.plan.copies.isEmpty ? "Nothing needed copying." : "Copied \(Fmt.plural(r.plan.copies.count, "chat")). \(r.plan.targetName) has \(r.plan.totalAfter) now."
                                if r.opened { liveText[.open] = r.openedRunning ? "\(r.plan.targetName) is open." : "Starting up. Give it a few seconds." }
                                result = r
                                withAnimation(.spring(duration: 0.45, bounce: 0.3)) { phase = .done }
                                Haptic.done()
                            case .failure(let error):
                                failure = error.localizedDescription
                                withAnimation { phase = .failed }
                            }
                        })
    }
}

/// Mochi in the switch sheet: ears perk up while it works, a happy hop when it's done.
struct SwitchMochi: View {
    let phase: SwitchSheet.Phase
    var size: CGFloat = 52
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hop = false

    var body: some View {
        Group {
            switch phase {
            case .running where !reduceMotion:
                TimelineView(.animation(minimumInterval: 1 / 30)) { tl in
                    let t = tl.date.timeIntervalSinceReferenceDate
                    MochiFace(mood: .ready, size: size, earTilt: sin(t * 9) * 9)
                }
            case .done:
                LiveMochi(mood: .happy, size: size)
                    .offset(y: hop ? -size * 0.2 : 0)
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(.spring(duration: 0.28, bounce: 0.5)) { hop = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                            withAnimation(.spring(duration: 0.4, bounce: 0.55)) { hop = false }
                        }
                    }
            case .failed:
                MochiFace(mood: .tired, size: size)
            default:
                LiveMochi(mood: .ready, size: size)
            }
        }
        .transition(.scale(scale: 0.8).combined(with: .opacity))
    }
}
