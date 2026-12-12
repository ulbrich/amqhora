/-
The previews slice (`previews.json`).
-/
import Vectors.History

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Previews -/

def bytesOf (s : String) : List UInt8 := s.toUTF8.toList

/-- Small stand-ins for images: the right magic number, then a few bytes. The
library never decodes them. -/
def png (n : Nat) : List UInt8 := [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] ++ bytesOf s!"IHDR {n}"
def jpeg (n : Nat) : List UInt8 := [0xFF, 0xD8, 0xFF, 0xE0] ++ bytesOf s!"JFIF {n}"
def webp (n : Nat) : List UInt8 := bytesOf "RIFF" ++ [12, 0, 0, 0] ++ bytesOf s!"WEBPVP8 {n}"
def gif : List UInt8 := bytesOf "GIF89a"
def wav : List UInt8 := bytesOf "RIFF" ++ [12, 0, 0, 0] ++ bytesOf "WAVEfmt "

def removePreviewsAt (node : Id) : Time → Op := fun _ => .removePreviews node

def previewScenarios : List (String × List (Time → Op)) := [
  ("previews of a node", [
    .createFile 1 0 "a.txt", .setPreview 1 (png 1) 64, .setPreview 1 (jpeg 1) 256,
    .setPreview 1 (png 2) 64, .setPreview 1 (png 2) 64, .setPreview 1 (webp 1) 1024,
    .setPreview 9 (png 1) 64, .createFolder 2 0 "F", .setPreview 2 (png 3) 64]),
  ("preview sizes and formats", [
    .createFile 1 0 "a", .setPreview 1 (png 1) 15, .setPreview 1 (png 1) 16,
    .setPreview 1 (png 1) 4096, .setPreview 1 (png 1) 4097, .setPreview 1 (png 1) 0,
    .setPreview 1 gif 32, .setPreview 1 [] 32, .setPreview 1 wav 32,
    .setPreview 1 ((png 1).take 7) 32, .setPreview 1 ((png 1).take 8) 32,
    .setPreview 1 ((jpeg 1).take 3) 48, .setPreview 1 ((jpeg 1).take 2) 48,
    .setPreview 1 ((webp 1).take 12) 64, .setPreview 1 ((webp 1).take 11) 64]),
  ("the first failing check wins for previews", [
    .createFile 1 0 "a", .setPreview 9 gif 1, .setPreview 1 gif 1, .setPreview 1 gif 16,
    .useAsContainerPreview 9, .useAsContainerPreview 0, removePreviewsAt 9]),
  ("the container preview", [
    .setPreview 0 (png 1) 128, .createFile 1 0 "main.doc", .setPreview 1 (png 2) 128,
    .setPreview 1 (jpeg 2) 512, .useAsContainerPreview 1, .useAsContainerPreview 1,
    .setPreview 1 (png 3) 128, .useAsContainerPreview 1, .createFile 2 0 "empty",
    .useAsContainerPreview 2, .useAsContainerPreview 2, .setPreview 0 (webp 1) 256]),
  ("previews go with their node", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", .createFile 3 0 "b.txt",
    .setPreview 1 (png 1) 64, .setPreview 2 (png 2) 64, .setPreview 3 (png 3) 64, .softDelete 1,
    .setPreview 2 (jpeg 2) 256, .setWritable 3 false, .setPreview 3 (jpeg 3) 256, purgeAt 1,
    .setPreview 2 (png 2) 64, .softDelete 3, .setDeletable 3 false, emptyTrashAt,
    .setDeletable 3 true, emptyTrashAt, .createFile 4 0 "c.txt", .setPreview 4 (png 4) 32,
    .setPreview 4 (png 4) 64, removePreviewsAt 4, removePreviewsAt 4, removePreviewsAt 0,
    .setPreview 0 (png 5) 32, removePreviewsAt 0])
]

def images : List (List UInt8) := [png 1, png 2, jpeg 1, webp 1, gif, []]
def previewSizes : List Nat := [15, 16, 64, 256, 4096, 4097]

/-- Random step of the previews slice: preview operations with tree operations
in between. -/
def randomPreviewOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 400 then return randomOp s x
  let ids := s.nodes.map (·.id)
  let maxId := (ids ++ s.tombstones).foldl max 0
  let (r, x1) := roll x; x := x1
  let node := if r < 80 then maxId + 3 else pick ids x
  let (_, x1) := roll x; x := x1
  let image := pick images x
  let (_, x1) := roll x; x := x1
  let size := pick previewSizes x
  let op : Time → Op :=
    weighted kind [
      (800, .setPreview node image size),
      (100, .useAsContainerPreview node)]
      (removePreviewsAt node)
  return (op, x)

def previewCodes : List String := [.notFound, .isRoot, .invalidPreview].map Error.code
