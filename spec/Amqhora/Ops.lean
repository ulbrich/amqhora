/-
Amqhora specification: every operation. `Vectors.opJson` gives the names the
conformance tests use.
-/
import Amqhora.Content

namespace Amqhora

inductive Op where
  | createFolder (id parent : Id) (name : String) (now : Time)
  | createFile (id parent : Id) (name : String) (now : Time)
  | rename (id : Id) (name : String) (now : Time)
  | move (id parent : Id) (now : Time)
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
  deriving Repr

def Op.apply : Op → State → Except Error State
  | .createFolder id parent name now => Amqhora.createFolder id parent name now
  | .createFile id parent name now => Amqhora.createFile id parent name now
  | .rename id name now => Amqhora.rename id name now
  | .move id parent now => Amqhora.move id parent now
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

end Amqhora
