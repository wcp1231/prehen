fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("healthcheck") => println!("ok"),
        _ => {
            eprintln!("usage: prehen-vfs healthcheck");
            std::process::exit(1);
        }
    }
}
