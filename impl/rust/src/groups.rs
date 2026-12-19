//! The groups of operations reached through a [`Container`]: the everyday
//! work on the tree, its content and its versions stays on the container,
//! the rest is grouped by topic. A group holds no state of its own; it is a
//! view on the container that made it, and its methods live in the module
//! of their topic.

use crate::container::Container;

/// The trash of nodes and of versions: moving things there, back out, and
/// out of the file for good. Made by [`Container::trash`].
#[derive(Clone, Copy, Debug)]
pub struct Trash<'a> {
    pub(crate) c: &'a Container,
}

/// The app's own container metadata: text values by key, which the format
/// stores but does not interpret. Made by [`Container::properties`].
#[derive(Clone, Copy, Debug)]
pub struct Properties<'a> {
    pub(crate) c: &'a Container,
}

/// Free key-value metadata of single folders and files (and of the root,
/// though metadata of the whole container belongs in [`Properties`]). Made by
/// [`Container::node_properties`].
#[derive(Clone, Copy, Debug)]
pub struct NodeProperties<'a> {
    pub(crate) c: &'a Container,
}

/// The register of the tables apps add to a container (rule R12):
/// `x_<vendor>_<name>` for their own data, `cache_<name>` for derived data
/// that anyone may drop. Registering is recommended, not required. Made by
/// [`Container::extensions`].
#[derive(Clone, Copy, Debug)]
pub struct Extensions<'a> {
    pub(crate) c: &'a Container,
}

/// Full-text search over names, the node properties title, description,
/// purpose and tags, and the content of text files. The index is the
/// derived table `cache_search`, an FTS5 table any tool can query; the
/// library keeps nothing up to date while writing, a search first brings it
/// up to date. Sealed names and content, and nodes in the trash, are never
/// indexed. The index is plain text in the file: share a container with
/// [`Maintenance::clean_copy`], which leaves it out. A container opened
/// read-only keeps its index in a temporary database of its own instead,
/// and never reads the file's. Made by [`Container::search`].
#[derive(Clone, Copy, Debug)]
pub struct Search<'a> {
    pub(crate) c: &'a Container,
}

/// Preview images of nodes and of the container as a whole. Made by
/// [`Container::previews`].
#[derive(Clone, Copy, Debug)]
pub struct Previews<'a> {
    pub(crate) c: &'a Container,
}

/// Encryption: the keys that open the container, unlocking and locking it,
/// sealing nodes and changing the data key. Made by
/// [`Container::encryption`].
#[derive(Clone, Copy, Debug)]
pub struct Encryption<'a> {
    pub(crate) c: &'a Container,
}

/// Signatures of versions and of the whole container, and checking them.
/// Made by [`Container::signatures`].
#[derive(Clone, Copy, Debug)]
pub struct Signatures<'a> {
    pub(crate) c: &'a Container,
}

/// Looking after the file: checking and repairing it, giving space back,
/// clean copies, removing unused content and dumping its state. Made by
/// [`Container::maintenance`].
#[derive(Clone, Copy, Debug)]
pub struct Maintenance<'a> {
    pub(crate) c: &'a Container,
}

impl Container {
    /// The trash: soft-deleting and restoring nodes and versions, purging
    /// them and emptying the trash.
    pub fn trash(&self) -> Trash<'_> {
        Trash { c: self }
    }

    /// The app's own container metadata.
    pub fn properties(&self) -> Properties<'_> {
        Properties { c: self }
    }

    /// Metadata of single folders and files.
    pub fn node_properties(&self) -> NodeProperties<'_> {
        NodeProperties { c: self }
    }

    /// The register of extension tables.
    pub fn extensions(&self) -> Extensions<'_> {
        Extensions { c: self }
    }

    /// Full-text search.
    pub fn search(&self) -> Search<'_> {
        Search { c: self }
    }

    /// Preview images of nodes and of the container.
    pub fn previews(&self) -> Previews<'_> {
        Previews { c: self }
    }

    /// Keys, unlocking, locking, sealing and rekeying.
    pub fn encryption(&self) -> Encryption<'_> {
        Encryption { c: self }
    }

    /// Signing versions and the container, and verifying signatures.
    pub fn signatures(&self) -> Signatures<'_> {
        Signatures { c: self }
    }

    /// Checking, repairing, compacting, clean copies, garbage collection and
    /// dumps.
    pub fn maintenance(&self) -> Maintenance<'_> {
        Maintenance { c: self }
    }
}
