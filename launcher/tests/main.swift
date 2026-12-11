// Tests of the launcher's new-profile logic, without a window:
//   swiftc launcher/NewProfile.swift launcher/tests/main.swift -o new-profile-tests && ./new-profile-tests
// The argument lists must stay what tests/cli.rs (launcher_creates_profiles_through_add) runs
// against the real CLI.

import Foundation

var failures = 0

func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        print("FAIL line \(line): \(message)")
        failures += 1
    }
}

func expect(_ actual: [String], _ expected: [String], line: Int = #line) {
    check(actual == expected, "\(actual) != \(expected)", line: line)
}

var p = NewProfile()
p.name = "Personal"
p.removeSubscriptionVariables = true
p.bg = "#4c9aff"
p.fg = "#000000"

// ~/.claude is a symlink or the first profile is created: nothing else to decide.
for state in ["symlink", "missing"] {
    expect(
        p.arguments(claudeDir: state, hasProfiles: false),
        ["add", "Personal", "--forbid-env-template", "subscription",
         "--badge-bg", "#4c9aff", "--badge-fg", "#000000", "--yes"])
}
check(p.id == "personal", "the ID is lowercase")

// A real ~/.claude: adopt it or keep it.
expect(Array(p.arguments(claudeDir: "real", hasProfiles: false).suffix(2)), ["--adopt", "--yes"])
p.existingDir = .keep
expect(Array(p.arguments(claudeDir: "real", hasProfiles: true).suffix(2)), ["--new", "--yes"])

// The symlink is missing while profiles exist: it points to the new profile or the chosen one.
p.removeSubscriptionVariables = false
let missing = p.arguments(claudeDir: "missing", hasProfiles: true)
check(missing.contains("none"), "template none: \(missing)")
expect(Array(missing.suffix(3)), ["--link-target", "personal", "--yes"])
p.linkTarget = "acme"
expect(Array(p.arguments(claudeDir: "missing", hasProfiles: true).suffix(3)), ["--link-target", "acme", "--yes"])
// A symlink that exists stays untouched.
check(!p.arguments(claudeDir: "symlink", hasProfiles: true).contains("--link-target"), "no link target")

// Names as the CLI accepts them.
for (name, valid) in [("acme", true), ("Team-2", true), ("", false), ("no spaces", false),
                      ("ümlaut", false), ("a_b", false), ("a.b", false)] {
    var q = NewProfile()
    q.name = name
    check(q.isValidName == valid, "\(name.debugDescription) valid: \(valid)")
}

if failures > 0 {
    print("\(failures) failure(s)")
    exit(1)
}
print("new-profile tests passed")
