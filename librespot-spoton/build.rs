// D-08 (98-09): export the fork commit the helper is built against, so the `effective settings:`
// start line can name it. Reads only this crate's own Cargo.lock: no network, no file written
// outside OUT_DIR, `unknown` on any parse or read failure. No build-dependency.
#[path = "src/fork_rev.rs"]
mod fork_rev;

fn main() {
    let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap_or_default();
    let lock = std::fs::read_to_string(std::path::Path::new(&manifest).join("Cargo.lock")).unwrap_or_default();
    println!("cargo:rustc-env=SPOTON_FORK_REV={}", fork_rev::parse(&lock));
    println!("cargo:rerun-if-changed=Cargo.lock");
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=src/fork_rev.rs");
}
