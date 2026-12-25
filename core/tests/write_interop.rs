//! What paw writes, read by the tools `pass` users have: GnuPG decrypts
//! it, and git shows one entry per commit in pass's words. Every key is
//! generated for the test in a throwaway GnuPG home.

#![cfg(feature = "sim")]

mod support;

use paw_core::files::content_id;
use paw_core::entry::EntryDoc;
use paw_core::recipients::{Recipient, entry_recipients};
use paw_core::write::Draft;
use pgp::composed::{Deserializable, SignedPublicKey};
use pgp::packet::{PubKeyInner, PublicKey};
use pgp::types::KeyDetails;
use support::gpg::Gpg;
use support::{Store, git, new_entry, store_with};

/// Pins the encryption subkey of `gpg`'s key `who`, as setup pins the
/// card's key, and binds each of `lines` to it, as setup's test decrypt
/// binds a line.
fn pin(store: &Store, gpg: &Gpg, who: &str, lines: &[&str]) {
    let certificate = SignedPublicKey::from_bytes(&gpg.run(&["--export", who], b"").stdout[..]).unwrap();
    let subkey = &certificate.public_subkeys[0].key;
    let key = PubKeyInner::new(subkey.version(), subkey.algorithm(), subkey.created_at(), None, subkey.public_params().clone())
        .and_then(PublicKey::from_inner)
        .unwrap();
    let fingerprint = store.pin(&key);
    for line in lines {
        support::bind_recipient(&store.state, line, fingerprint.as_str());
    }
}

/// What `gpg` decrypts `ciphertext` to, and its status lines.
fn decrypt(gpg: &Gpg, ciphertext: &[u8]) -> (String, String) {
    let output = gpg.run(&["--status-fd", "2", "--decrypt"], ciphertext);
    (String::from_utf8(output.stdout).unwrap(), output.stderr)
}

fn key_id(fingerprint: &str) -> Recipient {
    Recipient::KeyId { id: fingerprint[24..].to_owned() }
}

#[test]
fn an_entry_saved_by_paw_decrypts_with_gpg_and_reads_as_pass_would() {
    let gpg = Gpg::new();
    let primary = gpg.generate("Alice <alice@example.com>");
    let store = store_with(&format!("{primary}\n"), &[]);
    pin(&store, &gpg, &primary, &[&primary]);

    let mut draft = new_entry("Work", "github.com", "tidal-Quartz-88");
    draft.set_username("alice@example.com");
    draft.set_url("https://github.com/login");
    draft.set_notes("Recovery codes are in the blue notebook.");
    store.write().save(&draft).unwrap();

    let (text, status) = decrypt(&gpg, &store.file("Work/github.com"));
    assert_eq!(
        text,
        "tidal-Quartz-88\nlogin: alice@example.com\nurl: https://github.com/login\nRecovery codes are in the blue notebook.\n"
    );
    // What `pass show -c` copies: the first line.
    assert_eq!(text.lines().next(), Some("tidal-Quartz-88"));
    // SEIPD v1 (MDC) with AES-256 (algorithm 9), and no compression.
    assert!(status.contains("DECRYPTION_INFO 2 9"), "{status}");
    let packets = String::from_utf8(gpg.run(&["--list-packets"], &store.file("Work/github.com")).stdout).unwrap();
    assert!(!packets.contains("compressed packet"), "{packets}");
    // Encrypted to the encryption subkey, as `gpg -e -r <primary>` would.
    let subkey = gpg.encryption_fingerprint(&primary);
    assert_eq!(entry_recipients(&store.file("Work/github.com")).unwrap().keys, [key_id(&subkey)]);
}

#[test]
fn an_entry_for_two_recipients_decrypts_with_each_of_them() {
    let alice = Gpg::new();
    let bob = Gpg::new();
    let alice_fpr = alice.generate("Alice <alice@example.com>");
    let bob_fpr = bob.generate("Bob <bob@example.com>");
    // One line by fingerprint, one by address, as people write them.
    let store = store_with(&format!("{alice_fpr} # Alice's laptop\n<bob@example.com>\n"), &[]);
    pin(&store, &alice, &alice_fpr, &[&alice_fpr]);
    pin(&store, &bob, &bob_fpr, &["<bob@example.com>"]);

    store.write().save(&new_entry("", "shared", "for both of us")).unwrap();

    let ciphertext = store.file("shared");
    assert_eq!(decrypt(&alice, &ciphertext).0, "for both of us\n");
    assert_eq!(decrypt(&bob, &ciphertext).0, "for both of us\n");
    assert_eq!(
        entry_recipients(&ciphertext).unwrap().keys,
        [key_id(&alice.encryption_fingerprint(&alice_fpr)), key_id(&bob.encryption_fingerprint(&bob_fpr))]
    );
}

#[test]
fn an_entry_written_by_gpg_and_edited_by_paw_differs_only_in_the_edited_line() {
    let gpg = Gpg::new();
    let primary = gpg.generate("Alice <alice@example.com>");
    let store = store_with(&format!("{primary}\n"), &[]);
    pin(&store, &gpg, &primary, &[&primary]);
    // As `pass insert -m` on another machine might leave it: CRLF, odd
    // spacing, a one-time-code line, no final newline.
    let original = "Old-Pass\r\nUser:   alice\r\notpauth://totp/x?secret=JBSWY3DPEHPK3PXP\r\n# keep me\r\n\
                    security answer:\tBiscuit\r\nlast line without newline";
    std::fs::create_dir_all(store.repo.join("Bank")).unwrap();
    std::fs::write(store.repo.join("Bank/acme.gpg"), gpg.encrypt(&[&primary], &["--compress-algo=none", "--no-encrypt-to"], original.as_bytes())).unwrap();
    git(&store.repo, &["add", "Bank/acme.gpg"]);
    git(&store.repo, &["commit", "--quiet", "-m", "Add given password for Bank/acme to store."]);

    let ciphertext = store.file("Bank/acme");
    let opened = EntryDoc::parse(decrypt(&gpg, &ciphertext).0.into_bytes()).unwrap();
    let mut draft = Draft::edit("Bank/acme", opened, content_id(&ciphertext));
    draft.set_field("security answer", "Rex");
    store.write().save(&draft).unwrap();

    let edited = decrypt(&gpg, &store.file("Bank/acme")).0;
    let before: Vec<&str> = original.split_inclusive('\n').collect();
    let after: Vec<&str> = edited.split_inclusive('\n').collect();
    assert_eq!(before.len(), after.len());
    let differing: Vec<(&&str, &&str)> = before.iter().zip(&after).filter(|(a, b)| a != b).collect();
    assert_eq!(differing, [(&"security answer:\tBiscuit\r\n", &"security answer:\tRex\r\n")]);
}
