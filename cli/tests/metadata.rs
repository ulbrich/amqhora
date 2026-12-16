//! prop, describe and tables: metadata of nodes, of the container, and the
//! register of extension tables.

mod common;

use common::*;
use serde_json::json;

fn sample() -> Env {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    e
}

#[test]
fn node_properties() {
    let e = sample();
    assert_eq!(e.ok(&["prop", "/Docs"]), "");
    e.ok(&["prop", "/Docs", "colour", "blue"]);
    e.ok(&["prop", "/Docs", "owner", "ann"]);
    assert_eq!(e.ok(&["prop", "/Docs", "colour"]), "blue\n");
    assert_eq!(e.ok(&["prop", "/Docs"]), "colour = blue\nowner = ann\n");
    assert_eq!(e.json(&["prop", "/Docs"])["properties"], json!({"colour": "blue", "owner": "ann"}));
    assert_eq!(e.json(&["prop", "/Docs", "colour"])["value"], "blue");
    e.ok(&["prop", "-d", "/Docs", "colour"]);
    // a key that is not set prints nothing and fails
    e.fails(&["prop", "/Docs", "colour"], "NOT_FOUND");
    assert_eq!(e.json(&["prop", "/Docs"])["properties"], json!({"owner": "ann"}));
    e.fails(&["prop", "/nothing", "k", "v"], "NOT_FOUND");
    // too many arguments
    assert_eq!(e.run(&["prop", "/Docs", "a", "b", "c"]).status.code(), Some(2));
}

#[test]
fn container_properties() {
    let e = sample();
    e.ok(&["prop", "--container", "app", "notes 2.1"]);
    assert_eq!(e.ok(&["prop", "--container", "app"]), "notes 2.1\n");
    assert_eq!(e.json(&["prop", "--container"])["properties"]["app"], "notes 2.1");
    // not the root's node properties
    assert_eq!(e.json(&["prop", "/"])["properties"], json!({}));
    e.ok(&["prop", "--container", "-d", "app"]);
    assert_eq!(e.json(&["prop", "--container"])["properties"], json!({}));
}

#[test]
fn describe_a_node_and_the_container() {
    let e = sample();
    e.ok(&["describe", "/Docs", "--title", "Documents", "--purpose", "Signed contracts; never change one."]);
    let d = e.json(&["describe", "/Docs"]);
    assert_eq!(d["title"], "Documents");
    assert_eq!(d["purpose"], "Signed contracts; never change one.");
    assert_eq!(d["description"], json!(null));
    let text = e.ok(&["describe", "/Docs"]);
    assert!(text.contains("title:") && text.contains("Documents"), "{text}");
    assert!(text.contains("purpose:") && text.contains("never change one"), "{text}");
    // the same keys as prop
    assert_eq!(e.ok(&["prop", "/Docs", "title"]), "Documents\n");
    // an empty value removes
    e.ok(&["describe", "/Docs", "--title", ""]);
    assert_eq!(e.json(&["describe", "/Docs"])["title"], json!(null));

    e.ok(&["describe", "--description", "Our notes"]);
    assert_eq!(e.json(&["describe"])["description"], "Our notes");
    assert_eq!(e.json(&["prop", "--container"])["properties"]["description"], "Our notes");
}

#[test]
fn tables_register() {
    let e = sample();
    assert_eq!(e.json(&["tables"])["tables"], json!([]));
    e.ok(&["tables", "register", "x_notes_tags", "--purpose", "Tags of notes, one row per tag", "--owner", "notes"]);
    let t = e.json(&["tables"]);
    assert_eq!(t["tables"][0]["name"], "x_notes_tags");
    assert_eq!(t["tables"][0]["purpose"], "Tags of notes, one row per tag");
    assert_eq!(t["tables"][0]["owner"], "notes");
    assert_eq!(t["tables"][0]["exists"], false);
    assert!(e.ok(&["tables"]).contains("x_notes_tags"));
    e.fails(&["tables", "register", "notes", "--purpose", "p"], "INVALID_TABLE");
    e.ok(&["tables", "remove", "x_notes_tags"]);
    assert_eq!(e.json(&["tables"])["tables"], json!([]));
    e.fails(&["tables", "remove", "x_notes_tags"], "NOT_FOUND");
}
