//! Reading and writing content chunk by chunk.

mod common;

use std::cell::{Cell, RefCell};
use std::io::{self, Read};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    Code, Container, Content, ContentReader, CreateOptions, Error, FileOptions, Id, RandomSource, ReadOptions,
    VersionOptions,
};
use common::*;

const TEXT: &[u8] = b"0123456789abcdefghij!"; // 21 bytes, 6 chunks of 4

fn streaming_container() -> (Container, TempPath) {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    (c, t)
}

fn read_all(c: &Container, file: Id, options: ReadOptions) -> amqhora::Result<Vec<u8>> {
    let mut r = c.open_reader(file, options)?;
    let mut out = Vec::new();
    r.read_to_end(&mut out).map_err(Error::from)?;
    Ok(out)
}

/// Counts the reads that return data.
struct Counting<'a> {
    r: ContentReader<'a>,
    reads: usize,
}

impl Read for Counting<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.r.read(buf)?;
        if n > 0 {
            self.reads += 1;
        }
        Ok(n)
    }
}

#[test]
fn read_all_or_part_across_chunks() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(read_all(&c, f, ReadOptions::new()).unwrap(), TEXT);
    // one read per chunk
    let mut counter = Counting { r: c.open_reader(f, ReadOptions::new()).unwrap(), reads: 0 };
    assert_eq!(counter.r.content_size(), 21);
    io::copy(&mut counter, &mut io::sink()).unwrap();
    assert_eq!(counter.reads, 6);
    for (options, want) in [
        (ReadOptions::new().range(3, 9), "345678"),
        (ReadOptions::new().start_at(20), "!"),
        (ReadOptions::new().start_at(21), ""),
        (ReadOptions::new().range(4, 8), "4567"),
        (ReadOptions::new().range(5, 5), ""),
    ] {
        assert_eq!(read_all(&c, f, options).unwrap(), want.as_bytes(), "{options:?}");
    }
    for options in [ReadOptions::new().start_at(22), ReadOptions::new().range(5, 4), ReadOptions::new().range(0, 22)] {
        let err = c.open_reader(f, options).unwrap_err();
        assert!(matches!(err, Error::InvalidArgument(_)), "out of range: {err}");
    }
    let empty = c.create_file(Id::ROOT, "empty", FileOptions::new()).unwrap();
    assert!(read_all(&c, empty, ReadOptions::new()).unwrap().is_empty());
    let folder = c.create_folder(Id::ROOT, "folder").unwrap();
    assert_eq!(code(c.open_reader(folder, ReadOptions::new())), Code::NotAFile);
    assert_eq!(code(c.open_reader(f, ReadOptions::new().version(Id::ROOT))), Code::NotFound);
}

#[test]
fn reader_of_an_older_version() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.set_keep_copies(f, None).unwrap();
    let v1 = c.write(f, b"first", VersionOptions::new().media_type("text/plain")).unwrap();
    c.write(f, b"second", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(read_all(&c, f, ReadOptions::new().version(v1).start_at(1)).unwrap(), b"irst");
}

#[test]
fn whole_read_checks_the_hash() {
    let (c, t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    raw_sql(&t.path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
    assert_eq!(code(read_all(&c, f, ReadOptions::new())), Code::Corrupt);
    // a part is not checked against the hash
    assert_eq!(read_all(&c, f, ReadOptions::new().range(0, 4)).unwrap(), b"HELL");
    raw_sql(&t.path, "DELETE FROM blob_chunks WHERE seq = 2");
    assert_eq!(code(read_all(&c, f, ReadOptions::new().start_at(4))), Code::Corrupt, "missing chunk");
}

/// Every part `next_chunk` gives until the end.
fn chunks(r: &mut ContentReader<'_>) -> io::Result<Vec<Vec<u8>>> {
    let mut out = Vec::new();
    while let Some(part) = r.next_chunk()? {
        assert!(!part.is_empty(), "an empty part");
        out.push(part);
    }
    Ok(out)
}

#[test]
fn next_chunk_gives_the_chunks_within_the_range() {
    let (c, t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let parts = chunks(&mut r).unwrap();
    assert_eq!(parts.iter().map(Vec::len).collect::<Vec<_>>(), [4, 4, 4, 4, 4, 1]);
    assert_eq!(parts.concat(), TEXT);
    assert_eq!(r.next_chunk().unwrap(), None, "the end again");
    let mut r = c.open_reader(f, ReadOptions::new().range(3, 9)).unwrap();
    assert_eq!(chunks(&mut r).unwrap(), [b"3".to_vec(), b"4567".to_vec(), b"8".to_vec()]);
    // mixed with read: what is left of the chunk, then the next
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut two = [0; 2];
    r.read_exact(&mut two).unwrap();
    assert_eq!(&two, b"01");
    assert_eq!(r.next_chunk().unwrap().unwrap(), b"23");
    assert_eq!(r.next_chunk().unwrap().unwrap(), b"4567");
    // the hash check at the end, and the same error after it
    raw_sql(&t.path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let err = chunks(&mut r).unwrap_err();
    assert_eq!(Error::from_io(&err).and_then(Error::code), Some(Code::Corrupt));
    let again = r.next_chunk().unwrap_err();
    assert_eq!(Error::from_io(&again).and_then(Error::code), Some(Code::Corrupt));
}

#[test]
fn take_check_moves_the_hash_check_to_the_caller() {
    let (c, t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut check = r.take_check().unwrap();
    assert!(r.take_check().is_none(), "taken once");
    for part in chunks(&mut r).unwrap() {
        check.update(&part);
    }
    check.finish().unwrap();
    // only before the first read, and only for the whole content
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    r.next_chunk().unwrap();
    assert!(r.take_check().is_none(), "after a read");
    assert!(c.open_reader(f, ReadOptions::new().range(0, 4)).unwrap().take_check().is_none(), "a range");
    let empty = c.create_file(Id::ROOT, "empty", FileOptions::new()).unwrap();
    assert!(c.open_reader(empty, ReadOptions::new()).unwrap().take_check().is_none(), "no content");
    // empty content has a check like any other
    c.write(empty, b"", VersionOptions::new().media_type("text/plain")).unwrap();
    c.open_reader(empty, ReadOptions::new()).unwrap().take_check().expect("empty content").finish().unwrap();
    // too little, or other bytes, is CORRUPT
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut check = r.take_check().unwrap();
    check.update(&TEXT[..20]);
    assert_eq!(check.finish().unwrap_err().code(), Some(Code::Corrupt));
    // damaged content: the reader no longer notices, the check does
    raw_sql(&t.path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut check = r.take_check().unwrap();
    for part in chunks(&mut r).unwrap() {
        check.update(&part);
    }
    assert_eq!(check.finish().unwrap_err().code(), Some(Code::Corrupt));
}

#[test]
fn take_check_of_sealed_content() {
    let (c, _t) = streaming_container();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)).unwrap();
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut check = r.take_check().unwrap();
    let parts = chunks(&mut r).unwrap();
    assert_eq!(parts.concat(), TEXT);
    for part in &parts {
        check.update(part);
    }
    check.finish().unwrap();
}

/// Gives its parts one read at a time, the last one byte by byte.
struct Pieces(Vec<Vec<u8>>);

impl Read for Pieces {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let last = self.0.len() == 1;
        let Some(first) = self.0.first_mut() else {
            return Ok(0);
        };
        let n = buf.len().min(first.len()).min(if last { 1 } else { usize::MAX });
        buf[..n].copy_from_slice(&first[..n]);
        first.drain(..n);
        if first.is_empty() {
            self.0.remove(0);
        }
        Ok(n)
    }
}

/// Fails at once.
struct Broken;

impl Read for Broken {
    fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
        Err(io::Error::other("broken"))
    }
}

#[test]
fn write_from_stores_what_write_stores() {
    let (c, _t) = streaming_container();
    let a = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let b = c.create_file(Id::ROOT, "b", FileOptions::new()).unwrap();
    let va = c.write(a, TEXT, VersionOptions::new().media_type("text/plain").comment("c")).unwrap();
    // (a read of 0 bytes is the end in Rust: no empty piece)
    let source = Pieces(vec![TEXT[..1].to_vec(), TEXT[1..10].to_vec(), TEXT[10..].to_vec()]);
    let vb = c.write(b, Content::stream(source), VersionOptions::new().media_type("text/plain").comment("c")).unwrap();
    assert_eq!(c.version(vb).unwrap().hash, c.version(va).unwrap().hash);
    assert_eq!(c.read(b).unwrap().unwrap(), TEXT);
    assert_eq!(c.maintenance().dump().unwrap().blobs.len(), 1);
    // new content in its own blob, with chunks like write's
    let other =
        c.write(a, Content::stream(&b"streamed content"[..]), VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(c.read_version(a, other).unwrap(), b"streamed content");
    let e = c.create_file(Id::ROOT, "e", FileOptions::new()).unwrap();
    let empty = c.write(e, Content::stream(io::empty()), VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(c.version(empty).unwrap().size, 0);
    // the reader's error is returned and nothing is written
    let err = c.write(e, Content::stream(Broken), VersionOptions::new().media_type("text/plain")).unwrap_err();
    assert!(matches!(&err, Error::Io(e) if e.to_string() == "broken"), "{err}");
    assert_eq!(c.versions(e).unwrap().len(), 1);
}

/// Fails the test if it is read.
struct Unreadable;

impl Read for Unreadable {
    fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
        panic!("the reader was read")
    }
}

#[test]
fn write_from_fails_before_reading() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.set_writable(f, false).unwrap();
    let sealed = || VersionOptions::new().sealing(amqhora::Sealing::Sealed);
    assert_eq!(
        code(c.write(f, Content::stream(Unreadable), VersionOptions::new().media_type("text/plain"))),
        Code::NotWritable
    );
    assert_eq!(
        code(c.write(f, Content::stream(Unreadable), VersionOptions::new().media_type("nope"))),
        Code::InvalidMediaType
    );
    assert_eq!(code(c.write(f, Content::stream(Unreadable), sealed().media_type("text/plain"))), Code::NotWritable);
    let g = c.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
    assert_eq!(code(c.write(g, Content::stream(Unreadable), sealed().media_type("text/plain"))), Code::NotEncrypted);
}

/// Calls `change` after its first read.
struct Meddler<R, F: FnMut()> {
    r: R,
    change: Option<F>,
}

impl<R: Read, F: FnMut()> Read for Meddler<R, F> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.r.read(buf)?;
        if let Some(mut change) = self.change.take() {
            change();
        }
        Ok(n)
    }
}

#[test]
fn write_from_checks_again_at_the_end() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let source = Meddler { r: TEXT, change: Some(|| c.set_writable(f, false).unwrap()) };
    assert_eq!(
        code(c.write(f, Content::stream(source), VersionOptions::new().media_type("text/plain"))),
        Code::NotWritable
    );
    assert!(c.versions(f).unwrap().is_empty());
    assert!(c.maintenance().dump().unwrap().blobs.is_empty());
}

#[test]
fn sealed_content_streams_both_ways() {
    let (c, _t) = streaming_container();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let sealed = || VersionOptions::new().sealing(amqhora::Sealing::Sealed);
    c.write(f, Content::stream(TEXT), sealed().media_type("text/plain")).unwrap();
    assert_eq!(read_all(&c, f, ReadOptions::new().range(2, 6)).unwrap(), &TEXT[2..6]);
    assert_eq!(read_all(&c, f, ReadOptions::new()).unwrap(), TEXT);
    assert_eq!(c.read(f).unwrap().unwrap(), TEXT);
    c.encryption().lock();
    assert_eq!(code(c.open_reader(f, ReadOptions::new())), Code::Locked);
    assert_eq!(code(c.write(f, Content::stream(Unreadable), sealed().media_type("text/plain"))), Code::Locked);
    // locked while streaming
    c.encryption().unlock("pw").unwrap();
    let source = Meddler { r: TEXT, change: Some(|| c.encryption().lock()) };
    assert_eq!(code(c.write(f, Content::stream(source), sealed().media_type("text/plain"))), Code::Locked);
}

/// Gives 0, 1, 2, … and counts what it gave.
#[derive(Default)]
struct CountingRandom(AtomicUsize);

impl RandomSource for CountingRandom {
    fn fill(&self, buf: &mut [u8]) -> io::Result<()> {
        for b in buf {
            *b = self.0.fetch_add(1, Ordering::SeqCst) as u8;
        }
        Ok(())
    }
}

// write_from stages without the container's random source: it draws what
// write draws for the same content, so results stay reproducible.
#[test]
fn write_from_draws_what_write_draws() {
    let mut drawn = [0usize; 2];
    for (i, stream) in [false, true].into_iter().enumerate() {
        let random = Arc::new(CountingRandom::default());
        let c = Container::create_in_memory(CreateOptions::from(cheap_open().random(random.clone())).chunk_size(4))
            .unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
        let before = random.0.load(Ordering::SeqCst);
        let sealed = VersionOptions::new().sealing(amqhora::Sealing::Sealed);
        if stream {
            c.write(f, Content::stream(TEXT), sealed.media_type("text/plain")).unwrap();
        } else {
            c.write(f, TEXT, sealed.media_type("text/plain")).unwrap();
        }
        drawn[i] = random.0.load(Ordering::SeqCst) - before;
        assert_eq!(c.read(f).unwrap().unwrap(), TEXT, "stream {stream}");
    }
    assert_eq!(drawn[0], drawn[1], "write drew {}, write_from {}", drawn[0], drawn[1]);
}

// create_file_from's checks before reading draw nothing: a sealed name is
// sealed only once, so it draws what create_file_with_content draws.
#[test]
fn create_file_from_draws_what_create_file_with_content_draws() {
    let mut drawn = [0usize; 2];
    for (i, stream) in [false, true].into_iter().enumerate() {
        let random = Arc::new(CountingRandom::default());
        let c = Container::create_in_memory(CreateOptions::from(cheap_open().random(random.clone())).chunk_size(4))
            .unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let before = random.0.load(Ordering::SeqCst);
        let node = FileOptions::new().sealed_name(true);
        let sealed = VersionOptions::new().sealing(amqhora::Sealing::Sealed).media_type("text/plain");
        let node = if stream { node.content(Content::stream(TEXT)) } else { node.content(TEXT) };
        let f = c.create_file(Id::ROOT, "a", node.version(sealed)).unwrap();
        drawn[i] = random.0.load(Ordering::SeqCst) - before;
        assert_eq!(c.read(f).unwrap().unwrap(), TEXT, "stream {stream}");
    }
    assert_eq!(drawn[0], drawn[1], "create_file_with_content drew {}, create_file_from {}", drawn[0], drawn[1]);
}

/// Locks the container (and unlocks it again) on its second read.
struct Locking<'a> {
    r: &'a [u8],
    c: &'a Container,
    n: usize,
    unlock: bool,
}

impl Read for Locking<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.n += 1;
        if self.n == 2 {
            self.c.encryption().lock();
            if self.unlock {
                self.c.encryption().unlock("pw").map_err(io::Error::other)?;
            }
        }
        let len = buf.len().min(3);
        self.r.read(&mut buf[..len])
    }
}

#[test]
fn lock_during_write_from() {
    for unlock in [false, true] {
        let (c, _t) = streaming_container();
        c.encryption().add_password("pw", "").unwrap();
        let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
        let source = Locking { r: TEXT, c: &c, n: 0, unlock };
        let result = c.write(
            f,
            Content::stream(source),
            VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed),
        );
        if !unlock {
            assert_eq!(code(result), Code::Locked, "locked during write_from");
            continue;
        }
        result.unwrap();
        assert_eq!(c.read(f).unwrap().unwrap(), TEXT);
    }
}

// A new data key while streaming: the staged content was hashed with the old
// one, so the write fails with LOCKED.
#[test]
fn rekey_during_write_from() {
    let (c, _t) = streaming_container();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let source = Meddler {
        r: TEXT,
        change: Some(|| {
            c.encryption().rekey_with_password("pw2", "").unwrap();
        }),
    };
    assert_eq!(
        code(c.write(
            f,
            Content::stream(source),
            VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)
        )),
        Code::Locked
    );
}

// The data key changed while staging is a LOCKED check right after the key
// is required, so it comes before VERSION_TOO_LONG (SPECIFICATION 3.3).
#[test]
fn rekey_during_write_from_comes_before_version_too_long() {
    let (c, t) = streaming_container();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    // while staging: a new data key, and the next version string would be
    // 256 bytes long
    let long = format!("UPDATE versions SET version = '{}'", "9".repeat(255));
    let source = Meddler {
        r: TEXT,
        change: Some(|| {
            c.encryption().rekey_with_password("pw2", "").unwrap();
            raw_sql(&t.path, &long);
        }),
    };
    assert_eq!(
        code(c.write(
            f,
            Content::stream(source),
            VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)
        )),
        Code::Locked
    );
    assert_eq!(
        code(c.write(
            f,
            Content::stream(TEXT),
            VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)
        )),
        Code::VersionTooLong,
        "without a new data key"
    );
}

// Content that goes while a reader reads it (here: seal replaces it) ends
// the reader with ContentChanged, not CORRUPT.
#[test]
fn reader_of_content_that_goes() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut first = [0u8; 4];
    r.read_exact(&mut first).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    c.encryption().seal(Id::ROOT).unwrap();
    let err = r.read_to_end(&mut Vec::new()).unwrap_err();
    assert!(matches!(Error::from_io(&err), Some(Error::ContentChanged)), "{err}");
}

// A source that fails with an error of the library, as a ContentReader does,
// fails write_from and create_file_from with that error, not with an I/O
// error without a code.
#[test]
fn write_from_returns_the_library_error_of_its_source() {
    let (a, ta) = streaming_container();
    let (b, _tb) = streaming_container();
    let damaged = a.create_file(Id::ROOT, "damaged", FileOptions::new()).unwrap();
    a.write(damaged, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    raw_sql(&ta.path, "UPDATE blob_chunks SET data = X'00' WHERE seq = 1");
    let g = b.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
    let r = a.open_reader(damaged, ReadOptions::new()).unwrap();
    assert_eq!(code(b.write(g, Content::stream(r), VersionOptions::new().media_type("text/plain"))), Code::Corrupt);
    let r = a.open_reader(damaged, ReadOptions::new()).unwrap();
    let created = b.create_file(
        Id::ROOT,
        "h",
        FileOptions::new().content(Content::stream(r)).version(VersionOptions::new().media_type("text/plain")),
    );
    assert_eq!(code(created), Code::Corrupt);

    // the content goes while it is read: sealing replaces it
    let going = a.create_file(Id::ROOT, "going", FileOptions::new()).unwrap();
    a.write(going, b"other content of a few chunks", VersionOptions::new().media_type("text/plain")).unwrap();
    a.encryption().add_password("pw", "").unwrap();
    let source = Meddler {
        r: a.open_reader(going, ReadOptions::new()).unwrap(),
        change: Some(|| a.encryption().seal(going).unwrap()),
    };
    let r = b.write(g, Content::stream(source), VersionOptions::new().media_type("text/plain"));
    assert!(matches!(r, Err(Error::ContentChanged)), "{r:?}");
    assert!(b.versions(g).unwrap().is_empty());
}

// Other threads can work while a reader is open.
#[test]
fn readers_do_not_hold_the_lock() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    let r = Mutex::new(c.open_reader(f, ReadOptions::new()).unwrap());
    std::thread::scope(|s| {
        s.spawn(|| c.create_folder(Id::ROOT, "x").unwrap()).join().unwrap();
    });
    let mut out = Vec::new();
    r.lock().unwrap().read_to_end(&mut out).unwrap();
    assert_eq!(out, TEXT);
}

// A read that failed fails again with the same typed error, not with text.
#[test]
fn failed_read_repeats_its_error() {
    let (c, t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, TEXT, VersionOptions::new().media_type("text/plain")).unwrap();
    raw_sql(&t.path, "UPDATE blob_chunks SET data = X'00' WHERE seq = 1");
    let mut r = c.open_reader(f, ReadOptions::new()).unwrap();
    let mut buf = Vec::new();
    for attempt in 0..3 {
        let e = r.read_to_end(&mut buf).unwrap_err();
        let inner = Error::from_io(&e).unwrap_or_else(|| panic!("attempt {attempt}: not an amqhora error: {e}"));
        assert_eq!(inner.code(), Some(Code::Corrupt), "attempt {attempt}: {inner}");
    }
}

#[test]
fn create_file_from_creates_a_file_with_streamed_content() {
    let (c, _t) = streaming_container();
    let f = c
        .create_file(
            Id::ROOT,
            "a b ü",
            FileOptions::new()
                .content(Content::stream(TEXT))
                .version(VersionOptions::new().media_type("text/plain").comment("c")),
        )
        .unwrap();
    assert_eq!(c.node_at("a b ü").unwrap().id, f);
    assert_eq!(c.read(f).unwrap().unwrap(), TEXT);
    let v = c.versions(f).unwrap();
    assert_eq!(c.node(f).unwrap().head, Some(v[0].id));
    assert_eq!((v.len(), v[0].label.as_str(), v[0].comment.as_deref()), (1, "1", Some("c")));
    // a failed read leaves no file behind
    let err = c.create_file(
        Id::ROOT,
        "b",
        FileOptions::new().content(Content::stream(Broken)).version(VersionOptions::new().media_type("text/plain")),
    );
    assert!(matches!(&err, Err(Error::Io(e)) if e.to_string() == "broken"), "{err:?}");
    assert_eq!(code(c.node_at("b")), Code::NotFound);
    assert!(c.maintenance().dump().unwrap().blobs.len() == 1);
}

#[test]
fn create_file_from_checks_in_the_order_of_create_file_with_content_before_reading() {
    let (c, _t) = streaming_container();
    let plain = VersionOptions::new;
    let file = c.create_file(Id::ROOT, "taken", FileOptions::new()).unwrap();
    assert_eq!(
        code(c.create_file(
            Id::ROOT,
            "x/y",
            FileOptions::new().content(Content::stream(Unreadable)).version(plain().media_type("nope"))
        )),
        Code::InvalidName
    );
    assert_eq!(
        code(c.create_file(
            file,
            "y",
            FileOptions::new().content(Content::stream(Unreadable)).version(plain().media_type("nope"))
        )),
        Code::NotAFolder
    );
    assert_eq!(
        code(c.create_file(
            Id::ROOT,
            "taken",
            FileOptions::new().content(Content::stream(Unreadable)).version(plain().media_type("nope"))
        )),
        Code::NameTaken
    );
    assert_eq!(
        code(c.create_file(
            Id::ROOT,
            "new",
            FileOptions::new().content(Content::stream(Unreadable)).version(plain().media_type("nope"))
        )),
        Code::InvalidMediaType
    );
    let sealed = plain().sealing(amqhora::Sealing::Sealed);
    assert_eq!(
        code(c.create_file(
            Id::ROOT,
            "new",
            FileOptions::new().content(Content::stream(Unreadable)).version(sealed.media_type("text/plain"))
        )),
        Code::NotEncrypted
    );
    assert_eq!(c.children(Id::ROOT).unwrap().len(), 1);
}

#[test]
fn create_file_from_checks_again_at_the_end() {
    let (c, _t) = streaming_container();
    let source = Meddler {
        r: TEXT,
        change: Some(|| {
            c.create_folder(Id::ROOT, "a").unwrap();
        }),
    };
    let r = c.create_file(
        Id::ROOT,
        "a",
        FileOptions::new().content(Content::stream(source)).version(VersionOptions::new().media_type("text/plain")),
    );
    assert_eq!(code(r), Code::NameTaken);
    assert!(c.maintenance().dump().unwrap().blobs.is_empty());
}

#[test]
fn write_from_with_commits_app_rows_with_the_version() {
    let (c, _t) = streaming_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch(
        "CREATE TABLE x_test_tags (version_id BLOB PRIMARY KEY REFERENCES versions(id) ON DELETE CASCADE, tag TEXT)",
    )
    .unwrap();
    let tags = || -> Vec<String> {
        let mut s = app.prepare("SELECT tag FROM x_test_tags ORDER BY tag").unwrap();
        s.query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
    };
    let seen = Cell::new(None);
    let first = VersionOptions::new().media_type("text/plain").transaction(|tx| {
        tx.set_keep_copies(tx.file(), None)?;
        tx.execute("INSERT INTO x_test_tags VALUES (?, 'first')", [tx.version().as_bytes().to_vec()])?;
        seen.set(Some((tx.file(), tx.version())));
        Ok(())
    });
    let f = c.create_file(Id::ROOT, "a", FileOptions::new().content(Content::stream(TEXT)).version(first)).unwrap();
    let (file, v) = seen.take().unwrap();
    assert_eq!(file, f);
    assert_eq!(c.node(f).unwrap().head, Some(v));
    assert_eq!(c.node(f).unwrap().keep_copies, None);
    let n = Cell::new(0);
    let second = VersionOptions::new().media_type("text/plain").transaction(|tx| {
        n.set(tx.execute("INSERT INTO x_test_tags VALUES (?, 'second')", [tx.version().as_bytes().to_vec()])?);
        Ok(())
    });
    let v2 = c.write(f, Content::stream(&b"more"[..]), second).unwrap();
    assert_eq!((c.node(f).unwrap().head, n.get()), (Some(v2), 1));
    assert_eq!(tags(), ["first", "second"]);
    // an error in the transaction function rolls the version back too
    let third = VersionOptions::new().media_type("text/plain").transaction(|tx| {
        tx.execute("INSERT INTO x_test_tags VALUES (?, 'third')", [tx.version().as_bytes().to_vec()])?;
        Err(Error::InvalidArgument("no".into()))
    });
    let failed = c.write(f, Content::stream(&b"gone"[..]), third);
    assert!(matches!(failed, Err(Error::InvalidArgument(_))));
    assert_eq!(c.node(f).unwrap().head, Some(v2));
    assert_eq!(tags(), ["first", "second"]);
    // the checks of set_keep_copies, and only the app's tables
    let other = c.create_folder(Id::ROOT, "folder").unwrap();
    let options = VersionOptions::new().media_type("text/plain").transaction(|tx| tx.set_keep_copies(other, None));
    let failed = c.write(f, Content::stream(&b"x"[..]), options);
    assert_eq!(code(failed), Code::NotAFile);
    for sql in [
        "UPDATE nodes SET name = 'b'",
        "DELETE FROM versions",
        "INSERT INTO container_properties VALUES ('k', 'v')",
        "CREATE TABLE x_test_more (a)",
        "DROP TABLE x_test_tags",
        "PRAGMA foreign_keys = OFF",
    ] {
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| tx.execute(sql, []).map(drop));
        let failed = c.write(f, Content::stream(&b"x"[..]), options);
        assert!(matches!(failed, Err(Error::InvalidArgument(_))), "{sql}: {failed:?}");
    }
    assert_eq!(c.node(f).unwrap().head, Some(v2));
    assert_eq!(c.node(f).unwrap().name.as_deref(), Some("a"));
    // reading any table, and the library's own statements afterwards
    let n = Cell::new(0);
    let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
        n.set(tx.execute("UPDATE x_test_tags SET tag = tag || '!' WHERE version_id IN (SELECT id FROM versions)", [])?);
        Ok(())
    });
    c.write(f, Content::stream(&b"y"[..]), options).unwrap();
    assert_eq!(n.get(), 2);
    c.rename(f, "b").unwrap();
}

/// The statements of a transaction function (`VersionOptions::transaction`), as all four libraries
/// draw the line: reads of ordinary tables other than `cache_search*`,
/// writes of `x_…` and `cache_…` tables other than `cache_search*`, no
/// virtual table, one statement. A refused statement fails the whole write,
/// even if the callback ignores the error.
#[test]
fn write_tx_guards_the_statements_of_the_callback() {
    let (c, _t) = streaming_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch(
        "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT UNIQUE); CREATE VIRTUAL TABLE x_f USING fts5(a);",
    )
    .unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.set_keep_copies(f, Some(0)).unwrap(); // one version after every write
    c.search().query("a", 10).unwrap();
    let state = || -> String {
        let (rows, values): (i64, Option<String>) = app
            .query_row("SELECT count(*), group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        let versions: i64 = app.query_row("SELECT count(*) FROM versions", [], |r| r.get(0)).unwrap();
        let nodes: i64 = app.query_row("SELECT count(*) FROM nodes", [], |r| r.get(0)).unwrap();
        format!("{rows} rows {:?}, {versions} versions, {nodes} nodes", values.unwrap_or_default())
    };
    let run = |sql: &str, params: &[&str], ignore: bool| {
        let options = VersionOptions::new().media_type("text/plain").transaction(move |tx| {
            let r = tx.execute(sql, params);
            if ignore { Ok(()) } else { r.map(|_| ()) }
        });
        c.write(f, Content::stream(&b"x"[..]), options)
    };
    for (sql, params) in [
        ("INSERT INTO x_t(v) VALUES (?)", &["p"][..]),
        ("UPDATE x_t SET v=? WHERE v=?", &["q", "p"]),
        ("DELETE FROM x_t WHERE v=?", &["q"]),
        ("INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1", &[]),
        ("SELECT count(*) FROM versions", &[]),
        (" \x0bSELECT count(*) FROM versions", &[]),
        ("WITH a(n) AS (SELECT 'w') INSERT INTO x_t(v) SELECT n FROM a", &[]),
        ("INSERT INTO x_t(v) VALUES ('r') RETURNING k", &[]),
    ] {
        run(sql, params, false).unwrap_or_else(|e| panic!("{sql}: {e:?}"));
    }
    assert_eq!(state(), r#"3 rows ",w,r", 1 versions, 2 nodes"#);
    let before = state();
    for sql in [
        "DELETE FROM nodes",
        "WITH a(n) AS (SELECT 1) DELETE FROM nodes",
        "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
        "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
        "SELECT * FROM cache_search_data",
        "DELETE FROM cache_search_docsize",
        "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'",
        "INSERT INTO x_f(x_f) VALUES ('rebuild')",
        "INSERT INTO x_f VALUES ('a')",
        "SELECT * FROM x_f",
        "SELECT * FROM pragma_table_info('nodes')",
        "PRAGMA user_version",
        "INSERT INTO x_t(v) VALUES ('a'); INSERT INTO x_t(v) VALUES ('b')",
        "ATTACH ':memory:' AS m",
        "BEGIN",
        "SAVEPOINT s",
        "CREATE TABLE x_new(a)",
        "EXPLAIN INSERT INTO x_t(v) VALUES ('e')",
        "EXPLAIN SELECT * FROM x_t",
        "explain query plan SELECT * FROM x_t",
        "VACUUM",
        " -- a comment\n/* another */ ;vacuum main",
        // white space as SQLite reads it: a vertical tab may go on a run
        " \x0bVACUUM",
        "\t\x0b vacuum main",
        " \x0bEXPLAIN SELECT * FROM x_t",
        "\n\x0bEXPLAIN QUERY PLAN SELECT * FROM x_t",
    ] {
        for ignore in [false, true] {
            let r = run(sql, &[], ignore);
            assert!(matches!(r, Err(Error::InvalidArgument(_))), "{sql} (error ignored: {ignore}): {r:?}");
            assert_eq!(state(), before, "{sql} (error ignored: {ignore})");
        }
    }
    // the container goes on as before
    c.write(f, b"after", VersionOptions::new().media_type("text/plain")).unwrap();
}

/// The line every library draws around exactly one statement: no NUL, no
/// empty statement first, nothing but white space and comments after the
/// first statement, which is never compiled, and exactly as many parameters
/// as the statement takes. A refusal fails the write even if the callback
/// ignores it.
#[test]
fn write_tx_runs_exactly_one_statement() {
    let (c, _t) = streaming_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch("CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.set_keep_copies(f, None).unwrap();
    let state = || -> String {
        let values: Option<String> =
            app.query_row("SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)", [], |r| r.get(0)).unwrap();
        let versions: i64 = app.query_row("SELECT count(*) FROM versions", [], |r| r.get(0)).unwrap();
        format!("{:?}, {versions} versions", values.unwrap_or_default())
    };
    let run = |sql: &str, params: &[&str], ignore: bool| {
        let failed = RefCell::new(None);
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            let r = tx.execute(sql, params);
            if let Err(e) = &r {
                *failed.borrow_mut() = Some(e.to_string());
            }
            if ignore { Ok(()) } else { r.map(|_| ()) }
        });
        let r = c.write(f, Content::stream(&b"x"[..]), options);
        (r, failed.into_inner())
    };
    for (sql, params) in [
        ("INSERT INTO x_t(v) VALUES ('a');", &[][..]),
        ("INSERT INTO x_t(v) VALUES ('b') ; -- done\n /* really; */ \t\x0c\r\n", &[]),
        ("INSERT INTO x_t(v) VALUES (';')", &[]),
        ("INSERT INTO \"x_t\"(v) VALUES ('c') -- a comment; with a semicolon", &[]),
        ("INSERT INTO [x_t](v) VALUES ('d'); /* a comment to the end", &[]),
        ("INSERT INTO x_t(v) VALUES (?)", &["e"]),
        ("INSERT INTO x_t(v) VALUES (?2 || ?1)", &["g", "f"]),
        ("INSERT INTO x_t(v) VALUES (?1 || ?1)", &["h"]),
        ("INSERT INTO x_t(v) VALUES (?3 || CAST(x'3b3b' AS TEXT) || ?) ;", &["x", "y", "i", "z"]),
        (" \x0b\t\x0bINSERT INTO x_t(v) VALUES ('j')", &[]),
        (" -- comment\n\x0b INSERT INTO x_t(v) VALUES ('k')", &[]),
        // ?NNN with leading zeros is parameter NNN, as SQLite reads it
        ("INSERT INTO x_t(v) VALUES (?01)", &["l"]),
        ("INSERT INTO x_t(v) VALUES (?002 || ?1 || ?02)", &["m", "n"]),
        // a double-quoted string, as SQLite's default build reads it
        ("INSERT INTO x_t(v) VALUES (\"o\")", &[]),
    ] {
        let (r, failed) = run(sql, params, false);
        r.unwrap_or_else(|e| panic!("{sql:?}: {e:?} ({failed:?})"));
    }
    assert_eq!(state(), r#""a,b,;,c,d,e,fg,hh,i;;z,j,k,l,nmn,o", 14 versions"#);
    let before = state();
    for (sql, params) in [
        (";INSERT INTO x_t(v) VALUES ('semi')", &[][..]),
        ("  ; SELECT 1", &[]),
        ("/* first */ -- then\n;INSERT INTO x_t(v) VALUES ('semi')", &[]),
        (";", &[]),
        ("", &[]),
        (" -- nothing\n", &[]),
        ("INSERT INTO x_t(v) VALUES ('nul')\0", &[]),
        ("INSERT INTO x_t(v) VALUES ('nul');\0", &[]),
        ("INSERT INTO x_t(v) VALUES ('nul')\0; DELETE FROM x_t", &[]),
        ("INSERT INTO x_t(v) VALUES ('nul\0')", &[]),
        ("INSERT INTO x_t(v) VALUES ('one'); INSERT INTO x_t(v) VALUES ('two')", &[]),
        ("INSERT INTO x_t(v) VALUES ('one');;", &[]),
        ("INSERT INTO x_t(v) VALUES ('one'); x", &[]),
        ("INSERT INTO x_t(v) VALUES ('one');\x0b", &[]),
        ("INSERT INTO x_t(v) VALUES ('one'); \x0b", &[]),
        ("INSERT INTO x_t(v) VALUES ($a(;)); x", &["one"]),
        ("\x0bINSERT INTO x_t(v) VALUES ('one')", &[]),
        ("/* a */\x0bINSERT INTO x_t(v) VALUES ('one')", &[]),
        (" \x0b; INSERT INTO x_t(v) VALUES ('one')", &[]),
        ("INSERT INTO x_t(v) VALUES (?)", &[]),
        ("INSERT INTO x_t(v) VALUES (?)", &["one", "two"]),
        ("INSERT INTO x_t(v) VALUES ('one')", &["one"]),
        ("INSERT INTO x_t(v) VALUES (?2)", &["one"]),
    ] {
        for ignore in [false, true] {
            let (r, failed) = run(sql, params, ignore);
            assert!(matches!(r, Err(Error::InvalidArgument(_))), "{sql:?} (error ignored: {ignore}): {r:?}");
            assert!(failed.is_some(), "{sql:?}: execute succeeded");
            assert_eq!(state(), before, "{sql:?} (error ignored: {ignore})");
        }
    }
    // what follows the first statement is refused without being compiled:
    // compiling it would report the missing table or SQLite's authorizer
    for sql in [
        "INSERT INTO x_t(v) VALUES ('one'); SELECT * FROM x_missing",
        "INSERT INTO x_t(v) VALUES ('one'); PRAGMA foreign_keys = OFF",
        "INSERT INTO x_t(v) VALUES ('one'); (",
    ] {
        let (r, failed) = run(sql, &[], false);
        assert!(matches!(r, Err(Error::InvalidArgument(_))), "{sql:?}: {r:?}");
        let failed = failed.unwrap();
        assert!(failed.contains("more than one statement"), "{sql:?}: {failed}");
    }
    assert_eq!(state(), before);
}

/// Parameters are positional only: a named one (`:a`, `@a`, `$a`, `#a` and
/// Tcl's forms) is refused, values given by name are refused, and the number of
/// values must match whatever form they come in. A value that cannot be
/// bound is refused too. Each refusal fails the write even if the callback
/// ignores it.
#[test]
fn write_tx_takes_positional_values_only() {
    struct Unbindable;
    impl rusqlite::ToSql for Unbindable {
        fn to_sql(&self) -> rusqlite::Result<rusqlite::types::ToSqlOutput<'_>> {
            Err(rusqlite::Error::ToSqlConversionFailure("not a value".into()))
        }
    }
    struct NotUtf8;
    impl rusqlite::ToSql for NotUtf8 {
        fn to_sql(&self) -> rusqlite::Result<rusqlite::types::ToSqlOutput<'_>> {
            Ok(rusqlite::types::ToSqlOutput::Borrowed(rusqlite::types::ValueRef::Text(b"a\xffb")))
        }
    }
    let (c, _t) = streaming_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch("CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.set_keep_copies(f, None).unwrap();
    let state = || -> String {
        let values: Option<String> =
            app.query_row("SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)", [], |r| r.get(0)).unwrap();
        let versions: i64 = app.query_row("SELECT count(*) FROM versions", [], |r| r.get(0)).unwrap();
        format!("{:?}, {versions} versions", values.unwrap_or_default())
    };
    type Call<'a> = &'a dyn Fn(&amqhora::WriteTx<'_>) -> amqhora::Result<usize>;
    let run = |call: Call<'_>, ignore: bool| {
        let failed = RefCell::new(None);
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            let r = call(tx);
            if let Err(e) = &r {
                *failed.borrow_mut() = Some(e.to_string());
            }
            if ignore { Ok(()) } else { r.map(|_| ()) }
        });
        (c.write(f, Content::stream(&b"x"[..]), options), failed.into_inner())
    };
    const ONE: &str = "INSERT INTO x_t(v) VALUES (?)";
    const TWO: &str = "INSERT INTO x_t(v) VALUES (?1 || ?2)";
    let accepted: [(&str, Call<'_>); 8] = [
        ("tuple", &|tx| tx.execute(ONE, ("a",))),
        ("pair", &|tx| tx.execute(TWO, ("b", 1))),
        ("array", &|tx| tx.execute(TWO, ["c", "d"])),
        ("array of references", &|tx| tx.execute(ONE, [&"e"])),
        ("params!", &|tx| tx.execute(TWO, rusqlite::params!["f", 2])),
        ("slice", &|tx| tx.execute(TWO, &["g", "h"][..])),
        ("no values", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ('i')", ())),
        ("empty array", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ('j')", [])),
    ];
    for (what, call) in accepted {
        let (r, failed) = run(call, false);
        r.unwrap_or_else(|e| panic!("{what}: {e:?} ({failed:?})"));
    }
    assert_eq!(state(), r#""a,b1,cd,e,f2,gh,i,j", 8 versions"#);
    let before = state();
    let refused: [(&str, Call<'_>); 20] = [
        (":a", &|tx| tx.execute("INSERT INTO x_t(v) VALUES (:a)", ("one",))),
        ("@a", &|tx| tx.execute("INSERT INTO x_t(v) VALUES (@a)", ("one",))),
        ("$a", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ($a)", ("one",))),
        ("#a", &|tx| tx.execute("INSERT INTO x_t(v) VALUES (#a)", ("one",))),
        ("$a::b", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ($a::b)", ("one",))),
        ("$a(x)", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ($a(x))", ("one",))),
        ("$a(;)", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ($a(;) || ';')", ("one",))),
        ("?1 and :a", &|tx| tx.execute("INSERT INTO x_t(v) VALUES (?1 || :a)", ("one", "two"))),
        ("named_params! for :a", &|tx| {
            tx.execute("INSERT INTO x_t(v) VALUES (:a)", rusqlite::named_params! {":a": "one"})
        }),
        ("named_params! for ?1", &|tx| tx.execute(ONE, rusqlite::named_params! {"?1": "one"})),
        ("empty named_params!", &|tx| tx.execute("INSERT INTO x_t(v) VALUES ('one')", rusqlite::named_params! {})),
        ("too few by name", &|tx| tx.execute(TWO, &[("?1", &"one")])),
        ("by index", &|tx| tx.execute(TWO, &[(1, "one"), (2, "two")][..])),
        ("too few in a tuple", &|tx| tx.execute(TWO, ("one",))),
        ("too many in a tuple", &|tx| tx.execute(ONE, ("one", "two"))),
        ("too few in an array", &|tx| tx.execute(TWO, ["one"])),
        ("too few in a slice", &|tx| tx.execute(TWO, &["one"][..])),
        ("none for one", &|tx| tx.execute(ONE, ())),
        ("unbindable", &|tx| tx.execute(ONE, (Unbindable,))),
        ("text that is not UTF-8", &|tx| tx.execute(ONE, (NotUtf8,))),
    ];
    for (what, call) in refused {
        for ignore in [false, true] {
            let (r, failed) = run(call, ignore);
            assert!(matches!(r, Err(Error::InvalidArgument(_))), "{what} (error ignored: {ignore}): {r:?}");
            assert!(failed.is_some(), "{what}: execute succeeded");
            assert_eq!(state(), before, "{what} (error ignored: {ignore})");
        }
    }
}

/// A callback that calls its own container fails instead of waiting for
/// the lock it runs under.
#[test]
fn write_tx_callback_must_not_call_the_container() {
    let (c, _t) = streaming_container();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let calls: [(&str, &dyn Fn() -> amqhora::Result<()>); 3] = [
        ("node", &|| c.node(f).map(|_| ())),
        ("create_folder", &|| c.create_folder(Id::ROOT, "b").map(|_| ())),
        ("write", &|| c.write(f, b"y", VersionOptions::new().media_type("text/plain")).map(|_| ())),
    ];
    for (name, call) in calls {
        let options = VersionOptions::new().media_type("text/plain").transaction(|_| {
            let inside = call();
            assert!(matches!(inside, Err(Error::InvalidArgument(_))), "{name} inside the callback: {inside:?}");
            Ok(())
        });
        let r = c.write(f, Content::stream(&b"x"[..]), options);
        assert!(matches!(r, Err(Error::InvalidArgument(_))), "{name}: the write returned {r:?}");
    }
    assert!(c.versions(f).unwrap().is_empty());
    c.create_folder(Id::ROOT, "b").unwrap();
}

#[test]
fn write_tx_refuses_everything_after_sqlite_rolled_back() {
    let (c, _t) = streaming_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch("CREATE TABLE x_t (v TEXT UNIQUE); INSERT INTO x_t VALUES ('a')").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let versions = || -> i64 { app.query_row("SELECT count(*) FROM versions", [], |r| r.get(0)).unwrap() };
    let before = versions();
    let keep = c.node(f).unwrap().keep_copies;
    let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
        assert!(tx.execute("INSERT OR ROLLBACK INTO x_t VALUES ('a')", []).is_err());
        assert!(matches!(tx.set_keep_copies(f, Some(3)), Err(Error::InvalidArgument(_))));
        assert!(matches!(tx.execute("INSERT INTO x_t VALUES ('after')", []), Err(Error::InvalidArgument(_))));
        Ok(())
    });
    let r = c.write(f, Content::stream(&b"x"[..]), options);
    assert!(r.is_err());
    assert_eq!(versions(), before);
    let rows: i64 = app.query_row("SELECT count(*) FROM x_t", [], |r| r.get(0)).unwrap();
    assert_eq!(rows, 1);
    assert_eq!(c.node(f).unwrap().keep_copies, keep);
}

/// The four writes that run a callback: a new file or a new version of
/// `f`, with content in memory or streamed.
const WAYS: [&str; 4] = ["create_file", "create_file streamed", "write", "write streamed"];

fn write_way(c: &Container, f: Id, way: usize, options: VersionOptions<'_>) -> amqhora::Result<Id> {
    let content = || Content::stream(&b"x"[..]);
    match way {
        0 => c.create_file(Id::ROOT, "new0", FileOptions::new().content(b"x").version(options)),
        1 => c.create_file(Id::ROOT, "new1", FileOptions::new().content(content()).version(options)),
        2 => c.write(f, b"x", options),
        _ => c.write(f, content(), options),
    }
}

/// SQLite's primary result code of an [`Error::Sqlite`].
fn sqlite_code<T: std::fmt::Debug>(r: &amqhora::Result<T>) -> Option<i32> {
    match r {
        Err(Error::Sqlite(e)) => e.code(),
        other => panic!("not an error of SQLite: {other:?}"),
    }
}

/// A container with `x_t`, whose one row is 'a', and an empty file.
fn conflict_container() -> (Container, TempPath, rusqlite::Connection, Id) {
    let (c, t) = streaming_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch(
        "CREATE TABLE x_t (v TEXT PRIMARY KEY); INSERT INTO x_t VALUES ('a');
         CREATE TABLE x_no (v TEXT);
         CREATE TRIGGER x_no_insert BEFORE INSERT ON x_no BEGIN SELECT RAISE(ABORT, 'no'); END",
    )
    .unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    (c, t, app, f)
}

fn x_t(app: &rusqlite::Connection) -> Vec<String> {
    let mut s = app.prepare("SELECT v FROM x_t ORDER BY v").unwrap();
    s.query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
}

/// A statement that fails in SQLite fails the whole write, even if the
/// callback catches the error and returns `Ok`: with the error of the first
/// statement that failed, and every later statement refused.
#[test]
fn write_tx_a_caught_sqlite_error_fails_the_write() {
    let (c, _t, app, f) = conflict_container();
    for (way, name) in WAYS.iter().enumerate() {
        let before = c.maintenance().dump().unwrap();
        let mut seen = Vec::new();
        let mut keep = None;
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            seen.push(tx.execute("INSERT INTO x_t VALUES ('b')", []));
            seen.push(tx.execute("INSERT INTO x_t VALUES ('a')", []));
            seen.push(tx.execute("INSERT INTO x_t VALUES ('c')", []));
            seen.push(tx.execute("SELECT 1", []));
            keep = Some(tx.set_keep_copies(tx.file(), None));
            Ok(())
        });
        let r = write_way(&c, f, way, options);
        assert_eq!(seen[0].as_ref().ok(), Some(&1), "{name}: {seen:?}");
        assert_eq!(sqlite_code(&seen[1]), Some(19), "{name}: the conflict");
        assert!(matches!(seen[2], Err(Error::InvalidArgument(_))), "{name}: {seen:?}");
        assert!(matches!(seen[3], Err(Error::InvalidArgument(_))), "{name}: {seen:?}");
        assert!(matches!(keep, Some(Err(Error::InvalidArgument(_)))), "{name}: {keep:?}");
        assert_eq!(sqlite_code(&r), Some(19), "{name}: the write fails with the first error");
        assert_eq!(c.maintenance().dump().unwrap(), before, "{name}");
        assert_eq!(x_t(&app), ["a"], "{name}");
    }
}

/// The write fails with the error of the first statement that failed,
/// whatever the callback returns, and a trigger's `RAISE(ABORT)` and a
/// missing table fail it too.
#[test]
fn write_tx_fails_with_the_first_error_whatever_the_callback_returns() {
    let (c, _t, app, f) = conflict_container();
    for (way, name) in WAYS.iter().enumerate() {
        let before = c.maintenance().dump().unwrap();
        // the callback returns an error of its own
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            let _ = tx.execute("INSERT INTO x_t VALUES ('a')", []);
            Err(Error::InvalidArgument("the callback's own".into()))
        });
        assert_eq!(sqlite_code(&write_way(&c, f, way, options)), Some(19), "{name}");
        // the callback returns the refusal of a later statement
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            let _ = tx.execute("INSERT INTO x_t VALUES ('a')", []);
            tx.execute("INSERT INTO x_t VALUES ('b')", []).map(drop)
        });
        assert_eq!(sqlite_code(&write_way(&c, f, way, options)), Some(19), "{name}");
        // RAISE(ABORT) in a trigger
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            tx.execute("INSERT INTO x_t VALUES ('b')", []).unwrap();
            assert_eq!(sqlite_code(&tx.execute("INSERT INTO x_no VALUES ('z')", [])), Some(19));
            Ok(())
        });
        assert_eq!(sqlite_code(&write_way(&c, f, way, options)), Some(19), "{name}");
        // a missing table, which SQLite finds while it compiles the statement
        let mut missing = None;
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            tx.execute("INSERT INTO x_t VALUES ('b')", []).unwrap();
            missing = Some(tx.execute("SELECT * FROM x_missing", []));
            Ok(())
        });
        let r = write_way(&c, f, way, options);
        assert!(matches!(missing, Some(Err(Error::InvalidArgument(_)))), "{name}: {missing:?}");
        assert!(matches!(r, Err(Error::InvalidArgument(_))), "{name}: {r:?}");
        assert_eq!(c.maintenance().dump().unwrap(), before, "{name}");
        assert_eq!(x_t(&app), ["a"], "{name}");
    }
}

/// A statement whose failure the app expects is written so that it cannot
/// fail, and the write commits.
#[test]
fn write_tx_on_conflict_do_nothing_commits() {
    let (c, _t, app, f) = conflict_container();
    for (way, name) in WAYS.iter().enumerate() {
        let row = format!("{way}");
        let mut changed = None;
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            changed = Some(tx.execute("INSERT INTO x_t VALUES ('a') ON CONFLICT DO NOTHING", []).unwrap());
            tx.execute("INSERT INTO x_t VALUES (?)", [&row]).map(drop)
        });
        write_way(&c, f, way, options).unwrap();
        assert_eq!(changed, Some(0), "{name}");
    }
    assert_eq!(x_t(&app), ["0", "1", "2", "3", "a"]);
}

/// Every call of the transaction follows the same rule: a failed check of
/// `set_keep_copies` fails the whole write too, even if the callback
/// ignores it, and later calls are refused.
#[test]
fn write_tx_a_caught_set_keep_copies_error_fails_the_write() {
    let (c, _t, app, f) = conflict_container();
    let missing = Id::parse("eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee").unwrap();
    for (way, name) in WAYS.iter().enumerate() {
        let before = c.maintenance().dump().unwrap();
        let mut seen = None;
        let mut after = None;
        let mut keep = None;
        let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
            tx.execute("INSERT INTO x_t VALUES ('b')", []).unwrap();
            seen = Some(tx.set_keep_copies(missing, None));
            after = Some(tx.execute("INSERT INTO x_t VALUES ('c')", []));
            keep = Some(tx.set_keep_copies(tx.file(), None));
            Ok(())
        });
        let r = write_way(&c, f, way, options);
        assert_eq!(code(seen.unwrap()), Code::NotFound, "{name}");
        assert!(matches!(after, Some(Err(Error::InvalidArgument(_)))), "{name}: {after:?}");
        assert!(matches!(keep, Some(Err(Error::InvalidArgument(_)))), "{name}: {keep:?}");
        assert_eq!(code(r), Code::NotFound, "{name}: the write fails with the first error");
        assert_eq!(c.maintenance().dump().unwrap(), before, "{name}");
        assert_eq!(x_t(&app), ["a"], "{name}");
    }
}
