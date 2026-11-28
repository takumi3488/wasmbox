//! WASI Preview 1 fixture for wasmbox integration tests.
//! Usage: fixture <command> [args...]
use std::io::Write;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = args.first().map(String::as_str).unwrap_or("hello");
    match command {
        "hello" => println!("hello from wasm"),
        "args" => println!("{}", args[1..].join(",")),
        "env" => println!("{}", std::env::var(&args[1]).unwrap_or_default()),
        "stderr" => eprintln!("{}", args[1]),
        "exit" => std::process::exit(args[1].parse().unwrap()),
        "read" => match std::fs::read_to_string(&args[1]) {
            Ok(text) => print!("{text}"),
            Err(error) => fail(&error),
        },
        "write" => match std::fs::write(&args[1], &args[2]) {
            Ok(()) => println!("written"),
            Err(error) => fail(&error),
        },
        "spin" => {
            println!("spinning");
            std::io::stdout().flush().unwrap();
            loop {
                std::hint::black_box(());
            }
        }
        _ => std::process::exit(64),
    }
}

fn fail(error: &std::io::Error) -> ! {
    eprintln!("{error}");
    std::process::exit(3)
}
