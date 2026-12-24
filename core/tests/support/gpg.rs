//! GnuPG, as `pass` users have it.

use std::io::Write;
use std::process::{Command, Stdio};

/// A GnuPG home that exists for one test.
pub struct Gpg {
    home: tempfile::TempDir,
}

pub struct Output {
    pub stdout: Vec<u8>,
    pub stderr: String,
}

impl Gpg {
    pub fn new() -> Self {
        Self { home: tempfile::tempdir().unwrap() }
    }

    fn command(&self, program: &str) -> Command {
        let mut command = Command::new(program);
        command.env("GNUPGHOME", self.home.path()).env_remove("GPG_AGENT_INFO");
        command
    }

    pub fn run(&self, args: &[&str], input: &[u8]) -> Output {
        let mut child = self
            .command("gpg")
            .args(["--batch", "--no-tty", "--yes", "--trust-model", "always"])
            .args(["--pinentry-mode", "loopback", "--passphrase", ""])
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("gpg is installed (it is in the dev shell)");
        child.stdin.take().unwrap().write_all(input).unwrap();
        let output = child.wait_with_output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
        assert!(output.status.success(), "gpg {args:?} failed: {stderr}");
        Output { stdout: output.stdout, stderr }
    }

    /// A new key for `uid` (ed25519 primary, cv25519 encryption subkey).
    /// Returns the primary fingerprint.
    pub fn generate(&self, uid: &str) -> String {
        self.run(&["--quick-generate-key", uid, "future-default", "default", "never"], b"");
        self.fingerprints(uid).swap_remove(0)
    }

    /// Fingerprint of the encryption subkey of the key `who`: what a
    /// recipient packet names.
    pub fn encryption_fingerprint(&self, who: &str) -> String {
        self.fingerprints(who).swap_remove(1)
    }

    /// Every fingerprint of the key `who`: primary first, then subkeys.
    fn fingerprints(&self, who: &str) -> Vec<String> {
        let listing = self.run(&["--list-keys", "--with-colons", "--with-subkey-fingerprint", who], b"").stdout;
        let listing = String::from_utf8(listing).unwrap();
        listing.lines().filter(|l| l.starts_with("fpr:")).map(|l| l.split(':').nth(9).unwrap().to_owned()).collect()
    }

    pub fn encrypt(&self, recipients: &[&str], extra: &[&str], text: &[u8]) -> Vec<u8> {
        let mut args = vec!["--encrypt"];
        for recipient in recipients {
            args.extend(["--recipient", recipient]);
        }
        args.extend(extra);
        self.run(&args, text).stdout
    }
}

impl Drop for Gpg {
    fn drop(&mut self) {
        let _ = self.command("gpgconf").args(["--kill", "all"]).output();
    }
}
