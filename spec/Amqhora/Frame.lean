/-
Amqhora specification: what each operation may change (its footprint) and
the frame lemma that everything else stays. The proofs of the invariants start
here: an invariant about parts an operation does not touch holds after it
without looking at the operation.
-/
import Amqhora.Ops

namespace Amqhora

/-- The parts of the state an operation can change. The chunk size and the
container ID never change. -/
inductive Part where
  | nodes | tombstones | versions | versionTombstones | blobs | properties | previews | signatures
  | keys | dataKey | keyId | unlocked | nodeProps | extensions
  deriving DecidableEq, Repr

/-- What `prune` and the other removals of versions change. -/
def Part.pruning : List Part := [.versions, .versionTombstones, .signatures]

/-- What a hard delete changes (`State.removeNodes`). -/
def Part.removal : List Part :=
  [.nodes, .tombstones, .versions, .versionTombstones, .previews, .signatures, .nodeProps]

/-- The footprint: the parts an operation may change. No wildcard: a new
constructor must say what it touches. -/
def Op.touches : Op → List Part
  | .createFolder .. | .createFile .. | .createSealed .. | .rename .. | .move .. | .moveAs ..
  | .softDelete .. | .restore .. | .setDeletable .. | .setWritable .. | .setHead .. => [.nodes]
  | .purge .. | .emptyTrash => Part.removal
  | .write .. | .writeSealed .. | .revert .. | .createFileWithContent .. =>
    [.nodes, .blobs, .previews] ++ Part.pruning
  | .setKeepCopies .. => .nodes :: Part.pruning
  | .softDeleteVersion .. | .restoreVersion .. => [.versions]
  | .setProperty .. | .removeProperty .. => [.properties]
  | .gcBlobs => [.blobs]
  | .setPreview .. | .useAsContainerPreview .. | .removePreviews .. => [.previews]
  | .signVersion .. | .signContainer .. => [.signatures]
  | .verify .. => []
  | .addKey .. => [.keys, .dataKey, .keyId, .unlocked]
  | .unlock .. | .lock => [.unlocked]
  | .removeKey .. => [.keys]
  | .copy .. => [.nodes, .versions, .previews, .nodeProps]
  | .sealNode .. => [.nodes, .versions, .blobs, .previews]
  | .rekey .. => [.keys, .dataKey, .keyId, .versions, .blobs]
  | .setNodeProperty .. | .removeNodeProperty .. => [.nodeProps]
  | .registerExtension .. | .removeExtension .. => [.extensions]

/-- `s'` agrees with `s` on every part outside `ps`. -/
structure Frame (ps : List Part) (s s' : State) : Prop where
  nodes : .nodes ∉ ps → s'.nodes = s.nodes
  tombstones : .tombstones ∉ ps → s'.tombstones = s.tombstones
  versions : .versions ∉ ps → s'.versions = s.versions
  versionTombstones : .versionTombstones ∉ ps → s'.versionTombstones = s.versionTombstones
  blobs : .blobs ∉ ps → s'.blobs = s.blobs
  properties : .properties ∉ ps → s'.properties = s.properties
  previews : .previews ∉ ps → s'.previews = s.previews
  signatures : .signatures ∉ ps → s'.signatures = s.signatures
  keys : .keys ∉ ps → s'.keys = s.keys
  dataKey : .dataKey ∉ ps → s'.dataKey = s.dataKey
  keyId : .keyId ∉ ps → s'.keyId = s.keyId
  unlocked : .unlocked ∉ ps → s'.unlocked = s.unlocked
  nodeProps : .nodeProps ∉ ps → s'.nodeProps = s.nodeProps
  extensions : .extensions ∉ ps → s'.extensions = s.extensions
  chunkSize : s'.chunkSize = s.chunkSize
  containerId : s'.containerId = s.containerId

theorem Frame.refl (ps : List Part) (s : State) : Frame ps s s :=
  ⟨fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl,
   fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, fun _ => rfl, rfl, rfl⟩

/-- A frame of no parts is equality. The proof names every field of `State`,
so a new field breaks the build until it is a `Part` with a field of `Frame`
(or, like the chunk size, a field that never changes). -/
theorem Frame.eq {s s' : State} (h : Frame [] s s') : s' = s := by
  obtain ⟨n, t, v, vt, b, c, pr, p, g, ci, k, dk, ki, u, np, e⟩ := s
  obtain ⟨n', t', v', vt', b', c', pr', p', g', ci', k', dk', ki', u', np', e'⟩ := s'
  have nil : ∀ q : Part, q ∉ ([] : List Part) := fun _ => List.not_mem_nil
  obtain ⟨hn, ht, hv, hvt, hb, hpr, hp, hg, hk, hdk, hki, hu, hnp, he, hc, hci⟩ := h
  simp only at hn ht hv hvt hb hpr hp hg hk hdk hki hu hnp he hc hci
  rw [hn (nil _), ht (nil _), hv (nil _), hvt (nil _), hb (nil _), hpr (nil _), hp (nil _), hg (nil _), hk (nil _),
    hdk (nil _), hki (nil _), hu (nil _), hnp (nil _), he (nil _), hc, hci]

/-- The frame lemma: an operation changes only the parts it touches. -/
theorem Op.frame {op : Op} {s s' : State} (h : op.apply s = .ok s') : Frame op.touches s s' := by
  cases op
  all_goals
    simp only [Op.apply, Op.touches, Amqhora.createFolder, Amqhora.createFile, Amqhora.createSealed,
      Amqhora.createNode, Amqhora.rename, Amqhora.move, Amqhora.moveAs, Amqhora.softDelete, Amqhora.restore,
      Amqhora.purge, Amqhora.setDeletable, Amqhora.setWritable, Amqhora.write, Amqhora.writeSealed,
      Amqhora.writeAs, Amqhora.setHead, Amqhora.revert, Amqhora.setProperty, Amqhora.removeProperty,
      Amqhora.softDeleteVersion, Amqhora.restoreVersion, Amqhora.setKeepCopies, Amqhora.emptyTrash,
      Amqhora.gcBlobs, Amqhora.setPreview, Amqhora.useAsContainerPreview, Amqhora.removePreviews,
      Amqhora.signVersion, Amqhora.signContainer, Amqhora.verify, Amqhora.addKey, Amqhora.unlock,
      Amqhora.lock, Amqhora.removeKey, Amqhora.copy, Amqhora.sealNode, Amqhora.rekey,
      Amqhora.createFileWithContent, Amqhora.setNodeProperty, Amqhora.removeNodeProperty,
      Amqhora.registerExtension, Amqhora.removeExtension, Part.pruning, Part.removal] at h ⊢
  all_goals op_cases h
  all_goals (try subst h)
  all_goals constructor
  all_goals first
    | rfl
    | (intro _; rfl)
    | (intro hp; simp at hp; done)
    | (intro _; split <;> rfl)
    | (intro _; simp_all <;> rfl)

/-- Proves that a concrete operation does not touch a part (or several, as a conjunction). -/
macro "untouched" : tactic => `(tactic| simp [Op.touches, Part.pruning, Part.removal])

end Amqhora
