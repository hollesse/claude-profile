// Window of “Claude Profiles.app”: shows the profiles with their icons and which starter app
// is already installed, installs missing ones and opens them, and creates new profiles.
//
// The app itself knows no profiles. It asks `claude-profile launcher-data` and calls
// `claude-profile add`, `claude-profile desktop-app` and `open` for everything else. build.rs compiles this file,
// the binary is embedded in claude-profile and written into the bundle by
// `claude-profile launcher`.

import AppKit
import SwiftUI

struct Profile: Decodable, Identifiable {
    /// Lowercase ID
    let id: String
    /// Display name
    let name: String
    /// PNG of the profile icon
    let icon: String
    /// Path of the installed starter app, if there is one
    let app: String?

    var isInstalled: Bool { app != nil }
}

/// A badge color the window suggests for a new profile.
struct BadgeColor: Decodable, Hashable {
    let label: String
    let bg: String
    let fg: String
}

struct Payload: Decodable {
    let profiles: [Profile]
    /// State of `~/.claude`: `symlink`, `real`, `missing` or `other`.
    let claude_dir: String?
    let colors: [BadgeColor]?
}

extension Color {
    /// `#rrggbb`
    init(hex: String) {
        let value = UInt64(hex.dropFirst(), radix: 16) ?? 0
        self.init(
            red: Double((value >> 16) & 0xff) / 255,
            green: Double((value >> 8) & 0xff) / 255,
            blue: Double(value & 0xff) / 255)
    }

    /// `#rrggbb` in sRGB.
    var hex: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .black
        let v = [c.redComponent, c.greenComponent, c.blueComponent]
            .map { Int(($0 * 255).rounded()).clamped(to: 0...255) }
        return String(format: "#%02x%02x%02x", v[0], v[1], v[2])
    }

    /// Black or white, whichever reads better on this background.
    var readableText: Color {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .black
        let luminance = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        return luminance > 0.5 ? .black : .white
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

struct ToolError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Tool {
    private static let environment = ProcessInfo.processInfo.environment

    /// Path of the claude-profile binary; `claude-profile launcher` writes it into the Info.plist.
    static let bin: String =
        environment["CLAUDE_PROFILE_BIN"]
        ?? Bundle.main.object(forInfoDictionaryKey: "ClaudeProfileBin") as? String
        ?? "/usr/local/bin/claude-profile"

    /// Folder for the starter apps: the one the launcher itself lives in.
    static let appsDir: String =
        environment["CLAUDE_PROFILE_APPS_DIR"]
        ?? Bundle.main.bundleURL.deletingLastPathComponent().path

    static func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw ToolError(message: "\(bin) cannot be started – recreate the launcher with `claude-profile launcher`.")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: errorData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolError(message: text.isEmpty ? "claude-profile failed." : text)
        }
        return data
    }
}

final class Model: ObservableObject {
    @Published var profiles: [Profile] = []
    @Published var claudeDir = "symlink"
    @Published var colors: [BadgeColor] = []
    @Published var error: String?
    /// ID of the profile whose starter app is being installed
    @Published var installing: String?
    @Published var isLoaded = false
    /// The form for a new profile is shown instead of the profiles.
    @Published var isCreating =
        ProcessInfo.processInfo.environment["CLAUDE_PROFILE_LAUNCHER_VIEW"] == "new-profile"
    @Published var isBusy = false

    func reload() {
        do {
            let data = try Tool.run(["launcher-data", "--dir", Tool.appsDir])
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            profiles = payload.profiles
            claudeDir = payload.claude_dir ?? "symlink"
            colors = payload.colors ?? []
        } catch {
            self.error = error.localizedDescription
        }
        isLoaded = true
    }

    /// Creates the profile with `claude-profile add` and, if asked, its starter app with
    /// `claude-profile desktop-app`. Errors are the messages of claude-profile itself.
    func create(id: String, arguments: [String], installApp: Bool) {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                _ = try Tool.run(arguments)
                if installApp {
                    _ = try Tool.run(["desktop-app", id, "--dir", Tool.appsDir])
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.reload()
                switch result {
                case .failure(let failure):
                    self.error = failure.localizedDescription
                case .success:
                    self.isCreating = false
                }
            }
        }
    }

    func install(_ profile: Profile, thenOpen: Bool) {
        guard installing == nil else { return }
        installing = profile.id
        error = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Tool.run(["desktop-app", profile.id, "--dir", Tool.appsDir]) }
            DispatchQueue.main.async {
                self.installing = nil
                switch result {
                case .failure(let failure):
                    self.error = failure.localizedDescription
                case .success:
                    self.reload()
                    let installed = self.profiles.first { $0.id == profile.id && $0.isInstalled }
                    if thenOpen, let installed {
                        self.open(installed)
                    }
                }
            }
        }
    }

    /// Opens the profile's starter app; if it is missing, it is installed first.
    func open(_ profile: Profile) {
        guard let app = profile.app else {
            install(profile, thenOpen: true)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", app]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            self.error = error.localizedDescription
            return
        }
        guard process.terminationStatus == 0 else {
            error = "\(app) cannot be opened."
            return
        }
        // The launcher has done its job and disappears from the Dock.
        NSApp.terminate(nil)
    }
}

struct Tile: View {
    let profile: Profile
    @ObservedObject var model: Model
    @State private var isHovering = false

    private var icon: NSImage {
        NSImage(contentsOfFile: profile.icon) ?? NSApp.applicationIconImage
    }

    private var isInstalling: Bool { model.installing == profile.id }

    var body: some View {
        VStack(spacing: 10) {
            Button {
                model.open(profile)
            } label: {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 116, height: 116)
                    .saturation(profile.isInstalled ? 1 : 0.35)
                    .opacity(profile.isInstalled ? 1 : 0.7)
                    .scaleEffect(isHovering ? 1.05 : 1)
                    .animation(.easeOut(duration: 0.12), value: isHovering)
            }
            .buttonStyle(.plain)
            .help(profile.isInstalled ? "Open \(profile.name)" : "Install and open \(profile.name)")

            Text(profile.name)
                .font(.headline)
                .lineLimit(1)

            if profile.isInstalled {
                Label("Installed", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Label("Not installed", systemImage: "arrow.down.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isInstalling {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: 46)
            } else if profile.isInstalled {
                Button("Open") { model.open(profile) }
                    .buttonStyle(.borderedProminent)
                    .frame(height: 46, alignment: .top)
            } else {
                VStack(spacing: 4) {
                    Button("Install & open") { model.open(profile) }
                        .buttonStyle(.borderedProminent)
                    Button("Install only") { model.install(profile, thenOpen: false) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                .frame(height: 46, alignment: .top)
            }
        }
        .padding(.vertical, 16)
        .frame(width: Layout.tileWidth)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(isHovering ? 0.09 : 0.045))
        )
        .onHover { isHovering = $0 }
        .disabled(model.installing != nil)
    }
}

/// What the form asks for; turned into the arguments of `claude-profile add`.
struct NewProfile {
    enum ExistingDir { case adopt, keep }

    var name = ""
    /// Remove the subscription template's variables (Vertex, gateway, telemetry) on start.
    var removeSubscriptionVariables = false
    var bg = "#4c9aff"
    var fg = "#000000"
    /// Only when `~/.claude` is a real directory.
    var existingDir = ExistingDir.adopt
    /// Only when the symlink `~/.claude` is missing and other profiles exist; empty: the new one.
    var linkTarget = ""

    var id: String { name.lowercased() }

    var isValidName: Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-"
        }
    }

    /// The call the form makes; `--yes` because the form is the confirmation.
    func arguments(claudeDir: String, hasProfiles: Bool) -> [String] {
        var args = [
            "add", name,
            "--forbid-env-template", removeSubscriptionVariables ? "subscription" : "none",
            "--badge-bg", bg, "--badge-fg", fg,
        ]
        if claudeDir == "real" {
            args.append(existingDir == .adopt ? "--adopt" : "--new")
        }
        if claudeDir == "missing" && hasProfiles {
            args += ["--link-target", linkTarget.isEmpty ? id : linkTarget]
        }
        args.append("--yes")
        return args
    }
}

struct NewProfileForm: View {
    @ObservedObject var model: Model
    @State private var request = NewProfile()
    @State private var templateTouched = false
    @State private var custom = Color(hex: "#4c9aff")
    @State private var isCustom = false
    @State private var installApp = true

    private var exists: Bool { model.profiles.contains { $0.id == request.id } }

    private var problem: String? {
        if request.name.isEmpty { return nil }
        if !request.isValidName { return "Only letters a–z, A–Z, digits and - are allowed." }
        if exists { return "A profile `\(request.id)` already exists." }
        return nil
    }

    private var canCreate: Bool {
        request.isValidName && !exists && model.claudeDir != "other" && !model.isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New profile")
                    .font(.title2.weight(.semibold))
                Text("Creates the profile with `claude-profile add` – as in the terminal.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 16) {
                GridRow {
                    Text("Name").gridColumnAlignment(.trailing)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Name", text: $request.name, prompt: Text("e.g. personal, vertex, acme"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .onChange(of: request.name) { name in
                                if !templateTouched {
                                    request.removeSubscriptionVariables = name.lowercased() == "subscription"
                                }
                            }
                        if let problem {
                            Text(problem).font(.caption).foregroundStyle(.red)
                        } else {
                            Text("Own folder ~/.claude-\(request.id.isEmpty ? "<name>" : request.id): settings, history, login.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                GridRow {
                    Text("On start, remove")
                    Picker("On start, remove", selection: Binding(
                        get: { request.removeSubscriptionVariables },
                        set: { request.removeSubscriptionVariables = $0; templateTouched = true }
                    )) {
                        Text("Vertex, gateway and telemetry variables").tag(true)
                        Text("Nothing (e.g. for Vertex)").tag(false)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }

                GridRow(alignment: .center) {
                    Text("Badge color")
                    HStack(spacing: 8) {
                        ForEach(model.colors, id: \.self) { color in
                            Button {
                                isCustom = false
                                request.bg = color.bg
                                request.fg = color.fg
                            } label: {
                                Circle()
                                    .fill(Color(hex: color.bg))
                                    .frame(width: 20, height: 20)
                                    .padding(3)
                                    .overlay(Circle().stroke(Color.primary, lineWidth:
                                        !isCustom && request.bg == color.bg ? 2 : 0))
                            }
                            .buttonStyle(.plain)
                            .help(color.label)
                        }
                        ColorPicker("Custom color", selection: $custom, supportsOpacity: false)
                            .labelsHidden()
                            .help("Custom color")
                            .onChange(of: custom) { value in
                                isCustom = true
                                request.bg = value.hex
                                request.fg = value.readableText == .black ? "#000000" : "#ffffff"
                            }
                    }
                }

                GridRow(alignment: .center) {
                    Text("Preview")
                    Text(" \(request.name.isEmpty ? "profile" : request.name) ")
                        .font(.system(.body, design: .monospaced).weight(.bold))
                        .foregroundStyle(Color(hex: request.fg))
                        .padding(.vertical, 2)
                        .background(Color(hex: request.bg), in: RoundedRectangle(cornerRadius: 4))
                }

                if model.claudeDir == "real" {
                    GridRow {
                        Text("Existing ~/.claude")
                        Picker("Existing ~/.claude", selection: $request.existingDir) {
                            Text("Adopt it as this profile").tag(NewProfile.ExistingDir.adopt)
                            Text("Keep it, start the profile empty").tag(NewProfile.ExistingDir.keep)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                    }
                } else if model.claudeDir == "missing" && !model.profiles.isEmpty {
                    GridRow {
                        Text("~/.claude points to")
                        Picker("~/.claude points to", selection: $request.linkTarget) {
                            Text("the new profile").tag("")
                            ForEach(model.profiles) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                } else if model.claudeDir == "other" {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Text("~/.claude is neither a folder nor a symlink – please resolve that first.")
                            .font(.callout).foregroundStyle(.red)
                    }
                }

                GridRow {
                    Text("Starter app")
                    Toggle("Install “Claude (\(request.name.isEmpty ? "…" : request.name)).app”", isOn: $installApp)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                if model.isBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") {
                    model.error = nil
                    model.isCreating = false
                }
                .keyboardShortcut(.cancelAction)
                .disabled(model.isBusy || model.profiles.isEmpty && !model.isLoaded)
                Button("Create") {
                    model.create(
                        id: request.id,
                        arguments: request.arguments(
                            claudeDir: model.claudeDir, hasProfiles: !model.profiles.isEmpty),
                        installApp: installApp)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canCreate)
            }
        }
        .onAppear {
            if let first = model.colors.first {
                request.bg = first.bg
                request.fg = first.fg
            }
        }
        .onChange(of: model.colors) { colors in
            if !isCustom, let first = colors.first {
                request.bg = first.bg
                request.fg = first.fg
            }
        }
    }
}

enum Layout {
    static let tileWidth: CGFloat = 190
    static let spacing: CGFloat = 14
    static let padding: CGFloat = 24
    static let maxColumns = 4

    static func width(for count: Int) -> CGFloat {
        let columns = CGFloat(min(max(count, 2), maxColumns))
        return columns * tileWidth + (columns - 1) * spacing + 2 * padding
    }
}

struct ContentView: View {
    @ObservedObject var model: Model

    private var columns: [GridItem] {
        let count = min(max(model.profiles.count, 1), Layout.maxColumns)
        return Array(repeating: GridItem(.fixed(Layout.tileWidth), spacing: Layout.spacing), count: count)
    }

    private var shownDir: String {
        (Tool.appsDir as NSString).abbreviatingWithTildeInPath
    }

    var body: some View {
        Group {
            if model.isCreating {
                NewProfileForm(model: model)
                    .padding(Layout.padding)
                    .frame(width: 560)
            } else {
                profileList
                    .padding(Layout.padding)
                    .frame(width: Layout.width(for: model.profiles.count))
            }
        }
        .overlay(alignment: .bottom) {
            if model.isCreating, let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, Layout.padding)
                    .padding(.bottom, 52)
            }
        }
    }

    private var newProfileButton: some View {
        Button {
            model.error = nil
            model.isCreating = true
        } label: {
            Label("New profile…", systemImage: "plus")
        }
        .disabled(model.installing != nil)
    }

    private var profileList: some View {
        VStack(spacing: 18) {
            VStack(spacing: 4) {
                Text("Open Claude Desktop")
                    .font(.title2.weight(.semibold))
                Text("Choose a profile. Starter apps live in \(shownDir).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if model.profiles.isEmpty && model.isLoaded && model.error == nil {
                Text("No profiles yet.")
                    .foregroundStyle(.secondary)
                    .padding(.top, 30)
            } else {
                LazyVGrid(columns: columns, spacing: Layout.spacing) {
                    ForEach(model.profiles) { profile in
                        Tile(profile: profile, model: model)
                    }
                }
            }

            if model.profiles.isEmpty {
                newProfileButton.buttonStyle(.borderedProminent)
            } else {
                newProfileButton.buttonStyle(.bordered)
            }

            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // For visual checks during development: save the window content as PNG and quit.
        // CLAUDE_PROFILE_LAUNCHER_VIEW=new-profile starts with the form for a new profile.
        if let path = ProcessInfo.processInfo.environment["CLAUDE_PROFILE_LAUNCHER_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                Self.snapshot(to: path)
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private static func snapshot(to path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView,
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path))
    }
}

@main
struct LauncherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup("Claude Profiles") {
            ContentView(model: model)
                .onAppear { model.reload() }
        }
        .windowResizability(.contentSize)
        .commands {
            // One window is enough; ⌘N creates a profile instead.
            CommandGroup(replacing: .newItem) {
                Button("New Profile…") {
                    model.error = nil
                    model.isCreating = true
                }
                .keyboardShortcut("n")
            }
        }
    }
}
