/-
Amqhora specification: every operation. `Vectors.opJson` gives the names the
conformance tests use.
-/
import Amqhora.Encryption
import Amqhora.Copy
import Amqhora.Metadata

namespace Amqhora

inductive Op where
  | createFolder (id parent : Id) (name : String) (now : Time)
  | createFile (id parent : Id) (name : String) (now : Time)
  | rename (id : Id) (name : String) (now : Time)
  | move (id parent : Id) (now : Time)
  | moveAs (id parent : Id) (name : String) (now : Time)
  | softDelete (id : Id) (now : Time)
  | restore (id : Id) (newName : Option String) (now : Time)
  | purge (id : Id)
  | setDeletable (id : Id) (value : Bool) (now : Time)
  | setWritable (id : Id) (value : Bool) (now : Time)
  | write (file vid : Id) (content mediaType : String) (comment createdBy : Option String)
      (now : Time)
  | setHead (file version : Id) (now : Time)
  | revert (file version vid : Id) (comment createdBy : Option String) (now : Time)
  | setProperty (key value : String)
  | removeProperty (key : String)
  | softDeleteVersion (file version : Id) (now : Time)
  | restoreVersion (file version : Id)
  | setKeepCopies (file : Id) (value : Option Nat) (now : Time)
  | emptyTrash
  | gcBlobs
  | setPreview (node : Id) (image : List UInt8) (maxPx : Nat) (now : Time)
  | useAsContainerPreview (node : Id) (now : Time)
  | removePreviews (node : Id)
  | signVersion (file version sid : Id) (signer : Option String) (key : SigKey) (now : Time)
  | signContainer (sid : Id) (signer : Option String) (key : SigKey) (now : Time)
  | verify (sid : Id)
  | addKey (wid : Id) (secret : Secret) (label : Option String) (dataKey : DataKey) (keyId : Id)
      (now : Time)
  | unlock (secret : Secret)
  | lock
  | removeKey (wid : Id)
  | createSealed (kind : NewKind) (id parent : Id) (name : String) (now : Time)
  | writeSealed (file vid : Id) (content mediaType : String) (comment createdBy : Option String)
      (now : Time)
  | copy (id parent : Id) (name : Option String) (ids : List Id) (now : Time)
  | sealNode (id : Id)
  | rekey (wid : Id) (secret : Secret) (label : Option String) (dataKey : DataKey) (keyId : Id)
      (now : Time)
  | createFileWithContent (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id)
      (content mediaType : String) (comment createdBy : Option String) (sealed : Bool) (now : Time)
  | setNodeProperty (id : Id) (key value : String)
  | removeNodeProperty (id : Id) (key : String)
  | registerExtension (name purpose : String) (owner : Option String) (now : Time)
  | removeExtension (name : String)
  deriving Repr

def Op.apply : Op → State → Except Error State
  | .createFolder id parent name now => Amqhora.createFolder id parent name now
  | .createFile id parent name now => Amqhora.createFile id parent name now
  | .rename id name now => Amqhora.rename id name now
  | .move id parent now => Amqhora.move id parent now
  | .moveAs id parent name now => Amqhora.moveAs id parent name now
  | .softDelete id now => Amqhora.softDelete id now
  | .restore id newName now => Amqhora.restore id newName now
  | .purge id => Amqhora.purge id
  | .setDeletable id value now => Amqhora.setDeletable id value now
  | .setWritable id value now => Amqhora.setWritable id value now
  | .write file vid content mediaType comment createdBy now =>
    Amqhora.write file vid content mediaType comment createdBy now
  | .setHead file version now => Amqhora.setHead file version now
  | .revert file version vid comment createdBy now =>
    Amqhora.revert file version vid comment createdBy now
  | .setProperty key value => Amqhora.setProperty key value
  | .removeProperty key => Amqhora.removeProperty key
  | .softDeleteVersion file version now => Amqhora.softDeleteVersion file version now
  | .restoreVersion file version => Amqhora.restoreVersion file version
  | .setKeepCopies file value now => Amqhora.setKeepCopies file value now
  | .emptyTrash => Amqhora.emptyTrash
  | .gcBlobs => Amqhora.gcBlobs
  | .setPreview node image maxPx now => Amqhora.setPreview node image maxPx now
  | .useAsContainerPreview node now => Amqhora.useAsContainerPreview node now
  | .removePreviews node => Amqhora.removePreviews node
  | .signVersion file version sid signer key now =>
    Amqhora.signVersion file version sid signer key now
  | .signContainer sid signer key now => Amqhora.signContainer sid signer key now
  | .verify sid => Amqhora.verify sid
  | .addKey wid secret label dataKey keyId now => Amqhora.addKey wid secret label dataKey keyId now
  | .unlock secret => Amqhora.unlock secret
  | .lock => Amqhora.lock
  | .removeKey wid => Amqhora.removeKey wid
  | .createSealed kind id parent name now => Amqhora.createSealed kind id parent name now
  | .writeSealed file vid content mediaType comment createdBy now =>
    Amqhora.writeSealed file vid content mediaType comment createdBy now
  | .copy id parent name ids now => Amqhora.copy id parent name ids now
  | .sealNode id => Amqhora.sealNode id
  | .rekey wid secret label dataKey keyId now => Amqhora.rekey wid secret label dataKey keyId now
  | .createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now =>
    Amqhora.createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now
  | .setNodeProperty id key value => Amqhora.setNodeProperty id key value
  | .removeNodeProperty id key => Amqhora.removeNodeProperty id key
  | .registerExtension name purpose owner now => Amqhora.registerExtension name purpose owner now
  | .removeExtension name => Amqhora.removeExtension name

/-- Every operation's checks in state `s`, in order: `apply` fails with the
error of the first that fails (`Op.apply_runChecks`). No wildcard: a new
constructor must list its checks here. -/
def Op.checks : Op → State → List Check
  | .createFolder id parent name _, s => createNode.checks id parent name false s
  | .createFile id parent name _, s => createNode.checks id parent name false s
  | .rename id name _, s => rename.checks id name s
  | .move id parent _, s => move.checks id parent s
  | .moveAs id parent name _, s => moveAs.checks id parent name s
  | .softDelete id _, s => softDelete.checks id s
  | .restore id newName _, s => restore.checks id newName s
  | .purge id, s => purge.checks id s
  | .setDeletable id _ _, s => setDeletable.checks id s
  | .setWritable id _ _, s => setWritable.checks id s
  | .write file vid _ mediaType comment createdBy _, s =>
    writeAs.checks false file vid mediaType comment createdBy s
  | .setHead file version _, s => setHead.checks file version s
  | .revert file version vid comment createdBy _, s => revert.checks file version vid comment createdBy s
  | .setProperty key value, _ => setProperty.checks key value
  | .removeProperty _, _ => []
  | .softDeleteVersion file version _, s => softDeleteVersion.checks file version s
  | .restoreVersion file version, s => restoreVersion.checks file version s
  | .setKeepCopies file _ _, s => setKeepCopies.checks file s
  | .emptyTrash, _ => []
  | .gcBlobs, _ => []
  | .setPreview node image maxPx _, s => setPreview.checks node image maxPx s
  | .useAsContainerPreview node _, s => useAsContainerPreview.checks node s
  | .removePreviews node, s => removePreviews.checks node s
  | .signVersion file version sid signer _ _, s => signVersion.checks file version sid signer s
  | .signContainer sid signer _ _, s => signContainer.checks sid signer s
  | .verify sid, s => verify.checks sid s
  | .addKey wid secret label _ _ _, s => addKey.checks wid secret label s
  | .unlock secret, s => unlock.checks secret s
  | .lock, _ => []
  | .removeKey wid, s => removeKey.checks wid s
  | .createSealed _ id parent name _, s => createNode.checks id parent name true s
  | .writeSealed file vid _ mediaType comment createdBy _, s =>
    writeAs.checks true file vid mediaType comment createdBy s
  | .copy id parent name ids _, s => copy.checks id parent name ids s
  | .sealNode id, s => sealNode.checks id s
  | .rekey wid secret label _ _ _, s => rekey.checks wid secret label s
  | .createFileWithContent id parent name nameSealed vid _ mediaType comment createdBy sealed now, s =>
    createFileWithContent.checks id parent name nameSealed vid mediaType comment createdBy sealed now s
  | .setNodeProperty id key value, s => setNodeProperty.checks id key value s
  | .removeNodeProperty id _, s => removeNodeProperty.checks id s
  | .registerExtension name purpose owner _, _ => registerExtension.checks name purpose owner
  | .removeExtension _, _ => []

/-- Every operation is its checks and an effect. -/
theorem Op.apply_runChecks (op : Op) (s : State) :
    ∃ effect, op.apply s = runChecks (op.checks s) effect := by
  cases op <;> first | exact ⟨_, rfl⟩ | exact ⟨fun _ => _, rfl⟩

/-- An operation fails with `e` exactly when one of its checks fails with `e`
and every check before it passes. -/
theorem Op.apply_error_iff {op : Op} {s : State} {e : Error} :
    op.apply s = .error e ↔
      ∃ i, ∃ h : i < (op.checks s).length, (op.checks s)[i].fails = true ∧ (op.checks s)[i].error = e ∧
        ∀ j (hj : j < i), (op.checks s)[j].fails = false := by
  obtain ⟨effect, h⟩ := op.apply_runChecks s
  rw [h, runChecks_error_iff]

/-- An operation succeeds exactly when none of its checks fails. -/
theorem Op.apply_ok_iff {op : Op} {s : State} :
    (∃ s', op.apply s = .ok s') ↔ ∀ c ∈ op.checks s, c.fails = false := by
  obtain ⟨effect, h⟩ := op.apply_runChecks s
  rw [h]
  constructor
  · rintro ⟨s', hs⟩; exact (runChecks_ok_iff.1 hs).1
  · intro hc; exact ⟨effect (), runChecks_ok_iff.2 ⟨hc, rfl⟩⟩

/-- The name of an operation's constructor. No wildcard: a new constructor
needs a name, and `Op.mem_names` then needs it in `Op.names`. The conformance
generator fails unless a step of every name ran (`Coverage.ran`). The
check-order table of SPECIFICATION 3.3 has a row per test name, not per
constructor: `createSealed` shares `create_folder` and `create_file` with
`createFolder` and `createFile`, and `writeSealed` shares `write` with
`write`. One run of `createSealed`, of either kind, counts for it. -/
def Op.name : Op → String
  | .createFolder .. => "createFolder"
  | .createFile .. => "createFile"
  | .rename .. => "rename"
  | .move .. => "move"
  | .moveAs .. => "moveAs"
  | .softDelete .. => "softDelete"
  | .restore .. => "restore"
  | .purge .. => "purge"
  | .setDeletable .. => "setDeletable"
  | .setWritable .. => "setWritable"
  | .write .. => "write"
  | .setHead .. => "setHead"
  | .revert .. => "revert"
  | .setProperty .. => "setProperty"
  | .removeProperty .. => "removeProperty"
  | .softDeleteVersion .. => "softDeleteVersion"
  | .restoreVersion .. => "restoreVersion"
  | .setKeepCopies .. => "setKeepCopies"
  | .emptyTrash .. => "emptyTrash"
  | .gcBlobs .. => "gcBlobs"
  | .setPreview .. => "setPreview"
  | .useAsContainerPreview .. => "useAsContainerPreview"
  | .removePreviews .. => "removePreviews"
  | .signVersion .. => "signVersion"
  | .signContainer .. => "signContainer"
  | .verify .. => "verify"
  | .addKey .. => "addKey"
  | .unlock .. => "unlock"
  | .lock .. => "lock"
  | .removeKey .. => "removeKey"
  | .createSealed .. => "createSealed"
  | .writeSealed .. => "writeSealed"
  | .copy .. => "copy"
  | .sealNode .. => "sealNode"
  | .rekey .. => "rekey"
  | .createFileWithContent .. => "createFileWithContent"
  | .setNodeProperty .. => "setNodeProperty"
  | .removeNodeProperty .. => "removeNodeProperty"
  | .registerExtension .. => "registerExtension"
  | .removeExtension .. => "removeExtension"

/-- Every operation's name, once. -/
def Op.names : List String :=
  ["createFolder", "createFile", "rename", "move", "moveAs", "softDelete", "restore", "purge", "setDeletable",
   "setWritable", "write", "setHead", "revert", "setProperty", "removeProperty", "softDeleteVersion",
   "restoreVersion", "setKeepCopies", "emptyTrash", "gcBlobs", "setPreview", "useAsContainerPreview",
   "removePreviews", "signVersion", "signContainer", "verify", "addKey", "unlock", "lock", "removeKey",
   "createSealed", "writeSealed", "copy", "sealNode", "rekey", "createFileWithContent", "setNodeProperty",
   "removeNodeProperty", "registerExtension", "removeExtension"]

/-- `Op.names` is complete: a new constructor breaks the build until it is listed. -/
theorem Op.mem_names (op : Op) : op.name ∈ Op.names := by
  cases op <;> simp [Op.name, Op.names]

/-- No two constructors share a name. -/
theorem Op.names_nodup : Op.names.Nodup := by
  decide

end Amqhora
