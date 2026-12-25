# live-listing Specification

## Purpose

An open listing page follows its folder without a reload. This spec states how fast it follows,
which changes it shows, and where it goes when its folder disappears.

## Requirements

### Requirement: Live listing

The system SHALL update a connected listing within a second of a file being added to or removed
from its directory, applying the dot-file and ignore rules.

#### Scenario: A file added to and removed from a viewed directory shows and goes

- **WHEN** a browser shows a directory and a file is written into it, then removed
- **THEN** the listing links the file within a second, and then no longer links it

#### Scenario: A subdirectory's listing shows a file added to it

- **WHEN** a browser shows `/sub` and a file is written into `sub`
- **THEN** the listing links the file within a second

#### Scenario: A dot-file and an ignored file never appear

- **WHEN** a browser shows a directory and a dot-file, a file its `.slimserveignore` names and then a visible file are written into it
- **THEN** the listing links the visible file and neither of the other two

#### Scenario: A viewed directory that is removed sends the browser to its parent

- **WHEN** a browser shows `/sub` and `sub` is removed
- **THEN** the browser loads `/` within a second

#### Scenario: A directory reached through a symlink shows a file added to its target

- **WHEN** `link` is a symlink to `sub`, a browser shows `/link` and a file is written into `sub`
- **THEN** the listing links the file within a second

#### Scenario: A viewed directory whose parent is removed sends the browser to the nearest directory left

- **WHEN** a browser shows `/a/b` and `a` is removed
- **THEN** the browser loads `/` within a second, and shows no row of `/a/b`

#### Scenario: A file that sorts first leaves each existing row on its own entry

- **WHEN** a browser shows a folder and a file that sorts before the others is added to it
- **THEN** after the relist each existing row still shows its own entry, so no row is patched with
  another entry's content

#### Scenario: A file name with a line break leaves live updates on

- **WHEN** a file whose name holds a line break is written into `/b`, a browser shows `/b`, and
  `first.txt` and then `second.txt` are written into it
- **THEN** the listing links both

### Requirement: Moved folders

On local storage, after any folder is made, moved or renamed, into the root or out of it included,
the system SHALL keep every open listing following the folder at its address, whatever the folder's
name, unless that folder cannot be watched, two folders swapped names in one step, or the page
reaches it through a symlink and a folder above the symlink's target moved.

#### Scenario: A folder renamed to a name that another folder had is followed

- **WHEN** `b` is removed, `a` is renamed to `b` and then to `d`, a browser shows `/d` or a folder in it,
  and `first.txt` and then `second.txt` are written there
- **THEN** the listing links both

#### Scenario: A folder moved in after another was moved out is followed

- **WHEN** `a` is moved out of the root, another folder is moved in as `x`, a browser shows `/x`, and
  `first.txt` and then `second.txt` are written into it
- **THEN** the listing links both

#### Scenario: A folder made inside a folder made at the same moment is followed

- **WHEN** `mkdir -p` makes `/1/2/3/4`, a browser shows it, and `first.txt` and then `second.txt` are
  written into it
- **THEN** the listing links both

#### Scenario: A folder with a line break in its name is followed

- **WHEN** a folder whose name holds a line break is made, a browser shows it, and `first.txt` and then
  `second.txt` are written into it
- **THEN** the listing links both

#### Scenario: A page on a folder that is moved away goes to its parent

- **WHEN** a browser shows `/a` and `a` is moved out of the root
- **THEN** the browser loads `/`

#### Scenario: A page on a symlink whose target folder is moved away goes to its parent

- **WHEN** `link` is a symlink to `a/child`, a browser shows `/link`, and `child` is moved out of the root
- **THEN** the browser loads `/`

#### Scenario: A page below a folder that is swapped for another follows the new one

- **WHEN** a browser shows `/site/images`, `site` is moved out of the root and another folder that holds
  `images` is moved in as `site`
- **THEN** the listing shows the files of the new `images`

### Requirement: Failed watch

When the served folder cannot be watched, at the start or later, the system SHALL log an error and
SHALL keep serving files, without live updates. When only one folder in it cannot be read, the system
SHALL log an error that names it and SHALL keep the other folders live.

#### Scenario: A served folder that cannot be read leaves the app up and logs an error

- **WHEN** SlimServe starts on a folder that holds `a.txt` and that it may enter but not read
- **THEN** it logs an error, answers `/a.txt` with the file and sends no live updates

#### Scenario: A folder that cannot be read leaves the others live

- **WHEN** `/a/child` cannot be read when SlimServe starts, a browser shows `/b` and `first.txt` is
  written into it
- **THEN** an error names `a/child` and the listing links `first.txt`

#### Scenario: A served folder that is moved away is logged as an error

- **WHEN** the served folder is renamed while SlimServe runs
- **THEN** it logs an error

### Requirement: Changed rows

After a change in its folder, a connected listing SHALL be sent only the rows that are new, are gone
or show something different from what it was last sent, and SHALL show every row once and in listing
order.

#### Scenario: One added file sends one row

- **WHEN** a browser shows a folder and one file is added to it
- **THEN** the update carries that file's row and no row whose content is the same

#### Scenario: A file replaced by a folder of its name takes the folder's place

- **WHEN** a browser shows `a.txt` and `z`, and the file `z` is replaced by a folder `z`
- **THEN** `z` is listed once, before `a.txt`

#### Scenario: A rename beside another change keeps every row in order

- **WHEN** a browser has `z` selected in a folder of `b`, `h` and `z`, `g` is written into it and the
  browser renames `z` to `a`
- **THEN** the listing shows `a`, `b`, `g`, `h` in that order and `a` is selected

### Requirement: Compressed live connection

Over the live WebSocket, a large message to a browser that can unpack it SHALL be sent gzipped. The
server SHALL decline a browser's offer to compress what it sends, so a small message from outside
never unpacks into a large one and an upload arrives whatever it holds.

#### Scenario: Opening a folder of 1,000 files sends less than 150 KB

- **WHEN** a browser opens a folder of 1,000 files over the live WebSocket
- **THEN** it is sent every row in less than 150 KB
- **AND** a page that cannot unpack gzip is sent the same rows uncompressed

#### Scenario: An upload that compresses well arrives

- **WHEN** a browser that offers permessage-deflate uploads 64,000 zeros
- **THEN** the live connection stays open and takes them

#### Scenario: The browser's offer to compress what it sends is declined

- **WHEN** a browser opens the live WebSocket and offers permessage-deflate
- **THEN** the connection opens without it
