import AppKit
import LaunchKitCore
import SwiftUI

@main
struct LaunchKitApp: App {
    @StateObject private var model = Model()

    init() {
        // Also behave like a normal app when started unbundled (swift run).
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        Window("LaunchKit", id: "main") {
            ContentView().environmentObject(model).frame(minWidth: 900, minHeight: 560)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button("Refresh") { model.refresh() }.keyboardShortcut("r")
            }
        }
    }
}

extension Level {
    var color: Color {
        switch self {
        case .ok: return .green
        case .info: return .blue
        case .warn: return .orange
        case .fail: return .red
        }
    }
    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.octagon.fill"
        }
    }
}

struct EditorTarget: Identifiable {
    let id = UUID()
    let original: String?
    let yaml: String
}

struct ContentView: View {
    @EnvironmentObject var model: Model
    @State private var selection: String?
    @State private var editor: EditorTarget?
    @State private var confirmRemove: String?
    /// Height of the bottom pane (the tabs), remembered between launches.
    @AppStorage("detailPaneHeight") private var detailHeight = 300.0
    @State private var dragStart: Double?

    var body: some View {
        // Own splitter instead of VSplitView: that one cannot be told where its divider is, so
        // its position could not be remembered between launches.
        GeometryReader { geo in
          VStack(spacing: 0) {
            VStack(spacing: 0) {
                if let e = model.configError {
                    Label(e, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.red.opacity(0.08))
                }
                if !model.outOfSync.isEmpty {
                    HStack {
                        Label("launchd is not running what config.yaml says for: \(model.outOfSync.joined(separator: ", ")). Changes in the config take effect only after Sync.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Sync now…") { model.previewSync() }
                    }.padding(.horizontal, 8).padding(.vertical, 5).background(.orange.opacity(0.10))
                }
                if model.configMissing {
                    VStack(spacing: 12) {
                        Text("No config at \(model.env.abbreviate(model.env.configPath))").font(.title3)
                        Button("Create it") { model.createConfig() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    table
                }
                ForEach(model.orphans, id: \.path) { o in
                    Label("\(model.env.abbreviate(o.path)) is no longer in config — Sync removes it", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 3)
                }
            }
            .frame(maxHeight: .infinity)

            splitter(total: geo.size.height)

            Group {
                if let row = model.row(selection) {
                    DetailView(row: row)
                } else {
                    Text("Select a service to see its checks, logs and generated plist").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: clampedDetail(total: geo.size.height))
          }
        }
        .background(WindowFrameSaver(name: "LaunchKitMainWindow"))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text(model.env.abbreviate(model.env.configPath)).font(.callout.monospaced()).foregroundStyle(.tertiary)
                Text(BuildInfo.label).font(.callout.monospaced()).foregroundStyle(.tertiary)
                    .help("v… = a released build, otherwise the commit it was built from")
            }.padding(.horizontal, 10).padding(.vertical, 5).background(.bar)
        }
        .toolbar {
            ToolbarItemGroup {
                Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Re-run all checks")
                Button { model.previewSync() } label: { Label("Sync All", systemImage: "arrow.triangle.2.circlepath") }
                    .help("Regenerate plists from config and make launchd match")
                Button { model.simulateLogin() } label: { Label("Simulate Login", systemImage: "person.badge.clock") }
                    .help("Reload every enabled user-domain service, as launchd does at login")
                Divider()
                Button { editor = EditorTarget(original: nil, yaml: "") } label: { Label("Add", systemImage: "plus") }
                    .help("Add a service")
            }
        }
        .disabled(model.busy)
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        .sheet(item: $editor) { target in
            EditorSheet(target: target)
        }

        .sheet(item: $model.preview) { p in
            VStack(alignment: .leading, spacing: 12) {
                Text(p.title).font(.headline)
                ScrollView { Text(p.text).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minHeight: 120, maxHeight: 320)
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { model.preview = nil }.keyboardShortcut(.cancelAction)
                    Button("Apply") { model.preview = nil; model.applySync(p) }.keyboardShortcut(.defaultAction)
                }
            }.padding(16).frame(width: 620)
        }
        .alert("LaunchKit", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
            // Only when the message itself sends the user there, and says what to look for.
            if (model.errorMessage ?? "").contains("Login Items & Extensions") {
                Button("Open Login Items…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!) }
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog("Remove \(confirmRemove ?? "") from config?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            Button("Remove and unload", role: .destructive) { if let l = confirmRemove { model.remove(l) } }
        } message: {
            Text("The service is unloaded and its generated plist deleted. The previous config is kept as config.yaml.bak.")
        }
    }

    /// Both panes keep at least a usable height, whatever was stored and however small the window is.
    func clampedDetail(total: CGFloat) -> CGFloat {
        max(140, min(CGFloat(detailHeight), total - 150))
    }

    /// The bar between the list and the tabs: drag it to resize, the position is stored.
    func splitter(total: CGFloat) -> some View {
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            .padding(.vertical, 3).frame(maxWidth: .infinity).background(Color(nsColor: .windowBackgroundColor))
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { g in
                    if dragStart == nil { dragStart = Double(clampedDetail(total: total)) }
                    // dragging up makes the bottom pane taller
                    detailHeight = Double(max(140, min(CGFloat((dragStart ?? 300) - g.translation.height), total - 150)))
                }
                .onEnded { _ in dragStart = nil })
    }

    var table: some View {
        Table(model.rows, selection: $selection) {
            TableColumn("") { row in
                Image(systemName: row.report.level.symbol).foregroundStyle(row.report.level.color)
            }.width(22)
            TableColumn("On") { row in
                Toggle("", isOn: Binding(get: { row.report.service.enabled }, set: { model.setEnabled(row.id, $0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }.width(44)
            TableColumn("Label") { row in Text(row.id).font(.body.monospaced()) }.width(min: 200, ideal: 300)
            TableColumn("Type") { row in
                Text(row.report.service.kindTitle).help(row.report.service.restartPolicy)
            }.width(84)
            TableColumn("Domain") { row in Text(row.report.service.domain == .user ? "user · login" : "system · boot") }.width(96)
            TableColumn("Plist") { row in
                Text(row.report.sync.title + (row.report.sync == .inSync && !row.report.marked ? " (not adopted)" : ""))
                    .foregroundStyle(row.report.sync == .inSync ? Color.primary : Color.red)
            }.width(min: 70, ideal: 120)
            TableColumn("Perms") { row in
                Text(row.report.sync == .missing ? "–" : (row.report.permissionsOK ? "ok" : "bad"))
                    .foregroundStyle(row.report.permissionsOK ? Color.primary : Color.red)
            }.width(46)
            TableColumn("Health") { row in
                Text(row.report.health ?? "–").foregroundStyle(row.report.healthFailing ? Color.red : Color.primary)
                    .help(row.report.service.healthcheck.map { "every \($0.interval) s: \($0.command)" } ?? "no health check: Edit → Health check")
            }.width(min: 60, ideal: 96)
            TableColumn("State") { row in Text(row.report.stateSummary) }.width(min: 140, ideal: 220)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first {
                Button("Sync") { model.previewSync(only: [id]) }
                Button("Start") { model.control(.start, id) }
                Button("Stop") { model.control(.stop, id) }
                Button("Restart") { model.control(.restart, id) }
                Divider()
                Button("Edit…") { edit(id) }
                Button("Reveal Plist in Finder") { reveal(id) }
                Divider()
                Button("Remove…", role: .destructive) { confirmRemove = id }
            }
        } primaryAction: { ids in
            if let id = ids.first { edit(id) }
        }
    }

    func edit(_ label: String) {
        // A generated health-check job is edited through the service it belongs to.
        let label = model.config.service(label)?.derivedFrom ?? label
        guard let s = model.config.service(label), let yaml = try? Config.yaml(for: s) else { return }
        editor = EditorTarget(original: label, yaml: yaml)
    }

    func reveal(_ label: String) {
        guard let r = model.row(label) else { return }
        NSWorkspace.shared.selectFile(r.report.plistPath, inFileViewerRootedAtPath: "")
    }
}

struct DetailView: View {
    @EnvironmentObject var model: Model
    let row: Row
    @AppStorage("detailTab") private var tab = 0
    @State private var logText = ""

    var report: ServiceReport { row.report }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $tab) {
                    Text("Checks").tag(0)
                    Text("Logs").tag(1)
                    Text("launchd log").tag(2)
                    Text("Plist").tag(3)
                    Text("launchctl").tag(4)
                    Text("Files").tag(5)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                if tab == 1 {
                    Button("Clear") { clearLog() }
                        .disabled(Ops(env: model.env).logPaths(report.service).isEmpty)
                        .help("Empty the log file(s) of this service. Cannot be undone")
                }
                // Every tab can be copied whole, as plain text.
                CopyButton(text: tabText, title: "Copy all")
                Spacer()
                Button("Sync") { model.previewSync(only: [row.id]) }
                Button { model.control(.start, row.id) } label: { Label("Start", systemImage: "play.fill") }
                    .disabled(report.job.running).help("Start through launchd, in the job's real environment (loads it first if it was stopped)")
                Button { model.control(.stop, row.id) } label: { Label("Stop", systemImage: "stop.fill") }
                    .disabled(!report.job.loaded).help("Unload until Start, Sync or the next login. To keep it off, use the On switch")
                Button { model.control(.restart, row.id) } label: { Label("Restart", systemImage: "arrow.counterclockwise") }
                    .disabled(!report.job.loaded).help("Kill the running instance and start a fresh one")
            }.padding(8)
            Divider()
            switch tab {
            case 0: checks
            case 3: mono((try? PlistGenerator.generate(report.service, env: model.env)) ?? "")
            case 4: mono(report.job.loaded ? report.job.raw : "Not loaded in \(model.env.domainTarget(report.service.domain))")
            case 5: files
            default: mono(logText.isEmpty ? "(empty)" : logText, scrollToEnd: true)
            }
        }
        .task(id: "\(row.id)-\(tab)") {
            guard tab == 1 || tab == 2 else { return }
            logText = ""
            while !Task.isCancelled {
                let env = model.env, service = report.service, which = tab
                let text = await Task.detached { DetailView.loadLog(env: env, service: service, tab: which) }.value
                if text != logText { logText = text }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// The content of the current tab as plain text, for the Copy button.
    var tabText: String {
        switch tab {
        case 0:
            // One "label: value" per line. A message which
            // spans several lines is joined into one, so every entry stays a single line.
            // Problems carry their status in front of the value (WARN / FAIL), fine ones nothing.
            var entries = [
                "service: \(report.label)",
                "type: \(report.service.kindTitle)",
                "domain: \(report.service.domain.rawValue)",
                "enabled: \(report.service.enabled ? "yes" : "no")",
                "plist: \(report.sync.title)",
                "health: \(report.health ?? "-")",
                "state: \(report.stateSummary)",
            ]
            for c in report.checks {
                let message = c.message.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                let status = c.level == .fail ? "FAIL: " : (c.level == .warn ? "WARN: " : "")
                entries.append("\(c.name): \(status)\(message)")
            }
            return entries.joined(separator: "\n") + "\n"
        case 3: return (try? PlistGenerator.generate(report.service, env: model.env)) ?? ""
        case 4: return report.job.loaded ? report.job.raw : "Not loaded in \(model.env.domainTarget(report.service.domain))"
        // label: absolute path, one file per line, in the order of the list
        case 5: return Ops(env: model.env).files(report.service).map { "\($0.title): \($0.path)" }.joined(separator: "\n") + "\n"
        default: return logText
        }
    }

    func clearLog() {
        do {
            try Ops(env: model.env).clearLogs(report.service)
            logText = ""
        } catch {
            model.errorMessage = "\(error)"
        }
    }

    nonisolated static func loadLog(env: Env, service: Service, tab: Int) -> String {
        let ops = Ops(env: env)
        if tab == 2 { return ops.launchdLog(label: service.label, lines: 300) }
        let paths = ops.logPaths(service)
        if paths.isEmpty { return "No StandardOutPath / StandardErrorPath in config: launchd discards this service's output.\nAdd them to see logs here." }
        return paths.map { p in (paths.count > 1 ? "── \(env.abbreviate(p))\n" : "") + Ops.stripANSI(Ops.tail(p, lines: 500)) }.joined(separator: "\n")
    }

    var files: some View {
        let command = report.service.openCommand
        return VStack(alignment: .leading, spacing: 0) {
            List(Ops(env: model.env).files(report.service), id: \.title) { f in
                let exists = FileManager.default.fileExists(atPath: f.path)
                HStack(spacing: 8) {
                    Text(f.title).font(.callout.weight(.medium)).frame(width: 120, alignment: .leading)
                    Text(model.env.abbreviate(f.path)).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(exists ? .primary : .secondary).textSelection(.enabled)
                    if !exists { Text("not created yet").font(.caption).foregroundStyle(.orange) }
                    Spacer()
                    // Absolute path (not the abbreviated ~/ form shown in the row): ready to paste anywhere.
                    CopyButton(text: f.path)
                    Button("Open") { model.open(f.path, label: row.id) }.disabled(!exists)
                    Button("Open in Finder") { model.reveal(f.path) }
                }
            }
            Divider()
            Text(command.map { "Open runs this service's open command, for every file above:\n\($0)" }
                 ?? "Open uses the default app of macOS. To open in your editor, in the project of this service: Edit → Advanced → Open command.")
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(5).padding(8).textSelection(.enabled)
        }
    }

    var checks: some View {
        List(Array(report.checks.enumerated()), id: \.offset) { _, c in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: c.level.symbol).foregroundStyle(c.level.color)
                Text(c.name).font(.callout.weight(.medium)).frame(width: 90, alignment: .leading)
                Text(c.message).font(.callout).textSelection(.enabled)
            }
        }
    }

    func mono(_ text: String, scrollToEnd: Bool = false) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: text) { _ in if scrollToEnd { proxy.scrollTo("end") } }
            .onAppear { if scrollToEnd { proxy.scrollTo("end") } }
        }
    }
}

/// "Copy" which confirms: a small "Copied" bubble pops up above the button and goes away by
/// itself. Without it nothing on screen says the click did anything.
struct CopyButton: View {
    let text: String
    var title = "Copy"
    @State private var copied = false
    @State private var hide: DispatchWorkItem?

    var body: some View {
        Button(title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            // a second click restarts the countdown instead of closing the bubble early
            hide?.cancel()
            let work = DispatchWorkItem { copied = false }
            hide = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
        }
        .popover(isPresented: $copied, arrowEdge: .top) {
            Label("Copied", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                .font(.callout).padding(.horizontal, 10).padding(.vertical, 6)
        }
    }
}

/// Makes the window remember its size and position between launches. AppKit does the saving
/// (UserDefaults, on every move and resize) once the window has an autosave name, which a
/// SwiftUI scene does not give it.
struct WindowFrameSaver: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // the view has no window yet while it is being created
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.setFrameUsingName(name)
            window.setFrameAutosaveName(name)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
