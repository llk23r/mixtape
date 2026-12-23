//! Mixtape as a contestant in tb-perf (https://github.com/softwaremill/tb-perf).
//!
//! A transfer is a line sent through the door (a Unix socket), or, with `batch`, many of
//! them are one line, as TigerBeetle's client sends them. The answer is the line the
//! ledger Cell writes on its output `done`, read from that output's log file. A line is in
//! that file only once it is synced to disk, so an answer is never given before it is safe.

use crate::metrics::WorkloadMetrics;
use crate::workload::{TransferExecutor, TransferResult, WorkloadRunner};
use anyhow::{Context, Result};
use async_trait::async_trait;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::sync::{mpsc, oneshot};

type Answer = oneshot::Sender<TransferResult>;

/// The most transfers in one line, as TigerBeetle's client and tb-perf's batched Postgres have it.
const MAX_BATCH: usize = 8190;

struct Request {
    source: u64,
    dest: u64,
    amount: u64,
    answer: Answer,
}

/// What the matcher hears: line `n` was taken for these callers, or line `n` is done.
enum Heard {
    Taken(u64, Line),
    Done(Vec<(u64, Vec<u8>)>),
}

/// Who waits for one line: a caller for each transfer in it, and the door if it sends one
/// line at a time.
struct Line {
    answers: Vec<Answer>,
    done: Option<oneshot::Sender<()>>,
}

#[derive(Clone)]
pub struct MixtapeExecutor {
    doors: Arc<Vec<mpsc::UnboundedSender<Request>>>,
    next: Arc<AtomicUsize>,
}

#[async_trait]
impl TransferExecutor for MixtapeExecutor {
    async fn execute(&self, source: u64, dest: u64, amount: u64) -> Result<TransferResult> {
        let (answer, answered) = oneshot::channel();
        let door = self.next.fetch_add(1, Ordering::Relaxed) % self.doors.len();
        self.doors[door].send(Request { source, dest, amount, answer }).map_err(|_| anyhow::anyhow!("the door is closed"))?;
        answered.await.map_err(|_| anyhow::anyhow!("no answer"))
    }
}

/// One connection. Without `batch` a transfer is a line, written as it comes. With it, what
/// comes while one line is on its way goes together in the next.
async fn door(path: PathBuf, batch: bool, mut requests: mpsc::UnboundedReceiver<Request>, heard: mpsc::UnboundedSender<Heard>) -> Result<()> {
    // A door lets in a few callers at a time: one turned away knocks again.
    let mut tries = 0;
    let stream = loop {
        match UnixStream::connect(&path).await {
            Ok(stream) => break stream,
            Err(e) if tries == 100 => return Err(e).context("no door"),
            Err(_) => tries += 1,
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    };
    let (read, mut write) = stream.into_split();
    let (sent, mut waiting) = mpsc::unbounded_channel::<Line>();

    tokio::spawn(async move {
        let mut lines = BufReader::with_capacity(1 << 16, read).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Some(callers) = waiting.recv().await else { return };
            // {"ok":"in:/ledger/move:17"}
            match line.strip_suffix("\"}").and_then(|l| l.rsplit(':').next()).and_then(|n| n.parse().ok()) {
                Some(n) if line.starts_with("{\"ok\"") => drop(heard.send(Heard::Taken(n, callers))),
                _ => {
                    tracing::warn!("refused: {line}");
                    for answer in callers.answers {
                        let _ = answer.send(TransferResult::Failed);
                    }
                }
            }
        }
    });

    let mut out = Vec::with_capacity(1 << 18);
    while let Some(first) = requests.recv().await {
        let mut next = Some(first);
        let mut done = None;
        if batch {
            let mut answers = Vec::new();
            out.extend_from_slice(b"{\"op\":\"send\",\"to\":\"/ledger\",\"in\":\"move\",\"body\":[");
            while let Some(r) = next {
                let comma = if answers.is_empty() { "" } else { "," };
                write!(out, "{comma}{},{},{}", r.source, r.dest, r.amount)?;
                answers.push(r.answer);
                next = if answers.len() < MAX_BATCH { requests.try_recv().ok() } else { None };
            }
            out.extend_from_slice(b"]}\n");
            let (tell, told) = oneshot::channel();
            done = Some(told);
            let _ = sent.send(Line { answers, done: Some(tell) });
        } else {
            while let Some(r) = next {
                writeln!(
                    out,
                    "{{\"op\":\"send\",\"to\":\"/ledger\",\"in\":\"move\",\"body\":[{},{},{}]}}",
                    r.source, r.dest, r.amount
                )?;
                let _ = sent.send(Line { answers: vec![r.answer], done: None });
                next = if out.len() < 1 << 16 { requests.try_recv().ok() } else { None };
            }
        }
        write.write_all(&out).await?;
        out.clear();
        if let Some(done) = done {
            let _ = done.await;
        }
    }
    Ok(())
}

/// Follow a log file, as `tail -F` does: when it is sealed (renamed), the old one is read
/// to its end and the new one from its start.
fn follow(path: &Path, heard: mpsc::UnboundedSender<Heard>) -> Result<()> {
    let mut file = std::fs::File::open(path)?;
    std::io::Seek::seek(&mut file, std::io::SeekFrom::End(0))?;
    let mut inode = file.metadata()?.ino();
    let mut buffer = vec![0u8; 1 << 20];
    let mut rest: Vec<u8> = Vec::new();

    loop {
        let n = file.read(&mut buffer)?;
        if n == 0 {
            if let Ok(now) = std::fs::metadata(path)
                && now.ino() != inode
            {
                // Once more: it may have grown between the read and the rename.
                let n = file.read(&mut buffer)?;
                rest.extend_from_slice(&buffer[..n]);
                file = std::fs::File::open(path)?;
                inode = file.metadata()?.ino();
            } else {
                std::thread::sleep(Duration::from_micros(200));
            }
            continue;
        }
        rest.extend_from_slice(&buffer[..n]);
        let Some(end) = rest.iter().rposition(|b| *b == b'\n') else { continue };
        let done = rest[..end].split(|b| *b == b'\n').filter_map(answer_in).collect();
        rest.drain(..=end);
        if heard.send(Heard::Done(done)).is_err() {
            return Ok(());
        }
    }
}

/// `{... "body":[0,0,1], ... "p":"in:/ledger/move:17", ...}`: one code for each transfer.
#[derive(serde::Deserialize)]
struct Done<'a> {
    body: Vec<u8>,
    p: &'a str,
}

fn answer_in(line: &[u8]) -> Option<(u64, Vec<u8>)> {
    let line: Done = serde_json::from_slice(line).ok()?;
    Some((line.p.rsplit(':').next()?.parse().ok()?, line.body))
}

async fn matcher(mut heard: mpsc::UnboundedReceiver<Heard>) {
    let mut waiting: HashMap<u64, Line> = HashMap::new();
    let mut early: HashMap<u64, Vec<u8>> = HashMap::new();
    let tell = |line: Line, codes: Vec<u8>| {
        for (answer, code) in line.answers.into_iter().zip(codes) {
            let _ = answer.send(match code {
                0 => TransferResult::Success,
                1 => TransferResult::InsufficientBalance,
                _ => TransferResult::AccountNotFound,
            });
        }
        line.done.map(|done| done.send(()));
    };
    while let Some(what) = heard.recv().await {
        match what {
            Heard::Taken(n, line) => match early.remove(&n) {
                Some(codes) => tell(line, codes),
                None => drop(waiting.insert(n, line)),
            },
            Heard::Done(lines) => {
                for (n, codes) in lines {
                    match waiting.remove(&n) {
                        Some(line) => tell(line, codes),
                        None => drop(early.insert(n, codes)),
                    }
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub async fn create_workload(
    root: &str,
    connections: usize,
    batch: bool,
    num_accounts: u64,
    zipfian_exponent: f64,
    min_transfer_amount: u64,
    max_transfer_amount: u64,
    warmup_duration_secs: u64,
    test_duration_secs: u64,
    metrics: WorkloadMetrics,
) -> Result<WorkloadRunner<MixtapeExecutor>> {
    let nobody = root == "nobody";
    let root = PathBuf::from(root);
    if nobody {
        // Nothing is asked and nothing is kept: how fast the client itself can go.
        let (tx, mut rx) = mpsc::unbounded_channel::<Request>();
        tokio::spawn(async move {
            while let Some(r) = rx.recv().await {
                let _ = r.answer.send(TransferResult::Success);
            }
        });
        let executor = MixtapeExecutor { doors: Arc::new(vec![tx]), next: Arc::new(AtomicUsize::new(0)) };
        return Ok(WorkloadRunner::new(
            executor,
            num_accounts,
            zipfian_exponent,
            min_transfer_amount,
            max_transfer_amount,
            warmup_duration_secs,
            test_duration_secs,
            metrics,
        ));
    }
    let socket = PathBuf::from(std::fs::read_to_string(root.join("door")).context("is it up?")?.trim());
    let (hear, heard) = mpsc::unbounded_channel();
    tokio::spawn(matcher(heard));

    let log = root.join("cells/ledger/out/done.log");
    let tell = hear.clone();
    std::thread::spawn(move || {
        if let Err(e) = follow(&log, tell) {
            tracing::error!("cannot follow {}: {e}", log.display());
        }
    });

    let mut doors = Vec::new();
    for _ in 0..connections {
        let (tx, rx) = mpsc::unbounded_channel();
        let (socket, hear) = (socket.clone(), hear.clone());
        tokio::spawn(async move {
            if let Err(e) = door(socket, batch, rx, hear).await {
                tracing::error!("door: {e:?}");
            }
        });
        doors.push(tx);
    }

    let executor = MixtapeExecutor { doors: Arc::new(doors), next: Arc::new(AtomicUsize::new(0)) };
    Ok(WorkloadRunner::new(
        executor,
        num_accounts,
        zipfian_exponent,
        min_transfer_amount,
        max_transfer_amount,
        warmup_duration_secs,
        test_duration_secs,
        metrics,
    ))
}
