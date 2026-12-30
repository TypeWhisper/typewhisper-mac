// SPDX-License-Identifier: GPL-3.0-or-later
//! tinyasr in a process of its own. PROTOCOL.md describes what it reads and writes.
//!
//! The main thread only reads requests, so it notices the end of standard input at once, even while a recognition
//! runs. Every session and detector works on a thread of its own and answers in the order of its requests.

mod terms;

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::{self, BufRead, Read, Write};
use std::process::exit;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread;
use terms::Terms;
use tinyasr::{
    DEFAULT_BEAM, Event, Models, Options, SAMPLE_RATE, Session, Transcription, Word, lid,
};

const PROTOCOL: u32 = 1;
/// How strongly the recognition prefers the terms of a session, per token of the model.
const TERM_SCORE: f32 = 1.6;
/// Silence before a recording. Without it the model often finds no words at all when the speech starts abruptly.
const LEAD: [f32; SAMPLE_RATE as usize / 2] = [0.0; SAMPLE_RATE as usize / 2];
/// A live session without any words is recognized again with [`LEAD`], up to one minute.
const MAX_RETRY: usize = 60 * SAMPLE_RATE as usize;
/// Ten minutes of audio in one request.
const MAX_SAMPLES: usize = 600 * SAMPLE_RATE as usize;

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Request {
    Load {
        id: u64,
        model: String,
        vad: String,
        threads: usize,
    },
    LoadDetector {
        id: u64,
        model: String,
        vad: String,
        threads: usize,
    },
    Open {
        id: u64,
        model: u64,
        language: String,
        mode: Mode,
        #[serde(default)]
        terms: Vec<String>,
    },
    Push {
        id: u64,
        session: u64,
        samples: usize,
    },
    Finish {
        id: u64,
        session: u64,
    },
    Speech {
        id: u64,
        detector: u64,
        samples: usize,
    },
    Detect {
        id: u64,
        detector: u64,
        candidates: Vec<String>,
        samples: usize,
    },
    Close {
        handle: u64,
    },
}

#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "camelCase")]
enum Mode {
    Live,
    File,
}

#[derive(Serialize)]
struct Reply<T: Serialize> {
    id: u64,
    #[serde(flatten)]
    body: T,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
enum Body {
    Languages(Vec<String>),
    Opened(bool),
    Words(Vec<JsonWord>),
    Events(Vec<JsonEvent>),
    /// Seconds.
    Speech(f64),
    Detected(Option<Detected>),
    Error(Failure),
}

#[derive(Serialize)]
struct Detected {
    language: String,
    probability: f32,
}

#[derive(Serialize)]
struct Failure {
    code: &'static str,
    message: String,
}

#[derive(Serialize)]
struct JsonWord {
    text: String,
    start: f32,
    end: f32,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    join: bool,
}

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
enum JsonEvent {
    Commit {
        words: Vec<JsonWord>,
    },
    Replace {
        words: Vec<JsonWord>,
    },
    Partial {
        open: Vec<JsonWord>,
        tail: Vec<JsonWord>,
    },
}

enum Job {
    Push(u64, Vec<f32>),
    Finish(u64),
    Speech(u64, Vec<f32>),
    Detect(u64, Vec<String>, Vec<f32>),
}

#[derive(Clone)]
enum Object {
    Model(Arc<Models>),
    Session(Sender<Job>, Arc<AtomicBool>),
    Detector(Sender<Job>),
}

/// What the client opened, by the id of the request that opened it.
type Objects = Arc<Mutex<HashMap<u64, Object>>>;

fn main() {
    if std::env::args().nth(1).is_some_and(|a| a == "--version") {
        println!(
            "tinyasr-helper {} (protocol {PROTOCOL}, tinyasr library {})",
            env!("CARGO_PKG_VERSION"),
            tinyasr::version()
        );
        println!(
            "License: GNU GPL version 3 or later. There is no warranty, to the extent permitted by law."
        );
        return;
    }
    write_line(&serde_json::json!({
        "protocol": PROTOCOL, "helper": env!("CARGO_PKG_VERSION"), "library": tinyasr::version(),
    }));

    let objects = Objects::default();
    let mut input = io::stdin().lock();
    let mut line = Vec::new();
    loop {
        line.clear();
        match input.read_until(b'\n', &mut line) {
            Ok(n) if n > 0 && line.ends_with(b"\n") => {}
            _ => exit(0), // the client closed the pipe or is gone
        }
        let request: Request = serde_json::from_slice(&line)
            .unwrap_or_else(|e| give_up(&format!("not a request: {e}")));
        let audio = match &request {
            Request::Push { samples, .. }
            | Request::Speech { samples, .. }
            | Request::Detect { samples, .. } => read_audio(&mut input, *samples),
            _ => Vec::new(),
        };
        handle(request, audio, &objects);
    }
}

fn read_audio(input: &mut impl Read, samples: usize) -> Vec<f32> {
    if samples > MAX_SAMPLES {
        give_up("too much audio in one request");
    }
    let mut bytes = vec![0u8; samples * 4];
    if input.read_exact(&mut bytes).is_err() {
        exit(0);
    }
    bytes
        .as_chunks()
        .0
        .iter()
        .map(|b| f32::from_le_bytes(*b))
        .collect()
}

fn handle(request: Request, audio: Vec<f32>, objects: &Objects) {
    let get = |handle: u64| objects.lock().unwrap().get(&handle).cloned();
    // A worker that is gone has finished its session.
    let send = |id: u64, to: Option<Sender<Job>>, job: Job| {
        if to.is_none_or(|to| to.send(job).is_err()) {
            fail(id, "handle", "nothing is open under this handle");
        }
    };
    let session = |handle: u64| match get(handle) {
        Some(Object::Session(jobs, _)) => Some(jobs),
        _ => None,
    };
    let detector = |handle: u64| match get(handle) {
        Some(Object::Detector(jobs)) => Some(jobs),
        _ => None,
    };
    match request {
        Request::Load {
            id,
            model,
            vad,
            threads,
        } => {
            let objects = objects.clone();
            thread::spawn(move || match Models::load_file(&model, &vad) {
                Ok(mut models) => {
                    models.set_threads(threads);
                    let languages = models.langs().iter().map(|l| l.to_string()).collect();
                    objects
                        .lock()
                        .unwrap()
                        .insert(id, Object::Model(Arc::new(models)));
                    reply(id, Body::Languages(languages));
                }
                Err(e) => fail(id, "load", e),
            });
        }
        Request::LoadDetector {
            id,
            model,
            vad,
            threads,
        } => {
            let (jobs, queue) = channel();
            let objects = objects.clone();
            thread::spawn(move || match load_detector(&model, &vad, threads) {
                Ok(model) => {
                    objects.lock().unwrap().insert(id, Object::Detector(jobs));
                    drop(objects);
                    reply(id, Body::Languages(model.languages().to_vec()));
                    detect(&model, queue);
                }
                Err(e) => fail(id, "load", &e),
            });
        }
        Request::Open {
            id,
            model,
            language,
            mode,
            terms,
        } => {
            let Some(Object::Model(models)) = get(model) else {
                return fail(id, "handle", "no model is loaded under this handle");
            };
            let (jobs, queue) = channel();
            let closed = Arc::new(AtomicBool::new(false));
            objects
                .lock()
                .unwrap()
                .insert(id, Object::Session(jobs, closed.clone()));
            let objects = objects.clone();
            let terms = Terms::new(terms);
            thread::spawn(move || {
                let result = match mode {
                    Mode::Live => live(&models, &language, &terms, id, queue, &closed),
                    Mode::File => file(&models, &language, &terms, id, queue, &closed),
                };
                objects.lock().unwrap().remove(&id);
                if let Err(e) = result {
                    fail(id, "language", &e);
                }
            });
        }
        Request::Push {
            id,
            session: handle,
            ..
        } => send(id, session(handle), Job::Push(id, audio)),
        Request::Finish {
            id,
            session: handle,
        } => send(id, session(handle), Job::Finish(id)),
        Request::Speech {
            id,
            detector: handle,
            ..
        } => send(id, detector(handle), Job::Speech(id, audio)),
        Request::Detect {
            id,
            detector: handle,
            candidates,
            ..
        } => send(id, detector(handle), Job::Detect(id, candidates, audio)),
        Request::Close { handle } => {
            // A session that is working keeps its model until it stops.
            if let Some(Object::Session(_, closed)) = objects.lock().unwrap().remove(&handle) {
                closed.store(true, Ordering::Relaxed);
            }
        }
    }
}

/// Recognizes while the audio comes in, until the session is finished or closed.
fn live(
    models: &Models,
    language: &str,
    terms: &Terms,
    id: u64,
    queue: Receiver<Job>,
    closed: &AtomicBool,
) -> Result<(), String> {
    let mut session = Session::new(models, language, Options::default())?;
    session.set_context_phrases(&terms.first(), TERM_SCORE);
    let mut chosen = Vec::new();
    let mut last = String::new(); // the end of the final words
    // The silence costs accuracy in live recognition, so only a session that found no words gets it.
    let mut unheard = Some(Vec::new());
    reply(id, Body::Opened(true));
    for job in queue {
        if closed.load(Ordering::Relaxed) {
            break;
        }
        match job {
            Job::Push(id, audio) => {
                let events = events(session.push(&audio));
                unheard = unheard.filter(|u: &Vec<f32>| {
                    !has_words(&events) && u.len() + audio.len() <= MAX_RETRY
                });
                if let Some(unheard) = &mut unheard {
                    unheard.extend(&audio);
                }
                // The words that are still open are recognized again, then with the terms that resemble them.
                let heard = terms.is_long().then(|| heard(&events, &mut last)).flatten();
                reply(id, Body::Events(events));
                if let Some(heard) = heard {
                    let now = terms.resembling(&heard);
                    if now != chosen {
                        session.set_context_phrases(&now, TERM_SCORE);
                        chosen = now;
                    }
                }
            }
            Job::Finish(id) => {
                let mut events = events(session.finish());
                if let Some(audio) = unheard.filter(|_| !has_words(&events)) {
                    let mut again = Transcription::new(models, language, DEFAULT_BEAM)?;
                    again.set_context_phrases(&terms.first(), TERM_SCORE);
                    again.push(&LEAD);
                    again.push(&audio);
                    again.finish();
                    while !closed.load(Ordering::Relaxed)
                        && let Some(piece) = again.next()
                    {
                        events.push(JsonEvent::Commit {
                            words: words(piece, LEAD.len()),
                        });
                    }
                }
                reply(id, Body::Events(events));
                break;
            }
            _ => {}
        }
    }
    Ok(())
}

/// Recognizes a recording that is handed over in pieces.
fn file(
    models: &Models,
    language: &str,
    terms: &Terms,
    id: u64,
    queue: Receiver<Job>,
    closed: &AtomicBool,
) -> Result<(), String> {
    let mut transcription = Transcription::new(models, language, DEFAULT_BEAM)?;
    transcription.set_context_phrases(&terms.first(), TERM_SCORE);
    // Hears everything first, without terms, to choose those of a long list.
    let mut scout = match terms.is_long() {
        true => Some(Transcription::new(models, language, 1)?),
        false => None,
    };
    let mut heard = String::new();
    transcription.push(&LEAD);
    if let Some(scout) = &mut scout {
        scout.push(&LEAD);
    }
    reply(id, Body::Opened(true));
    for job in queue {
        let (id, is_last) = match job {
            Job::Push(id, audio) => {
                if let Some(scout) = &mut scout {
                    scout.push(&audio);
                }
                transcription.push(&audio);
                (id, false)
            }
            Job::Finish(id) => {
                if let Some(scout) = &mut scout {
                    scout.finish();
                }
                transcription.finish();
                (id, true)
            }
            _ => continue,
        };
        if let Some(scout) = &mut scout {
            // The transcription may still have to work through the end of the piece before.
            let before = std::mem::take(&mut heard);
            while !closed.load(Ordering::Relaxed)
                && let Some(piece) = scout.next()
            {
                piece.iter().for_each(|w| add_word(&mut heard, &w.text));
            }
            let now = terms.resembling(&format!("{} {heard}", tail(&before, 400)));
            transcription.set_context_phrases(&now, TERM_SCORE);
        }
        let mut result = Vec::new();
        while !closed.load(Ordering::Relaxed) {
            let Some(piece) = transcription.next() else {
                break;
            };
            result.extend(words(piece, LEAD.len()));
        }
        if closed.load(Ordering::Relaxed) {
            break;
        }
        reply(id, Body::Words(result));
        if is_last {
            break;
        }
    }
    Ok(())
}

/// Whether there are final words in these events.
fn has_words(events: &[JsonEvent]) -> bool {
    events.iter().any(|event| match event {
        JsonEvent::Commit { words } | JsonEvent::Replace { words } => !words.is_empty(),
        JsonEvent::Partial { .. } => false,
    })
}

/// The words that can still change after these events, with the last final ones, or nothing when none changed.
fn heard(events: &[JsonEvent], last: &mut String) -> Option<String> {
    let mut open = String::new();
    for event in events {
        match event {
            JsonEvent::Commit { words } | JsonEvent::Replace { words } => {
                words.iter().for_each(|w| add_word(last, &w.text));
                *last = tail(last, 60).to_string();
            }
            JsonEvent::Partial { open: words, tail } => {
                open.clear();
                words
                    .iter()
                    .chain(tail)
                    .for_each(|w| add_word(&mut open, &w.text));
            }
        }
    }
    (!events.is_empty()).then(|| format!("{last} {open}"))
}

fn add_word(text: &mut String, word: &str) {
    text.push(' ');
    text.push_str(word);
}

/// About the last `bytes` bytes, from the start of a character.
fn tail(text: &str, bytes: usize) -> &str {
    &text[text.ceil_char_boundary(text.len().saturating_sub(bytes))..]
}

fn load_detector(model: &str, vad: &str, threads: usize) -> Result<lid::Model, String> {
    let mut model = lid::Model::from_file(model)?;
    model.set_vad(&std::fs::read(vad).map_err(|_| "vad file: cannot read")?)?;
    model.set_threads(threads);
    Ok(model)
}

fn detect(model: &lid::Model, queue: Receiver<Job>) {
    for job in queue {
        match job {
            Job::Speech(id, audio) => {
                let samples = model.speech(&audio).map_or(0, |s| s.len());
                reply(id, Body::Speech(samples as f64 / SAMPLE_RATE as f64));
            }
            Job::Detect(id, candidates, audio) => {
                let candidates: Vec<&str> = candidates.iter().map(String::as_str).collect();
                let detected = model.detect(&audio, &candidates);
                reply(
                    id,
                    Body::Detected(detected.map(|(language, probability)| Detected {
                        language,
                        probability,
                    })),
                );
            }
            _ => {}
        }
    }
}

fn events(events: Vec<Event>) -> Vec<JsonEvent> {
    events
        .into_iter()
        .filter_map(|event| match event {
            Event::Commit(w) => Some(JsonEvent::Commit { words: words(w, 0) }),
            Event::Replace(w) => Some(JsonEvent::Replace { words: words(w, 0) }),
            Event::Partial { open, tail } => Some(JsonEvent::Partial {
                open: words(open, 0),
                tail: words(tail, 0),
            }),
            Event::Eou { .. } => None,
        })
        .collect()
}

/// The words with their times in the client's audio, which came after `lead` samples of silence.
fn words(words: Vec<Word>, lead: usize) -> Vec<JsonWord> {
    let lead = lead as f32 / SAMPLE_RATE as f32;
    words
        .into_iter()
        .map(|w| JsonWord {
            text: w.text,
            start: (w.start - lead).max(0.0),
            end: (w.end - lead).max(0.0),
            join: w.join,
        })
        .collect()
}

fn reply(id: u64, body: Body) {
    write_line(&Reply { id, body });
}

fn fail(id: u64, code: &'static str, message: &str) {
    reply(
        id,
        Body::Error(Failure {
            code,
            message: message.to_string(),
        }),
    );
}

fn write_line(value: &impl Serialize) {
    let mut line = serde_json::to_vec(value).expect("replies are plain data");
    line.push(b'\n');
    let mut output = io::stdout().lock();
    if output
        .write_all(&line)
        .and_then(|()| output.flush())
        .is_err()
    {
        exit(0); // nobody reads the answers any more
    }
}

/// A client that breaks the protocol cannot be understood any further.
fn give_up(reason: &str) -> ! {
    eprintln!("tinyasr-helper: {reason}");
    exit(2)
}
