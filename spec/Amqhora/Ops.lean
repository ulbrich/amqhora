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

end Amqhora
