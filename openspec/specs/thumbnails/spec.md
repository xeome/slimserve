# thumbnails Specification

## Purpose

SlimServe shows a small preview of each image in a listing. This spec states which files get a
thumbnail, how large it is, and how the disk cache behind it behaves.

## Requirements

### Requirement: On-demand thumbnail

The system SHALL answer `GET <path>?thumb=1` with a WebP no larger than the configured size for a
visible file that is a JPEG, PNG, GIF or WebP by both its name and its content, and with 404 for
any other path. The WebP SHALL carry none of the source's metadata. The system SHALL answer 413
for an image file larger than the configured input size, without decoding it.

#### Scenario: Each image format answers a WebP that fits the configured size

- **WHEN** a client requests the thumbnail of a `.JPG`, `.jpeg`, `.png`, `.gif` or `.webp` file
  larger than the configured size, in landscape or portrait
- **THEN** the answer is 200 with `content-type: image/webp`
- **AND** the longer side of the image is the configured size

#### Scenario: An image smaller than the configured size is not enlarged

- **WHEN** a client requests the thumbnail of an image smaller than the configured size
- **THEN** the answer is a WebP with the image's own width and height

#### Scenario: A path that is not an image answers 404

- **WHEN** a client requests the thumbnail of a text file, a directory, a missing path, or a file
  with an image extension that does not decode
- **THEN** the answer is 404

#### Scenario: A file that holds another format than its name says answers 404

- **WHEN** a client requests the thumbnail of an SVG file named `.png` that references a hidden
  image beside it
- **THEN** the answer is 404

#### Scenario: A thumbnail carries none of the source's metadata

- **WHEN** a client requests the thumbnail of a JPEG that carries EXIF
- **THEN** the WebP in the answer carries no EXIF

#### Scenario: An ignored image answers 404 while its twin answers 200

- **WHEN** a `.slimserveignore` file names one of two images in a directory
- **THEN** the thumbnail of the ignored image answers 404
- **AND** the thumbnail of the other answers 200

#### Scenario: An image over the input size limit answers 413

- **WHEN** a client requests the thumbnail of an image file larger than the configured input size
- **THEN** the answer is 413, whatever the file holds

#### Scenario: The listing shows a thumbnail for each image it can make one for

- **WHEN** a directory holds an image, a text file and an image over the input size limit
- **THEN** its listing shows one thumbnail, for the image, and its URL answers a WebP
- **AND** after the image is overwritten with one of another size, the listing shows a new URL,
  which answers the new picture

### Requirement: Render slots

The system SHALL render at most as many cold thumbnails at once as it has render slots: the smaller
of the CPU cores and half the Erlang VM's dirty I/O schedulers (`+SDio`, 10 by default), so at most
5 by default. A cold thumbnail beyond that SHALL wait for a free slot.

#### Scenario: Cold thumbnails wait for a free render slot

- **WHEN** every render slot is busy and a client requests the thumbnail of `a.png`, which is not
  cached
- **THEN** it renders only after a slot frees, and then answers a WebP

### Requirement: Shared render

On one node, requests for the same cold thumbnail that find its render waiting or running SHALL
share that render and its result, a failure included. A request whose render "Thumbnail cache" would
store SHALL NOT share a render that it does not store.

#### Scenario: Requests that arrive together share one render

- **WHEN** every render slot is busy, 40 clients request the thumbnail of `a.png`, which is not
  cached, and a slot then frees
- **THEN** `a.png` is rendered once
- **AND** all 40 answers carry the same WebP

#### Scenario: A thumbnail that will be stored does not join a render that will not

- **WHEN** a render of `a.png` that began just after `a.png` changed still waits for a slot, and a
  client requests the listing's URL for it 5 seconds after the change
- **THEN** `a.png` is rendered twice
- **AND** the second answer carries `cache-control: private, max-age=31536000, immutable`

### Requirement: Thumbnail caching in the browser

The listing's thumbnail URL SHALL name a version that changes with the file's path, inode, times and
size, or an S3 object's key and ETag, and with the thumbnail size. An answer SHALL carry an ETag of
its bytes, and `cache-control: private, max-age=31536000, immutable` when the URL names the current
version, except for a render that "Thumbnail cache" does not store because its file changed in the
last two seconds, else `private, no-cache`. A matching `If-None-Match` SHALL answer 304.

#### Scenario: A thumbnail is cached by the browser for good

- **WHEN** a client fetches the thumbnail URL that the listing shows for `a.png`
- **THEN** the answer carries `cache-control: private, max-age=31536000, immutable` and an ETag
- **AND** the same thumbnail fetched with `v=old` carries `cache-control: private, no-cache` and
  the same ETag

#### Scenario: A revalidated thumbnail answers 304

- **WHEN** a client requests the thumbnail of `a.png` with `If-None-Match` set to the ETag of its
  last answer
- **THEN** the answer is 304 with no body

### Requirement: Thumbnail cache

The system SHALL serve a repeated thumbnail from disk, with the source's pixel size beside it for
the inspector, make a new one when the source file changes, and keep the cache under its
configured size by deleting the oldest thumbnails. It SHALL NOT store a render of a local file
changed in the last two seconds. The cache SHALL delete only files named like its own. The system
SHALL still answer thumbnails when the cache is down. A cache directory that cannot be made SHALL
stop the start.

#### Scenario: A repeated request is served from the cache

- **WHEN** a client requests the thumbnail of `a.png`, last changed a minute ago, twice
- **THEN** the first answer carries `x-cache: miss` and the second `x-cache: hit`
- **AND** both carry the same bytes

#### Scenario: A thumbnail of a file changed in the last two seconds is not stored

- **WHEN** `a.png` was written a second ago, and a client fetches the thumbnail URL that the listing
  shows for it twice
- **THEN** both answers carry `x-cache: miss` and `cache-control: private, no-cache`

#### Scenario: A thumbnail and its source's pixel size are one cache entry

- **WHEN** a client requests the thumbnail of `a.png` on an empty cache
- **THEN** the cache directory holds one entry for it, so an eviction never keeps the size
  without the thumbnail

#### Scenario: A HEAD on a cold cache renders and stores as a GET does

- **WHEN** a client sends a HEAD for the thumbnail of `a.png`, which is not cached, and then a GET
- **THEN** the HEAD answers 200 WebP with `x-cache: miss`
- **AND** the GET answers `x-cache: hit` with the same ETag

#### Scenario: A changed source file misses the cache

- **WHEN** `a.png` is overwritten with a picture of another size after its thumbnail was cached
- **THEN** the next request answers `x-cache: miss` with a thumbnail of the new image

#### Scenario: A replacement with the same size and time misses the cache

- **WHEN** another image of the same byte size and modification time is moved onto `a.png`, whose
  thumbnail is cached
- **THEN** the next request answers `x-cache: miss` with a thumbnail of the new image

#### Scenario: A thumbnail is served while the cache process is down

- **WHEN** the cache is not running, the thumbnail of `a.png` was cached before, and that of `b.png`
  was not
- **THEN** the thumbnail of `a.png` answers `x-cache: hit`
- **AND** that of `b.png` answers `x-cache: miss`

#### Scenario: A put past the cap deletes the oldest thumbnails

- **WHEN** the cap is 260 bytes, the cache holds thumbnails a and b of 100 bytes each, b has the
  older file time, and a third, c, of 100 bytes is stored
- **THEN** b is deleted from disk
- **AND** a and c stay

#### Scenario: A restart keeps the cache and its cap

- **WHEN** the server starts on a cache directory that holds thumbnails and an unfinished write
- **THEN** the unfinished write is deleted
- **AND** the thumbnails already there count toward the configured size

#### Scenario: Files the cache did not write are left alone

- **WHEN** the cache directory holds a `.tmp` and a `.webp` file not named like a cache entry
- **THEN** both are still there after a start and after an eviction

#### Scenario: A thumbnail is stored and read with its dimensions

- **WHEN** the thumbnail of a 640 × 480 picture is stored
- **THEN** reading it back gives the same bytes and the size 640 × 480

#### Scenario: A cache directory that cannot be made stops the start

- **WHEN** the server starts and the cache directory cannot be made
- **THEN** the cache does not start
- **AND** the error names the directory

#### Scenario: An empty thumbnail cache directory takes the default

- **WHEN** `SLIMSERVE_CACHE_DIR` is set empty
- **THEN** the cache lives in its default folder under the system's temporary folder
