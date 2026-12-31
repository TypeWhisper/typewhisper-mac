// SPDX-License-Identifier: GPL-3.0-or-later
//! What needs no models. The tests of the TinyASR plugin cover the recognition.

use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};

/// The greeting, `expected` more lines the helper answers with, and its exit status.
fn run(input: &[u8], expected: usize) -> (Vec<String>, i32) {
    let mut helper = Command::new(env!("CARGO_BIN_EXE_tinyasr-helper"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut stdin = helper.stdin.take().unwrap();
    let mut lines = BufReader::new(helper.stdout.take().unwrap()).lines();
    let mut answers = vec![lines.next().unwrap().unwrap()];
    stdin.write_all(input).unwrap();
    answers.extend(lines.by_ref().take(expected).map(Result::unwrap));
    drop(stdin);
    (answers, helper.wait().unwrap().code().unwrap())
}

#[test]
fn greets_and_ends_with_its_input() {
    let (answers, status) = run(b"", 0);
    assert!(answers[0].contains("\"protocol\":1"));
    assert_eq!(status, 0);
}

#[test]
fn answers_failures_and_goes_on() {
    let (mut answers, status) = run(concat!(
        "{\"op\":\"open\",\"id\":1,\"model\":9,\"language\":\"de\",\"mode\":\"live\"}\n",
        "{\"op\":\"push\",\"id\":2,\"session\":1,\"samples\":2}\n\0\0\0\0\0\0\0\0",
        "{\"op\":\"load\",\"id\":3,\"model\":\"/nonexistent\",\"vad\":\"/nonexistent\",\"threads\":1}\n",
    ).as_bytes(), 3);
    answers[1..].sort();
    assert!(answers[1].starts_with("{\"id\":1,\"error\":{\"code\":\"handle\""));
    assert!(answers[2].starts_with("{\"id\":2,\"error\":{\"code\":\"handle\""));
    assert!(answers[3].starts_with("{\"id\":3,\"error\":{\"code\":\"load\""));
    assert_eq!(status, 0);
}

#[test]
fn refuses_what_is_not_a_request() {
    assert_eq!(run(b"hello\n", 0).1, 2);
    assert_eq!(
        run(
            b"{\"op\":\"push\",\"id\":1,\"session\":1,\"samples\":99999999}\n",
            0
        )
        .1,
        2
    );
}
