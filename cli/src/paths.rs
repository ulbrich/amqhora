//! Paths inside the container. Looking a path up is the library's
//! `node_at`: `/`-separated from the root, empty parts skipped, so a leading
//! `/` is optional and `/` or `""` is the root. Names cannot contain `/`, so
//! there is nothing to escape. The only parsing here is splitting off the
//! last name of a path that does not exist yet.

use amqhora::{Code, Container, Id, Node};

use crate::output::Failure;

/// The live node at `path`.
pub fn lookup(c: &Container, path: &str) -> Result<Node, Failure> {
    c.node_at(path).map_err(|e| Failure::from(e).at(path))
}

/// The live node at `path`, or `None` if there is none.
pub fn find(c: &Container, path: &str) -> Result<Option<Node>, Failure> {
    match c.node_at(path) {
        Ok(n) => Ok(Some(n)),
        Err(e) if e.is(Code::NotFound) => Ok(None),
        Err(e) => Err(Failure::from(e).at(path)),
    }
}

/// A path split into its parent's path and its last name; `None` for the
/// root.
pub fn split(path: &str) -> Option<(&str, &str)> {
    let trimmed = path.trim_end_matches('/');
    let (parent, name) = trimmed.rsplit_once('/').unwrap_or(("", trimmed));
    (!name.is_empty()).then_some((parent, name))
}

/// The path of a node with a leading `/`: `/` for the root.
pub fn path_of(c: &Container, id: Id) -> Result<String, Failure> {
    Ok(format!("/{}", c.path_of(id)?))
}

/// `parent/name` with a leading `/`.
pub fn join(parent: &str, name: &str) -> String {
    let p = parent.trim_end_matches('/');
    if p.is_empty() { format!("/{name}") } else { format!("{}/{name}", crate::output::shown(p)) }
}

/// The folder at `path`: an error if it is missing or a file.
pub fn folder(c: &Container, path: &str) -> Result<Node, Failure> {
    let n = lookup(c, path)?;
    if n.is_file() {
        return Err(Failure::new(Code::NotAFolder.as_str(), "is a file").at(path));
    }
    Ok(n)
}

/// The folder at `path`, created with every missing folder above it
/// (`mkdir -p`). Returns the folder and the paths of the folders created.
pub fn ensure_folder(c: &Container, path: &str) -> Result<(Node, Vec<(String, Id)>), Failure> {
    let mut current = c.root()?;
    let mut prefix = String::new();
    let mut created = Vec::new();
    for name in path.split('/').filter(|n| !n.is_empty()) {
        prefix = format!("{prefix}/{name}");
        current = match find(c, &prefix)? {
            Some(n) if n.is_file() => return Err(Failure::new(Code::NotAFolder.as_str(), "is a file").at(&prefix)),
            Some(n) => n,
            None => {
                let id = c.create_folder(current.id, name).map_err(|e| Failure::from(e).at(&prefix))?;
                created.push((prefix.clone(), id));
                c.node(id)?
            }
        };
    }
    Ok((current, created))
}

/// A node's name for people; a sealed name while locked shows as `?<ID>`.
pub fn name(n: &Node) -> String {
    match &n.name {
        Some(name) => name.clone(),
        None => format!("?{}", n.id),
    }
}

/// Where a path argument points: `host:PATH` is the local file system,
/// anything else the container.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Location<'a> {
    Container(&'a str),
    Host(&'a str),
}

/// The location of a path argument. A leading `^[A-Za-z][A-Za-z0-9+.-]*:` is
/// a location prefix; only `host:` is known, any other is a usage error. A
/// container path that starts like a prefix is written with a leading `/`.
pub fn locate(arg: &str) -> Location<'_> {
    if let Some((prefix, rest)) = arg.split_once(':') {
        let b = prefix.as_bytes();
        let is_prefix = b.first().is_some_and(u8::is_ascii_alphabetic)
            && b.iter().all(|&c| c.is_ascii_alphanumeric() || b"+.-".contains(&c));
        if is_prefix {
            if prefix == "host" {
                return Location::Host(rest);
            }
            crate::output::usage(&format!(
                "unknown location '{prefix}:'; a container path containing ':' must start with '/'"
            ));
        }
    }
    Location::Container(arg)
}

/// A path argument of a command that works in the container only.
pub fn in_container<'a>(command: &str, arg: &'a str) -> &'a str {
    match locate(arg) {
        Location::Container(p) => p,
        Location::Host(_) => crate::output::usage(&format!(
            "{command} works on container paths only; use cp to copy between host: and the container"
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::{Location, locate};

    #[test]
    fn locations() {
        assert_eq!(locate("host:a/b"), Location::Host("a/b"));
        assert_eq!(locate("host:C:\\x"), Location::Host("C:\\x"));
        assert_eq!(locate("host:-"), Location::Host("-"));
        assert_eq!(locate("/host:notes"), Location::Container("/host:notes"));
        assert_eq!(locate("a b:c"), Location::Container("a b:c"));
        assert_eq!(locate("1x:c"), Location::Container("1x:c"));
        assert_eq!(locate("plain"), Location::Container("plain"));
    }
}
