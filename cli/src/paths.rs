//! Paths inside the container. Looking a path up is the library's
//! `node_at`: `/`-separated from the root, empty parts skipped, so a leading
//! `/` is optional and `/` or `""` is the root. Names cannot contain `/`, so
//! there is nothing to escape. The only parsing here is splitting off the
//! last name of a path that does not exist yet.

use amqhora::{Code, Container, Id, Node, NodeOptions, Version};

use crate::output::{ErrorCode, Failure};
use crate::unlock;

/// Why a lookup needs the key: the library's `LOCKED` of `node_at`.
const SEALED_ON_PATH: &str = "a name on the path may be sealed, which needs the key";

/// Why creating or moving a node into a folder needs the key.
pub const SEALED_IN_FOLDER: &str =
    "the folder has sealed names, and comparing a name with them, or sealing one, needs the key";

/// The live node at `path`. A path that may have a sealed name unlocks the
/// container (or fails with `LOCKED`).
pub fn lookup(c: &Container, path: &str) -> Result<Node, Failure> {
    unlock::retry(c, SEALED_ON_PATH, || c.node_at(path)).map_err(|f| f.at(path))
}

/// The live node at `path`, or `None` if there is none.
pub fn find(c: &Container, path: &str) -> Result<Option<Node>, Failure> {
    match lookup(c, path) {
        Ok(n) => Ok(Some(n)),
        Err(f) if f.code == ErrorCode::Format(Code::NotFound) => Ok(None),
        Err(f) => Err(f),
    }
}

/// `n` again, with its name, if the name is sealed and read while locked
/// and the container can be unlocked: with `need`, as [`unlock::need`]
/// does (asking if no secret is given), else only with a secret given.
pub fn reveal(c: &Container, n: Node, need: bool) -> Result<Node, Failure> {
    if !n.name_sealed || n.name.is_some() {
        return Ok(n);
    }
    let unlocked = if need {
        unlock::need(c, "the name is sealed, which needs the key")?;
        true
    } else {
        unlock::want(c)?
    };
    if unlocked { Ok(c.node(n.id)?) } else { Ok(n) }
}

/// `v` again, with its comment and author, if it is sealed and read while
/// locked and a secret is given to unlock with.
pub fn reveal_version(c: &Container, v: Version) -> Result<Version, Failure> {
    if v.sealed && !c.encryption().is_unlocked() && unlock::want(c)? { Ok(c.version(v.id)?) } else { Ok(v) }
}

/// Unlocks the container if the current version of `n` is sealed: reading
/// it needs the key.
pub fn readable(c: &Container, n: &Node, path: &str) -> Result<(), Failure> {
    if let Some(h) = n.head
        && c.version(h).map_err(|e| Failure::from(e).at(path))?.sealed
    {
        unlock::need(c, "the content is sealed, which needs the key").map_err(|f| f.at(path))?;
    }
    Ok(())
}

/// A path split into its parent's path and its last name; `None` for the
/// root.
pub fn split(path: &str) -> Option<(&str, &str)> {
    let trimmed = path.trim_end_matches('/');
    let (parent, name) = trimmed.rsplit_once('/').unwrap_or(("", trimmed));
    (!name.is_empty()).then_some((parent, name))
}

/// Whether `path` names a folder by its form: it ends with `/` and is not
/// the root. Such a path, as a destination, is a folder that must exist.
pub fn names_folder(path: &str) -> bool {
    path.ends_with('/') && split(path).is_some()
}

/// The path of a node with a leading `/`: `/` for the root. A sealed name
/// on it while locked, unless a secret is given to unlock with, shows as
/// `?<ID>`, as [`name`] shows it.
pub fn path_of(c: &Container, id: Id) -> Result<String, Failure> {
    match c.path_of(id) {
        Ok(p) => Ok(format!("/{p}")),
        Err(e) if e.is(Code::Locked) => {
            if unlock::want(c)? {
                return Ok(format!("/{}", c.path_of(id)?));
            }
            let mut names = Vec::new();
            let mut n = c.node(id)?;
            while let Some(parent) = n.parent {
                if names.len() > MAX_DEPTH {
                    return Err(Failure::from(e));
                }
                names.push(name(&n));
                n = c.node(parent)?;
            }
            names.reverse();
            Ok(format!("/{}", names.join("/")))
        }
        Err(e) => Err(Failure::from(e)),
    }
}

/// How deep a node can be: the root is level 0 (SPECIFICATION R13).
pub const MAX_DEPTH: usize = 255;

/// `parent/name` with a leading `/`.
pub fn join(parent: &str, name: &str) -> String {
    let p = parent.trim_end_matches('/');
    if p.is_empty() { format!("/{name}") } else { format!("{}/{name}", crate::output::shown(p)) }
}

/// The folder at `path`: an error if it is missing or a file.
pub fn folder(c: &Container, path: &str) -> Result<Node, Failure> {
    let n = lookup(c, path)?;
    if n.is_file() {
        return Err(Failure::new(Code::NotAFolder, "is a file").at(path));
    }
    Ok(n)
}

/// Creates the folder `name` in `parent`, its name sealed if `seal`;
/// `path` names it in messages. Sealing, or a plain name among sealed ones,
/// unlocks the container.
pub fn create_folder(c: &Container, parent: Id, name: &str, seal: bool, path: &str) -> Result<Id, Failure> {
    if seal {
        unlock::need(c, "sealing a name needs the key").map_err(|f| f.at(path))?;
    }
    let options = NodeOptions::new().sealed_name(seal);
    unlock::retry(c, SEALED_IN_FOLDER, || c.create_folder_with(parent, name, options)).map_err(|f| f.at(path))
}

/// The folder at `path`, created with every missing folder above it
/// (`mkdir -p`), their names sealed if `seal`. Returns the folder and the
/// paths of the folders created.
pub fn ensure_folder(c: &Container, path: &str, seal: bool) -> Result<(Node, Vec<(String, Id)>), Failure> {
    let mut current = c.root()?;
    let mut prefix = String::new();
    let mut created = Vec::new();
    for name in path.split('/').filter(|n| !n.is_empty()) {
        prefix = format!("{prefix}/{name}");
        current = match find(c, &prefix)? {
            Some(n) if n.is_file() => return Err(Failure::new(Code::NotAFolder, "is a file").at(&prefix)),
            Some(n) => n,
            None => {
                let id = create_folder(c, current.id, name, seal, &prefix)?;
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
/// `ssh:[USER@]HOST:PATH` another machine, anything else the container.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Location {
    Container(String),
    Host(String),
    Ssh(crate::remote::Remote),
}

/// The location of a path argument. A leading `^[A-Za-z][A-Za-z0-9+.-]*:` is
/// a location prefix; `host:` and `ssh:` are known, any other is a usage error. A
/// container path that starts like a prefix is written with a leading `/`.
pub fn locate(arg: &str) -> Result<Location, Failure> {
    if let Some((prefix, rest)) = arg.split_once(':') {
        let b = prefix.as_bytes();
        let is_prefix = b.first().is_some_and(u8::is_ascii_alphabetic)
            && b.iter().all(|&c| c.is_ascii_alphanumeric() || b"+.-".contains(&c));
        if is_prefix {
            match prefix {
                "host" => return Ok(Location::Host(rest.to_string())),
                "ssh" => return Ok(Location::Ssh(crate::remote::Remote::parse(rest)?)),
                _ => {}
            }
            return Err(Failure::usage(format!(
                "unknown location '{prefix}:'; a container path containing ':' must start with '/'"
            )));
        }
    }
    Ok(Location::Container(arg.to_string()))
}

/// Checks a path argument of a command that works in the container only.
pub fn in_container(command: &str, arg: &str) -> Result<(), Failure> {
    match locate(arg)? {
        Location::Container(_) => Ok(()),
        Location::Host(_) | Location::Ssh(_) => Err(Failure::usage(format!(
            "{command} works on container paths only; use cp or mv between host: or ssh: and the container"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::{Location, locate};

    #[test]
    fn locations() {
        let at = |s: &str| locate(s).unwrap();
        assert_eq!(at("host:a/b"), Location::Host("a/b".into()));
        assert_eq!(at("host:C:\\x"), Location::Host("C:\\x".into()));
        assert_eq!(at("host:-"), Location::Host("-".into()));
        assert_eq!(at("/host:notes"), Location::Container("/host:notes".into()));
        assert_eq!(at("a b:c"), Location::Container("a b:c".into()));
        assert_eq!(at("1x:c"), Location::Container("1x:c".into()));
        assert_eq!(at("plain"), Location::Container("plain".into()));
        assert!(locate("server:x").is_err());
        assert!(matches!(at("ssh:h:/x"), Location::Ssh(_)));
    }
}
