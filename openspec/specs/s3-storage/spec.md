# s3-storage Specification

## Purpose

SlimServe can serve a private bucket of an S3-compatible store, MinIO included, instead of a
folder on disk. The store SHALL honour `If-Match` on a GET, because that is how the server learns
that an object changed in the bucket directly. It SHALL honour `If-None-Match` on a PUT and on a
CompleteMultipartUpload. It SHALL accept `If-Match` on a DELETE, which it may ignore, and
`x-amz-copy-source-if-match` on a part copy. A store that rejects either of those two cannot
delete or move files. This spec states the settings, how a bucket lists
and downloads, how the server keeps the store's work low, and how writes behave on a store. How
fresh a listing is across nodes, and after an edit made in the bucket directly, is the system
spec's. A folder move checks the folder's new name once and then moves each key as a file move
does, so a folder with files made at the same moment under that name can be merged into, and a file
uploaded or moved at the same moment under the target name is hidden by the folder.

## Requirements

### Requirement: Serving a bucket

With `SLIMSERVE_STORAGE=s3` a server SHALL serve `SLIMSERVE_S3_BUCKET` with `AWS_ACCESS_KEY_ID`
and `AWS_SECRET_ACCESS_KEY`, all required, `AWS_REGION` (default `us-east-1`),
`AWS_SESSION_TOKEN`, and `AWS_ENDPOINT_URL_S3` for a store other than AWS, and needs no root.
Requests SHALL be path-style, so the endpoint names the store, not the bucket. Local storage MUST
stay the default.

#### Scenario: An S3 server needs no root, and takes its bucket and the standard AWS variables

- **WHEN** a server starts with `SLIMSERVE_STORAGE=s3`, a bucket, an endpoint and credentials, and
  no root
- **THEN** it serves that bucket from that endpoint with those credentials, in `us-east-1`

#### Scenario: An S3 server without a bucket or credentials, or an unknown backend, refuses to boot

- **WHEN** a server starts on S3 without `SLIMSERVE_S3_BUCKET` or `AWS_SECRET_ACCESS_KEY`, or with
  `SLIMSERVE_STORAGE` naming an unknown backend
- **THEN** it refuses to boot, naming the variable

#### Scenario: A local server is still the default and still needs an existing root

- **WHEN** a server starts with no `SLIMSERVE_STORAGE`
- **THEN** it serves local storage
- **AND** a production server started with `PHX_SERVER` refuses to boot when `SLIMSERVE_ROOT`
  names a missing path

#### Scenario: A bucket that redirects to its regional host answers 502

- **WHEN** a bucket on AWS lives in another region and `AWS_ENDPOINT_URL_S3` is unset, so requests
  go to the global host
- **THEN** every request answers 502, until the endpoint names the bucket region's host

### Requirement: Bucket listing

A bucket listing SHALL show folders first, each folder once even where a key is both an object
and a prefix, and drop each folder's own marker. The object at that key is neither listed nor
served while any key is under that prefix; a GET of the name answers the folder.
`.slimserveignore` objects and hidden names SHALL work as on disk, and a key whose name is not
valid UTF-8, or holds a NUL, SHALL not be listed.

#### Scenario: A bucket lists folders first and drops each folder's own marker

- **WHEN** a bucket holds files, a name with a space and a plus, folders with markers and an
  empty folder
- **THEN** the root lists the folders first and then the files, and each folder lists no marker
- **AND** each file downloads through its link

#### Scenario: A bucket hides dot-names, ignored paths and invalid names, and refuses them by URL

- **WHEN** a bucket holds an ignore object, dot-names, an ignored folder and file, and a visible file
- **THEN** the root lists only the visible file
- **AND** each hidden path, a NUL path, a missing path and an encoded slash answer 404

#### Scenario: A name that is both an object and a prefix is listed once, as a folder

- **WHEN** the store lists one name as both an object and a prefix
- **THEN** the listing shows it once, as a folder

#### Scenario: A bucket ignore file that is not valid UTF-8 hides what is in its folder

- **WHEN** a folder's ignore object is not valid UTF-8
- **THEN** the folder is listed, it lists nothing, and its files answer 404

#### Scenario: A bucket listing follows the store past its first page

- **WHEN** a folder holds 1001 objects
- **THEN** it lists all of them in order, and the last downloads

#### Scenario: The tree and the card show a bucket's folders and files, and a change lists no unchanged subfolder again

- **WHEN** a browser opens a bucket folder
- **THEN** the tree and the "In this folder" card count its visible entries as on disk
- **AND** after a change in that folder, the bucket gets no listing request for an unchanged
  subfolder or sibling

#### Scenario: On a bucket, an unfolded level drops a subfolder another page deletes

- **WHEN** a page unfolds a bucket folder and another page deletes one of its subfolders
- **THEN** the tree drops that subfolder within a second

#### Scenario: On a bucket, an image's kind line carries its pixel size once its thumbnail is made

- **WHEN** a guest selects a bucket PNG before and after its thumbnail is made
- **THEN** the kind line reads "PNG image" first, and then "PNG image · 200 × 100"

### Requirement: Download cache

A file up to 100 MB SHALL be kept in `SLIMSERVE_DOWNLOAD_CACHE_DIR`, up to
`SLIMSERVE_DOWNLOAD_CACHE_MB` (default 1024), once a client downloads it whole or its thumbnail is
made, so a repeat download, ranged or not, reads no bytes from the store. Larger files, misses the
cache has no room for, and a range of a file not yet kept SHALL stream through, fetching only the
bytes asked for. A HEAD SHALL fetch no body, and a HEAD of a kept file SHALL answer from the cache.

#### Scenario: A small file is fetched once, then a range of it comes from the cache

- **WHEN** a client downloads the 10-byte `digits.txt`, and then asks for `bytes=2-5` of it
- **THEN** the first answer misses with the type `text/plain` and `Accept-Ranges: bytes`
- **AND** the second answers `2345` from the cache, with no GET to the store

#### Scenario: A range of an uncached file fetches only that range and keeps nothing

- **WHEN** a client asks for `bytes=2-5` of the uncached 10-byte `digits.txt`, and then for all of it
- **THEN** the store gets one GET for the first answer, for `bytes=2-5`
- **AND** the second answer misses

#### Scenario: A miss the cache has no room for streams, with the normalized range pinned to the ETag

- **WHEN** the cache is full and a client asks for `bytes=-3` of the 10-byte `digits.txt`
- **THEN** the answer streams `789`, with its length and `Content-Range: bytes 7-9/10`
- **AND** the store gets a path-style GET for `bytes=7-9` with `If-Match` on the object's ETag

#### Scenario: A HEAD that would stream answers with GET's status and headers but fetches no body

- **WHEN** the cache is full and a client sends a HEAD for `digits.txt`
- **THEN** it gets the GET's status and headers with no body, and the store gets no GET

#### Scenario: A HEAD on an uncached small file fetches and caches nothing

- **WHEN** a client sends a HEAD for the uncached 10-byte `digits.txt`, and then a GET
- **THEN** the HEAD gets the GET's status and headers and its length, with no GET to the store
- **AND** the GET still misses

#### Scenario: A streamed answer with the wrong length is refused before any header

- **WHEN** the cache is full, a client asks for `bytes=2-5`, and the store's answer carries
  `Content-Length: 5`
- **THEN** the client gets 502, with no range, length or cache header

#### Scenario: An empty download cache directory takes the default

- **WHEN** `SLIMSERVE_DOWNLOAD_CACHE_DIR` is set empty
- **THEN** the cache lives in its default folder under the system's temporary folder

#### Scenario: A kept file is served from the cache with its bytes, and a file never kept misses

- **WHEN** the cache holds one file
- **THEN** a download of it reads its bytes from the cache folder
- **AND** a download of any other file misses

#### Scenario: While one download fills the cache, another miss gets no room, and gets room once the first ends

- **WHEN** one download holds the whole cache, another file misses, and then the first download ends
- **THEN** the other miss gets no room in the cache
- **AND** a miss after the first download ends gets room

#### Scenario: A download that ends early leaves no partial file, and a file the size of the cache still fits

- **WHEN** a download holding room in the cache ends before it is done
- **THEN** no partial file stays in the cache folder
- **AND** a file as large as the whole cache can still be kept

#### Scenario: Eviction takes the least recently downloaded file, and never one being sent

- **WHEN** the cache is full and another file is fetched
- **THEN** the file least recently downloaded goes, but never one a client is still receiving

#### Scenario: A file larger than the whole cache is not kept and evicts nothing

- **WHEN** a file is larger than the whole cache
- **THEN** it is not kept, and the cache keeps every file it had

#### Scenario: A cache directory removed from outside is made again

- **WHEN** the cache folder is deleted while the server runs, and a file is fetched
- **THEN** the folder is made again, and a file can be written there again

#### Scenario: Two misses of one file at once keep one copy, and a file that fills the rest still fits

- **WHEN** two clients miss on the same file at once and both keep it
- **THEN** the cache serves one copy of it
- **AND** a file that fills the rest of the cache can still be kept

#### Scenario: The download cache defaults to 1024 MB

- **WHEN** `SLIMSERVE_DOWNLOAD_CACHE_MB` is unset
- **THEN** the cache holds up to 1024 MB

### Requirement: Streamed downloads

A streamed file SHALL be read from the store in pieces of at most 5 MB, each after the client has
taken the one before, so a slow client never makes the server hold the file. Renaming, deleting or
replacing a file through SlimServe SHALL break a streamed download of it that still has a piece to
read from the store.

#### Scenario: A client that stops reading leaves the rest of a large file unrequested

- **WHEN** a client reads the first 5 MB of a streamed 40 MB file and then stops reading
- **THEN** the store gets no GET for the bytes from 20971520 on, and each GET it does get asks for at
  most 5 MB

#### Scenario: A streamed download whose first piece is cut short answers 502

- **WHEN** the cache is full, a client downloads the 10-byte `digits.txt`, and the store's body ends
  after 4 bytes
- **THEN** the client gets 502, with no byte of the file

#### Scenario: A later piece that stays cut short closes an HTTP/1 connection

- **WHEN** a client downloads a streamed 6 MB file, and every answer to the GET for its last 1 MB ends
  early
- **THEN** an HTTP/1 client sees the connection close after a 200 and part of the body

#### Scenario: Deleting a file through SlimServe breaks a streamed download of it

- **WHEN** a writer deletes a 40 MB file after a client got the first 5 MB of its streamed download
- **THEN** the client's connection breaks before the file is complete

### Requirement: Object changed in the bucket directly

A download or thumbnail that finds its object changed in the bucket since the server last read it
(the store answers 412) SHALL fail that request, with 502 for a download and 503 for a thumbnail.
One that finds its object gone (404) SHALL answer 404. A streamed download past its first piece, with a
piece still to read, SHALL break its connection instead. In each case the next request SHALL read the
object again.

#### Scenario: A download replaced directly in the bucket answers its new bytes on the next request

- **WHEN** the server has read `digits.txt`, the object is overwritten in the bucket directly, and a
  client downloads it twice
- **THEN** the first download answers 502
- **AND** the second answers 200 with the new bytes

#### Scenario: An object replaced in the bucket during a streamed download breaks it, and the next request gets the new bytes

- **WHEN** a client downloads a streamed 6 MB file, and the object is overwritten in the bucket directly
  after its first 5 MB
- **THEN** the client's connection breaks after a 200 and part of the body
- **AND** the next download answers 200 with the new bytes

#### Scenario: An object deleted directly from the bucket answers 404

- **WHEN** the server has read `digits.txt`, the object is deleted in the bucket directly, and a
  client downloads it
- **THEN** the download answers 404

### Requirement: Bucket thumbnails

Thumbnails of bucket images SHALL behave as on disk, and an image too big to cache SHALL answer 503
with no fetch.

#### Scenario: A thumbnail HEAD on a miss fetches, renders and stores as a GET does

- **WHEN** a client sends a HEAD for the thumbnail of `one.png`, which is not cached, over HTTP/1,
  then a GET, and the same for `two.png` over HTTP/2
- **THEN** each HEAD fetches the image and answers 200 WebP with `x-cache: miss` and the GET's length
- **AND** each GET answers `x-cache: hit` with no fetch

#### Scenario: A thumbnail HEAD for an image too big to cache answers the GET's 503 and fetches nothing

- **WHEN** a bucket image is over 100 MB and under the thumbnail input limit
- **THEN** a HEAD and a GET of its thumbnail both answer 503, and the image is never fetched

#### Scenario: A replaced image gets a new thumbnail URL and the new thumbnail

- **WHEN** a writer deletes a bucket image whose thumbnail is cached and uploads another at its name
- **THEN** the listing shows a new thumbnail URL, which misses and shows the new image

### Requirement: Listing cache

The server SHALL keep each folder's listing and ignore rules and ask the store again only for what
a SlimServe write changed, or an object a download or thumbnail found changed or gone, with its
folder's listing and, for a gone object, the folders above it. Other nodes drop it too. An open
page SHALL show a write at its next update and keep its rows while the store fails. It SHALL add no
request to the store while idle, and after a write SHALL read from the store only what the write
dropped.

#### Scenario: A listing read before a change is not served after it

- **WHEN** a change lands while a listing is being read from the store
- **THEN** the next listing shows the change

#### Scenario: A fresh listing reads each folder's ignore object once

- **WHEN** a folder is listed with nothing cached
- **THEN** the store gets one read of each ignore object on its path

#### Scenario: After an upload, another folder lists again with no request to the bucket

- **WHEN** a writer uploads into one folder
- **THEN** listing another folder shows its file, and looking that file up again finds it, with no
  request to the bucket

#### Scenario: After an upload, only its own folder's listing is read from the store again

- **WHEN** a writer uploads into a folder two levels down, and each level is then listed
- **THEN** the store gets one listing request, for that folder alone

#### Scenario: A delete that empties an implicit folder leaves it absent

- **WHEN** a writer deletes the last file of a folder that has no marker
- **THEN** its parent no longer lists the folder
- **AND** the folder answers 404

#### Scenario: A folder emptied just before an upload into it lists again once the upload lands

- **WHEN** a folder's last file is deleted just before an upload into it lands
- **THEN** the parent lists the folder again, and the folder resolves

#### Scenario: A folder move makes the names under its destination resolve

- **WHEN** a name under a folder was looked up and missing, and a folder is moved there
- **THEN** that name resolves to the moved file

#### Scenario: After an upload wakes a page, its first listing reads the folder from the bucket once and shows the new file

- **WHEN** a writer uploads into a folder an open page shows
- **THEN** the page is woken
- **AND** its first listing after the wake sends one listing request for that folder and shows the
  new file and the old one
- **AND** a second listing sends none

#### Scenario: A burst of uploads into one folder gets one listing request, and the open page shows all three

- **WHEN** a writer uploads three files at once into a folder an open page shows
- **THEN** the store gets one listing request for that folder, and the page lists all three

#### Scenario: After a malformed listing answer, the folder is listed from the store again and the server keeps serving

- **WHEN** the store answers a folder's listing malformed after a write
- **THEN** the server keeps serving, and the next listing of that folder asks the store again and
  shows every file in it

#### Scenario: An open bucket page shows a write with one listing request to the bucket

- **WHEN** a writer uploads into a folder an open page shows
- **THEN** the page lists the new file
- **AND** the bucket gets one listing request for that folder beyond those the write itself makes

#### Scenario: While a bucket page sits open and idle, the bucket gets no request

- **WHEN** a bucket page sits open and idle with nothing cached
- **THEN** the bucket gets no request

#### Scenario: An open bucket page shows an upload whose answer was lost

- **WHEN** an upload lands in the store but its answer never comes back
- **THEN** the upload reports a failure, and the open page and the next listing show the file

#### Scenario: An open bucket page drops a file whose delete's answer was lost

- **WHEN** a delete lands in the store but its answer never comes back
- **THEN** the delete reports a failure, and the open page and the next listing drop the file

#### Scenario: An open bucket page keeps its rows while the bucket fails

- **WHEN** the store starts failing right after an upload, and the page lists again
- **THEN** the page keeps the rows it had

#### Scenario: An open bucket page lists a folder it could not read again once the store recovers

- **WHEN** a page could not list its folder because the store failed, and the store recovers
- **THEN** the page lists the folder, the new file included

#### Scenario: A delete of the open bucket folder sends the page to the nearest folder

- **WHEN** a page shows the bucket folder `/p` and `p` is deleted
- **THEN** the page loads `/`, and shows no row of `/p`

#### Scenario: A store error while finding the nearest folder keeps the rows

- **WHEN** a page's folder seems gone and the store fails while the page looks for the nearest folder
- **THEN** the page keeps its rows

#### Scenario: A write in the open folder counts none of its unchanged subfolders again

- **WHEN** a writer uploads into a folder an open page shows, with nothing cached
- **THEN** the store is asked for no listing of its subfolders or of other folders

#### Scenario: A change made while the page lists its folder still reaches the page

- **WHEN** a change lands right after a page's own listing of its folder comes back from the store
- **THEN** the page shows the change

### Requirement: Conditional writes

Every upload, new folder and move SHALL send `If-None-Match` on its write, so the store refuses
to overwrite an existing key. Every part copy SHALL send the source's ETag as
`x-amz-copy-source-if-match`. Every delete SHALL read the object again and compare its ETag with
the one it found, and SHALL then send a DELETE that carries `If-Match`.

#### Scenario: A file replaced after the delete found it is kept

- **WHEN** `a.txt` is replaced in the bucket after a delete looked it up and before the delete's
  own check
- **THEN** the delete reports a failure and the new `a.txt` stays

#### Scenario: A request right after a refused write is answered

- **WHEN** the store refuses a move's write to `f.txt` with 412 and closes its connection
- **THEN** a download of `a.txt` right after it is answered

#### Scenario: An upload or a new folder onto a name taken after the fresh check is refused, and the winner stays

- **WHEN** another writer takes the name right after an upload's or a new folder's last check
- **THEN** the upload shows an error, and the other writer's file and folder stay

### Requirement: Bucket writes

Bucket writes SHALL behave as on disk, except as this spec states. A move SHALL be a copy then a
delete, key by key, and files over 5 GiB SHALL copy in 5 GiB parts. A folder move or delete SHALL
work on at most ten keys at once. A move SHALL start no further key after one fails, and SHALL
finish those it started unless the server stops or the page fails. The wait for a part copy SHALL
be 15 seconds and 1 more for each MB. A move or delete that fails part-way SHALL say so and leave
what it did.

#### Scenario: On a bucket, a writer uploads, makes a folder, moves a file there and back and deletes it, and another page follows

- **WHEN** a writer uploads a file, makes a folder, moves the file into it, moves it back and
  deletes it
- **THEN** the bucket holds each result in turn, with no error
- **AND** a second open page lists each result within a second

#### Scenario: A folder moves key by key to the exact new keys, markers and dot-files included

- **WHEN** a writer moves a folder into itself, and then into a sibling whose name starts the same
- **THEN** the first is refused with an error
- **AND** every key of the folder, markers, dot-files and names with spaces and plus signs
  included, is at the new prefix and nowhere else

#### Scenario: A folder holding a file its ignore rules hide does not move, even when the cached rules are older

- **WHEN** an ignore object that hides a file in a folder appears after the page listed, and a
  writer moves the folder
- **THEN** the bucket is unchanged

#### Scenario: A move uses the entry's kind now, not the kind the page listed

- **WHEN** a page listed a name as a file, the name became a folder, and a writer moves it to a
  name off the upload type list
- **THEN** the folder moves

#### Scenario: A bucket folder with files is deleted only after the bar that counts them, and asks again after a change

- **WHEN** a writer deletes an empty folder, and then a folder with two files
- **THEN** the empty folder goes at once, and the other asks with a count of 2
- **AND** a file added before the confirm makes the bar ask again with 3, and a second confirm
  deletes everything

#### Scenario: A folder holding only empty folders is deleted at once

- **WHEN** a writer deletes `sub/`, whose only keys are `sub/` and `sub/deep/`
- **THEN** both keys leave the bucket with no confirm bar

#### Scenario: A folder delete that fails for one key reports a partial outcome and keeps that key

- **WHEN** a folder delete is confirmed and the store refuses one of its keys
- **THEN** that key stays, the rest go, and the page says part of the change was refused

#### Scenario: A folder move that fails for one file keeps every file once and starts no more

- **WHEN** a writer moves a folder of 40 files and the store refuses the copy of the 15th
- **THEN** every file is in the bucket exactly once, at its old key or its new one, the last file is
  still at its old key, and the move answers that part of it was refused

#### Scenario: A large file whose copy takes longer than 15 seconds moves

- **WHEN** a writer moves a file of 20 MB and the store takes 17 seconds to copy it
- **THEN** the file is at its new key only

#### Scenario: A file over 5 GiB moves in 5 GiB parts

- **WHEN** a writer moves a file over 5 GiB
- **THEN** it is copied in parts of at most 5 GiB, and then the old key is deleted
