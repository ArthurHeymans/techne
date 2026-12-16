//! The desktop owns application process groups across editor restarts.
//! Keep exec and the check for descendants of exited shells off the seat loop.
use std::{
    io,
    path::{Path, PathBuf},
    sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender},
    thread,
    time::Duration,
};
use techne_process::{Exit, Io, Place, Process, Retain};

#[derive(serde::Deserialize)]
pub struct Launch {
    pub program: String,
    pub args: Vec<String>,
    pub directory: Option<PathBuf>,
}

pub enum Report {
    Started(u32),
    Failed(String),
    Exited(u32, Exit),
}

pub struct Applications {
    submit: Option<SyncSender<Launch>>,
    worker: Option<thread::JoinHandle<()>>,
    pub results: Receiver<Report>,
}

impl Applications {
    pub fn new(dir: &Path) -> io::Result<Self> {
        let (submit, requests) = mpsc::sync_channel::<Launch>(16);
        let (report, results) = mpsc::sync_channel(64);
        let place = client_place(dir);
        let worker = thread::Builder::new().name("desktop-apps".into()).spawn(move || {
            let mut jobs: Vec<Process> = Vec::new();
            loop {
                jobs.retain(|job| {
                    if !job.finished() {
                        return true;
                    }
                    if let Some(exit) = job.exit() {
                        let _ = report.try_send(Report::Exited(job.pid(), exit));
                    }
                    false
                });
                let request = if jobs.is_empty() {
                    requests.recv().map_err(|_| RecvTimeoutError::Disconnected)
                } else {
                    requests.recv_timeout(Duration::from_millis(250))
                };
                let Launch { program, args, directory } = match request {
                    Ok(request) => request,
                    Err(RecvTimeoutError::Timeout) => continue,
                    Err(RecvTimeoutError::Disconnected) => break,
                };
                let result = if jobs.len() >= 64 {
                    Report::Failed("Too many running desktop applications".into())
                } else {
                    let name: String = program.chars().take(128).collect();
                    let place = Place { directory, ..place.clone() };
                    match Process::spawn_in(&program, &args, false, Retain::Queue, &place) {
                        Ok(job) => {
                            let pid = job.pid();
                            jobs.push(job);
                            Report::Started(pid)
                        }
                        Err(e) => Report::Failed(format!("Cannot launch {name}: {e}")),
                    }
                };
                let _ = report.try_send(result);
            }
        })?;
        Ok(Self { submit: Some(submit), worker: Some(worker), results })
    }
    pub fn launch(&self, launch: Launch) -> io::Result<()> {
        self.submit.as_ref().unwrap().try_send(launch).map_err(|_| io::Error::other("Desktop launcher busy"))
    }
}
impl Drop for Applications {
    fn drop(&mut self) {
        self.submit.take();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

pub fn client_place(dir: &Path) -> Place {
    let mut place = Place {
        environment: vec![
            ("XDG_RUNTIME_DIR".into(), dir.display().to_string()),
            ("WAYLAND_DISPLAY".into(), "wayland-0".into()),
            ("XDG_CURRENT_DESKTOP".into(), "Techne".into()),
        ],
        removed: vec!["WAYLAND_SOCKET".into(), "DISPLAY".into(), "SWAYSOCK".into()],
        streams: [Io::Null, Io::Null, Io::Inherit],
        ..Place::default()
    };
    if let Ok(value) = std::env::var("TECHNE_SOFTWARE_VULKAN_DRIVER") {
        place.environment.push(("VK_DRIVER_FILES".into(), value));
    }
    place
}
