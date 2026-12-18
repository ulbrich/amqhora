//! Group commit: writes of threads at the same time share a commit.

mod common;

use std::sync::{Arc, Barrier};
use std::thread;
use std::time::Duration;

use amqhora::{Code, Container, Content, FileOptions, Id, VersionOptions};
use common::*;

/// A container whose first write holds the lock for `hold`, inside its
/// transaction, while `others` threads each make a folder; returns what
/// they returned.
fn crowd(
    c: &Container,
    others: usize,
    hold: Duration,
    name: impl Fn(usize) -> String + Sync,
) -> Vec<amqhora::Result<Id>> {
    let f = c.create_file(Id::ROOT, "slow", FileOptions::new()).unwrap();
    let start = Barrier::new(others + 1);
    thread::scope(|s| {
        let slow = s.spawn(|| {
            let options = VersionOptions::new().media_type("text/plain").transaction(|_| {
                start.wait();
                // the others now wait for the lock
                thread::sleep(hold);
                Ok(())
            });
            c.write(f, Content::stream(&b"x"[..]), options).unwrap();
        });
        let handles: Vec<_> = (0..others)
            .map(|n| {
                let (start, name) = (&start, &name);
                s.spawn(move || {
                    start.wait();
                    c.create_folder(Id::ROOT, &name(n))
                })
            })
            .collect();
        slow.join().unwrap();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    })
}

#[test]
fn writes_at_the_same_time_share_commits() {
    let t = temp_path("g.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    let before = c.group_commits();
    let made = crowd(&c, 8, Duration::from_millis(100), |n| format!("f{n}"));
    let ids: Vec<Id> = made.into_iter().map(Result::unwrap).collect();
    let (writes, commits) = c.group_commits();
    assert_eq!(writes - before.0, 10, "a file, its version and 8 folders");
    assert!(commits - before.1 < 5, "{} commits for 10 writes", commits - before.1);
    // all of it is there, also for another connection
    let other = Container::open(&t.path, amqhora::OpenOptions::new()).unwrap();
    for (n, id) in ids.iter().enumerate() {
        assert_eq!(other.node(*id).unwrap().name.as_deref(), Some(format!("f{n}").as_str()));
    }
    // one write alone commits at once
    let before = c.group_commits();
    c.create_folder(Id::ROOT, "alone").unwrap();
    assert_eq!(c.group_commits(), (before.0 + 1, before.1 + 1));
}

#[test]
fn a_failed_write_leaves_the_others_of_its_group() {
    let (c, _t) = (Container::create_in_memory(cheap(4)).unwrap(), ());
    // two of them want the same name: one of the two fails
    let made = crowd(&c, 6, Duration::from_millis(50), |n| if n < 2 { "same".into() } else { format!("f{n}") });
    let failed: Vec<_> = made.iter().filter(|r| r.is_err()).collect();
    assert_eq!(failed.len(), 1, "{made:?}");
    assert_eq!(failed[0].as_ref().unwrap_err().code(), Some(Code::NameTaken));
    let names: Vec<String> =
        c.children(Id::ROOT).unwrap().into_iter().filter_map(|n| n.name).filter(|n| n != "slow").collect();
    assert_eq!(names.len(), 5, "{names:?}");
    for r in made.iter().filter(|r| r.is_ok()) {
        assert!(c.node(*r.as_ref().unwrap()).is_ok());
    }
}

#[test]
fn a_panic_in_a_write_leaves_the_others_of_its_group() {
    let t = temp_path("p.amqhora");
    let c = Arc::new(Container::create(&t.path, cheap(4)).unwrap());
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let start = Arc::new(Barrier::new(5));
    let panicking = {
        let (c, start) = (c.clone(), start.clone());
        thread::spawn(move || {
            let options = VersionOptions::new().media_type("text/plain").transaction(|_| {
                start.wait();
                thread::sleep(Duration::from_millis(50));
                panic!("in the transaction");
            });
            let _ = c.write(f, Content::stream(&b"x"[..]), options);
        })
    };
    let others: Vec<_> = (0..4)
        .map(|n| {
            let (c, start) = (c.clone(), start.clone());
            thread::spawn(move || {
                start.wait();
                c.create_folder(Id::ROOT, &format!("f{n}"))
            })
        })
        .collect();
    assert!(panicking.join().is_err());
    for h in others {
        let id = h.join().unwrap().unwrap();
        assert!(c.node(id).is_ok());
    }
    assert_eq!(c.node(f).unwrap().head, None, "the panicking write left nothing");
    // and the container works on
    c.write(f, b"after", VersionOptions::new().media_type("text/plain")).unwrap();
}

/// A write whose checks fail on the uncommitted changes of its group
/// reports that only if they commit.
#[test]
fn a_failed_check_holds_only_if_the_group_commits() {
    for streamed in [false, true] {
        let t = temp_path("n.amqhora");
        let c = Container::create(&t.path, cheap(4)).unwrap();
        let app = c.open_app_connection().unwrap();
        // a row that breaks a deferred foreign key makes the commit fail
        app.execute_batch(
            "CREATE TABLE x_p (id INTEGER PRIMARY KEY); \
             CREATE TABLE x_c (p INTEGER REFERENCES x_p(id) DEFERRABLE INITIALLY DEFERRED);",
        )
        .unwrap();
        let (first, second) = thread::scope(|s| {
            let mut second = None;
            let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
                tx.execute("INSERT INTO x_c VALUES (1)", [])?;
                let c = &c;
                second = Some(s.spawn(move || {
                    if streamed {
                        c.create_file(
                            Id::ROOT,
                            "foo",
                            FileOptions::new()
                                .content(Content::stream(&b"y"[..]))
                                .version(VersionOptions::new().media_type("text/plain")),
                        )
                    } else {
                        c.create_folder(Id::ROOT, "foo")
                    }
                }));
                // the second now waits for the lock
                thread::sleep(Duration::from_millis(30));
                Ok(())
            });
            let first =
                c.create_file(Id::ROOT, "foo", FileOptions::new().content(Content::stream(&b"x"[..])).version(options));
            (first, second.unwrap().join().unwrap())
        });
        assert!(first.is_err(), "the group committed");
        assert!(
            !matches!(&second, Err(e) if e.code() == Some(Code::NameTaken)),
            "NAME_TAKEN for a name that was never committed"
        );
        let foo = c.node_at("/foo");
        if streamed {
            // checked again once the group failed, so it went on
            assert_eq!(foo.unwrap().id, second.unwrap());
        } else {
            assert!(second.is_err(), "{second:?}");
            assert_eq!(code(foo), Code::NotFound);
        }
    }
}
