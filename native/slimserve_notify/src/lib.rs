//! Watches one folder tree with notify and sends each change to one process. The rules are in `SlimServe.Watcher`.

use notify::event::{EventKind, ModifyKind, RenameMode};
use notify::{
    Config, Error, ErrorKind, Event, EventHandler, EventKindMask, RecommendedWatcher,
    RecursiveMode, Watcher,
};
use rustler::{
    Atom, Binary, Encoder, Env, LocalPid, NewBinary, OwnedEnv, Resource, ResourceArc, Term,
};
use std::ffi::OsStr;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::mpsc::{Receiver, Sender, channel};

mod atoms {
    rustler::atoms! { ok, changed, lost, failed, stopped }
}

/// notify's thread owns it, and drops it once its inotify instance is closed, after a panic too.
struct Handler {
    pid: LocalPid,
    root: PathBuf,
    _alive: Sender<()>,
}

impl Handler {
    fn send(&self, message: impl for<'a> FnOnce(Env<'a>) -> Term<'a>) {
        // Fails only once the process is gone, and then its handle ends the watch.
        let _ = OwnedEnv::new().send_and_clear(&self.pid, message);
    }

    fn root_gone(&self, event: &Event) -> bool {
        matches!(
            event.kind,
            EventKind::Remove(_) | EventKind::Modify(ModifyKind::Name(RenameMode::From))
        ) && event.paths.first() == Some(&self.root)
    }
}

impl EventHandler for Handler {
    fn handle_event(&mut self, event: notify::Result<Event>) {
        match event {
            // A file has taken the folder's name, so no folder is left to follow.
            Err(Error {
                kind: ErrorKind::Io(error),
                ..
            }) if error.kind() == io::ErrorKind::NotADirectory => {}
            Err(error) => self.send(|env| (atoms::failed(), error.to_string()).encode(env)),
            Ok(event) if event.need_rescan() || self.root_gone(&event) => {
                self.send(|env| atoms::lost().encode(env))
            }
            Ok(event) => {
                for path in &event.paths {
                    self.send(|env| (atoms::changed(), bytes(env, path)).encode(env));
                }
            }
        }
    }
}

impl Drop for Handler {
    fn drop(&mut self) {
        // notify's thread ends here when it panics. No later event would say so.
        if std::thread::panicking() {
            self.send(|env| atoms::stopped().encode(env));
        }
    }
}

fn bytes<'a>(env: Env<'a>, path: &Path) -> Term<'a> {
    let path = path.as_os_str().as_bytes();
    let mut binary = NewBinary::new(env, path.len());
    binary.as_mut_slice().copy_from_slice(path);
    binary.into()
}

struct Watch {
    pid: LocalPid,
    root: PathBuf,
    // The receiver fails once notify's thread has dropped its Handler.
    watcher: Mutex<Option<(RecommendedWatcher, Receiver<()>)>>,
}

fn close(watcher: RecommendedWatcher) {
    // notify panics here when its thread is gone, and a panic in a resource's destructor aborts the VM.
    let _ = catch_unwind(AssertUnwindSafe(|| drop(watcher)));
}

#[rustler::resource_impl]
impl Resource for Watch {}

impl Drop for Watch {
    fn drop(&mut self) {
        if let Ok(Some((watcher, _))) = self.watcher.get_mut().map(Option::take) {
            close(watcher);
        }
    }
}

#[rustler::nif]
fn new(pid: LocalPid, root: Binary) -> ResourceArc<Watch> {
    ResourceArc::new(Watch {
        pid,
        root: PathBuf::from(OsStr::from_bytes(&root)),
        watcher: Mutex::new(None),
    })
}

/// A later call closes the inotify instance and starts with a new one, because
/// notify keeps the old name of a folder whose move was lost, and would not follow it when it returns to that name.
#[rustler::nif(schedule = "DirtyIo")]
fn watch(handle: ResourceArc<Watch>) -> Result<Atom, String> {
    let kinds = EventKindMask::CREATE
        | EventKindMask::REMOVE
        | EventKindMask::MODIFY_NAME
        | EventKindMask::MODIFY_META
        | EventKindMask::ACCESS_CLOSE;
    let config = Config::default()
        .with_event_kinds(kinds)
        .with_follow_symlinks(false);
    let mut slot = handle.watcher.lock().unwrap();
    if let Some((old, ended)) = slot.take() {
        close(old);
        // Until notify's thread has closed the old instance, its watches count towards the kernel's limit too.
        let _ = ended.recv();
    }
    let (alive, ended) = channel();
    let handler = Handler {
        pid: handle.pid,
        root: handle.root.clone(),
        _alive: alive,
    };
    let mut watcher =
        RecommendedWatcher::new(handler, config).map_err(|error| error.to_string())?;
    let watched = watcher.watch(&handle.root, RecursiveMode::Recursive);
    *slot = Some((watcher, ended));
    watched
        .map(|()| atoms::ok())
        .map_err(|error| error.to_string())
}

rustler::init!("Elixir.SlimServe.Notify");
