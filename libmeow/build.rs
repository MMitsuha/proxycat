use std::{env, fs, process::Command};

fn value(command: &mut Command) -> String {
    command
        .output()
        .ok()
        .filter(|output| output.status.success())
        .and_then(|out| String::from_utf8(out.stdout).ok())
        .map(|value| value.trim().into())
        .unwrap_or_else(|| "unknown".into())
}

fn main() {
    println!("cargo:rerun-if-changed=../meow-rs/Cargo.toml");
    let head = value(Command::new("git").args([
        "-C",
        "../meow-rs",
        "rev-parse",
        "--path-format=absolute",
        "--git-path",
        "HEAD",
    ]));
    if head != "unknown" {
        println!("cargo:rerun-if-changed={head}");
    }
    let revision = value(Command::new("git").args(["-C", "../meow-rs", "rev-parse", "HEAD"]));
    let version = fs::read_to_string("../meow-rs/Cargo.toml")
        .unwrap()
        .lines()
        .skip_while(|l| l.trim() != "[workspace.package]")
        .find_map(|s| s.strip_prefix("version = \""))
        .unwrap()
        .trim_end_matches('"')
        .to_owned();
    println!("cargo:rustc-env=MEOW_VERSION={version}");
    println!("cargo:rustc-env=MEOW_COMMIT={revision}");
    println!(
        "cargo:rustc-env=PC_RUSTC={}",
        value(Command::new(env::var_os("RUSTC").unwrap()).arg("-V"))
    );
    println!("cargo:rustc-env=PC_TARGET={}", env::var("TARGET").unwrap());
}
