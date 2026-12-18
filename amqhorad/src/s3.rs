//! The S3 personality: `s3s` parses requests and checks signatures; this
//! maps each operation onto the store and the library.

use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use s3s::dto::*;
use s3s::{S3, S3Error, S3ErrorCode, S3Request, S3Response, S3Result, s3_error};

use crate::access::Who;
use crate::conditions::{Conditions, Tag, Verdict};
use crate::copies::{self, Replace};
use crate::listing::{self, Entry};
use crate::locks::{self, Locks};
use crate::multipart::{UploadError, Uploads};
use crate::objects::{self, ObjectError, ObjectInfo, Parents};
use crate::store::{Bucket as Box_, Store, StoreError};
use crate::streams;
use crate::versions::{self, Deleted, VersionEntry};

/// The S3 service on a store.
#[derive(Clone)]
pub struct AmqhoraS3 {
    pub(crate) store: Arc<Store>,
    pub(crate) uploads: Arc<Uploads>,
    /// The WebDAV locks, which refuse S3 writes to what they cover.
    pub(crate) locks: Locks,
}

impl AmqhoraS3 {
    /// `Locked` (423) if a WebDAV lock covers `key`: S3 sends no lock token,
    /// so it cannot hold one. The bucket's locks are cut to its maximum
    /// first.
    async fn unlocked(&self, bucket: &Arc<Box_>, key: &str) -> S3Result<()> {
        self.cut_locks(bucket).await;
        if self.locks.locked(&bucket.name, key) {
            return Err(locked(key));
        }
        Ok(())
    }

    /// Cuts the locks of `bucket` to its maximum, if it has any.
    async fn cut_locks(&self, bucket: &Arc<Box_>) {
        if self.locks.any_in(&bucket.name) {
            let (b, l) = (bucket.clone(), self.locks.clone());
            let _ = tokio::task::spawn_blocking(move || locks::enforce(&l, &b)).await;
        }
    }
}

/// `AccessDenied` for content that is sealed in a bucket the server cannot
/// unlock: refused before the answer begins, not cut off half-way.
fn sealed_content(key: &str) -> S3Error {
    s3_error!(AccessDenied, "the content of {key} is sealed, and the server has not the bucket's password")
}

/// An I/O error as S3 reports it: the client's body that broke off is
/// `IncompleteBody` (400); a full disk of the server `InsufficientStorage`
/// (507); anything else of the server's `InternalError` (500).
fn io_error(e: &std::io::Error) -> S3Error {
    if streams::is_body_error(e) {
        s3_error!(IncompleteBody, "{e}")
    } else if e.kind() == std::io::ErrorKind::StorageFull {
        custom("InsufficientStorage", format!("the server's disk is full: {e}"), http::StatusCode::INSUFFICIENT_STORAGE)
    } else {
        s3_error!(InternalError, "{e}")
    }
}

fn locked(key: &str) -> S3Error {
    custom("Locked", format!("a WebDAV lock covers {key}"), http::StatusCode::LOCKED)
}

/// Runs blocking library calls off the async runtime.
pub(crate) async fn blocking<T: Send + 'static>(f: impl FnOnce() -> S3Result<T> + Send + 'static) -> S3Result<T> {
    tokio::task::spawn_blocking(f).await.map_err(|e| s3_error!(InternalError, "{e}"))?
}

/// Unix milliseconds as an S3 timestamp.
pub(crate) fn timestamp(ms: i64) -> Timestamp {
    Timestamp::from(UNIX_EPOCH + Duration::from_millis(ms.max(0) as u64))
}

impl From<StoreError> for S3Error {
    fn from(e: StoreError) -> S3Error {
        match e {
            StoreError::InvalidName => s3_error!(InvalidBucketName),
            StoreError::NoSuchBucket => s3_error!(NoSuchBucket),
            StoreError::Exists => s3_error!(BucketAlreadyOwnedByYou),
            StoreError::NotEmpty => s3_error!(BucketNotEmpty),
            StoreError::Library(e) => library_error(e),
            StoreError::Io(e) => io_error(&e),
        }
    }
}

impl From<ObjectError> for S3Error {
    fn from(e: ObjectError) -> S3Error {
        match e {
            ObjectError::InvalidKey(m) => custom("InvalidObjectName", m, http::StatusCode::BAD_REQUEST),
            ObjectError::Conflict(m) => custom("ObjectConflict", m, http::StatusCode::CONFLICT),
            ObjectError::MarkerWithContent => {
                S3Error::with_message(S3ErrorCode::InvalidArgument, "a key ending in / names a folder: no content")
            }
            ObjectError::NoSuchKey => s3_error!(NoSuchKey),
            ObjectError::NoSuchVersion => s3_error!(NoSuchVersion),
            ObjectError::PreconditionFailed => s3_error!(PreconditionFailed),
            ObjectError::HeadersInSealedBucket => s3_error!(
                NotImplemented,
                "an encrypted bucket keeps no headers or user metadata: they would be stored in plain text"
            ),
            ObjectError::Sealed(what) => {
                s3_error!(AccessDenied, "{what} is sealed, and the server has not the bucket's password")
            }
            ObjectError::TooDeep => {
                code_error(Some(amqhora::Code::NestedTooDeep), "the folder nests too deep to copy".into())
            }
            ObjectError::Library(e) => library_error(e),
            ObjectError::Io(e) => io_error(&e),
        }
    }
}

impl From<UploadError> for S3Error {
    fn from(e: UploadError) -> S3Error {
        match e {
            UploadError::NoSuchUpload => s3_error!(NoSuchUpload),
            UploadError::InvalidPartNumber => s3_error!(InvalidArgument, "part numbers are 1 to 10,000"),
            UploadError::NoParts => s3_error!(MalformedXML, "a completion names at least one part"),
            UploadError::InvalidPartOrder => s3_error!(InvalidPartOrder),
            UploadError::InvalidPart(n) => s3_error!(InvalidPart, "part {n} is missing or its ETag differs"),
            UploadError::EntityTooSmall(n) => s3_error!(EntityTooSmall, "part {n} is smaller than 5 MiB"),
            UploadError::Object(e) => e.into(),
        }
    }
}

/// `bytes=first-last` of a part copy, as the range `first..last + 1`
/// within `size` bytes.
fn copy_range(r: &str, size: u64) -> S3Result<(u64, u64)> {
    let bad = || s3_error!(InvalidArgument, "the copy range is not bytes=first-last within the object");
    let (first, last) = r.strip_prefix("bytes=").and_then(|r| r.split_once('-')).ok_or_else(bad)?;
    let (first, last): (u64, u64) = (first.parse().map_err(|_| bad())?, last.parse().map_err(|_| bad())?);
    if first > last || last >= size {
        return Err(s3_error!(InvalidRange));
    }
    Ok((first, last + 1))
}

/// An error code S3 does not define.
fn custom(code: &str, message: String, status: http::StatusCode) -> S3Error {
    let mut e = S3Error::with_message(S3ErrorCode::Custom(code.to_string().into()), message);
    e.set_status_code(status);
    e
}

/// An ETag as S3 sends it.
fn etag(info: &ObjectInfo) -> ETag {
    ETag::Strong(info.etag.clone())
}

/// An error of the library as S3 reports it.
pub(crate) fn library_error(e: amqhora::Error) -> S3Error {
    if let amqhora::Error::Io(io) = &e {
        return io_error(io);
    }
    code_error(e.code(), e.to_string())
}

/// A broken rule of the format with `code` as S3 reports it; `None` for an
/// error of the library that is not one.
fn code_error(code: Option<amqhora::Code>, message: String) -> S3Error {
    use amqhora::Code;
    let s3 = match code {
        Some(Code::NotFound) => S3ErrorCode::NoSuchKey,
        Some(Code::InvalidName | Code::NestedTooDeep) => S3ErrorCode::Custom("InvalidObjectName".into()),
        Some(Code::InvalidMediaType) => S3ErrorCode::InvalidArgument,
        Some(Code::NameTaken | Code::NotAFolder | Code::NotAFile) => S3ErrorCode::Custom("ObjectConflict".into()),
        Some(Code::NotWritable | Code::NotDeletable) => S3ErrorCode::AccessDenied,
        Some(Code::Locked) => S3ErrorCode::AccessDenied,
        // another request changed the node meanwhile: it went to the
        // trash, or its version became the current one; try again
        Some(Code::InTrash | Code::IsHead) => S3ErrorCode::OperationAborted,
        _ => S3ErrorCode::InternalError,
    };
    let mut err = S3Error::with_message(s3, message);
    if let S3ErrorCode::Custom(_) = err.code() {
        err.set_status_code(http::StatusCode::CONFLICT);
        if code == Some(Code::InvalidName) || code == Some(Code::NestedTooDeep) {
            err.set_status_code(http::StatusCode::BAD_REQUEST);
        }
    }
    err
}

/// How many keys a page holds unless the client asks for fewer.
const MAX_KEYS: i32 = 1000;

/// The headers and user metadata a request gives, checked against S3's
/// limit of 2 KiB of user metadata.
fn headers_from(
    cache_control: Option<String>,
    content_disposition: Option<String>,
    content_encoding: Option<String>,
    content_language: Option<String>,
    expires: Option<String>,
    metadata: Option<Metadata>,
) -> S3Result<objects::Headers> {
    let metadata: std::collections::BTreeMap<String, String> = metadata.into_iter().flatten().collect();
    if metadata.iter().map(|(k, v)| k.len() + v.len()).sum::<usize>() > objects::MAX_METADATA_BYTES {
        return Err(s3_error!(MetadataTooLarge, "user metadata is limited to 2 KiB"));
    }
    Ok(objects::Headers { cache_control, content_disposition, content_encoding, content_language, expires, metadata })
}

/// The user metadata of `h` as S3 returns it; `None` if there is none.
fn metadata_of(h: &objects::Headers) -> Option<Metadata> {
    (!h.metadata.is_empty()).then(|| h.metadata.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
}

/// The listing as S3 sends it: objects, common prefixes, both URL-encoded
/// if the client asked so.
fn listing_parts(page: &listing::Page, url: bool) -> (Vec<Object>, Vec<CommonPrefix>) {
    let enc = |k: &str| if url { listing::url_encode(k) } else { k.to_string() };
    let mut objects = Vec::new();
    let mut prefixes = Vec::new();
    for e in &page.entries {
        match e {
            Entry::Object(key, info) => objects.push(Object {
                key: Some(enc(key)),
                size: Some(info.size as i64),
                e_tag: Some(etag(info)),
                last_modified: Some(timestamp(info.modified)),
                storage_class: Some(ObjectStorageClass::from_static(ObjectStorageClass::STANDARD)),
                ..Default::default()
            }),
            Entry::Prefix(p) => prefixes.push(CommonPrefix { prefix: Some(enc(p)) }),
        }
    }
    (objects, prefixes)
}

/// Whether the client asked for URL-encoded keys.
fn wants_url(e: &Option<EncodingType>) -> bool {
    e.as_ref().is_some_and(|e| e.as_str().eq_ignore_ascii_case("url"))
}

/// An S3 ETag condition as the server's.
fn tag(c: &Option<ETagCondition>) -> Option<Tag> {
    c.as_ref().map(|c| match c {
        ETagCondition::Any => Tag::Any,
        ETagCondition::ETag(e) => Tag::Value(e.value().to_string()),
    })
}

/// A time of a condition in Unix seconds.
fn secs(t: &Option<Timestamp>) -> Option<i64> {
    t.as_ref().map(|t| time::OffsetDateTime::from(t.clone()).unix_timestamp())
}

/// A version ID of a request.
pub(crate) fn version_id(v: &Option<String>) -> S3Result<Option<amqhora::Id>> {
    match v.as_deref() {
        None | Some("null") => Ok(None),
        Some(s) => amqhora::Id::parse(s).map(Some).map_err(|_| s3_error!(NoSuchVersion)),
    }
}

/// The `Content-Range` of a range `start..end` of `size` bytes.
fn range_header(start: u64, end: u64, size: u64, ranged: bool) -> Option<String> {
    ranged.then(|| format!("bytes {start}-{}/{size}", end.saturating_sub(1)))
}

impl AmqhoraS3 {
    /// What a read sees of `key` (one version of it, if given), after the
    /// conditions.
    async fn read_info(
        &self,
        bucket: &Arc<Box_>,
        key: String,
        version: &Option<String>,
        conds: &Conditions,
    ) -> S3Result<ObjectInfo> {
        let version = version_id(version)?;
        let b = bucket.clone();
        let info = blocking(move || objects::lookup_version(&b, &key, version).map_err(S3Error::from)).await?;
        match conds.read(&info) {
            Verdict::Proceed => Ok(info),
            Verdict::NotModified => Err(s3_error!(NotModified)),
            Verdict::Failed => Err(s3_error!(PreconditionFailed)),
        }
    }

    /// Lists the bucket after `after`.
    async fn list(
        &self,
        bucket: &str,
        prefix: Option<String>,
        delimiter: Option<String>,
        after: Option<String>,
        max: Option<i32>,
    ) -> S3Result<listing::Page> {
        let bucket = self.bucket(bucket).await?;
        let max = max.unwrap_or(MAX_KEYS).clamp(0, MAX_KEYS) as usize;
        blocking(move || {
            let q = listing::Query {
                prefix: prefix.as_deref().unwrap_or(""),
                delimiter: delimiter.as_deref(),
                after: after.as_deref(),
                max,
            };
            listing::list(&bucket, &q).map_err(S3Error::from)
        })
        .await
    }

    /// The open bucket `name`.
    async fn bucket(&self, name: &str) -> S3Result<Arc<Box_>> {
        let store = self.store.clone();
        let name = name.to_string();
        blocking(move || store.get(&name).map_err(S3Error::from)).await
    }
}

#[async_trait::async_trait]
impl S3 for AmqhoraS3 {
    async fn list_buckets(&self, req: S3Request<ListBucketsInput>) -> S3Result<S3Response<ListBucketsOutput>> {
        let store = self.store.clone();
        // set by the access check; none when the server serves anonymously
        let who = req.extensions.get::<Who>().cloned().unwrap_or(Who::Anyone);
        let buckets = blocking(move || {
            Ok(store
                .list()
                .into_iter()
                .filter(|b| who.may_use(&b.name))
                .map(|b| Bucket {
                    name: Some(b.name.clone()),
                    creation_date: Some(timestamp(b.container.info().created_at)),
                    ..Default::default()
                })
                .collect::<Vec<_>>())
        })
        .await?;
        Ok(S3Response::new(ListBucketsOutput { buckets: Some(buckets), ..Default::default() }))
    }

    async fn create_bucket(&self, req: S3Request<CreateBucketInput>) -> S3Result<S3Response<CreateBucketOutput>> {
        let store = self.store.clone();
        let name = req.input.bucket;
        let location = format!("/{name}");
        blocking(move || store.create(&name).map(|_| ()).map_err(S3Error::from)).await?;
        Ok(S3Response::new(CreateBucketOutput { location: Some(location), ..Default::default() }))
    }

    async fn head_bucket(&self, req: S3Request<HeadBucketInput>) -> S3Result<S3Response<HeadBucketOutput>> {
        let store = self.store.clone();
        let name = req.input.bucket;
        blocking(move || store.get(&name).map(|_| ()).map_err(S3Error::from)).await?;
        Ok(S3Response::new(HeadBucketOutput::default()))
    }

    async fn delete_bucket(&self, req: S3Request<DeleteBucketInput>) -> S3Result<S3Response<DeleteBucketOutput>> {
        let (store, uploads, locks) = (self.store.clone(), self.uploads.clone(), self.locks.clone());
        let name = req.input.bucket;
        blocking(move || {
            store.delete(&name).map_err(S3Error::from)?;
            // what waited beside the container for it goes with it
            locks.drop_bucket(&name);
            uploads.drop_bucket(&name);
            Ok(())
        })
        .await?;
        Ok(S3Response::new(DeleteBucketOutput::default()))
    }

    async fn put_object(&self, req: S3Request<PutObjectInput>) -> S3Result<S3Response<PutObjectOutput>> {
        let input = req.input;
        let bucket = self.bucket(&input.bucket).await?;
        self.unlocked(&bucket, &input.key).await?;
        let body: Box<dyn std::io::Read + Send> = match input.body {
            Some(body) => Box::new(streams::upload(body)),
            None => Box::new(std::io::empty()),
        };
        let key = input.key;
        let media_type = input.content_type;
        let headers = headers_from(
            input.cache_control,
            input.content_disposition,
            input.content_encoding,
            input.content_language,
            input.expires,
            input.metadata,
        )?;
        let conds = Conditions {
            if_match: tag(&input.if_match),
            if_none_match: tag(&input.if_none_match),
            ..Default::default()
        };
        let info = blocking(move || {
            objects::put(&bucket, &key, body, media_type.as_deref(), &headers, None, &conds).map_err(S3Error::from)
        })
        .await?;
        Ok(S3Response::new(PutObjectOutput {
            e_tag: Some(etag(&info)),
            version_id: info.version.map(|v| v.to_string()),
            ..Default::default()
        }))
    }

    async fn get_object(&self, req: S3Request<GetObjectInput>) -> S3Result<S3Response<GetObjectOutput>> {
        let i = req.input;
        let bucket = self.bucket(&i.bucket).await?;
        let conds = Conditions {
            if_match: tag(&i.if_match),
            if_none_match: tag(&i.if_none_match),
            if_modified_since: secs(&i.if_modified_since),
            if_unmodified_since: secs(&i.if_unmodified_since),
        };
        let info = self.read_info(&bucket, i.key.clone(), &i.version_id, &conds).await?;
        if info.sealed && !bucket.sealed {
            return Err(sealed_content(&i.key));
        }
        let range = match &i.range {
            Some(r) => Some(r.check(info.size).map_err(|_| s3_error!(InvalidRange))?),
            None => None,
        };
        let (start, end) = range.as_ref().map(|r| (r.start, r.end)).unwrap_or((0, info.size));
        let body = match info.version {
            Some(_) if end > start => {
                StreamingBlob::wrap(streams::download(bucket, info.node, info.version, range.map(|r| (r.start, r.end))))
            }
            _ => StreamingBlob::from(bytes::Bytes::new()),
        };
        Ok(S3Response::new(GetObjectOutput {
            body: Some(body),
            accept_ranges: Some("bytes".into()),
            content_length: Some((end - start) as i64),
            content_range: range_header(start, end, info.size, i.range.is_some()),
            content_type: Some(info.media_type.clone()),
            e_tag: Some(etag(&info)),
            last_modified: Some(timestamp(info.modified)),
            version_id: info.version.map(|v| v.to_string()),
            metadata: metadata_of(&info.headers),
            expires: info.headers.expires,
            cache_control: info.headers.cache_control,
            content_disposition: info.headers.content_disposition,
            content_encoding: info.headers.content_encoding,
            content_language: info.headers.content_language,
            ..Default::default()
        }))
    }

    async fn head_object(&self, req: S3Request<HeadObjectInput>) -> S3Result<S3Response<HeadObjectOutput>> {
        let i = req.input;
        let bucket = self.bucket(&i.bucket).await?;
        let conds = Conditions {
            if_match: tag(&i.if_match),
            if_none_match: tag(&i.if_none_match),
            if_modified_since: secs(&i.if_modified_since),
            if_unmodified_since: secs(&i.if_unmodified_since),
        };
        let info = self.read_info(&bucket, i.key, &i.version_id, &conds).await?;
        Ok(S3Response::new(HeadObjectOutput {
            accept_ranges: Some("bytes".into()),
            content_length: Some(info.size as i64),
            content_type: Some(info.media_type.clone()),
            e_tag: Some(etag(&info)),
            last_modified: Some(timestamp(info.modified)),
            version_id: info.version.map(|v| v.to_string()),
            metadata: metadata_of(&info.headers),
            expires: info.headers.expires,
            cache_control: info.headers.cache_control,
            content_disposition: info.headers.content_disposition,
            content_encoding: info.headers.content_encoding,
            content_language: info.headers.content_language,
            ..Default::default()
        }))
    }

    async fn copy_object(&self, req: S3Request<CopyObjectInput>) -> S3Result<S3Response<CopyObjectOutput>> {
        let i = req.input;
        let CopySource::Bucket { bucket: src_bucket, key: src_key, version_id } = &i.copy_source else {
            return Err(s3_error!(NotImplemented, "copies from access points"));
        };
        let source = self.bucket(src_bucket).await?;
        let target = self.bucket(&i.bucket).await?;
        self.unlocked(&target, &i.key).await?;
        let replace = i.metadata_directive.as_ref().is_some_and(|d| d.as_str() == MetadataDirective::REPLACE);
        if src_bucket.as_ref() == i.bucket && src_key.as_ref() == i.key && version_id.is_none() && !replace {
            return Err(s3_error!(
                InvalidRequest,
                "This copy request is illegal because it is trying to copy an object to itself without changing \
                 the object's metadata, storage class, website redirect location or encryption attributes."
            ));
        }
        let src_conds = Conditions {
            if_match: tag(&i.copy_source_if_match),
            if_none_match: tag(&i.copy_source_if_none_match),
            if_modified_since: secs(&i.copy_source_if_modified_since),
            if_unmodified_since: secs(&i.copy_source_if_unmodified_since),
        };
        let version = version_id.as_ref().map(|v| v.to_string());
        let info = match self.read_info(&source, src_key.to_string(), &version, &src_conds).await {
            Err(e) if *e.code() == S3ErrorCode::NotModified => return Err(s3_error!(PreconditionFailed)),
            r => r?,
        };
        let changes = if replace {
            let headers = headers_from(
                i.cache_control,
                i.content_disposition,
                i.content_encoding,
                i.content_language,
                i.expires,
                i.metadata,
            )?;
            let media_type = objects::media_type(i.content_type.as_deref()).map(String::from);
            Replace { media_type, headers: Some(headers) }
        } else {
            Replace::default()
        };
        let conds =
            Conditions { if_match: tag(&i.if_match), if_none_match: tag(&i.if_none_match), ..Default::default() };
        let key = i.key;
        let written = blocking(move || {
            {
                let node = source.reader().container.node(info.node).map_err(ObjectError::from)?;
                copies::copy_file(&source, &node, info.version, &target, &key, &changes, &conds)
            }
            .map_err(S3Error::from)
        })
        .await?;
        Ok(S3Response::new(CopyObjectOutput {
            copy_object_result: Some(CopyObjectResult {
                e_tag: Some(etag(&written)),
                last_modified: Some(timestamp(written.modified)),
                ..Default::default()
            }),
            version_id: written.version.map(|v| v.to_string()),
            copy_source_version_id: version_id.as_ref().map(|v| v.to_string()),
            ..Default::default()
        }))
    }

    async fn delete_object(&self, req: S3Request<DeleteObjectInput>) -> S3Result<S3Response<DeleteObjectOutput>> {
        let i = req.input;
        let bucket = self.bucket(&i.bucket).await?;
        self.unlocked(&bucket, &i.key).await?;
        let key = i.key;
        let locks = self.locks.clone();
        let out = match version_id(&i.version_id)? {
            Some(v) => {
                let deleted = blocking(move || {
                    let covered = |k: &str| locks.locked(&bucket.name, k);
                    versions::delete(&bucket, &key, v, &Parents::Prune(&covered)).map_err(S3Error::from)
                })
                .await?;
                DeleteObjectOutput {
                    delete_marker: (deleted == Deleted::Marker).then_some(true),
                    version_id: Some(v.to_string()),
                    ..Default::default()
                }
            }
            None => {
                let conds = Conditions { if_match: tag(&i.if_match), ..Default::default() };
                let trashed = blocking(move || {
                    let covered = |k: &str| locks.locked(&bucket.name, k);
                    objects::delete_if(&bucket, &key, &conds, &Parents::Prune(&covered)).map_err(S3Error::from)
                })
                .await?;
                DeleteObjectOutput {
                    delete_marker: trashed.map(|_| true),
                    version_id: trashed.map(|id| id.to_string()),
                    ..Default::default()
                }
            }
        };
        Ok(S3Response::new(out))
    }

    async fn delete_objects(&self, req: S3Request<DeleteObjectsInput>) -> S3Result<S3Response<DeleteObjectsOutput>> {
        let i = req.input;
        let bucket = self.bucket(&i.bucket).await?;
        self.cut_locks(&bucket).await;
        let quiet = i.delete.quiet.unwrap_or(false);
        let objects = i.delete.objects;
        let locks = self.locks.clone();
        let name = i.bucket.clone();
        let (deleted, errors) = blocking(move || {
            let mut deleted = Vec::new();
            let mut errors = Vec::new();
            let covered = |k: &str| locks.locked(&name, k);
            let parents = Parents::Prune(&covered);
            for o in objects {
                let result = match version_id(&o.version_id) {
                    _ if locks.locked(&name, &o.key) => Err(locked(&o.key)),
                    Err(e) => Err(e),
                    Ok(Some(v)) => versions::delete(&bucket, &o.key, v, &parents)
                        .map(|d| (d == Deleted::Marker, Some(v.to_string())))
                        .map_err(S3Error::from),
                    Ok(None) => objects::delete(&bucket, &o.key, &parents)
                        .map(|t| (t.is_some(), t.map(|id| id.to_string())))
                        .map_err(S3Error::from),
                };
                match result {
                    Ok((marker, version)) => deleted.push(DeletedObject {
                        key: Some(o.key),
                        delete_marker: marker.then_some(true),
                        delete_marker_version_id: if marker && o.version_id.is_none() { version.clone() } else { None },
                        version_id: o.version_id.or(if marker { None } else { version }),
                    }),
                    Err(e) => errors.push(Error {
                        code: Some(e.code().as_str().to_string()),
                        message: e.message().map(String::from),
                        key: Some(o.key),
                        version_id: o.version_id,
                    }),
                }
            }
            Ok((deleted, errors))
        })
        .await?;
        Ok(S3Response::new(DeleteObjectsOutput {
            deleted: Some(if quiet { Vec::new() } else { deleted }),
            errors: Some(errors),
            ..Default::default()
        }))
    }

    async fn get_bucket_versioning(
        &self,
        req: S3Request<GetBucketVersioningInput>,
    ) -> S3Result<S3Response<GetBucketVersioningOutput>> {
        self.bucket(&req.input.bucket).await?;
        Ok(S3Response::new(GetBucketVersioningOutput {
            status: Some(BucketVersioningStatus::from_static(BucketVersioningStatus::ENABLED)),
            ..Default::default()
        }))
    }

    async fn put_bucket_versioning(
        &self,
        req: S3Request<PutBucketVersioningInput>,
    ) -> S3Result<S3Response<PutBucketVersioningOutput>> {
        self.bucket(&req.input.bucket).await?;
        match req.input.versioning_configuration.status.as_ref().map(|s| s.as_str()) {
            Some(BucketVersioningStatus::ENABLED) => Ok(S3Response::new(PutBucketVersioningOutput::default())),
            _ => Err(s3_error!(InvalidArgument, "versioning is always on: a container keeps every version")),
        }
    }

    async fn list_object_versions(
        &self,
        req: S3Request<ListObjectVersionsInput>,
    ) -> S3Result<S3Response<ListObjectVersionsOutput>> {
        let i = req.input;
        let bucket = self.bucket(&i.bucket).await?;
        let prefix = i.prefix.clone().unwrap_or_default();
        let entries = blocking(move || versions::list(&bucket, &prefix).map_err(S3Error::from)).await?;
        let max = i.max_keys.unwrap_or(MAX_KEYS).clamp(0, MAX_KEYS);
        let page = listing::page_by_key(
            entries,
            VersionEntry::key,
            VersionEntry::version_id,
            &listing::Markers {
                prefix: i.prefix.as_deref().unwrap_or(""),
                delimiter: i.delimiter.as_deref(),
                key_marker: i.key_marker.as_deref(),
                id_marker: i.version_id_marker.as_deref(),
                max: max as usize,
                ..Default::default()
            },
        );
        let url = wants_url(&i.encoding_type);
        let enc = |k: String| if url { listing::url_encode(&k) } else { k };
        let mut list = Vec::new();
        let mut markers = Vec::new();
        let mut prefixes = Vec::new();
        for item in page.items {
            let e = match item {
                listing::Item::Entry(e) => e,
                listing::Item::Prefix(p) => {
                    prefixes.push(CommonPrefix { prefix: Some(enc(p)) });
                    continue;
                }
            };
            match e {
                VersionEntry::Version { key, info, latest } => list.push(ObjectVersion {
                    key: Some(enc(key)),
                    // a folder's marker has one version, as an object
                    // written before versioning has in S3
                    version_id: Some(info.version.map_or_else(|| "null".to_string(), |v| v.to_string())),
                    is_latest: Some(latest),
                    size: Some(info.size as i64),
                    e_tag: Some(etag(&info)),
                    last_modified: Some(timestamp(info.modified)),
                    ..Default::default()
                }),
                VersionEntry::Marker { key, node, deleted_at, latest } => markers.push(DeleteMarkerEntry {
                    key: Some(enc(key)),
                    version_id: Some(node.to_string()),
                    is_latest: Some(latest),
                    last_modified: Some(timestamp(deleted_at)),
                    ..Default::default()
                }),
            }
        }
        Ok(S3Response::new(ListObjectVersionsOutput {
            name: Some(i.bucket),
            prefix: i.prefix.map(&enc),
            delimiter: i.delimiter.map(&enc),
            key_marker: i.key_marker.map(&enc),
            version_id_marker: i.version_id_marker,
            max_keys: Some(max),
            is_truncated: Some(page.truncated),
            next_key_marker: page.next_key.map(&enc),
            next_version_id_marker: page.next_id,
            encoding_type: i.encoding_type,
            versions: Some(list),
            delete_markers: Some(markers),
            common_prefixes: Some(prefixes),
            ..Default::default()
        }))
    }

    async fn list_objects_v2(&self, req: S3Request<ListObjectsV2Input>) -> S3Result<S3Response<ListObjectsV2Output>> {
        let i = req.input;
        let token = match &i.continuation_token {
            Some(t) => Some(
                hex::decode(t)
                    .ok()
                    .and_then(|b| String::from_utf8(b).ok())
                    .ok_or_else(|| s3_error!(InvalidArgument, "the continuation token is not one of this server"))?,
            ),
            None => None,
        };
        let after = match (token, i.start_after.clone()) {
            (Some(t), Some(s)) => Some(t.max(s)),
            (t, s) => t.or(s),
        };
        let page = self.list(&i.bucket, i.prefix.clone(), i.delimiter.clone(), after, i.max_keys).await?;
        let next = page.truncated.then(|| page.entries.last().map(|e| hex::encode(e.key()))).flatten();
        let (objects, prefixes) = listing_parts(&page, wants_url(&i.encoding_type));
        Ok(S3Response::new(ListObjectsV2Output {
            name: Some(i.bucket),
            prefix: i.prefix,
            delimiter: i.delimiter,
            max_keys: Some(i.max_keys.unwrap_or(MAX_KEYS)),
            key_count: Some((objects.len() + prefixes.len()) as i32),
            is_truncated: Some(page.truncated),
            continuation_token: i.continuation_token,
            next_continuation_token: next,
            start_after: i.start_after,
            encoding_type: i.encoding_type,
            contents: Some(objects),
            common_prefixes: Some(prefixes),
            ..Default::default()
        }))
    }

    async fn list_objects(&self, req: S3Request<ListObjectsInput>) -> S3Result<S3Response<ListObjectsOutput>> {
        let i = req.input;
        let page = self.list(&i.bucket, i.prefix.clone(), i.delimiter.clone(), i.marker.clone(), i.max_keys).await?;
        let next = page.truncated.then(|| page.entries.last().map(|e| e.key().to_string())).flatten();
        let url = wants_url(&i.encoding_type);
        let (objects, prefixes) = listing_parts(&page, url);
        Ok(S3Response::new(ListObjectsOutput {
            name: Some(i.bucket),
            prefix: i.prefix,
            delimiter: i.delimiter,
            marker: i.marker,
            max_keys: Some(i.max_keys.unwrap_or(MAX_KEYS)),
            is_truncated: Some(page.truncated),
            next_marker: next.map(|k| if url { listing::url_encode(&k) } else { k }),
            encoding_type: i.encoding_type,
            contents: Some(objects),
            common_prefixes: Some(prefixes),
            ..Default::default()
        }))
    }

    async fn create_multipart_upload(
        &self,
        req: S3Request<CreateMultipartUploadInput>,
    ) -> S3Result<S3Response<CreateMultipartUploadOutput>> {
        let i = req.input;
        let target = self.bucket(&i.bucket).await?;
        let uploads = self.uploads.clone();
        // chosen when the upload completes if the client gave none
        let media_type = objects::media_type(i.content_type.as_deref()).unwrap_or_default().to_string();
        let headers = headers_from(
            i.cache_control,
            i.content_disposition,
            i.content_encoding,
            i.content_language,
            i.expires,
            i.metadata,
        )?;
        if target.sealed && !headers.is_empty() {
            return Err(ObjectError::HeadersInSealedBucket.into());
        }
        let (bucket, key) = (i.bucket.clone(), i.key.clone());
        let u = blocking(move || uploads.create(&bucket, &key, &media_type, &headers).map_err(S3Error::from)).await?;
        Ok(S3Response::new(CreateMultipartUploadOutput {
            bucket: Some(i.bucket),
            key: Some(i.key),
            upload_id: Some(u.id),
            ..Default::default()
        }))
    }

    async fn upload_part(&self, req: S3Request<UploadPartInput>) -> S3Result<S3Response<UploadPartOutput>> {
        let i = req.input;
        let uploads = self.uploads.clone();
        let body: Box<dyn std::io::Read + Send> = match i.body {
            Some(body) => Box::new(streams::upload(body)),
            None => Box::new(std::io::empty()),
        };
        let part = blocking(move || {
            {
                let u = uploads.get(&i.bucket, &i.key, &i.upload_id)?;
                uploads.put_part(&u, i.part_number, body)
            }
            .map_err(S3Error::from)
        })
        .await?;
        Ok(S3Response::new(UploadPartOutput { e_tag: Some(ETag::Strong(part.etag)), ..Default::default() }))
    }

    async fn upload_part_copy(
        &self,
        req: S3Request<UploadPartCopyInput>,
    ) -> S3Result<S3Response<UploadPartCopyOutput>> {
        let i = req.input;
        let CopySource::Bucket { bucket: src_bucket, key: src_key, version_id } = &i.copy_source else {
            return Err(s3_error!(NotImplemented, "copies from access points"));
        };
        let uploads = self.uploads.clone();
        let (bucket, key, id) = (i.bucket.clone(), i.key.clone(), i.upload_id.clone());
        let upload = blocking(move || uploads.get(&bucket, &key, &id).map_err(S3Error::from)).await?;
        let source = self.bucket(src_bucket).await?;
        let conds = Conditions {
            if_match: tag(&i.copy_source_if_match),
            if_none_match: tag(&i.copy_source_if_none_match),
            if_modified_since: secs(&i.copy_source_if_modified_since),
            if_unmodified_since: secs(&i.copy_source_if_unmodified_since),
        };
        let version = version_id.as_ref().map(|v| v.to_string());
        let info = match self.read_info(&source, src_key.to_string(), &version, &conds).await {
            Err(e) if *e.code() == S3ErrorCode::NotModified => return Err(s3_error!(PreconditionFailed)),
            r => r?,
        };
        if info.sealed && !source.sealed {
            return Err(sealed_content(src_key));
        }
        let range = match &i.copy_source_range {
            Some(r) => Some(copy_range(r, info.size)?),
            None => None,
        };
        let uploads = self.uploads.clone();
        let number = i.part_number;
        let part = blocking(move || {
            {
                let view = source.reader();
                let reader = view.container.open_reader(info.node, objects::read_options(info.version, range));
                let reader = reader.map_err(ObjectError::from)?;
                uploads.put_part(&upload, number, reader)
            }
            .map_err(S3Error::from)
        })
        .await?;
        Ok(S3Response::new(UploadPartCopyOutput {
            copy_part_result: Some(CopyPartResult {
                e_tag: Some(ETag::Strong(part.etag)),
                last_modified: Some(timestamp(part.modified)),
                ..Default::default()
            }),
            copy_source_version_id: version,
            ..Default::default()
        }))
    }

    async fn complete_multipart_upload(
        &self,
        req: S3Request<CompleteMultipartUploadInput>,
    ) -> S3Result<S3Response<CompleteMultipartUploadOutput>> {
        let i = req.input;
        let bucket = self.bucket(&i.bucket).await?;
        self.unlocked(&bucket, &i.key).await?;
        let named: Vec<(i32, String)> = i
            .multipart_upload
            .and_then(|m| m.parts)
            .unwrap_or_default()
            .into_iter()
            .map(|p| (p.part_number.unwrap_or(0), p.e_tag.map(|e| e.value().to_string()).unwrap_or_default()))
            .collect();
        let conds =
            Conditions { if_match: tag(&i.if_match), if_none_match: tag(&i.if_none_match), ..Default::default() };
        let uploads = self.uploads.clone();
        let (key, id) = (i.key.clone(), i.upload_id.clone());
        let info = blocking(move || {
            {
                let u = uploads.get(&bucket.name, &key, &id)?;
                uploads.complete(&bucket, &u, &named, &conds)
            }
            .map_err(S3Error::from)
        })
        .await?;
        Ok(S3Response::new(CompleteMultipartUploadOutput {
            location: Some(format!("/{}/{}", i.bucket, i.key)),
            bucket: Some(i.bucket),
            key: Some(i.key),
            e_tag: Some(etag(&info)),
            version_id: info.version.map(|v| v.to_string()),
            ..Default::default()
        }))
    }

    async fn abort_multipart_upload(
        &self,
        req: S3Request<AbortMultipartUploadInput>,
    ) -> S3Result<S3Response<AbortMultipartUploadOutput>> {
        let i = req.input;
        let uploads = self.uploads.clone();
        blocking(move || {
            {
                let u = uploads.get(&i.bucket, &i.key, &i.upload_id)?;
                uploads.abort(&u)
            }
            .map_err(S3Error::from)
        })
        .await?;
        Ok(S3Response::new(AbortMultipartUploadOutput::default()))
    }

    async fn list_parts(&self, req: S3Request<ListPartsInput>) -> S3Result<S3Response<ListPartsOutput>> {
        let i = req.input;
        let uploads = self.uploads.clone();
        let (bucket, key, id) = (i.bucket.clone(), i.key.clone(), i.upload_id.clone());
        let parts = blocking(move || {
            {
                let u = uploads.get(&bucket, &key, &id)?;
                uploads.parts(&u)
            }
            .map_err(S3Error::from)
        })
        .await?;
        let after = i.part_number_marker.unwrap_or(0);
        let max = i.max_parts.unwrap_or(1000).clamp(0, 1000) as usize;
        let rest: Vec<_> = parts.into_iter().filter(|p| p.number > after).collect();
        let truncated = rest.len() > max;
        let page: Vec<Part> = rest
            .into_iter()
            .take(max)
            .map(|p| Part {
                part_number: Some(p.number),
                e_tag: Some(ETag::Strong(p.etag)),
                size: Some(p.size as i64),
                last_modified: Some(timestamp(p.modified)),
                ..Default::default()
            })
            .collect();
        Ok(S3Response::new(ListPartsOutput {
            bucket: Some(i.bucket),
            key: Some(i.key),
            upload_id: Some(i.upload_id),
            is_truncated: Some(truncated),
            next_part_number_marker: truncated.then(|| page.last().and_then(|p| p.part_number)).flatten(),
            part_number_marker: i.part_number_marker,
            max_parts: i.max_parts,
            parts: Some(page),
            ..Default::default()
        }))
    }

    async fn list_multipart_uploads(
        &self,
        req: S3Request<ListMultipartUploadsInput>,
    ) -> S3Result<S3Response<ListMultipartUploadsOutput>> {
        let i = req.input;
        self.bucket(&i.bucket).await?;
        let uploads = self.uploads.clone();
        let (bucket, prefix) = (i.bucket.clone(), i.prefix.clone().unwrap_or_default());
        let list = blocking(move || Ok(uploads.list(&bucket, &prefix))).await?;
        let max = i.max_uploads.unwrap_or(MAX_KEYS).clamp(0, MAX_KEYS);
        let page = listing::page_by_key(
            list,
            |u| u.key.as_str(),
            |u| u.id.clone(),
            &listing::Markers {
                prefix: i.prefix.as_deref().unwrap_or(""),
                delimiter: i.delimiter.as_deref(),
                key_marker: i.key_marker.as_deref(),
                id_marker: i.upload_id_marker.as_deref(),
                max: max as usize,
                ..Default::default()
            },
        );
        let url = wants_url(&i.encoding_type);
        let enc = |k: String| if url { listing::url_encode(&k) } else { k };
        let mut uploads = Vec::new();
        let mut prefixes = Vec::new();
        for item in page.items {
            match item {
                listing::Item::Entry(u) => uploads.push(MultipartUpload {
                    key: Some(enc(u.key)),
                    upload_id: Some(u.id),
                    initiated: Some(timestamp(u.initiated)),
                    ..Default::default()
                }),
                listing::Item::Prefix(p) => prefixes.push(CommonPrefix { prefix: Some(enc(p)) }),
            }
        }
        Ok(S3Response::new(ListMultipartUploadsOutput {
            bucket: Some(i.bucket),
            prefix: i.prefix.map(&enc),
            delimiter: i.delimiter.map(&enc),
            key_marker: i.key_marker.map(&enc),
            upload_id_marker: i.upload_id_marker,
            max_uploads: Some(max),
            is_truncated: Some(page.truncated),
            next_key_marker: page.next_key.map(&enc),
            next_upload_id_marker: page.next_id,
            encoding_type: i.encoding_type,
            uploads: Some(uploads),
            common_prefixes: Some(prefixes),
            ..Default::default()
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use amqhora::Code;

    // What a race leaves (a node gone to the trash, a version become the
    // current one) is a conflict to try again, not a fault of the server;
    // a folder too deep is a key the format refuses.
    #[test]
    fn codes_as_s3_reports_them() {
        for (code, s3, status) in [
            (Code::InTrash, S3ErrorCode::OperationAborted, 409),
            (Code::IsHead, S3ErrorCode::OperationAborted, 409),
            (Code::NestedTooDeep, S3ErrorCode::Custom("InvalidObjectName".into()), 400),
            (Code::InvalidName, S3ErrorCode::Custom("InvalidObjectName".into()), 400),
            (Code::NameTaken, S3ErrorCode::Custom("ObjectConflict".into()), 409),
            (Code::NotWritable, S3ErrorCode::AccessDenied, 403),
        ] {
            let e = code_error(Some(code), String::new());
            assert_eq!(*e.code(), s3, "{code:?}");
            assert_eq!(
                e.status_code().or_else(|| e.code().status_code()).map(|s| s.as_u16()),
                Some(status),
                "{code:?}"
            );
        }
        let e = S3Error::from(ObjectError::TooDeep);
        assert_eq!(*e.code(), S3ErrorCode::Custom("InvalidObjectName".into()));
        assert_eq!(*S3Error::from(ObjectError::Sealed("a.txt".into())).code(), S3ErrorCode::AccessDenied);
    }
}
