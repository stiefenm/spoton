//! D-08 (98-09): the fork commit the helper was built against, read from `Cargo.lock`.
//!
//! Pure and shared: `build.rs` includes this file with `#[path]` to export `SPOTON_FORK_REV`
//! at build time, and the unit tests below run it against lock text. No I/O, no network.

/// The first seven characters of the commit hash in the `librespot-core` git source line of a
/// `Cargo.lock`, or `unknown` when the lock does not hold exactly one such package, its source is
/// a path or registry source, or the source has no 40-hex `#<sha>`.
pub fn parse(lock: &str) -> String {
    const UNKNOWN: &str = "unknown";
    let mut in_package = false;
    let mut in_core = false;
    // one entry per librespot-core package: its source line, if it has one
    let mut cores: Vec<Option<&str>> = Vec::new();
    for line in lock.lines() {
        let line = line.trim_end();
        if line.starts_with('[') {
            // any other table (`[[patch.unused]]`, `[metadata]`) is not a package
            in_package = line == "[[package]]";
            in_core = false;
        } else if !in_package {
            continue;
        } else if let Some(name) = line.strip_prefix("name = ") {
            in_core = name == "\"librespot-core\"";
            if in_core {
                cores.push(None);
            }
        } else if in_core {
            if let Some(src) = line.strip_prefix("source = \"") {
                if let Some(entry) = cores.last_mut() {
                    *entry = Some(src.trim_end_matches('"'));
                }
            }
        }
    }
    let [Some(src)] = cores.as_slice() else {
        return UNKNOWN.to_string();
    };
    if !src.starts_with("git+") {
        return UNKNOWN.to_string();
    }
    match src.rsplit_once('#') {
        Some((_, sha)) if sha.len() == 40 && sha.bytes().all(|b| b.is_ascii_hexdigit()) => sha[..7].to_string(),
        _ => UNKNOWN.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::parse;

    const SHA: &str = "6861a4d083a9ce9e6bced3227f80377b5d90cd80";

    fn lock_with_core(source: &str) -> String {
        format!(
            "[[package]]\nname = \"librespot-audio\"\nversion = \"0.8.0\"\nsource = \"git+https://github.com/stiefenm/librespot?branch=spoton%2Frebase-2026-11#aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\n\n\
             [[package]]\nname = \"librespot-core\"\nversion = \"0.8.0\"\nsource = \"{source}\"\ndependencies = [\n \"aes\",\n]\n"
        )
    }

    #[test]
    fn git_source_gives_the_first_seven() {
        let lock = lock_with_core(&format!(
            "git+https://github.com/stiefenm/librespot?branch=spoton%2Frebase-2026-11#{SHA}"
        ));
        assert_eq!(parse(&lock), "6861a4d");
    }

    #[test]
    fn only_the_core_package_counts() {
        // the librespot-audio block above carries another sha; it must not leak into the answer
        let lock = lock_with_core(&format!("git+https://github.com/x/y#{SHA}"));
        assert_eq!(parse(&lock), "6861a4d");
    }

    #[test]
    fn lock_without_core_is_unknown() {
        assert_eq!(parse("[[package]]\nname = \"serde\"\nversion = \"1.0.0\"\n"), "unknown");
        assert_eq!(parse(""), "unknown");
    }

    #[test]
    fn path_or_registry_source_is_unknown() {
        assert_eq!(parse(&lock_with_core("registry+https://github.com/rust-lang/crates.io-index")), "unknown");
        let no_source = "[[package]]\nname = \"librespot-core\"\nversion = \"0.8.0\"\n";
        assert_eq!(parse(no_source), "unknown");
    }

    #[test]
    fn a_malformed_sha_is_unknown() {
        assert_eq!(parse(&lock_with_core("git+https://github.com/x/y#nothex")), "unknown");
        assert_eq!(parse(&lock_with_core("git+https://github.com/x/y#6861a4d")), "unknown");
        assert_eq!(parse(&lock_with_core("git+https://github.com/x/y")), "unknown");
    }

    #[test]
    fn core_block_is_not_confused_with_a_longer_name() {
        let lock = format!(
            "[[package]]\nname = \"librespot-core-extra\"\nversion = \"0.1.0\"\nsource = \"git+https://x/y#{SHA}\"\n"
        );
        assert_eq!(parse(&lock), "unknown");
    }

    /// 98-11 (A1-IN-2): `[[patch.unused]]` is not a package; a path-sourced core stays unknown.
    #[test]
    fn a_patch_unused_block_is_not_the_package() {
        let lock = format!(
            "[[package]]\nname = \"librespot-core\"\nversion = \"0.8.0\"\n\n\
             [[patch.unused]]\nname = \"librespot-core\"\nversion = \"0.8.0\"\nsource = \"git+https://x/y#{SHA}\"\n"
        );
        assert_eq!(parse(&lock), "unknown");
    }

    /// 98-11 (A1-IN-2): with two librespot-core packages the lock does not say which one the
    /// helper links.
    #[test]
    fn two_core_packages_are_unknown() {
        let two = lock_with_core(&format!("git+https://github.com/x/y#{SHA}"))
            + "\n[[package]]\nname = \"librespot-core\"\nversion = \"0.9.0\"\nsource = \"git+https://x/z#bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"\n";
        assert_eq!(parse(&two), "unknown");
    }

    #[test]
    fn build_script_exports_the_rev_and_reruns_on_lock_change() {
        let src = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/build.rs"))
            .expect("build.rs exists next to Cargo.toml");
        assert!(src.contains("cargo:rustc-env=SPOTON_FORK_REV="), "exports the rev");
        assert!(src.contains("cargo:rerun-if-changed=Cargo.lock"), "reruns when the lock moves");
        assert!(src.contains("#[path = \"src/fork_rev.rs\"]"), "shares the parser with the unit tests");
    }
}
