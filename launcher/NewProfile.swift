// The new-profile form of “Claude Profiles.app”, without the view: what it asks for and the
// `claude-profile add` call it makes. Foundation only, so launcher/tests can run it without a
// window (see .github/workflows/ci.yml).

import Foundation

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
