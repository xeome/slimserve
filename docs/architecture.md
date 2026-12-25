# Architecture

SlimServe is one OTP application, `:slimserve`, with no database.

## Supervision tree

`SlimServe.Application` starts `SlimServe.Supervisor` (`:one_for_one`) with, in order:

| Child | Role |
|---|---|
| `DNSCluster` | Joins nodes found by `DNS_CLUSTER_QUERY`; ignored when unset |
| `Phoenix.PubSub` (`SlimServe.PubSub`) | Message bus for LiveView and channels |
| `SlimServe.LoginLimit` | Owns the public ETS table of login attempts per client (an IPv6 one by its /64), shares each attempt with the other nodes over PubSub, and sweeps it every minute |
| `SlimServe.ThumbCache` | The thumbnail disk cache: the only process that writes or deletes in the cache directory |
| `SlimServe.Watcher` | Watches the root through `SlimServe.Notify` and tells open listings their directory changed; `:temporary` |
| `SlimServe.RenderQueue` | The render slots: at most as many cold thumbnails render at once as it has slots |
| `Task.Supervisor` (`SlimServe.RenderTasks`) | Runs each shared render in its own task |
| `SlimServe.SharedRender` | Gives requests for the same cold thumbnail one render, and hands its result to all of them |
| `SlimServeWeb.Endpoint` | The Bandit HTTP server; serves only once the rest is up. On shutdown it first closes every live connection (an upload on one is cut), then closes its listener and waits for every open HTTP request |
| `SlimServe.Readiness` | `/.app/readyz`'s answer. Started last, so it stops first: it turns not ready and holds the Endpoint up for the 5 s accept window |

## Request path

```
Bandit
  -> SlimServeWeb.Endpoint   SlimServeWeb.Health (the two probe paths, before the HTTPS redirect),
                             Plug.Static (priv/static, at /.app), live reload in dev, RequestId,
                             Telemetry, Parsers, Head, SlimServeWeb.ClientIp
                             (X-Forwarded-For from a trusted proxy), Session (signed cookie)
  -> SlimServeWeb.Router     :serve pipeline: session, the SlimServeWeb.Login gate, flash, root layout, CSRF protection,
                             secure headers with the CSP. No `accepts`: a download answers
                             any Accept header
  -> /.app/login, /.app/logout  LoginController: the form, the credential check, the logout
  -> GET /*path              BrowseController.show asks SlimServe.Root.resolve/2, the one gate:
       a directory           live_render of ListingLive inside Layouts.app, inside layouts/root
       a file                send_file with its MIME type
       a file, ?thumb=1      a WebP thumbnail from SlimServe.ThumbCache, or made by
                             SlimServe.Thumbnail (libvips) and then cached
       anything else         404, the same for a hidden path and a missing one
```

`SlimServe.Root.resolve/2` refuses a path that leaves the root (`Path.safe_relative/2` follows
every symlink), has a component starting with ".", or is ignored by a `.slimserveignore` file
(`SlimServe.Ignore`). `ListingLive` lists exactly the names `resolve/2` accepts, so the listing
and the download cannot disagree. The root is `config :slimserve, :root`, read from
`SLIMSERVE_ROOT` at boot.

A thumbnail is asked for as `<path>?thumb=1`; the listing adds `&v=<key>`, the thumbnail's cache key, so an image that
was still being copied when it was first listed re-fetches once it changes. It passes the same gate, so a hidden image has no
thumbnail either. Only a file whose resolved name ends in jpg, jpeg, png, gif or webp gets one, and
only when libvips would decode it as one of those formats: libvips picks its decoder from the bytes,
so an SVG named x.png would otherwise render files it links to. Anything else answers 404. A source file over `SLIMSERVE_THUMB_MAX_FILE_SIZE_MB` (default 10)
answers 413 before libvips opens it. The thumbnail fits a square of `SLIMSERVE_THUMB_MAX_DIM` pixels
(default 250) and is never larger than its source. libvips comes precompiled inside the `vix`
package, so neither a build nor the release image installs it.

`SlimServe.ThumbCache` keeps one `<key>.webp` file per thumbnail in `SLIMSERVE_CACHE_DIR`
(default: `slimserve-thumbs` in the system temp directory). The key is a SHA-256 of the source's
path, inode, ctime, modification time, size and the thumbnail size, so a changed file misses. The directory is
the index: a hit is the file existing, and the request process reads it. libvips runs in a task that
every request waiting for the same thumbnail shares (`SlimServe.SharedRender`), which hands its result to
each of them. The cache process alone writes (to a `.tmp` name, then a rename) and deletes.
Past `SLIMSERVE_THUMB_CACHE_MB` (default 100) it deletes the oldest files down to 90% of the cap.
The answer's `x-cache` header says `hit` or `miss`. An entry is the source's shown pixel size (EXIF
rotation applied) followed by the WebP, so the size, which the inspector reads, is evicted with its
thumbnail; a source with no entry shows no size. An entry is used until its key changes, so the
browser keeps a thumbnail whose `v=` is the key for good. A render of a local file changed in the
last two seconds is not stored, because the file may still be being written.

`SlimServe.Kind` sorts a name into image, video, audio, document, archive, code or other by its
extension, for the Kind column, the card and the inspector; it gates nothing.

## Live listing

`SlimServe.Watcher` watches the whole root through `SlimServe.Notify`, a NIF around the Rust crate
`notify`. The kernel is not asked for opens, reads or a bare modify, so a download wakes nobody and a
long write wakes listings once, when the file closes. For each event it broadcasts
`{:dir_changed, rel_dir}` on `SlimServe.Root.topic(rel_dir)` for the event's directory, and `{:tree_changed, rel}` on
the path's own topic, which matters when a directory is moved or removed: a page then lists again
every directory it shows whose target is at or below it. A connected `ListingLive` subscribes to the
topic of the directory its path resolves to, so a view through a symlink hears its target. Its first
message schedules one re-list 100 ms later, so a burst of events re-lists once. The re-list applies
the same rules as the first render, so a dot-file or an ignored file cannot appear, and it sends only
the rows that are new, gone or show
something different, a changed age such as "5m ago" included. The sidebar tree lists each expanded
folder, the ancestors and the open folder included, and counts each folder shown: a re-list lists again
each listed folder that changed, and counts again each shown folder that changed or is new to the tree,
even when the open folder's own entries are the same.
When the directory no longer resolves, the view redirects to the nearest ancestor that does. A folder
the store could not list keeps its rows and is listed again, after 200 ms and then twice as long each
time up to 30 s, until it lists.

inotify needs one watch per directory in each replica on the machine, and a rollout runs one replica
more. So set `fs.inotify.max_user_watches` to at least directories x (replicas + 1). The walk that
sets them runs after the boot, on a dirty scheduler, and then every open page lists again
(`{:tree_changed, ""}`, on this node only). When the kernel's event queue overflowed or the root was
replaced, the Watcher closes its inotify instance and runs the same walk on a new one, because
`notify` keeps the old name of a folder whose move was lost. When a walk fails, past
`fs.inotify.max_user_watches` or with no root, the Watcher logs an error and stops, and is not
restarted: files are still served, but listings no longer update until the app restarts. It does the
same when `notify`'s own thread dies. A single directory it cannot watch, unreadable or made past
the limit, is logged and stays without updates until the next walk or a restart, while the others
keep theirs. A view under a directory whose `.slimserveignore` changed updates only on its next
event.

The app's own URLs live under `/.app`, a path the gate never serves: `/.app/live` is the
LiveView socket and `/.app/assets` the static files.

## Writes

Every write goes through `SlimServe.Root.target/4`, the write side of the gate: the parent must
resolve to a directory, the name must be one plain name, and the name must not be ignored at its
requested or its resolved path (`dir?: true` for a folder to be made, so a dir-only pattern
applies). It answers the name's own path, so a link is acted on as a link. `ListingLive` adds that
a new name has nothing at it, not even a dangling link, and that an existing one resolves, so it is
visible, that a link is renamed only within its own folder, and, with `SLIMSERVE_UPLOAD_TYPES`
set, that a file's new name keeps its extension or has a listed one, whatever type the browser
claimed. Every event
`ListingLive` handles but `select`, `deselect` and `filter` is a write, so an `attach_hook` on
`handle_event` halts every other event, an unknown one too, unless
the session's `"write"` digest, an HMAC of the write password keyed with the server secret,
still matches at that event, and the session's `"issued_at"` login time is younger than
`SLIMSERVE_SESSION_DAYS`.

An upload is copied to a `.upload-<random>` name in the target folder, hard-linked to its name and
the temporary name removed: a dot name is never served, and a hard link refuses an existing name,
so an upload never overwrites. A file moves the same way, by a hard link and a remove; a folder moves
by `File.rename/2`. So the root must support hard links: on exFAT and some SMB mounts uploads and
file moves are refused. A folder with no files is removed with `File.rmdir/1`, its empty folders
first, so a file that lands meanwhile makes the rmdir refuse. A confirmed folder delete uses
`File.rm_rf/1`, which removes links inside the tree without following them; a confirm whose folder
changed since the bar opened (its count, or on local storage its inode, or on S3 a key or ETag) is
taken as a new delete, so a folder left with no files goes at once. No write broadcasts:
`SlimServe.Watcher` sees each change and tells the open listings, the writer's too.

Assets: `assets/css/app.css` (Tailwind v4 plus the graphite tokens and components) and
`assets/js/app.js` are built by the `tailwind` and `esbuild` Mix tasks into `priv/static/assets`.
