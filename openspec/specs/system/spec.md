# system Specification

## Purpose

These rules hold for the whole app: how many nodes may serve, and how fast what one shows follows a
change. These cases are not required. An open page need not follow writers to the bucket other than
SlimServe, because only SlimServe should write the bucket. So a direct bucket edit shows on a page
loaded after the cached listing expires, at most 10 minutes after it was filled. And an upload whose
answer was lost while still in flight may look missing until that expiry. On local storage, a change
made inside a folder just after it was moved may not show on an open page before the next change in
it: for a few milliseconds, or for some seconds when the folder holds tens of thousands of folders.
Every other live update can wait as long meanwhile. A page opened through a symlink may not follow
when a folder above the symlink's target is moved. Two folders that swap names in one step, as
`mv --exchange` does, may leave one of them not followed. And a folder that cannot be watched, or a
disk mounted below the root after the start, is not followed until a later scan or a restart. A
folder that a bind mount shows at two paths is followed at only one of them. While many thousands of
small files arrive each second, an open page may show a change some seconds late. While SlimServe
scans the root, at the start or after the kernel dropped events, a change shows when the scan ends.
A page load still shows each of these folders as it is, if SlimServe can read it, because a local
listing is read from disk. And an upload still in progress over the page's live connection when a
node shuts down is cut, so the user sends it again. A page open when its login passes
`SLIMSERVE_SESSION_DAYS` is not cut at that moment: it loses write rights at its next write, and its
folder opens keep working until it reloads or reconnects.

## Requirements

### Requirement: Nodes

Several replicas MAY serve on either storage, and SHALL reach each other. More than one replica
MUST have a shared cluster cookie and signing key. More than one replica on local storage SHALL
share one persistent volume and run on the Kubernetes node that holds it. On S3 the replicas MAY
spread across nodes.

#### Scenario: Replicas cluster on either storage, with a shared cookie and signing key, beside the HTTP Service

- **WHEN** an operator deploys `replicas: 3`
- **THEN** it is refused without a shared cluster cookie and signing key, and on local storage
  without a persistent volume
- **AND** with them, each replica is named by its address and finds the others, the cluster's
  port stays off the public HTTP Service, and on local storage every replica runs on the
  Kubernetes node that holds the disk

### Requirement: Freshness

On local storage an open listing SHALL follow the disk within a second. On S3, a change made
through SlimServe SHALL show on every node at once. A change made in the bucket directly SHALL
show on any page loaded after the cached listing expires, at most 10 minutes after it was filled.
A page already open shows it only when the page reloads, or when a write through SlimServe, or a
download or thumbnail that finds the object changed or gone, wakes it.

#### Scenario: A write on one node shows at once on another node's open page and next request

- **WHEN** a node has listed a folder and looked up a missing name, and a write through another
  node makes a folder of that name
- **THEN** the first node's open page lists the folder within a second
- **AND** its next lookup finds the folder

### Requirement: Go settings refuse the boot

A start SHALL refuse to boot, and name what it found, when a setting or config file that only the
Go app read is present. So an upgrade from the Go app does not run on without its settings, and
does not serve the Go `slimserve.json`, logins included, as a plain file.

#### Scenario: A setting only the Go app read refuses the boot and names it

- **WHEN** an operator starts SlimServe with `SLIMSERVE_CONFIG=/x`
- **THEN** the start fails with a message that names `SLIMSERVE_CONFIG` and links the 1.0.0
  release notes

### Requirement: Health endpoints

Every node SHALL answer `GET /.app/healthz` with 200 while it runs, and `GET /.app/readyz` with 200
while it takes new requests. Both SHALL answer without login, over plain HTTP with HTTPS on, and
without reaching the bucket.

#### Scenario: The health paths answer 200 without login and with S3 unreachable

- **WHEN** login is on, the S3 endpoint refuses connections, and a probe asks for
  `/.app/healthz` and `/.app/readyz`
- **THEN** both answer 200
- **AND** `/` still answers 401

### Requirement: Clean shutdown

On SIGTERM a node SHALL answer `/.app/readyz` with 503 and keep accepting requests for 5 seconds,
so a proxy stops sending to it first. It SHALL then stop accepting and let every open HTTP request
other than the page's live connection, such as a download, run to its end.

#### Scenario: After SIGTERM, /.app/readyz answers 503 while an open download completes

- **WHEN** a client is part way through a 32 MB download and the node gets SIGTERM
- **THEN** `/.app/readyz` answers 503
- **AND** the download still receives every byte

### Requirement: Cluster messages survive a version step

A node SHALL keep serving when another node sends it a cluster message it does not know, as a
node of another version may during a rolling upgrade. An unknown message about S3 changes SHALL
empty that node's S3 cache, so its next request reads the bucket.

#### Scenario: An unknown cluster message empties that node's S3 cache

- **WHEN** a node has a folder listing cached and gets an S3 change message it does not know
- **THEN** the node keeps serving, and its next listing of that folder asks the bucket

### Requirement: Fixed cluster ports

A release SHALL run with no epmd and take cluster connections on port 4370 only, so a network
policy can name the one port. On a node started with distribution on (`RELEASE_DISTRIBUTION` set
to `name` or `sname`) and its own `RELEASE_COOKIE`, `bin/slimserve remote` and `bin/slimserve rpc`
SHALL reach it without taking that port.

#### Scenario: Two replicas cluster through port 4370 with nothing on 4369

- **WHEN** two release containers on one network start with `RELEASE_DISTRIBUTION=name` and one
  cookie, and one connects to the other through `bin/slimserve rpc`
- **THEN** each lists the other
- **AND** each listens on 4370 and nothing listens on 4369

### Requirement: Port table independent of the open-file limit

A release SHALL cap its port table at 65536 whatever the open-file limit, so a container given a
huge open-file limit still boots under a 512 MiB memory limit.

#### Scenario: A container with an open-file limit of 1048576 boots under 512 MiB with a port limit of 65536

- **WHEN** a container starts from the image with `--ulimit nofile=1048576 --memory 512m`
- **THEN** `/.app/healthz` answers 200
- **AND** `:erlang.system_info(:port_limit)` in the release answers 65536

### Requirement: Distribution off by default

A container started from the image SHALL take no cluster connection unless the operator sets
`RELEASE_DISTRIBUTION` to `name` or `sname`.

#### Scenario: A container started with no distribution setting takes no cluster connection

- **WHEN** a container starts from the image with no env
- **THEN** nothing listens on 4370 or 4369
- **AND** `/.app/healthz` answers 200

### Requirement: Distribution needs a cookie

A node started with distribution on and no `RELEASE_COOKIE` SHALL refuse to start.

#### Scenario: A node started with distribution but no cookie refuses to start

- **WHEN** a container starts with `RELEASE_DISTRIBUTION=sname` and no `RELEASE_COOKIE`
- **THEN** it exits non-zero before it listens on 4370

### Requirement: Login age on every node

Every node SHALL judge a login's age by the login time signed into its session cookie, so all
replicas end a login at the same age, and clock skew between nodes moves that end only by the
skew.

#### Scenario: A login made on one node ends on another node at the same age

- **WHEN** `SLIMSERVE_SESSION_DAYS` is 30, a browser logs in on one node, and asks another node for
  `/` 31 days later
- **THEN** the second node sends it to the login page

### Requirement: No login time on any node

Every node SHALL send a session with no login time to the login page, as the login spec's Login age
rule states.

#### Scenario: A session with no login time gets the login page on any node

- **WHEN** a browser sends a session cookie that holds the login digest and no login time
- **THEN** every node sends it to the login page

### Requirement: Watch load

On local storage each replica SHALL hold one inotify watch for each folder in the root that it
follows, and none for a file or for a folder that only a symlink leads to.

#### Scenario: One watch for each folder

- **WHEN** SlimServe has watched a root of 10 folders and a symlink to a folder outside it
- **THEN** it holds 11 inotify watches, the root's included
