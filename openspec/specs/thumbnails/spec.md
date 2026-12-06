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

### Requirement: Thumbnail caching in the browser

The listing's thumbnail URL SHALL name a version that changes with the file's path, inode, times
and size, or an S3 object's key and ETag, and with the configured thumbnail size. A thumbnail answer
SHALL carry an ETag of its bytes, and `cache-control: private, max-age` of up to one day when the
URL names the current version, else `private, no-cache`. A matching `If-None-Match` SHALL answer
304. A same-second, same-size overwrite keeps the version, so its old thumbnail can show for a day.

#### Scenario: A thumbnail is cached by the browser for up to a day

- **WHEN** a client fetches the thumbnail URL that the listing shows for `a.png`
- **THEN** the answer carries `cache-control: private, max-age=86400` and an ETag
- **AND** the same thumbnail fetched with `v=old` carries `cache-control: private, no-cache` and
  the same ETag

#### Scenario: A revalidated thumbnail answers 304

- **WHEN** a client requests a thumbnail with `If-None-Match` set to the ETag of its last answer
- **THEN** the answer is 304 with no body

### Requirement: Thumbnail cache

The system SHALL serve a repeated thumbnail from disk, with the source's pixel size beside it for
the inspector, make a new one when the source file changes, and keep the cache under its
configured size by deleting the oldest thumbnails. The cache SHALL delete only files named like
its own. The system SHALL still answer thumbnails when the cache is down or its directory cannot
be made.

#### Scenario: A repeated request is served from the cache

- **WHEN** a client requests the same thumbnail twice
- **THEN** the first answer carries `x-cache: miss` and the second `x-cache: hit`
- **AND** both carry the same bytes

#### Scenario: A thumbnail and its source's pixel size are one cache entry

- **WHEN** a client requests a thumbnail on an empty cache
- **THEN** the cache directory holds one entry for it, so an eviction never keeps the size
  without the thumbnail

#### Scenario: A HEAD on a cold cache renders and caches nothing

- **WHEN** a client sends a HEAD for a thumbnail that is not cached, and then a GET
- **THEN** the HEAD answers the GET's status and content type with `x-cache: miss`
- **AND** the GET still misses, so the HEAD stored nothing

#### Scenario: A changed source file misses the cache

- **WHEN** an image is replaced after its thumbnail was cached
- **THEN** the next request answers `x-cache: miss` with a thumbnail of the new image

#### Scenario: A replacement with the same size and time misses the cache

- **WHEN** another image of the same byte size and modification time is moved onto a cached image
- **THEN** the next request answers `x-cache: miss` with a thumbnail of the new image

#### Scenario: A thumbnail is served while the cache process is down

- **WHEN** the cache is not running
- **THEN** a thumbnail cached before answers `x-cache: hit`
- **AND** one not cached answers `x-cache: miss`

#### Scenario: A put past the cap deletes the oldest thumbnails

- **WHEN** storing a thumbnail takes the cache over its configured size
- **THEN** the thumbnails with the oldest file times are deleted from disk until the cache is under it
- **AND** the thumbnail just stored stays

#### Scenario: A restart keeps the cache and its cap

- **WHEN** the server starts on a cache directory that holds thumbnails and an unfinished write
- **THEN** the unfinished write is deleted
- **AND** the thumbnails already there count toward the configured size

#### Scenario: Files the cache did not write are left alone

- **WHEN** the cache directory holds a `.tmp` and a `.webp` file not named like a cache entry
- **THEN** both are still there after a start and after an eviction

#### Scenario: A thumbnail is stored and read with its dimensions

- **WHEN** a thumbnail is stored with its source's width and height
- **THEN** a lookup returns the same bytes, and the source's width and height beside them

#### Scenario: A cache directory that cannot be made leaves the server without a cache

- **WHEN** the server starts and the cache directory cannot be made
- **THEN** the cache still starts
- **AND** a stored thumbnail is dropped and a lookup misses

### Requirement: Thumbnail cache directory

The system SHALL make a thumbnail cache directory it creates readable only by its own user, and
SHALL leave the mode of an existing directory as it is. It SHALL refuse
a directory that is a symlink, owned by another user, or writable by group or others, at start and
when it makes the directory again, and then answer thumbnails without the cache.

#### Scenario: A cache directory another user could write to is refused

- **WHEN** the server starts on a cache directory with mode 0777
- **THEN** a stored thumbnail is dropped and a lookup misses
- **AND** the directory stays empty

### Requirement: Thumbnail age

The system SHALL render a thumbnail again when its stored copy was made a day ago or more. When
that render fails, the system SHALL serve the stored copy with `max-age=0`. A HEAD on a stored copy
a day old or more SHALL render nothing and SHALL answer from the stored copy with `max-age=0`.

#### Scenario: A thumbnail entry older than a day is rendered again

- **WHEN** a client requests a thumbnail whose stored copy was made a day ago
- **THEN** the answer is a new rendering of the image
- **AND** the next request answers `x-cache: hit` with the new rendering

#### Scenario: An old thumbnail whose source no longer renders is served with max-age=0

- **WHEN** a client requests a thumbnail whose stored copy was made a day ago, and the source file now holds the text `not an image`
- **THEN** the answer is the stored copy
- **AND** it carries `cache-control` with `max-age=0`

#### Scenario: A HEAD on an old thumbnail renders nothing

- **WHEN** a client sends a HEAD for a thumbnail whose stored copy was made a day ago
- **THEN** the answer is 200 with `cache-control` `max-age=0`
- **AND** the stored copy is unchanged on disk
