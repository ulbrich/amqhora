//! Paths that look like SQLite URIs are paths. This file's one test changes
//! the working directory, so it runs in a process of its own.

use amqhora::{Archive, CleanCopyOptions, Container, CreateOptions, Id, OpenOptions};

#[test]
fn a_path_that_starts_with_file_is_a_path() {
    let dir = tempfile::tempdir().unwrap();
    std::env::set_current_dir(dir.path()).unwrap();
    // as a URI: an in-memory database, and nothing on disk
    let name = "file:notes.amqhora?mode=memory";
    let c = Container::create(name, CreateOptions::new()).unwrap();
    c.create_folder(Id::ROOT, "Docs").unwrap();
    c.maintenance().clean_copy("file:clean.amqhora?mode=memory", CleanCopyOptions::new()).unwrap();
    c.export("file:out.sqlar?mode=memory", Archive::Sqlar, Id::ROOT).unwrap();
    c.close().unwrap();
    for name in [name, "file:clean.amqhora?mode=memory"] {
        let c = Container::open(name, OpenOptions::new()).unwrap();
        assert_eq!(c.children(Id::ROOT).unwrap().len(), 1, "{name}");
    }
    let mut files: Vec<String> =
        std::fs::read_dir(".").unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    files.sort();
    assert_eq!(
        files,
        ["file:clean.amqhora?mode=memory", "file:notes.amqhora?mode=memory", "file:out.sqlar?mode=memory"]
    );
    let d = Container::create_in_memory(CreateOptions::new()).unwrap();
    assert_eq!(d.import("file:out.sqlar?mode=memory", Archive::Sqlar, Id::ROOT, Default::default()).unwrap(), 0);
    assert_eq!(d.children(Id::ROOT).unwrap().len(), 1);
}
