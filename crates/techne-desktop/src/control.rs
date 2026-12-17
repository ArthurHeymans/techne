//! One outstanding request. Slow readers and PNG encoding never block
//! dispatch. No inherited diagnostic output on the protocol stream.
use anyhow::Result;
use serde::Deserialize;
use serde_json::{Value, json};
use smithay::reexports::calloop::channel::Sender;
use std::{
    io::{self, BufRead, Read, Write},
    path::Path,
    sync::mpsc,
};

#[derive(Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Command {
    State,
    Editor(String),
    Restart,
    Next(u64, u64),
    Look(String, u64),
    Resize(i32, i32),
    Focus(u64),
    Keys(u64, u64, Vec<Vec<String>>),
    Click(u64, u64, i32, i32),
    Layout(u64, Vec<(u64, i32, i32, i32, i32)>),
}

pub struct Pixels {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}
type Answer = (Result<Value>, Option<Pixels>);
pub struct Request {
    pub cmd: Command,
    reply: mpsc::Sender<Answer>,
}
impl Request {
    pub fn answer(&self, result: Result<Value>, pixels: Option<Pixels>) {
        let _ = self.reply.send((result, pixels));
    }
}

pub fn start(tx: Sender<Request>, dir: &Path) -> Result<()> {
    let ready = json!({"runtime":dir});
    std::thread::Builder::new().name("desktop-control".into()).spawn(move || {
        if let Err(e) = serve(tx, ready) {
            eprintln!("desktop control: {e:#}");
        }
    })?;
    Ok(())
}

fn serve(tx: Sender<Request>, ready: Value) -> Result<()> {
    let mut stdin = io::stdin().lock();
    let mut stdout = io::stdout().lock();
    writeln!(stdout, "{ready}")?;
    loop {
        let mut line = Vec::new();
        if stdin.by_ref().take(65536).read_until(b'\n', &mut line)? == 0 {
            return Ok(());
        }
        if !line.ends_with(b"\n") {
            stdin.skip_until(b'\n')?;
            writeln!(stdout, "{}", json!({"error":"request too long"}))?;
            continue;
        }
        let Ok(cmd) = serde_json::from_slice::<Command>(&line) else {
            writeln!(stdout, "{}", json!({"error":"invalid desktop request"}))?;
            continue;
        };
        let path = if let Command::Look(ref path, _) = cmd { Some(path.clone()) } else { None };
        let (reply, rx) = mpsc::channel();
        if tx.send(Request { cmd, reply }).is_err() {
            return Ok(());
        }
        let (result, pixels) = rx.recv()?;
        let answer = result
            .and_then(|mut data| {
                if let (Some(pixels), Some(path)) = (pixels, path) {
                    let png = techne_editor::images::encode_png(pixels.width, pixels.height, &pixels.rgba).map_err(anyhow::Error::msg)?;
                    let mut file = tempfile::NamedTempFile::new_in(Path::new(&path).parent().unwrap_or(Path::new(".")))?;
                    file.write_all(&png)?;
                    file.persist_noclobber(&path)?;
                    data["screenshot"] = json!(path);
                    data["pixels"] = json!([pixels.width, pixels.height]);
                }
                Ok(data)
            })
            .unwrap_or_else(|e| json!({"error":e.to_string()}));
        writeln!(stdout, "{answer}")?;
    }
}
