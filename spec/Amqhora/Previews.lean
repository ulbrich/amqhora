/-
Amqhora specification: previews.

Images that file managers and apps show without opening the app. The app
decides what gets a preview; the model only stores images and never decodes
them, apart from the magic number that gives the media type. Previews are not
versioned and not part of the trash: a node in the trash or a read-only file
can get previews, and they go only with the node itself (`purge`,
`emptyTrash`). The root's previews stand for the container.
-/
import Amqhora.Trash

namespace Amqhora

namespace State

def previewsOf (s : State) (node : Id) : List Preview :=
  s.previews.filter (·.node == node)

/-- The preview to show at `minPx` pixels: the smallest one at least that
large, else the largest there is. -/
def previewFor (s : State) (node minPx : Nat) : Option Preview :=
  let ps := s.previewsOf node
  let large := ps.filter (minPx ≤ ·.maxPx)
  let pick (better : Preview → Preview → Bool) : List Preview → Option Preview
    | [] => none
    | p :: rest => some (rest.foldl (fun a b => if better b a then b else a) p)
  if large.isEmpty then pick (fun a b => a.maxPx > b.maxPx) ps
  else pick (fun a b => a.maxPx < b.maxPx) large

end State

/-- Store an image of a node at one size, replacing the one at that size.
Fails with `INVALID_PREVIEW` for a size outside 16–4,096 pixels or an image
that is not PNG, JPEG or WebP. The same image again changes nothing. A file
with sealed content gets a sealed preview, which needs the key. -/
def setPreview (node : Id) (image : List UInt8) (maxPx : Nat) (now : Time) (s : State) :
    Except Error State := do
  let some _ := s.find? node | throw .notFound
  unless validPreviewPx maxPx do throw .invalidPreview
  let some mediaType := previewMediaType image | throw .invalidPreview
  let sealed := s.versions.any fun v => v.node == node && v.sealed
  if sealed then requireKey s
  if s.previews.any (fun p => p.node == node && p.maxPx == maxPx && p.image == image && p.sealed == sealed) then
    return s
  return { s with
    previews := s.previews.filter (fun p => !(p.node == node && p.maxPx == maxPx)) ++
      [{ node, maxPx, mediaType, image, createdAt := now, sealed }] }

/-- Make a node's previews the container's: the root's previews become copies
of them (none, if the node has none). Fails with `IS_ROOT` for the root. If
the root already has the same images at the same sizes, nothing changes.
Sealed previews stay sealed, sealed again for the root, which needs the key. -/
def useAsContainerPreview (node : Id) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? node | throw .notFound
  if n.kind == .root then throw .isRoot
  let theirs := s.previewsOf node
  let ours := s.previewsOf rootId
  if theirs.any (·.sealed) then requireKey s
  let same := fun (p q : Preview) => p.maxPx == q.maxPx && p.image == q.image && p.sealed == q.sealed
  if ours.length == theirs.length && theirs.all (fun p => ours.any (same p)) then return s
  return { s with
    previews := s.previews.filter (·.node != rootId) ++
      theirs.map fun p => { p with node := rootId, createdAt := now } }

/-- Remove every preview of a node. -/
def removePreviews (node : Id) (s : State) : Except Error State := do
  let some _ := s.find? node | throw .notFound
  return { s with previews := s.previews.filter (·.node != node) }

end Amqhora
