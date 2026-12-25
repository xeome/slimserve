# SlimServe

SlimServe serves a folder, or an S3 bucket, as a file browser in the web page. Folders list as a
table or a grid of thumbnails, and the listing updates by itself when files change. Click a file to
see its details; follow a link to download it. A login can guard the whole site, and a separate
write password lets you upload, rename, move and delete from the browser.

![The listing as a table](docs/screenshots/list.png)

![The grid view, with thumbnails](docs/screenshots/grid.png)

![The inspector, open on an image](docs/screenshots/inspector.png)

Hidden files (any name starting with a dot) are never listed or served. A `.slimserveignore` file
hides more, with gitignore-style patterns, in its folder and everything below it. On a
case-insensitive file system, changing the case of a name defeats each pattern that spells that
name, and a folder move can then reveal an entry its ignore rules hid. A folder requested that way
lists its contents, and with write rights the name can be renamed, moved, deleted or written into.
So put the root on a case-sensitive file system.

## Quickstart

The image is `ghcr.io/xeome/slimserve`. It listens on port 8080 and serves `/data`:

```sh
docker run -d --name slimserve -p 8080:8080 -v /srv/files:/data:ro ghcr.io/xeome/slimserve:1.0.0
```

Then open http://localhost:8080. The container runs as UID and GID 1001, so the files must be
readable by that user, and writable too if you turn on browser edits.

With Docker Compose, and a login:

```yaml
services:
  slimserve:
    image: ghcr.io/xeome/slimserve:1.0.0
    ports:
      - "8080:8080"
    volumes:
      - /srv/files:/data
    environment:
      SLIMSERVE_USERNAME: alice
      SLIMSERVE_PASSWORD: change-me
      SLIMSERVE_WRITE_PASSWORD: change-me-too
      SECRET_KEY_BASE: paste-the-output-of-openssl-rand-base64-48
    restart: unless-stopped
```

For Kubernetes, see the [Helm chart](manifests/helm/README.md).

The server speaks plain HTTP. On the internet, put it behind a proxy that terminates TLS, and set
`SLIMSERVE_HTTPS=true` and `PHX_HOST` to the hostname clients use. Do that behind any TLS proxy,
even on a LAN.

With `SLIMSERVE_HTTPS=true`, the server trusts `X-Forwarded-Proto` from any peer, and
`SLIMSERVE_TRUSTED_PROXIES` does not limit that trust. So a client that reaches the port directly
over plain HTTP skips the redirect when it forges `X-Forwarded-Proto: https` or sends
`Host: localhost` or `Host: 127.0.0.1`. Either way it also reaches the live socket, with a matching
Origin or none. Make the port reachable only through the proxy: with the proxy on the same host,
publish it as `-p 127.0.0.1:8080:8080` in `docker run`, or `"127.0.0.1:8080:8080"` in Compose. The
login cookie stays secure, because its flag comes from `SLIMSERVE_HTTPS`, not from the header.

## Configuration

Everything is set through environment variables.

| Variable | Default | What it does |
| --- | --- | --- |
| `SLIMSERVE_ROOT` | `.` (`/data` in the image) | The folder served at `/`. A release refuses to start unless it names an existing directory. |
| `PORT` | `4000` (`8080` in the image) | The HTTP port. |
| `PHX_HOST` | `localhost` | The hostname clients use, for the URLs the app builds. |
| `SLIMSERVE_HTTPS` | `false` | `true` redirects to HTTPS and marks cookies secure. Needs `PHX_HOST`. |
| `SECRET_KEY_BASE` | random per start | Signs the session cookie. Required with a login. |
| `SLIMSERVE_USERNAME`, `SLIMSERVE_PASSWORD` | unset | Put every page behind a login. Set both or neither. |
| `SLIMSERVE_WRITE_PASSWORD` | unset | Turns on editing from the browser. Must differ from `SLIMSERVE_PASSWORD`. |
| `SLIMSERVE_SESSION_DAYS` | `30` | Days a login, viewer or write, holds before the browser must log in again. |
| `SLIMSERVE_UPLOAD_MAX_MB` | `100` | The largest upload. |
| `SLIMSERVE_UPLOAD_TYPES` | any | Comma-separated extensions to accept, such as `jpg,png,pdf`. |
| `SLIMSERVE_THUMB_MAX_DIM` | `250` | The longest side of a thumbnail, in pixels. |
| `SLIMSERVE_THUMB_MAX_FILE_SIZE_MB` | `10` | Images larger than this get no thumbnail. |
| `SLIMSERVE_THUMB_CACHE_MB`, `SLIMSERVE_CACHE_DIR` | `100`, the temp dir | The thumbnail cache on disk. The directory must be private, see [Cache directories](#cache-directories). Each eviction lists and stats the whole cache directory, so the cache suits up to tens of thousands of files. Past that, SlimServe would have to keep the sizes in memory, as nginx does. |
| `SLIMSERVE_STORAGE` | `local` | `s3` serves a bucket instead of `SLIMSERVE_ROOT`. See below. |
| `SLIMSERVE_TRUSTED_PROXIES` | unset | Comma-separated addresses and CIDRs of proxies whose `X-Forwarded-For` names the client. See below. |

### Cache directories

No other local user may be able to read or write the cache directories. The image and the Helm
chart already meet this, because in their container the server's user is the only user. On a
shared host the temp dir is not private, so a bare release there needs its own cache directories.
Give each cache its own directory. With systemd, put this in the unit that runs the release:

```ini
[Service]
CacheDirectory=slimserve
CacheDirectoryMode=0700
Environment=SLIMSERVE_CACHE_DIR=/var/cache/slimserve/thumbs
Environment=SLIMSERVE_DOWNLOAD_CACHE_DIR=/var/cache/slimserve/downloads
```

SlimServe keeps a thumbnail until its picture's change time, modification time, size or inode
changes. On sshfs, some SMB mounts, or a network mount whose clock runs behind this host's, the
change time does not move on every write. There, an overwrite in place that keeps the size and the
modification time keeps the old thumbnail, in the server's cache and in browsers, until the picture
changes again. `touch` on the picture fixes it.

### Login

With `SLIMSERVE_USERNAME` and `SLIMSERVE_PASSWORD` set, every page asks for them. Setting only one
refuses to start. A login holds for `SLIMSERVE_SESSION_DAYS` days from the moment the user logs
in, and using the site does not extend it. Changing the password or `SECRET_KEY_BASE` logs
everyone out. Logging out ends the login in that browser only: a copy of its cookie keeps working
until one of those happens. The first release with `SLIMSERVE_SESSION_DAYS` logs every current login
out once, because older session cookies carry no login time.

Set a fixed `SECRET_KEY_BASE` whenever there is a login: `openssl rand -base64 48` makes one. The
server refuses to start with a login and without the key, because a fresh key on each start would
log everyone out.

### Editing from the browser

With `SLIMSERVE_WRITE_PASSWORD` set, whoever logs in with it at `/.app/login` can upload files,
create folders, and rename, move and delete from the listing. With a viewer login on, the write login takes the same username.
Changing the write password ends every write session. Without a fixed `SECRET_KEY_BASE`, so does
each restart.

- An upload or a move onto an existing name is refused. Pages of different users run in parallel,
  so two writes at the same moment, on one node or several, can still collide in two cases:
  - On local storage, an empty folder made at the same moment as a folder move or rename onto its
    name can be replaced. File moves and uploads use a hard link and have no such race.
  - On S3, a folder move checks the folder's new name once, so a folder with files made at the same
    moment under that name can be merged into, and a file uploaded or moved at the same moment under
    the target name is hidden by the folder.
- There is no trash. Deleting a folder deletes everything in it, hidden files too.
- Uploads and file moves need a file system with hard links: ext4, xfs, btrfs or overlayfs work,
  exFAT and some SMB mounts do not.
- A crash during an upload can leave a hidden `.upload-*` file in the target folder. It is never
  served, and you can delete it.
- An extension in `SLIMSERVE_UPLOAD_TYPES` with no known MIME type refuses to start.

### Serving an S3 bucket

Set `SLIMSERVE_STORAGE=s3` to serve a private bucket of an S3-compatible store, MinIO included.

| Variable | Default | What it does |
| --- | --- | --- |
| `SLIMSERVE_S3_BUCKET` | required | The bucket. |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | required | The credentials. |
| `AWS_SESSION_TOKEN` | unset | For temporary credentials. |
| `AWS_REGION` | `us-east-1` | The region requests are signed for. |
| `AWS_ENDPOINT_URL_S3` | AWS | The store's URL. Requests are path-style, so it names the store, not the bucket. |
| `SLIMSERVE_DOWNLOAD_CACHE_MB` | `1024` | The download cache's size. Each eviction lists and stats the whole cache directory, so the cache suits up to tens of thousands of files. Past that, SlimServe would have to keep the sizes in memory, as nginx does. |
| `SLIMSERVE_DOWNLOAD_CACHE_DIR` | the temp dir | Where the download cache lives. It must be private, see [Cache directories](#cache-directories). |

Files up to 100 MB are cached on disk once downloaded whole or once their thumbnail is made, so a
repeat download, ranged or not, reads nothing from the bucket. A range of a file not yet cached fetches
only that range. Larger files, and files the cache has no room for, stream through. A streamed download
can break if its file is renamed, deleted or replaced before it ends. A client that resumes a broken
download can then join the old and the new version, so download a replaced file again from the start.

AWS itself is untested. If you try it, set `AWS_ENDPOINT_URL_S3` to the bucket region's endpoint
(`https://s3.<region>.amazonaws.com`). Without it, requests go to the global host, and a bucket that
redirects to its regional host answers every request with a 502.

SlimServe must be the bucket's only writer. A change made through SlimServe shows at once, on every
node. A change made in the bucket directly can take up to 10 minutes to show.

The store must honour `If-Match` on a GET. That is how SlimServe notices an object changed in the
bucket directly: that download or thumbnail fails once, and the next request answers the new object.
The store must also honour `If-None-Match` on a PUT and on a CompleteMultipartUpload, and accept
`If-Match` on a DELETE and `x-amz-copy-source-if-match` on a part copy. A store that rejects
either of those two cannot delete or move files. On such a store, a move copies the file, then
its delete fails. The page says "Part of that change was refused.", and both names stay. A store
that answers `If-None-Match` with 501, such as Backblaze B2, Infomaniak or Alibaba OSS, cannot
take uploads, new folders or moves.

A key that is both an object and a prefix, such as `a` beside `a/b`, lists once, as a folder.
The object at that key is neither listed nor served while any key is under that prefix; a GET of
the name answers the folder.

A store may accept `If-Match` on a DELETE without enforcing it, as MinIO does. So a delete reads
the file again just before it, and a file replaced in that short window is deleted. A store may
also accept `If-None-Match` without enforcing it. That leaves a short race: an upload, a new
folder or a move can overwrite a file written after SlimServe checked the name. A move or delete
that fails part-way says so and leaves what it already did. The full rules are in [openspec/specs/s3-storage/spec.md](openspec/specs/s3-storage/spec.md).

### Running several replicas

Several replicas can serve one S3 bucket behind a proxy or an Ingress. On local storage they can
serve one volume too, all on the node that holds it: the [Helm chart](manifests/helm/README.md#storage)
pins them there.

- Probe `GET /.app/healthz` for liveness and `GET /.app/readyz` for readiness. Both answer without
  login, and over plain HTTP with `SLIMSERVE_HTTPS=true`. Neither reaches the bucket.
- Set `SLIMSERVE_TRUSTED_PROXIES` to the proxies' own addresses or the proxy pods' CIDR, such as
  `10.42.7.0/28` or `10.0.0.5, 10.0.0.6`. Without it the login rate limit sees every client as the
  proxy, and, with login or the write password on, the first request with `X-Forwarded-For` logs a
  warning that names the setting. With it, the client is the right-most `X-Forwarded-For` address
  that is not a trusted proxy, so a client cannot forge its own. Never list a range that also holds
  clients: a client inside it counts as a proxy, so it can forge its address and dodge the limit.
  The limit spans every replica, a moment late.
- The replicas cluster on port 4370, with no epmd. Open 4370 between the pods only, never on the
  public Service. To cluster, set on every replica:
  - `RELEASE_DISTRIBUTION=name`.
  - `RELEASE_NODE=<one name>@<the replica's own IP>`, such as `slimserve@$(POD_IP)`. The replicas
    find each other by IP, so every replica needs the same name before the `@`.
  - `DNS_CLUSTER_QUERY` to a DNS name whose A records are the replicas' IPs, such as a headless
    Service.
  - `RELEASE_COOKIE` to a secret that every replica shares. Without it the release refuses to
    start, because anyone who pulls the image can read its built-in cookie.
- Unless `RELEASE_DISTRIBUTION` is `name` or `sname`, the release runs no Erlang distribution and
  takes no cluster connection. An empty value also means none. So `bin/slimserve remote`, `rpc`,
  `stop` and `pid` cannot reach it, because each one connects to the node. For a live shell on one
  container, start it with `-e RELEASE_DISTRIBUTION=sname -e RELEASE_COOKIE=<a secret>`, then run
  `docker exec -it <name> bin/slimserve remote`.
- On SIGTERM, `/.app/readyz` answers 503 for 5 seconds while the replica still takes requests.
  Then it stops accepting and lets every open download run to its end. An upload still in progress
  is cut, and the user sends it again. So give the pod a grace period that fits your longest
  download.

## Development

```sh
mise install                   # Erlang, Elixir, bun, actionlint and Helm, pinned in .tool-versions
sudo pacman -S rust            # or rustup; cargo 1.91 or newer builds native/
sudo pacman -S inotify-tools   # optional: the browser's live reload in development
mix setup                      # deps, the Tailwind and esbuild binaries, a first asset build
SLIMSERVE_ROOT=~/Pictures mix phx.server   # http://localhost:4000
```

Two gates:

- `mix precommit` runs in seconds: compile with warnings as errors, unused locked deps, formatting
  (Styler), Credo and the tests. Run it before every commit.
- `mix ci` is everything CI runs: the above plus `hex.audit`, Sobelow, `deps.audit`, Dialyzer, a
  coverage floor, and the OpenSpec validate, which runs on bun. The first Dialyzer run builds its
  PLTs in `priv/plts` and takes a few minutes.

`scripts/browser-check.sh` drives the listing page in headless Chrome or Chromium, as CI does after `mix ci`.

CI also runs the chart suite (`mix test --only helm`, needs `helm`). The S3 suite runs only
locally, against a throwaway MinIO: `scripts/test-s3.sh mix test --only s3`. It needs Docker and a
cached or pullable MinIO image. CI cannot pull that image, so it skips the S3 suite.

What the app does, behaviour by behaviour, is in `openspec/specs/`. How a request flows is in
`docs/architecture.md`, and the project rules are in `AGENTS.md`.
