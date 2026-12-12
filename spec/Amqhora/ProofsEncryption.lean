/-
Amqhora specification: proofs that the encryption records stay valid.

`EncInv` states most of `encryptionValid` as propositions: wrapping IDs are
unique and unlike any node, version or signature ID; secrets and labels are
valid; without a key nothing is sealed and nothing unlocked (`Keyless`); the
root's name is never sealed; and a preview of a node with sealed content is
sealed. Every operation keeps it (`op_encInv`), so every container has it
(`reachable_encryption`).

Not proven here: that the data key has 32 bytes once there is a key (`addKey`
and `rekey` take it from the random source without checking its length, so
that check can fail: spec/README.md), and that a version is sealed exactly
when the blob found by its hash is (that rests on keyed MACs and content
hashes never colliding).
-/
import Amqhora.ProofsSignatures
import Amqhora.ProofsPreviews
import Amqhora.ProofsBlobs

namespace Amqhora

/-- Nothing sealed, nothing unlocked. -/
structure Keyless (s : State) : Prop where
  nodes : ∀ n ∈ s.nodes, n.nameSealed = false
  versions : ∀ v ∈ s.versions, v.sealed = false
  blobs : ∀ b ∈ s.blobs, b.sealed = false
  previews : ∀ p ∈ s.previews, p.sealed = false
  unlocked : s.unlocked = false

abbrev LabelValid (w : KeyWrap) : Prop := w.label.all (fun t => !t.isEmpty && validCreatedBy t) = true

structure EncInv (s : State) : Prop where
  ids : (s.keys.map (·.id)).Nodup
  valid : ∀ w ∈ s.keys, w.secret.valid = true ∧ LabelValid w
  notNode : ∀ w ∈ s.keys, ∀ n ∈ s.nodes, n.id ≠ w.id
  notVersion : ∀ w ∈ s.keys, ∀ v ∈ s.versions, v.id ≠ w.id
  notSig : ∀ w ∈ s.keys, ∀ g ∈ s.signatures, g.id ≠ w.id
  keyless : s.keys = [] → Keyless s
  root : ∀ n ∈ s.nodes, n.kind = .root → n.nameSealed = false
  previews : ∀ p ∈ s.previews, p.sealed = false → ∀ v ∈ s.versions, v.node = p.node → v.sealed = false

/-- What an operation that touches none of the parts the invariant is about keeps. -/
theorem EncInv.of_eq {s s' : State} (ei : EncInv s) (hn : s'.nodes = s.nodes) (hv : s'.versions = s.versions)
    (hb : s'.blobs = s.blobs) (hp : s'.previews = s.previews) (hg : s'.signatures = s.signatures)
    (hk : s'.keys = s.keys) (hu : s'.unlocked = s.unlocked) : EncInv s' := by
  obtain ⟨n', t', v', vt', b', c', pr', p', g', ci', k', dk', ki', u', np', e'⟩ := s'
  simp only at hn hv hb hp hg hk hu
  subst hn hv hb hp hg hk hu
  exact ⟨ei.1, ei.2, ei.3, ei.4, ei.5, fun he => let kl := ei.6 he; ⟨kl.1, kl.2, kl.3, kl.4, kl.5⟩, ei.7, ei.8⟩

theorem idUsed_keys {s : State} {i : Id} (h : s.idUsed i = false) : ∀ w ∈ s.keys, w.id ≠ i := by
  simp only [State.idUsed, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at h
  exact h.2

/-! ### Shapes of change -/

/-- Keys and the unlocked flag stay; every node, version, blob, preview and
signature is an old one as far as encryption is concerned. -/
theorem EncInv.frame {s s' : State} (ei : EncInv s) (hk : s'.keys = s.keys) (hu : s'.unlocked = s.unlocked)
    (hsig : ∀ g' ∈ s'.signatures, ∃ g ∈ s.signatures, g.id = g'.id)
    (hn : ∀ n' ∈ s'.nodes, ∃ n ∈ s.nodes, n.id = n'.id ∧ n.kind = n'.kind ∧ n.nameSealed = n'.nameSealed)
    (hv : ∀ v' ∈ s'.versions, ∃ v ∈ s.versions, v.id = v'.id ∧ v.node = v'.node ∧ v.sealed = v'.sealed)
    (hb : ∀ b' ∈ s'.blobs, ∃ b ∈ s.blobs, b.sealed = b'.sealed)
    (hp : ∀ p' ∈ s'.previews, ∃ p ∈ s.previews, p.node = p'.node ∧ p.sealed = p'.sealed) : EncInv s' := by
  refine ⟨hk ▸ ei.ids, hk ▸ ei.valid, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro w hw n' hn'
    obtain ⟨n, hn, e, -⟩ := hn n' hn'
    rw [← e]; exact ei.notNode w (hk ▸ hw) n hn
  · intro w hw v' hv'
    obtain ⟨v, hv, e, -⟩ := hv v' hv'
    rw [← e]; exact ei.notVersion w (hk ▸ hw) v hv
  · intro w hw g' hg'
    obtain ⟨g, hg, e⟩ := hsig g' hg'
    rw [← e]; exact ei.notSig w (hk ▸ hw) g hg
  · intro he
    have kl := ei.keyless (hk ▸ he)
    refine ⟨?_, ?_, ?_, ?_, hu ▸ kl.unlocked⟩
    · intro n' hn'; obtain ⟨n, hn, -, -, e⟩ := hn n' hn'; rw [← e]; exact kl.nodes n hn
    · intro v' hv'; obtain ⟨v, hv, -, -, e⟩ := hv v' hv'; rw [← e]; exact kl.versions v hv
    · intro b' hb'; obtain ⟨b, hb, e⟩ := hb b' hb'; rw [← e]; exact kl.blobs b hb
    · intro p' hp'; obtain ⟨p, hp, -, e⟩ := hp p' hp'; rw [← e]; exact kl.previews p hp
  · intro n' hn' hr
    obtain ⟨n, hn, -, ek, e⟩ := hn n' hn'
    rw [← e]; exact ei.root n hn (ek.trans hr)
  · intro p' hp' hps v' hv' hvn
    obtain ⟨p, hp, epn, eps⟩ := hp p' hp'
    obtain ⟨v, hv, -, evn, evs⟩ := hv v' hv'
    rw [← evs]; exact ei.previews p hp (eps.trans hps) v hv (by rw [evn, hvn, epn])

theorem refl_mem {α} {l : List α} : ∀ a ∈ l, ∃ b ∈ l, b = a := fun a ha => ⟨a, ha, rfl⟩

/-- Nothing but nodes changes, each keeping its ID, kind and sealed name. -/
theorem EncInv.nodes {s s' : State} (ei : EncInv s)
    (hrest : s'.keys = s.keys ∧ s'.unlocked = s.unlocked ∧ s'.signatures = s.signatures ∧
      s'.versions = s.versions ∧ s'.blobs = s.blobs ∧ s'.previews = s.previews)
    (hn : ∀ n' ∈ s'.nodes, ∃ n ∈ s.nodes, n.id = n'.id ∧ n.kind = n'.kind ∧ n.nameSealed = n'.nameSealed) :
    EncInv s' := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hrest
  refine ei.frame h1 h2 (fun g hg => ⟨g, h3 ▸ hg, rfl⟩) hn (fun v hv => ⟨v, h4 ▸ hv, rfl, rfl, rfl⟩)
    (fun b hb => ⟨b, h5 ▸ hb, rfl⟩) (fun p hp => ⟨p, h6 ▸ hp, rfl, rfl⟩)

theorem modify_enc {s : State} {x : Id} {g : Node → Node}
    (hg : ∀ n, (g n).id = n.id ∧ (g n).kind = n.kind ∧ (g n).nameSealed = n.nameSealed) :
    ∀ n' ∈ (s.modify x g).nodes, ∃ n ∈ s.nodes, n.id = n'.id ∧ n.kind = n'.kind ∧ n.nameSealed = n'.nameSealed := by
  intro n' hn'
  simp only [State.modify, List.mem_map] at hn'
  obtain ⟨n, hn, rfl⟩ := hn'
  refine ⟨n, hn, ?_⟩
  split <;> simp [hg]

theorem EncInv.modify {s : State} (ei : EncInv s) {x : Id} {g : Node → Node}
    (hg : ∀ n, (g n).id = n.id ∧ (g n).kind = n.kind ∧ (g n).nameSealed = n.nameSealed) :
    EncInv (s.modify x g) :=
  ei.nodes ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩ (modify_enc hg)

theorem EncInv.removeVersions {s : State} (ei : EncInv s) (ids : List Id) : EncInv (s.removeVersions ids) := by
  refine ei.frame rfl rfl (fun g hg => ⟨g, (List.mem_filter.1 hg).1, rfl⟩) (fun n hn => ⟨n, hn, rfl, rfl, rfl⟩) ?_
    (fun b hb => ⟨b, hb, rfl⟩) (fun p hp => ⟨p, hp, rfl, rfl⟩)
  intro v' hv'
  simp only [State.removeVersions, List.mem_map, List.mem_filter] at hv'
  obtain ⟨v, ⟨hv, -⟩, rfl⟩ := hv'
  exact ⟨v, hv, rfl, rfl, rfl⟩

theorem EncInv.removeNodes {s : State} (ei : EncInv s) (ids : List Id) : EncInv (s.removeNodes ids) :=
  ei.frame rfl rfl (fun g hg => ⟨g, (List.mem_filter.1 hg).1, rfl⟩)
    (fun n hn => ⟨n, (List.mem_filter.1 hn).1, rfl, rfl, rfl⟩)
    (fun v hv => ⟨v, (List.mem_filter.1 hv).1, rfl, rfl, rfl⟩) (fun b hb => ⟨b, hb, rfl⟩)
    (fun p hp => ⟨p, (List.mem_filter.1 hp).1, rfl, rfl⟩)

theorem EncInv.setVersionDeleted {s : State} (ei : EncInv s) (version : Id) (d : Option Time) :
    EncInv (s.setVersionDeleted version d) := by
  refine ei.frame rfl rfl (fun g hg => ⟨g, hg, rfl⟩) (fun n hn => ⟨n, hn, rfl, rfl, rfl⟩) ?_
    (fun b hb => ⟨b, hb, rfl⟩) (fun p hp => ⟨p, hp, rfl, rfl⟩)
  intro v' hv'
  simp only [State.setVersionDeleted, List.mem_map] at hv'
  obtain ⟨v, hv, rfl⟩ := hv'
  exact ⟨v, hv, by split <;> rfl, by split <;> rfl, by split <;> rfl⟩

/-! ### Writing -/

theorem EncInv.write {s : State} (ei : EncInv s) {file vid : Id} (hvid : s.idUsed vid = false) (blob : Blob)
    (hb : blob.sealed = true → s.keys ≠ []) (mediaType : String) (comment createdBy : Option String) (now : Time) :
    EncInv (prune file (Amqhora.addVersion file vid blob mediaType comment createdBy now s)) := by
  unfold prune
  refine EncInv.removeVersions ?_ _
  have hn := modify_enc (s := s) (x := file) (g := fun n => { n with head := some vid, updatedAt := now })
    (fun _ => ⟨rfl, rfl, rfl⟩)
  obtain ⟨nv, hvs, hnvid, hnvn, hnvs⟩ : ∃ nv : Version,
      (addVersion file vid blob mediaType comment createdBy now s).versions = s.versions ++ [nv] ∧
      nv.id = vid ∧ nv.node = file ∧ nv.sealed = blob.sealed := ⟨_, rfl, rfl, rfl, rfl⟩
  have hbs : (addVersion file vid blob mediaType comment createdBy now s).blobs ⊆ s.blobs ++ [blob] := by
    simp only [addVersion]; split
    · exact List.subset_append_left _ _
    · exact fun x hx => hx
  have hps : (addVersion file vid blob mediaType comment createdBy now s).previews =
      if blob.sealed then (s.sealPreviews file).previews else s.previews := rfl
  obtain ⟨hv1, hv2, hv3⟩ := idUsed_false hvid
  have hv4 := idUsed_keys hvid
  refine ⟨ei.ids, ei.valid, ?_, ?_, ei.notSig, ?_, ?_, ?_⟩
  · intro w hw n' hn'
    obtain ⟨n, hn, e, -⟩ := hn n' hn'
    rw [← e]; exact ei.notNode w hw n hn
  · intro w hw v hv
    rw [hvs] at hv
    rcases List.mem_append.1 hv with hv | hv
    · exact ei.notVersion w hw v hv
    · simp only [List.mem_singleton] at hv; subst hv; rw [hnvid]; exact (hv4 w hw).symm
  · intro he
    have kl := ei.keyless he
    have hbf : blob.sealed = false := by
      cases h : blob.sealed
      · rfl
      · exact absurd he (hb h)
    refine ⟨?_, ?_, ?_, ?_, kl.unlocked⟩
    · intro n' hn'; obtain ⟨n, hn, -, -, e⟩ := hn n' hn'; rw [← e]; exact kl.nodes n hn
    · intro v hv
      rw [hvs] at hv
      rcases List.mem_append.1 hv with hv | hv
      · exact kl.versions v hv
      · simp only [List.mem_singleton] at hv; subst hv; rw [hnvs, hbf]
    · intro b hb'
      rcases List.mem_append.1 (hbs hb') with hb' | hb'
      · exact kl.blobs b hb'
      · simp only [List.mem_singleton] at hb'; subst hb'; exact hbf
    · intro p hp
      rw [hps, hbf] at hp
      exact kl.previews p hp
  · intro n' hn' hr
    obtain ⟨n, hn, -, ek, e⟩ := hn n' hn'
    rw [← e]; exact ei.root n hn (ek.trans hr)
  · intro p hp hps' v hv hvn
    rw [hvs] at hv
    by_cases hbsl : blob.sealed = true
    · simp only [hps, hbsl, ↓reduceIte] at hp
      simp only [State.sealPreviews, List.mem_map] at hp
      obtain ⟨p0, hp0, rfl⟩ := hp
      by_cases hpf : (p0.node == file) = true
      · simp [hpf] at hps'
      · simp only [hpf, Bool.false_eq_true, ite_false] at hps' hvn ⊢
        rcases List.mem_append.1 hv with hv | hv
        · exact ei.previews p0 hp0 hps' v hv hvn
        · simp only [List.mem_singleton] at hv; subst hv
          exact absurd (by rw [← hvn, hnvn]; simp) hpf
    · have hbf : blob.sealed = false := by simpa using hbsl
      rw [hps, hbf] at hp
      simp only [Bool.false_eq_true, ite_false] at hp
      rcases List.mem_append.1 hv with hv | hv
      · exact ei.previews p hp hps' v hv hvn
      · simp only [List.mem_singleton] at hv; subst hv; rw [hnvs, hbf]

/-! ### What the operations do -/

theorem createNode_enc {kind id parent name sealed now s s'}
    (h : createNode kind id parent name sealed now s = .ok s') : sealed = true → s.keys ≠ [] := by
  simp only [createNode] at h
  op_cases h
  all_goals (intro hs; simp_all)

theorem EncInv.createNode {kind id parent name sealed now s s'} (ei : EncInv s) (hk : kind ≠ .root)
    (h : createNode kind id parent name sealed now s = .ok s') : EncInv s' := by
  have hs := createNode_enc h
  have hf := createNode_fresh h
  obtain ⟨-, -, rfl⟩ := createNode_ok h
  have hnn : ∀ n ∈ s.nodes ++ [{ Node.new kind id (some parent) name now with nameSealed := sealed }],
      n ∈ s.nodes ∨ (n.id = id ∧ n.kind = kind ∧ n.nameSealed = sealed) := by
    intro n hn
    rcases List.mem_append.1 hn with hn | hn
    · exact .inl hn
    · simp only [List.mem_singleton] at hn; subst hn; exact .inr ⟨rfl, rfl, rfl⟩
  refine ⟨ei.ids, ei.valid, ?_, ei.notVersion, ei.notSig, ?_, ?_, ei.previews⟩
  · intro w hw n hn
    rcases hnn n hn with hn | ⟨e, -, -⟩
    · exact ei.notNode w hw n hn
    · rw [e]; exact (idUsed_keys hf w hw).symm
  · intro he
    have kl := ei.keyless he
    refine ⟨fun n hn => ?_, kl.versions, kl.blobs, kl.previews, kl.unlocked⟩
    rcases hnn n hn with hn | ⟨-, -, e⟩
    · exact kl.nodes n hn
    · rw [e]; cases hsl : sealed; rfl; exact absurd he (hs hsl)
  · intro n hn hr
    rcases hnn n hn with hn | ⟨-, e, -⟩
    · exact ei.root n hn hr
    · exact absurd (e.symm.trans hr) hk

theorem writeAs_enc {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    ∃ blob : Blob, (blob.sealed = true → s.keys ≠ []) ∧ s.idUsed vid = false ∧
      s' = prune file (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [writeAs] at h
  op_cases h
  all_goals first
    | exact ⟨_, h.symm⟩
    | exact ⟨_, fun hs => by simp_all, h.symm⟩
    | exact ⟨_, fun hs => by simp at hs, h.symm⟩

theorem revert_enc {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') :
    ∃ blob mediaType, blob ∈ s.blobs ∧ s.idUsed vid = false ∧
      s' = prune file (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [revert] at h
  op_cases h
  all_goals exact ⟨_, List.mem_of_find?_eq_some (by unfold blobOf at *; assumption), _, h.symm⟩

theorem EncInv.blobKey {s : State} (ei : EncInv s) {b : Blob} (hb : b ∈ s.blobs) : b.sealed = true → s.keys ≠ [] :=
  fun hs he => by rw [(ei.keyless he).blobs b hb] at hs; cases hs

theorem addKey_enc {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') :
    s.idUsed wid = false ∧ secret.valid = true ∧ label.all validCreatedBy = true ∧
      ((s.keys = [] ∧
        s' = { s with keys := [KeyWrap.mk wid secret (nonEmpty label) now], dataKey := dataKey.bytes, keyId, unlocked := true }) ∨
       (s.keys ≠ [] ∧ s' = { s with keys := s.keys ++ [KeyWrap.mk wid secret (nonEmpty label) now] })) := by
  simp only [addKey] at h
  op_cases h
  all_goals (subst h; simp_all)

theorem unlock_enc {secret s s'} (h : unlock secret s = .ok s') :
    s.keys ≠ [] ∧ s' = { s with unlocked := true } := by
  simp only [unlock] at h
  op_cases h
  all_goals (subst h; simp_all)

theorem lock_enc {s s'} (h : lock s = .ok s') : s' = { s with unlocked := false } := by
  simp only [lock, runChecks, Except.ok.injEq] at h
  exact h.symm

theorem removeKey_enc {wid s s'} (h : removeKey wid s = .ok s') :
    (∃ w ∈ s.keys, w.id = wid) ∧ s.keys.length ≠ 1 ∧ s' = { s with keys := s.keys.filter (·.id != wid) } := by
  simp only [removeKey] at h
  op_cases h
  all_goals (subst h; simp_all)

theorem rekey_enc {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    s.idUsed wid = false ∧ secret.valid = true ∧ label.all validCreatedBy = true ∧ s.keys ≠ [] ∧
      s'.keys = [{ id := wid, secret, label := nonEmpty label, createdAt := now }] ∧
      s'.unlocked = s.unlocked ∧ s'.nodes = s.nodes ∧ s'.signatures = s.signatures ∧ s'.previews = s.previews ∧
      (∀ v' ∈ s'.versions, ∃ v ∈ s.versions, v.id = v'.id ∧ v.node = v'.node ∧ v.sealed = v'.sealed) := by
  simp only [rekey] at h
  op_cases h
  all_goals
    subst h
    repeat' constructor
    all_goals first
      | (intro v' hv'; simp only [List.mem_map] at hv'; obtain ⟨v, hv, rfl⟩ := hv'; exact ⟨v, hv, rfl, rfl, rfl⟩)
      | simp_all

theorem EncInv.sealNode {id s s'} (ei : EncInv s) (h : sealNode id s = .ok s') : EncInv s' := by
  simp only [Amqhora.sealNode] at h
  op_cases h
  all_goals
    subst h
    have hk : s.keys ≠ [] := by simp_all
    refine ⟨ei.ids, ei.valid, ?_, ?_, ei.notSig, fun he => absurd he hk, ?_, ?_⟩
    · intro w hw n hn
      simp only [List.mem_map] at hn
      obtain ⟨n, hn, rfl⟩ := hn
      have := ei.notNode w hw n hn
      split <;> exact this
    · intro w hw v hv
      simp only [List.mem_map] at hv
      obtain ⟨v, hv, rfl⟩ := hv
      have := ei.notVersion w hw v hv
      split <;> exact this
    · intro n hn hr
      simp only [List.mem_map] at hn
      obtain ⟨n, hn, rfl⟩ := hn
      have hrk : n.kind = .root := by split at hr <;> exact hr
      split <;> simp [hrk, ei.root n hn hrk]
    · intro p hp hps v hv hvn
      simp only [List.mem_map] at hp hv
      obtain ⟨p, hp, rfl⟩ := hp
      obtain ⟨v, hv, rfl⟩ := hv
      split at hps
      · simp at hps
      · rename_i hpc
        have hvn' : v.node = p.node := by split at hvn <;> exact hvn
        split
        · rename_i hvc
          exact absurd (hvn' ▸ hvc.1) hpc
        · exact ei.previews p hp hps v hv hvn'

theorem EncInv.addKey {wid secret label dataKey keyId now s s'} (ei : EncInv s)
    (h : addKey wid secret label dataKey keyId now s = .ok s') : EncInv s' := by
  obtain ⟨hid, hsec, hlab, hcase⟩ := addKey_enc h
  obtain ⟨hn, hv, hg⟩ := idUsed_false hid
  have hk := idUsed_keys hid
  have hw : secret.valid = true ∧ (nonEmpty label).all (fun t => !t.isEmpty && validCreatedBy t) = true :=
    ⟨hsec, nonEmpty_signer hlab⟩
  rcases hcase with ⟨he, rfl⟩ | ⟨hne, rfl⟩
  · refine ⟨by simp, ?_, ?_, ?_, ?_, fun h' => by simp at h', ?_, ei.previews⟩
    · intro w hw'; simp only [List.mem_singleton] at hw'; subst hw'; exact hw
    · intro w hw' n hn'; simp only [List.mem_singleton] at hw'; subst hw'; exact hn n hn'
    · intro w hw' v hv'; simp only [List.mem_singleton] at hw'; subst hw'; exact hv v hv'
    · intro w hw' g hg'; simp only [List.mem_singleton] at hw'; subst hw'; exact hg g hg'
    · exact ei.root
  · refine ⟨?_, ?_, ?_, ?_, ?_, fun h' => by simp at h', ei.root, ei.previews⟩
    · simp only [List.map_append, List.map_cons, List.map_nil]
      refine List.nodup_append.2 ⟨ei.ids, by simp, ?_⟩
      intro a ha b hb heq
      simp only [List.mem_singleton] at hb; subst hb heq
      obtain ⟨w, hw', e⟩ := List.mem_map.1 ha
      exact hk w hw' e
    all_goals
      intro w hw'
      rcases List.mem_append.1 hw' with hw' | hw'
      · first | exact ei.valid w hw' | exact ei.notNode w hw' | exact ei.notVersion w hw' | exact ei.notSig w hw'
      · simp only [List.mem_singleton] at hw'; subst hw'
        first | exact hw | exact hn | exact hv | exact hg

theorem EncInv.removeKey {wid s s'} (ei : EncInv s) (h : removeKey wid s = .ok s') : EncInv s' := by
  obtain ⟨⟨w0, hw0, hw0id⟩, hlen, rfl⟩ := removeKey_enc h
  have mem : ∀ w ∈ s.keys.filter (·.id != wid), w ∈ s.keys := fun w hw => (List.mem_filter.1 hw).1
  refine ⟨ei.ids.sublist (List.filter_sublist.map _), fun w hw => ei.valid w (mem w hw),
    fun w hw => ei.notNode w (mem w hw), fun w hw => ei.notVersion w (mem w hw),
    fun w hw => ei.notSig w (mem w hw), ?_, ei.root, ei.previews⟩
  intro he
  exfalso
  -- a second key stays
  obtain ⟨a, b, rest, hks⟩ : ∃ a b rest, s.keys = a :: b :: rest := by
    match hks : s.keys with
    | [] => rw [hks] at hw0; simp at hw0
    | [_] => rw [hks] at hlen; simp at hlen
    | a :: b :: rest => exact ⟨a, b, rest, rfl⟩
  have hab : a.id ≠ b.id := by
    have hnd := ei.ids; rw [hks] at hnd; simp only [List.map_cons] at hnd
    exact fun e => (List.nodup_cons.1 hnd).1 (List.mem_cons.2 (.inl e))
  have : a.id ≠ wid ∨ b.id ≠ wid := by
    by_cases ha : a.id = wid
    · exact .inr (fun hb => hab (ha.trans hb.symm))
    · exact .inl ha
  simp only [hks] at he
  rcases this with h1 | h1
  · have : a ∈ (a :: b :: rest).filter (·.id != wid) := List.mem_filter.2 ⟨by simp, by simpa using h1⟩
    rw [he] at this; simp at this
  · have : b ∈ (a :: b :: rest).filter (·.id != wid) := List.mem_filter.2 ⟨by simp, by simpa using h1⟩
    rw [he] at this; simp at this

theorem EncInv.rekey {wid secret label dataKey keyId now s s'} (ei : EncInv s)
    (h : rekey wid secret label dataKey keyId now s = .ok s') : EncInv s' := by
  obtain ⟨hid, hsec, hlab, hne, hk, -, hn, hg, hp, hv⟩ := rekey_enc h
  obtain ⟨hn', hv', hg'⟩ := idUsed_false hid
  refine ⟨by rw [hk]; simp, ?_, ?_, ?_, ?_, fun h' => by rw [hk] at h'; simp at h', ?_, ?_⟩
  · intro w hw; rw [hk] at hw; simp only [List.mem_singleton] at hw; subst hw; exact ⟨hsec, nonEmpty_signer hlab⟩
  · intro w hw n hn2; rw [hk] at hw; simp only [List.mem_singleton] at hw; subst hw; rw [hn] at hn2; exact hn' n hn2
  · intro w hw v2 hv2; rw [hk] at hw; simp only [List.mem_singleton] at hw; subst hw
    obtain ⟨v, hv1, e, -⟩ := hv v2 hv2; rw [← e]; exact hv' v hv1
  · intro w hw g hg2; rw [hk] at hw; simp only [List.mem_singleton] at hw; subst hw; rw [hg] at hg2; exact hg' g hg2
  · rw [hn]; exact ei.root
  · intro p' hp' hps v' hv2 hvn
    rw [hp] at hp'
    obtain ⟨v, hv1, -, en, es⟩ := hv v' hv2
    rw [← es]; exact ei.previews p' hp' hps v hv1 (en.trans hvn)

theorem EncInv.unlock {secret s s'} (ei : EncInv s) (h : unlock secret s = .ok s') : EncInv s' := by
  obtain ⟨hne, rfl⟩ := unlock_enc h
  exact ⟨ei.ids, ei.valid, ei.notNode, ei.notVersion, ei.notSig, fun he => absurd he hne, ei.root, ei.previews⟩

theorem EncInv.lock {s s'} (ei : EncInv s) (h : lock s = .ok s') : EncInv s' := by
  rw [lock_enc h]
  refine ⟨ei.ids, ei.valid, ei.notNode, ei.notVersion, ei.notSig, fun he => ?_, ei.root, ei.previews⟩
  have kl := ei.keyless he
  exact ⟨kl.nodes, kl.versions, kl.blobs, kl.previews, rfl⟩

theorem EncInv.sign {s : State} (ei : EncInv s) {g : Signature} (hid : s.idUsed g.id = false) :
    EncInv { s with signatures := s.signatures ++ [g] } := by
  refine ⟨ei.ids, ei.valid, ei.notNode, ei.notVersion, ?_, fun he => ?_, ei.root, ei.previews⟩
  · intro w hw g' hg'
    rcases List.mem_append.1 hg' with hg' | hg'
    · exact ei.notSig w hw g' hg'
    · simp only [List.mem_singleton] at hg'; subst hg'; exact (idUsed_keys hid w hw).symm
  · have kl := ei.keyless he
    exact ⟨kl.nodes, kl.versions, kl.blobs, kl.previews, kl.unlocked⟩

theorem EncInv.setPreview {node image maxPx now s s'} (ei : EncInv s)
    (h : setPreview node image maxPx now s = .ok s') : EncInv s' := by
  simp only [Amqhora.setPreview] at h
  op_cases h
  all_goals
    subst h
    refine ⟨ei.ids, ei.valid, ei.notNode, ei.notVersion, ei.notSig, fun he => ?_, ei.root, ?_⟩
    · have kl := ei.keyless he
      refine ⟨kl.nodes, kl.versions, kl.blobs, ?_, kl.unlocked⟩
      intro p hp
      simp only [List.mem_append, List.mem_filter, List.mem_singleton] at hp
      rcases hp with ⟨hp, -⟩ | rfl
      · exact kl.previews p hp
      · simp only [List.any_eq_false, Bool.and_eq_true, beq_iff_eq, not_and, Bool.not_eq_true]
        intro v hv _; exact kl.versions v hv
    · intro p hp hps v hv hvn
      simp only [List.mem_append, List.mem_filter, List.mem_singleton] at hp
      rcases hp with ⟨hp, -⟩ | rfl
      · exact ei.previews p hp hps v hv hvn
      · simp only [List.any_eq_false, Bool.and_eq_true, beq_iff_eq, not_and, Bool.not_eq_true] at hps
        exact hps v hv hvn

/-! ### Previews of the root, copies -/

/-- No version belongs to the root. -/
theorem no_root_versions {s : State} (inv : TreeInv s) (vinv : VersionInv s) : ∀ v ∈ s.versions, v.node ≠ rootId := by
  intro v hv e
  obtain ⟨n, hn, hnid, hk⟩ := vinv.files v hv
  obtain ⟨r, hr, hrid, hrk⟩ := inv.root_mem
  have := eq_of_id_eq inv.ids hn hr (hnid.trans (e.trans hrid.symm))
  subst this
  rw [hk] at hrk; cases hrk

theorem EncInv.useAsContainerPreview {node now s s'} (ei : EncInv s) (inv : TreeInv s) (vinv : VersionInv s)
    (h : useAsContainerPreview node now s = .ok s') : EncInv s' := by
  rcases useAsContainerPreview_shape h with rfl | rfl
  · exact ei
  refine ⟨ei.ids, ei.valid, ei.notNode, ei.notVersion, ei.notSig, fun he => ?_, ei.root, ?_⟩
  · have kl := ei.keyless he
    refine ⟨kl.nodes, kl.versions, kl.blobs, ?_, kl.unlocked⟩
    intro p hp
    rcases List.mem_append.1 hp with hp | hp
    · exact kl.previews p (List.mem_filter.1 hp).1
    · obtain ⟨q, hq, rfl⟩ := List.mem_map.1 hp
      exact kl.previews q (List.mem_filter.1 hq).1
  · intro p hp hps v hv hvn
    rcases List.mem_append.1 hp with hp | hp
    · exact ei.previews p (List.mem_filter.1 hp).1 hps v hv hvn
    · obtain ⟨q, -, rfl⟩ := List.mem_map.1 hp
      exact absurd hvn (no_root_versions inv vinv v hv)

theorem copiedVersion_sealed {s : State} {now : Time} {e : Node × Id × Option Id} {v : Version}
    (h : copiedVersion s now e = some v) : ∃ w, e.1.head.bind s.findVersion? = some w ∧ v.sealed = w.sealed := by
  unfold copiedVersion at h
  cases hx : e.2.2 with
  | none => rw [hx] at h; cases h
  | some x =>
    rw [hx] at h
    cases hw : e.1.head.bind s.findVersion? with
    | none => simp [hw] at h
    | some w =>
      simp only [hw, Option.bind_some, Option.map_some, Option.some.injEq] at h
      exact ⟨w, rfl, by rw [← h]⟩

theorem copy_keys {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s'.keys = s.keys ∧ s'.unlocked = s.unlocked ∧ s'.blobs = s.blobs := by
  simp only [Amqhora.copy] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, rfl⟩)

theorem EncInv.copy {id parent name ids now s s'} (ei : EncInv s) (inv : TreeInv s) (vinv : VersionInv s)
    (pi : PreviewInv s) (h : copy id parent name ids now s = .ok s') : EncInv s' := by
  have hp := copy_previews h
  have hsig := (Op.frame (op := .copy id parent name ids now) h).signatures (by untouched)
  obtain ⟨hvs, -, -⟩ := copy_rest h
  rw [copyVersions_eq] at hvs
  obtain ⟨n, p, -, -, -, -, hfr, -, -, hs⟩ := copy_checks h
  have hLspec := inv.copyPlan_spec (s.nodes.length + 1) id
  generalize s.copyPlan (s.nodes.length + 1) id = L at hfr hs hLspec hvs hp
  have hfst : (assignIds L ids).map (·.1) = L := assignIds_fst L ids
  generalize assignIds L ids = plan at hfr hs hfst hvs hp
  generalize name.getD n.name = newName at hs
  obtain ⟨hfresh, hfnd⟩ := hfr
  have hpk2 : (plan.map (·.2.1)).Nodup := hfnd.sublist (map_sublist_freshIds plan)
  have hinS : ∀ e ∈ plan, e.1 ∈ s.nodes := fun e he => (hLspec e.1 (hfst ▸ List.mem_map_of_mem he)).1
  have hfreshN : ∀ e ∈ plan, s.idUsed e.2.1 = false :=
    fun e he => (hfresh _ ((map_sublist_freshIds plan).subset (List.mem_map_of_mem he))).1
  obtain ⟨hk, hu, hb⟩ := copy_keys h
  -- new nodes, versions and previews
  have hN : ∀ n' ∈ s'.nodes, n' ∈ s.nodes ∨ ∃ e ∈ plan, n'.id = e.2.1 ∧ n'.kind = e.1.kind ∧
      n'.nameSealed = e.1.nameSealed := by
    intro n' hn'
    rw [hs] at hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact .inl hn'
    · simp only [State.copyNodes, List.mem_map] at hn'
      obtain ⟨⟨m, nid, vid⟩, he, rfl⟩ := hn'
      exact .inr ⟨_, he, rfl, rfl, rfl⟩
  have hV : ∀ v' ∈ s'.versions, v' ∈ s.versions ∨ ∃ e ∈ plan, ∃ w, e.1.head.bind s.findVersion? = some w ∧
      v'.sealed = w.sealed ∧ v'.node = e.2.1 ∧ s.idUsed v'.id = false := by
    intro v' hv'
    rw [hvs] at hv'
    rcases List.mem_append.1 hv' with hv' | hv'
    · exact .inl hv'
    · obtain ⟨e, he, hce⟩ := List.mem_filterMap.1 hv'
      obtain ⟨w, hw, hsw⟩ := copiedVersion_sealed hce
      obtain ⟨x, -, hx, -, hid, hnode, -⟩ := copiedVersion_some hce
      refine .inr ⟨e, he, w, hw, hsw, hnode, ?_⟩
      have : v'.id ∈ freshIds plan := by
        simp only [freshIds, List.mem_flatMap, List.mem_cons]
        exact ⟨e, he, .inr (by rw [hid, hx]; simp)⟩
      exact (hfresh _ this).1
  have hP : ∀ p' ∈ s'.previews, p' ∈ s.previews ∨ ∃ e ∈ plan, ∃ q ∈ s.previewsOf e.1.id,
      p'.node = e.2.1 ∧ p'.sealed = q.sealed := by
    intro p' hp'
    rw [hp] at hp'
    rcases List.mem_append.1 hp' with hp' | hp'
    · exact .inl hp'
    · simp only [State.copyPreviews, List.mem_flatMap, List.mem_map] at hp'
      obtain ⟨⟨m, nid, vid⟩, he, q, hq, rfl⟩ := hp'
      exact .inr ⟨_, he, q, hq, rfl, rfl⟩
  -- the head version of a copied file belongs to it
  have hhead : ∀ e ∈ plan, ∀ w, e.1.head.bind s.findVersion? = some w → w ∈ s.versions ∧ w.node = e.1.id := by
    intro e he w hw
    cases hh : e.1.head with
    | none => rw [hh] at hw; cases hw
    | some h0 =>
      rw [hh] at hw
      simp only [Option.bind_some, State.findVersion?] at hw
      have hwm := List.mem_of_find?_eq_some hw
      have hwid : w.id = h0 := by simpa using List.find?_some hw
      obtain ⟨-, v0, hv0, hv0id, hv0n, -⟩ := vinv.heads e.1 (hinS e he) h0 hh
      have := eq_of_key_eq (·.id) vinv.versionIds hwm hv0 (hwid.trans hv0id.symm)
      subst this
      exact ⟨hwm, hv0n⟩
  refine ⟨hk ▸ ei.ids, hk ▸ ei.valid, ?_, ?_, ?_, fun he => ?_, ?_, ?_⟩
  · intro w hw n' hn'
    rw [hk] at hw
    rcases hN n' hn' with hn' | ⟨e, he, e1, -, -⟩
    · exact ei.notNode w hw n' hn'
    · rw [e1]; exact (idUsed_keys (hfreshN e he) w hw).symm
  · intro w hw v' hv'
    rw [hk] at hw
    rcases hV v' hv' with hv' | ⟨-, -, -, -, -, -, hf⟩
    · exact ei.notVersion w hw v' hv'
    · exact (idUsed_keys hf w hw).symm
  · intro w hw g hg; rw [hk] at hw; rw [hsig] at hg; exact ei.notSig w hw g hg
  · rw [hk] at he
    have kl := ei.keyless he
    refine ⟨?_, ?_, by rw [hb]; exact kl.blobs, ?_, hu ▸ kl.unlocked⟩
    · intro n' hn'
      rcases hN n' hn' with hn' | ⟨e, he, -, -, e3⟩
      · exact kl.nodes n' hn'
      · rw [e3]; exact kl.nodes e.1 (hinS e he)
    · intro v' hv'
      rcases hV v' hv' with hv' | ⟨e, he, w, hw, e1, -, -⟩
      · exact kl.versions v' hv'
      · rw [e1]; exact kl.versions w (hhead e he w hw).1
    · intro p' hp'
      rcases hP p' hp' with hp' | ⟨e, -, q, hq, -, e2⟩
      · exact kl.previews p' hp'
      · rw [e2]; exact kl.previews q (List.mem_filter.1 hq).1
  · intro n' hn' hr
    rcases hN n' hn' with hn' | ⟨e, he, -, e2, e3⟩
    · exact ei.root n' hn' hr
    · rw [e3]; exact ei.root e.1 (hinS e he) (e2 ▸ hr)
  · intro p' hp' hps v' hv' hvn
    rcases hP p' hp' with hp' | ⟨e, he, q, hq, pn, ps⟩ <;>
      rcases hV v' hv' with hv' | ⟨e', he', w, hw, ws, wn, -⟩
    · exact ei.previews p' hp' hps v' hv' hvn
    · -- an old preview's node is old, a copy's version's node is new
      obtain ⟨k, hk', hkid⟩ := pi.nodes p' hp'
      exact absurd (hkid.trans (hvn.symm.trans wn)) ((idUsed_false (hfreshN e' he')).1 k hk')
    · obtain ⟨k, hk', hkid, -⟩ := vinv.files v' hv'
      exact absurd (hkid.trans (hvn.trans pn)) ((idUsed_false (hfreshN e he)).1 k hk')
    · have : e' = e := eq_of_key_eq (·.2.1) hpk2 he' he (wn.symm.trans (hvn.trans pn))
      subst this
      obtain ⟨hwm, hwn⟩ := hhead e' he' w hw
      rw [ws]
      exact ei.previews q (List.mem_filter.1 hq).1 (ps ▸ hps) w hwm (hwn.trans (previewsOf_node q hq).symm)

/-! ### Every operation, every container -/

theorem op_encInv {op : Op} {s s' : State} (inv : TreeInv s) (vinv : VersionInv s) (pi : PreviewInv s)
    (ei : EncInv s) (h : op.apply s = .ok s') : EncInv s' := by
  have hm : ∀ {x : Id} {g : Node → Node}, (∀ n, (g n).id = n.id ∧ (g n).kind = n.kind ∧
      (g n).nameSealed = n.nameSealed) → EncInv (s.modify x g) := fun hg => ei.modify hg
  cases op
  case createFolder => exact ei.createNode (by decide) h
  case createFile => exact ei.createNode (by decide) h
  case createSealed kind _ _ _ _ => exact ei.createNode (by cases kind <;> decide) h
  case rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩; exact ei; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case move =>
    rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩; exact ei; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case moveAs =>
    rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩; exact ei; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case setDeletable =>
    rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩; exact ei; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case setWritable =>
    rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩; exact ei; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case setHead => rcases setHead_checks h with rfl | ⟨_, _, _, rfl⟩; exact ei; exact hm fun _ => ⟨rfl, rfl, rfl⟩
  case setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact ei
    · unfold prune
      exact (hm (x := file) (g := fun n => { n with keepCopies := value, changedAt := now })
        fun _ => ⟨rfl, rfl, rfl⟩).removeVersions _
  case write | writeSealed =>
    obtain ⟨blob, hb, hv, rfl⟩ := writeAs_enc h
    exact ei.write hv blob hb _ _ _ _
  case revert =>
    obtain ⟨blob, _, hbm, hv, rfl⟩ := revert_enc h
    exact ei.write hv blob (ei.blobKey hbm) _ _ _ _
  case createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have ei1 := ei.createNode (by decide) h1
    obtain ⟨blob, hb, hv, rfl⟩ := writeAs_enc h2
    exact ei1.write hv blob hb _ _ _ _
  case purge => obtain ⟨-, rfl⟩ := purge_ok h; exact ei.removeNodes _
  case emptyTrash => rw [emptyTrash_eq h]; exact (ei.removeNodes _).removeVersions _
  case softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    exact ei.setVersionDeleted _ _
  case restoreVersion => rw [restoreVersion_shape h]; exact ei.setVersionDeleted _ _
  case gcBlobs =>
    rw [gcBlobs_eq h]
    exact ei.frame rfl rfl (fun g hg => ⟨g, hg, rfl⟩) (fun n hn => ⟨n, hn, rfl, rfl, rfl⟩)
      (fun v hv => ⟨v, hv, rfl, rfl, rfl⟩) (fun b hb => ⟨b, (List.mem_filter.1 hb).1, rfl⟩)
      (fun p hp => ⟨p, hp, rfl, rfl⟩)
  case setPreview => exact ei.setPreview h
  case useAsContainerPreview => exact ei.useAsContainerPreview inv vinv h
  case removePreviews node =>
    rw [removePreviews_shape h]
    exact ei.frame rfl rfl (fun g hg => ⟨g, hg, rfl⟩) (fun n hn => ⟨n, hn, rfl, rfl, rfl⟩)
      (fun v hv => ⟨v, hv, rfl, rfl, rfl⟩) (fun b hb => ⟨b, hb, rfl⟩)
      (fun p hp => ⟨p, (List.mem_filter.1 hp).1, rfl, rfl⟩)
  case signVersion =>
    obtain ⟨hid, -, -, g, rfl, -, -, -, rfl⟩ := signVersion_shape h
    exact ei.sign hid
  case signContainer =>
    obtain ⟨hid, -, g, rfl, -, -, -, rfl⟩ := signContainer_shape h
    exact ei.sign hid
  case addKey => exact ei.addKey h
  case unlock => exact ei.unlock h
  case lock => exact ei.lock h
  case removeKey => exact ei.removeKey h
  case rekey => exact ei.rekey h
  case sealNode => exact ei.sealNode h
  case copy => exact ei.copy inv vinv pi h
  all_goals exact ei.of_eq ((Op.frame h).nodes (by untouched)) ((Op.frame h).versions (by untouched)) ((Op.frame h).blobs (by untouched)) ((Op.frame h).previews (by untouched)) ((Op.frame h).signatures (by untouched)) ((Op.frame h).keys (by untouched)) ((Op.frame h).unlocked (by untouched))

theorem empty_encInv (now : Time) (chunkSize : Nat) : EncInv (State.empty now chunkSize) := by
  refine ⟨by simp [State.empty], by simp [State.empty], by simp [State.empty], by simp [State.empty],
    by simp [State.empty], fun _ => ⟨?_, by simp [State.empty], by simp [State.empty], by simp [State.empty], rfl⟩,
    ?_, by simp [State.empty]⟩ <;> simp [State.empty, Node.new]

/-! ### The data key -/

/-- Once there is a key, the data key has 32 bytes. -/
def DataKeyInv (s : State) : Prop := s.keys = [] ∨ s.dataKey.length = 32

/-- What most operations do to keys: nothing. -/
def KeysKept (s s' : State) : Prop := s'.keys = s.keys ∧ s'.dataKey = s.dataKey

theorem DataKeyInv.kept {s s' : State} (d : DataKeyInv s) (h : KeysKept s s') : DataKeyInv s' := by
  rw [DataKeyInv, h.1, h.2]; exact d

theorem rekey_dataKey {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') : s'.dataKey = dataKey.bytes := by
  simp only [rekey] at h
  op_cases h
  all_goals (subst h; rfl)

theorem op_dataKeyInv {op : Op} {s s' : State} (d : DataKeyInv s) (h : op.apply s = .ok s') : DataKeyInv s' := by
  cases op
  case addKey _ _ _ dataKey _ _ =>
    obtain ⟨-, -, -, ⟨-, rfl⟩ | ⟨hk, rfl⟩⟩ := addKey_enc h
    · exact .inr dataKey.size
    · exact .inr (d.resolve_left hk)
  case removeKey =>
    obtain ⟨-, -, rfl⟩ := removeKey_enc h
    rcases d with hk | hk
    · left; simp [hk]
    · exact .inr hk
  case rekey _ _ _ dataKey _ _ => exact .inr (by rw [rekey_dataKey h]; exact dataKey.size)
  all_goals exact d.kept ⟨(Op.frame h).keys (by untouched), (Op.frame h).dataKey (by untouched)⟩

end Amqhora
