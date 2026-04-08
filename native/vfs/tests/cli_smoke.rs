use std::process::Command;

#[test]
fn healthcheck_exits_successfully() {
    let output = Command::new(env!("CARGO_BIN_EXE_prehen-vfs"))
        .arg("healthcheck")
        .output()
        .expect("spawn prehen-vfs");

    assert!(output.status.success());
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "ok");
}
