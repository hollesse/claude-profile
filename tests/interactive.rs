//! Interactive prompts, driven through a pseudo terminal against a temporary HOME –
//! the real ~/.claude is never touched.
//!
//! Every step waits for the prompt before it answers, so keys never arrive before the prompt
//! has switched the terminal to raw mode. The output is read byte by byte, so assertions avoid
//! non-ASCII characters.

use rexpect::session::{spawn_command, PtySession};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::Command;
use tempfile::TempDir;

const FAKE_CLAUDE: &str = "#!/bin/sh\necho \"PROFILE=$CLAUDE_PROFILE\"\necho \"ARGS=$*\"\n";

const ENTER: &str = "\r";
const DOWN: &str = "\x1b[B";
const UP: &str = "\x1b[A";

struct Env {
    _tmp: TempDir,
    home: PathBuf,
    bin: PathBuf,
}

impl Env {
    fn new() -> Self {
        let tmp = TempDir::new().unwrap();
        let home = tmp.path().join("home");
        let bin = tmp.path().join("bin");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(&bin).unwrap();
        let claude = bin.join("claude");
        fs::write(&claude, FAKE_CLAUDE).unwrap();
        fs::set_permissions(&claude, fs::Permissions::from_mode(0o755)).unwrap();
        Env { _tmp: tmp, home, bin }
    }

    fn cmd(&self, args: &[&str]) -> Command {
        let mut c = Command::new(env!("CARGO_BIN_EXE_claude-profile"));
        c.env_clear()
            .env("HOME", &self.home)
            .env("PATH", format!("{}:/usr/bin:/bin", self.bin.display()))
            .env("TERM", "xterm-256color")
            .current_dir(&self.home)
            .args(args);
        // Where coverage data goes (`cargo llvm-cov`), which `env_clear` would drop.
        if let Some(v) = std::env::var_os("LLVM_PROFILE_FILE") {
            c.env("LLVM_PROFILE_FILE", v);
        }
        c
    }

    /// Without a terminal, for the setup of a test.
    fn ok(&self, args: &[&str]) {
        let out = self.cmd(args).stdin(std::process::Stdio::null()).output().unwrap();
        assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
    }

    /// In a pseudo terminal.
    fn spawn(&self, args: &[&str]) -> PtySession {
        spawn_command(self.cmd(args), Some(15_000)).unwrap()
    }

    fn with_two_profiles() -> Self {
        let e = Env::new();
        e.ok(&["add", "subscription", "--forbid-env-template", "subscription", "--yes"]);
        e.ok(&["add", "vertex", "--link-target", "vertex", "--yes"]);
        e
    }

    fn registry(&self) -> serde_json::Value {
        let s = fs::read_to_string(self.home.join(".config/claude-profiles/profiles.json")).unwrap();
        serde_json::from_str(&s).unwrap()
    }

    fn link_target(&self) -> PathBuf {
        fs::read_link(self.home.join(".claude")).unwrap()
    }
}

/// Waits for `prompt`, then sends `keys`.
fn answer(p: &mut PtySession, prompt: &str, keys: &str) {
    p.exp_string(prompt)
        .unwrap_or_else(|e| panic!("waiting for {prompt:?}: {e}"));
    p.send(keys).unwrap();
    p.flush().unwrap();
}

/// Waits for the end of the output and returns it.
fn finish(mut p: PtySession) -> String {
    p.exp_eof().unwrap()
}

#[test]
fn add_asks_for_name_template_colors_and_confirmation() {
    let e = Env::new();
    let mut p = e.spawn(&["add"]);
    answer(&mut p, "Profile name", &format!("Acme{ENTER}"));
    answer(&mut p, "removed on start?", ENTER); // default for a non-subscription name: none
    // Up from the first suggestion wraps to the last entry: custom values.
    answer(&mut p, "Badge color", &format!("{UP}{ENTER}"));
    answer(&mut p, "Background color", &format!("nope{ENTER}"));
    // An invalid value is rejected and asked again.
    answer(&mut p, "Background color", &format!("#123456{ENTER}"));
    answer(&mut p, "Text color", ENTER); // the suggested text color
    answer(&mut p, "Run the plan?", "y");
    let out = finish(p);
    assert!(out.contains("Profile `Acme` set up"), "{out}");

    let reg = e.registry();
    let acme = &reg["profiles"]["acme"];
    assert_eq!(acme["name"], "Acme");
    assert_eq!(acme["badge"]["bg"], "#123456");
    assert_eq!(acme["badge"]["fg"], "#ffffff");
    assert_eq!(acme["forbid_env"], serde_json::json!([]));
    assert!(e.link_target().ends_with(".claude-acme"));
}

#[test]
fn add_offers_to_adopt_a_real_claude_dir() {
    let e = Env::new();
    fs::create_dir_all(e.home.join(".claude")).unwrap();
    fs::write(e.home.join(".claude/settings.json"), "{}").unwrap();
    let mut p = e.spawn(&["add", "subscription"]);
    answer(&mut p, "~/.claude is a real directory", ENTER); // adopt
    answer(&mut p, "removed on start?", ENTER); // subscription template
    answer(&mut p, "Badge color", ENTER);
    answer(&mut p, "Run the plan?", "y");
    finish(p);

    assert!(e.link_target().ends_with(".claude-subscription"));
    assert!(e.home.join(".claude-subscription/settings.json").is_file());
    let forbid = e.registry()["profiles"]["subscription"]["forbid_env"].clone();
    assert!(forbid.as_array().unwrap().iter().any(|v| v == "OTEL_*"), "{forbid}");
}

#[test]
fn add_can_create_a_new_profile_next_to_a_real_claude_dir() {
    let e = Env::new();
    fs::create_dir_all(e.home.join(".claude")).unwrap();
    let mut p = e.spawn(&["add", "vertex"]);
    answer(&mut p, "~/.claude is a real directory", &format!("{DOWN}{ENTER}")); // new profile
    answer(&mut p, "removed on start?", ENTER);
    answer(&mut p, "Badge color", ENTER);
    // Nothing to confirm: only a new directory and the registry entry.
    let out = finish(p);
    assert!(out.contains("stays a real directory"), "{out}");
    assert!(e.home.join(".claude").is_dir());
    assert!(e.home.join(".claude-vertex").is_dir());
}

#[test]
fn add_asks_where_the_symlink_should_point() {
    let e = Env::with_two_profiles();
    let mut p = e.spawn(&["add", "acme"]);
    // Entries: leave unchanged, subscription, vertex, acme.
    answer(&mut p, "Symlink ~/.claude", &format!("{DOWN}{DOWN}{DOWN}{ENTER}"));
    answer(&mut p, "removed on start?", ENTER);
    answer(&mut p, "Badge color", ENTER);
    answer(&mut p, "Run the plan?", "y");
    finish(p);
    assert!(e.link_target().ends_with(".claude-acme"));
}

#[test]
fn add_asks_for_the_symlink_when_it_is_missing() {
    let e = Env::with_two_profiles();
    fs::remove_file(e.home.join(".claude")).unwrap();
    let mut p = e.spawn(&["add", "acme"]);
    // Candidates: subscription, vertex, acme – the new profile is preselected.
    answer(&mut p, "Which profile should the symlink ~/.claude point to?", &format!("{UP}{ENTER}"));
    answer(&mut p, "removed on start?", ENTER);
    answer(&mut p, "Badge color", ENTER);
    answer(&mut p, "Run the plan?", "y");
    finish(p);
    assert!(e.link_target().ends_with(".claude-vertex"));
}

#[test]
fn declining_the_plan_changes_nothing() {
    let e = Env::new();
    let mut p = e.spawn(&["add", "acme"]);
    answer(&mut p, "removed on start?", ENTER);
    answer(&mut p, "Badge color", ENTER);
    answer(&mut p, "Run the plan?", "n");
    let out = finish(p);
    assert!(out.contains("Aborted"), "{out}");
    assert!(!e.home.join(".claude-acme").exists());
    assert!(!e.home.join(".config/claude-profiles/profiles.json").exists());
}

#[test]
fn run_lets_you_pick_the_profile() {
    let e = Env::with_two_profiles();
    let mut p = e.spawn(&["run", "--", "--flag"]);
    answer(&mut p, "Claude profile", &format!("{DOWN}{ENTER}"));
    let out = finish(p);
    assert!(out.contains("PROFILE=vertex"), "{out}");
    assert!(out.contains("ARGS=--flag"), "{out}");
}

#[test]
fn aborting_the_picker_starts_nothing() {
    let e = Env::with_two_profiles();
    let mut p = e.spawn(&["run", "--"]);
    answer(&mut p, "Claude profile", "q");
    let out = finish(p);
    assert!(out.contains("aborted"), "{out}");
    assert!(!out.contains("PROFILE="), "{out}");
}

#[test]
fn confirmations_can_be_declined_and_accepted() {
    let e = Env::with_two_profiles();
    let bashrc = e.home.join(".bashrc");

    let mut p = e.spawn(&["replace-claude-command", "--shell", "bash"]);
    answer(&mut p, "Apply?", "n");
    assert!(finish(p).contains("Aborted"));
    assert!(!bashrc.exists());

    let mut p = e.spawn(&["replace-claude-command", "--shell", "bash"]);
    answer(&mut p, "Apply?", "y");
    finish(p);
    assert!(fs::read_to_string(&bashrc).unwrap().contains("claude-profile run"));

    let mut p = e.spawn(&["default", "subscription"]);
    answer(&mut p, "Proceed?", "n");
    finish(p);
    assert!(e.link_target().ends_with(".claude-vertex"));

    let mut p = e.spawn(&["default", "subscription"]);
    answer(&mut p, "Proceed?", "y");
    finish(p);
    assert!(e.link_target().ends_with(".claude-subscription"));
}

#[test]
fn set_offers_direnv_allow() {
    let e = Env::with_two_profiles();
    let marker = e.home.join("direnv-allowed");
    let direnv = e.bin.join("direnv");
    fs::write(&direnv, format!("#!/bin/sh\necho \"$1 $PWD\" > '{}'\n", marker.display())).unwrap();
    fs::set_permissions(&direnv, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(e.home.join(".zshrc"), "eval \"$(direnv hook zsh)\"\n").unwrap();

    let mut p = e.spawn(&["set", "vertex"]);
    answer(&mut p, "Run `direnv allow` for this folder?", "y");
    finish(p);
    let allowed = fs::read_to_string(&marker).unwrap();
    assert!(allowed.starts_with("allow "), "{allowed}");
}

#[test]
fn badge_without_options_offers_suggestions() {
    let e = Env::with_two_profiles();
    let before = e.registry()["profiles"]["vertex"]["badge"].clone();
    let mut p = e.spawn(&["badge", "vertex"]);
    answer(&mut p, "Badge color", &format!("{DOWN}{ENTER}"));
    finish(p);
    let after = e.registry()["profiles"]["vertex"]["badge"].clone();
    assert_ne!(before, after);
}

// macOS only: without a starter app, `desktop` asks whether to install one. The test takes
// "open without a starter app", so nothing is written to the real /Applications; without an
// installed Claude.app, `open` then fails with a clear message.
#[cfg(target_os = "macos")]
#[test]
fn desktop_offers_a_starter_app() {
    if std::path::Path::new("/Applications/Claude.app").exists() {
        eprintln!("skipped: /Applications/Claude.app is installed and would be started");
        return;
    }
    let e = Env::with_two_profiles();
    let mut p = e.spawn(&["desktop", "vertex"]);
    answer(&mut p, "No starter app is installed for `vertex`", &format!("{DOWN}{ENTER}"));
    let out = finish(p);
    assert!(out.contains("Claude Desktop could not be started"), "{out}");
}
