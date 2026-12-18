//! Multipart uploads. Each upload is a folder of the data folder,
//! `.amqhorad/uploads/<id>/`: a file `upload` with the bucket, the key, the
//! media type and the time it began, one line each, and a file per part,
//! `<number>.<md5>`. Completing joins the parts into one new version and
//! removes the folder; parts on disk survive a restart.
//!
//! In an encrypted bucket the parts are sealed spool files
//! ([`crate::sealed_spool`]) under a key derived from the bucket's password
//! and a salt in `.amqhorad/keys/<bucket>.salt`, and a part's ETag is a
//! keyed hash instead of its MD5, which would tell whether a guess of the
//! content is right.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufRead, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use hmac::{Hmac, KeyInit, Mac};
use sha2::Sha256;

use crate::conditions::Conditions;
use crate::objects::{self, Md5Reader, ObjectError, ObjectInfo};
use crate::sealed_spool::{self, SealedFile, SpoolKey};
use crate::store::Bucket;

/// The smallest part but the last, as in S3.
pub const MIN_PART: u64 = 5 << 20;

/// The highest part number, as in S3.
pub const MAX_PART_NUMBER: i32 = 10_000;

/// Why a multipart operation failed.
#[derive(Debug)]
pub enum UploadError {
    NoSuchUpload,
    /// A part number outside 1 to 10,000.
    InvalidPartNumber,
    /// A completion that names no parts.
    NoParts,
    /// The parts named are not in ascending order.
    InvalidPartOrder,
    /// A part named is missing, or its ETag differs.
    InvalidPart(i32),
    /// A part but the last is smaller than 5 MiB.
    EntityTooSmall(i32),
    Object(ObjectError),
}

impl From<io::Error> for UploadError {
    fn from(e: io::Error) -> Self {
        UploadError::Object(ObjectError::Io(e))
    }
}

impl From<ObjectError> for UploadError {
    fn from(e: ObjectError) -> Self {
        UploadError::Object(e)
    }
}

/// An upload that has begun.
#[derive(Debug, Clone)]
pub struct Upload {
    pub id: String,
    pub bucket: String,
    pub key: String,
    pub media_type: String,
    /// Unix milliseconds.
    pub initiated: i64,
    /// What the completed object keeps besides its content.
    pub headers: objects::Headers,
}

/// A part that has arrived.
#[derive(Debug, Clone)]
pub struct Part {
    pub number: i32,
    pub etag: String,
    pub size: u64,
    /// Unix milliseconds.
    pub modified: i64,
    path: PathBuf,
}

/// The uploads of a data folder.
pub struct Uploads {
    dir: PathBuf,
    /// Where the salts of the spool keys are.
    keys: PathBuf,
    /// The passwords of encrypted buckets, by name.
    passwords: HashMap<String, String>,
    /// The spool keys derived so far, by bucket.
    derived: Mutex<HashMap<String, SpoolKey>>,
}

/// Part `path` as a sealed file, or `None` if it is plain: as it begins.
fn sealed_part(path: &Path, key: Option<&SpoolKey>) -> io::Result<Option<SealedFile>> {
    let mut f = File::open(path)?;
    if !sealed_spool::is_sealed(&mut f) {
        return Ok(None);
    }
    let key =
        key.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "a sealed part without the bucket's password"))?;
    Ok(Some(SealedFile::open(f, key.clone())?))
}

/// Reads a part, sealed or plain.
fn open_part(path: &Path, key: Option<&SpoolKey>) -> io::Result<Box<dyn Read + Send>> {
    Ok(match sealed_part(path, key)? {
        Some(sealed) => Box::new(sealed),
        None => Box::new(File::open(path)?),
    })
}

/// The plain size of a part.
fn part_size(path: &Path, key: Option<&SpoolKey>) -> io::Result<u64> {
    Ok(match sealed_part(path, key)? {
        Some(sealed) => sealed.len(),
        None => fs::metadata(path)?.len(),
    })
}

/// Reads `inner`, keeping a keyed hash of what passed: the ETag of a part in
/// an encrypted bucket.
struct KeyedReader<R> {
    inner: R,
    mac: Hmac<Sha256>,
}

impl<R: Read> Read for KeyedReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.mac.update(&buf[..n]);
        Ok(n)
    }
}

/// The part files in `folder` (`<number>.<etag>`): number, ETag and path,
/// by number.
fn part_files(folder: &Path) -> io::Result<Vec<(i32, String, PathBuf)>> {
    let mut parts = Vec::new();
    for e in fs::read_dir(folder)? {
        let e = e?;
        let Some(name) = e.file_name().to_str().map(String::from) else { continue };
        let Some((n, etag)) = name.split_once('.') else { continue };
        let Ok(number) = n.parse::<i32>() else { continue };
        parts.push((number, etag.to_string(), e.path()));
    }
    parts.sort_by_key(|p| p.0);
    Ok(parts)
}

fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

fn modified_ms(path: &Path) -> i64 {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

impl Uploads {
    /// The uploads of the data folder `data`; `passwords` are those of the
    /// encrypted buckets, whose parts are sealed.
    pub fn new(data: &Path, passwords: HashMap<String, String>) -> io::Result<Uploads> {
        let dir = data.join(".amqhorad").join("uploads");
        fs::create_dir_all(&dir)?;
        Ok(Uploads { dir, keys: data.join(".amqhorad").join("keys"), passwords, derived: Mutex::new(HashMap::new()) })
    }

    /// The spool key of `bucket`; `None` for a bucket without a password.
    /// Derived once, from the password and the bucket's salt, made at first.
    fn key(&self, bucket: &str) -> io::Result<Option<SpoolKey>> {
        let Some(password) = self.passwords.get(bucket) else { return Ok(None) };
        let mut derived = self.derived.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(k) = derived.get(bucket) {
            return Ok(Some(k.clone()));
        }
        fs::create_dir_all(&self.keys)?;
        let path = self.keys.join(format!("{bucket}.salt"));
        let salt = match fs::read(&path) {
            Ok(s) if s.len() == 16 => s,
            Ok(_) => return Err(io::Error::new(io::ErrorKind::InvalidData, format!("{} is damaged", path.display()))),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let mut salt = [0u8; 16];
                getrandom::fill(&mut salt).map_err(|e| io::Error::other(e.to_string()))?;
                let mut f = File::create_new(&path)?;
                f.write_all(&salt)?;
                f.sync_all()?;
                salt.to_vec()
            }
            Err(e) => return Err(e),
        };
        let key = sealed_spool::derive_key(
            password,
            &salt,
            amqhora::DEFAULT_ARGON2_MEMORY_KIB,
            amqhora::DEFAULT_ARGON2_PASSES,
        )?;
        derived.insert(bucket.to_string(), key.clone());
        Ok(Some(key))
    }

    /// The folder of upload `id`; IDs are 32 lowercase hex digits, so no
    /// ID reaches outside.
    fn folder(&self, id: &str) -> Result<PathBuf, UploadError> {
        let valid = id.len() == 32 && id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
        let folder = self.dir.join(id);
        if !valid || !folder.is_dir() {
            return Err(UploadError::NoSuchUpload);
        }
        Ok(folder)
    }

    /// Begins an upload of `key` into `bucket`.
    pub fn create(
        &self,
        bucket: &str,
        key: &str,
        media_type: &str,
        headers: &objects::Headers,
    ) -> Result<Upload, UploadError> {
        objects::parse_key(key)?;
        let id = uuid::Uuid::new_v4().simple().to_string();
        let folder = self.dir.join(&id);
        fs::create_dir(&folder)?;
        let initiated = now_ms();
        let mut f = File::create(folder.join("upload"))?;
        let json = serde_json::to_string(headers).map_err(io::Error::other)?;
        writeln!(f, "{bucket}\n{key}\n{media_type}\n{initiated}\n{json}")?;
        f.sync_all()?;
        Ok(Upload {
            id,
            bucket: bucket.into(),
            key: key.into(),
            media_type: media_type.into(),
            initiated,
            headers: headers.clone(),
        })
    }

    /// The upload `id` of `key` in `bucket`.
    pub fn get(&self, bucket: &str, key: &str, id: &str) -> Result<Upload, UploadError> {
        let u = self.read(id)?;
        if u.bucket != bucket || u.key != key {
            return Err(UploadError::NoSuchUpload);
        }
        Ok(u)
    }

    fn read(&self, id: &str) -> Result<Upload, UploadError> {
        let folder = self.folder(id)?;
        let f = File::open(folder.join("upload")).map_err(|_| UploadError::NoSuchUpload)?;
        let lines: Vec<String> = io::BufReader::new(f).lines().collect::<io::Result<_>>()?;
        let (bucket, key, media_type, initiated, headers) = match lines.as_slice() {
            [b, k, m, i] => (b, k, m, i, objects::Headers::default()),
            [b, k, m, i, h] => (b, k, m, i, serde_json::from_str(h).map_err(|_| UploadError::NoSuchUpload)?),
            _ => return Err(UploadError::NoSuchUpload),
        };
        Ok(Upload {
            id: id.into(),
            bucket: bucket.clone(),
            key: key.clone(),
            media_type: media_type.clone(),
            initiated: initiated.parse().unwrap_or(0),
            headers,
        })
    }

    /// The uploads into `bucket` whose key starts with `prefix`, by key and
    /// then by when they began.
    pub fn list(&self, bucket: &str, prefix: &str) -> Vec<Upload> {
        let mut out: Vec<Upload> = fs::read_dir(&self.dir)
            .into_iter()
            .flatten()
            .filter_map(|e| e.ok()?.file_name().into_string().ok())
            .filter_map(|id| self.read(&id).ok())
            .filter(|u| u.bucket == bucket && u.key.starts_with(prefix))
            .collect();
        out.sort_by(|a, b| (&a.key, a.initiated, &a.id).cmp(&(&b.key, b.initiated, &b.id)));
        out
    }

    /// Stores part `number` of `upload`, replacing one of that number.
    pub fn put_part(&self, upload: &Upload, number: i32, content: impl Read) -> Result<Part, UploadError> {
        if !(1..=MAX_PART_NUMBER).contains(&number) {
            return Err(UploadError::InvalidPartNumber);
        }
        let folder = self.folder(&upload.id)?;
        let mut tmp = tempfile::NamedTempFile::new_in(&folder)?;
        let (size, etag) = match self.key(&upload.bucket)? {
            Some(key) => {
                let mac = <Hmac<Sha256> as KeyInit>::new_from_slice(key.bytes()).map_err(io::Error::other)?;
                let mut reader = KeyedReader { inner: content, mac };
                let mut sealed = SealedFile::create(tmp.as_file().try_clone()?, key)?;
                let size = io::copy(&mut reader, &mut sealed).map_err(objects::read_error)?;
                sealed.sync_all()?;
                (size, hex::encode(&reader.mac.finalize().into_bytes()[..16]))
            }
            None => {
                let mut reader = Md5Reader::new(content);
                let size = io::copy(&mut reader, &mut tmp).map_err(objects::read_error)?;
                tmp.as_file().sync_all()?;
                (size, reader.hex())
            }
        };
        let path = folder.join(format!("{number}.{etag}"));
        for (_, _, old) in part_files(&folder)?.into_iter().filter(|(n, _, _)| *n == number) {
            let _ = fs::remove_file(old);
        }
        tmp.persist(&path).map_err(|e| e.error)?;
        Ok(Part { number, etag, size, modified: now_ms(), path })
    }

    /// The parts of `upload` by number.
    pub fn parts(&self, upload: &Upload) -> Result<Vec<Part>, UploadError> {
        let key = self.key(&upload.bucket)?;
        let mut parts = Vec::new();
        for (number, etag, path) in part_files(&self.folder(&upload.id)?)? {
            let size = part_size(&path, key.as_ref())?;
            parts.push(Part { number, etag, size, modified: modified_ms(&path), path });
        }
        Ok(parts)
    }

    /// Joins the parts named, `(number, etag)` in ascending order, into a
    /// new version of the upload's key, then removes the upload.
    pub fn complete(
        &self,
        b: &Bucket,
        upload: &Upload,
        named: &[(i32, String)],
        conditions: &Conditions,
    ) -> Result<ObjectInfo, UploadError> {
        if named.is_empty() {
            return Err(UploadError::NoParts);
        }
        if named.windows(2).any(|w| w[0].0 >= w[1].0) {
            return Err(UploadError::InvalidPartOrder);
        }
        let parts = self.parts(upload)?;
        let mut chosen = Vec::new();
        for (number, etag) in named {
            let part = parts
                .iter()
                .find(|p| p.number == *number && p.etag == etag.trim_matches('"'))
                .ok_or(UploadError::InvalidPart(*number))?;
            chosen.push(part.clone());
        }
        if let Some(small) = chosen[..chosen.len() - 1].iter().find(|p| p.size < MIN_PART) {
            return Err(UploadError::EntityTooSmall(small.number));
        }
        let mut md5s = Vec::new();
        for p in &chosen {
            md5s.extend(hex::decode(&p.etag).map_err(|_| UploadError::InvalidPart(p.number))?);
        }
        let etag = format!("{}-{}", hex::encode(<md5::Md5 as md5::Digest>::digest(&md5s)), chosen.len());
        let key = self.key(&upload.bucket)?;
        let mut content: Box<dyn Read + Send> = Box::new(io::empty());
        for p in &chosen {
            content = Box::new(content.chain(open_part(&p.path, key.as_ref())?));
        }
        let media_type = Some(upload.media_type.as_str()).filter(|t| !t.is_empty());
        let info = objects::put(b, &upload.key, content, media_type, &upload.headers, Some(etag), conditions)?;
        let _ = fs::remove_dir_all(self.folder(&upload.id)?);
        Ok(info)
    }

    /// Drops every upload into `bucket`, which is gone, and the salt of its
    /// spool key.
    pub fn drop_bucket(&self, bucket: &str) {
        for u in self.list(bucket, "") {
            if let Err(e) = self.abort(&u) {
                tracing::error!(bucket, upload = %u.id, error = ?e, "an upload of a deleted bucket stays");
            }
        }
        self.derived.lock().unwrap_or_else(|e| e.into_inner()).remove(bucket);
        let _ = fs::remove_file(self.keys.join(format!("{bucket}.salt")));
    }

    /// Drops the upload and its parts.
    pub fn abort(&self, upload: &Upload) -> Result<(), UploadError> {
        fs::remove_dir_all(self.folder(&upload.id)?)?;
        Ok(())
    }
}
