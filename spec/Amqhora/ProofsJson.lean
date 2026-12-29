/-
Amqhora specification: the signed bytes name one JSON value.

A signature covers the text of a payload (`Signatures.lean`), and verifying
compares that text with the payload of the container as it is now. That is
sound only if two different payloads never have the same text: RFC 8785's
canonical form must be injective. `JValue.render_inj` proves it: two values
with the same text are equal once their objects' fields are sorted, which is
all the canonical form promises.
-/
import Amqhora.Signatures

namespace Amqhora

/-! ### Characters of a string -/

/-- Each control character's escape is a prefix of no other's. -/
private theorem jcsControl_prefix_inj :
    ∀ n m : Fin 32, (jcsControl n).isPrefixOf (jcsControl m) = true → n = m := by decide

/-- A control character's escape is `\` and then one of `b t n f r u`. -/
private theorem jcsControl_shape : ∀ n : Fin 32,
    (match jcsControl n with
     | '\\' :: k :: _ => k == 'b' || k == 't' || k == 'n' || k == 'f' || k == 'r' || k == 'u'
     | _ => false) = true := by decide

private theorem char_eq_of_toNat {c d : Char} (h : c.toNat = d.toNat) : c = d := by
  rw [← Char.ofNat_toNat c, ← Char.ofNat_toNat d, h]

private theorem prefix_or_prefix {a b y y' : List Char} (h : a ++ y = b ++ y') : a <+: b ∨ b <+: a := by
  rcases List.append_eq_append_iff.1 h with ⟨a', hb, -⟩ | ⟨c', ha, -⟩
  · exact .inl ⟨a', hb.symm⟩
  · exact .inr ⟨c', ha.symm⟩

private theorem control_eq {n m : Nat} (hn : n < 32) (hm : m < 32) {y y' : List Char}
    (h : jcsControl n ++ y = jcsControl m ++ y') : n = m := by
  have key := jcsControl_prefix_inj ⟨n, hn⟩ ⟨m, hm⟩
  have key' := jcsControl_prefix_inj ⟨m, hm⟩ ⟨n, hn⟩
  rcases prefix_or_prefix h with hp | hp
  · exact congrArg Fin.val (key (List.isPrefixOf_iff_prefix.2 hp))
  · exact (congrArg Fin.val (key' (List.isPrefixOf_iff_prefix.2 hp))).symm

/-- What a character that is no control character becomes. -/
private theorem jcsChar_plain {c : Char} (h : ¬ c.toNat < 0x20) :
    jcsChar c = if c = '"' then ['\\', '"'] else if c = '\\' then ['\\', '\\'] else [c] := by
  simp [jcsChar, h]

/-- The three forms of a character that is no control character. -/
private theorem plain_cases {c : Char} (h : ¬ c.toNat < 0x20) :
    (jcsChar c = ['\\', '"'] ∧ c = '"') ∨ (jcsChar c = ['\\', '\\'] ∧ c = '\\') ∨ (jcsChar c = [c] ∧ c ≠ '\\') := by
  rw [jcsChar_plain h]
  by_cases c1 : c = '"'
  · exact .inl ⟨by simp [c1], c1⟩
  · by_cases c2 : c = '\\'
    · exact .inr (.inl ⟨by simp [c2], c2⟩)
    · exact .inr (.inr ⟨by simp [c1, c2], c2⟩)

/-- A control character's escape cannot start the text of another character
that is no control character. -/
private theorem control_ne_plain {n : Nat} (hn : n < 32) {d : Char} (hd : ¬ d.toNat < 0x20)
    {y y' : List Char} (h : jcsControl n ++ y = jcsChar d ++ y') : False := by
  have hs := jcsControl_shape ⟨n, hn⟩
  simp only at hs
  rw [jcsChar_plain hd] at h
  split at hs
  · rename_i k rest he
    rw [he] at h
    split at h
    · simp at h; rw [h.1] at hs; simp at hs
    · split at h
      · simp at h; rw [h.1] at hs; simp at hs
      · rename_i h1 h2
        simp at h
        exact h2 h.1.symm
  · exact absurd hs (by simp)

/-- The text of one character determines the character, whatever follows. -/
theorem jcsChar_inj {c d : Char} {y y' : List Char} (h : jcsChar c ++ y = jcsChar d ++ y') :
    c = d ∧ y = y' := by
  suffices hcd : c = d by subst hcd; exact ⟨rfl, List.append_cancel_left h⟩
  by_cases hc : c.toNat < 0x20 <;> by_cases hd : d.toNat < 0x20
  · simp only [jcsChar, hc, hd, ite_true] at h
    exact char_eq_of_toNat (control_eq hc hd h)
  · simp only [jcsChar, hc, ite_true] at h
    exact (control_ne_plain hc hd h).elim
  · simp only [jcsChar, hd, ite_true] at h
    exact (control_ne_plain hd hc h.symm).elim
  · rcases plain_cases hc with ⟨ec, rfl⟩ | ⟨ec, rfl⟩ | ⟨ec, nc⟩ <;>
      rcases plain_cases hd with ⟨ed, rfl⟩ | ⟨ed, rfl⟩ | ⟨ed, nd⟩ <;>
      simp only [ec, ed, List.cons_append, List.nil_append, List.cons.injEq] at h
    · rfl
    · exact absurd h.2.1 (by decide)
    · exact absurd h.1.symm nd
    · exact absurd h.2.1 (by decide)
    · rfl
    · exact absurd h.1.symm nd
    · exact absurd h.1 nc
    · exact absurd h.1 nc
    · exact h.1

/-- No character's text starts with a quote, so the quote ends a string. -/
private theorem jcsChar_head_ne_quote (c : Char) {t : List Char} (h : jcsChar c = '"' :: t) : False := by
  by_cases hc : c.toNat < 0x20
  · simp only [jcsChar, hc, ite_true] at h
    have hs := jcsControl_shape ⟨c.toNat, hc⟩
    simp only at hs
    split at hs
    · rename_i k rest he; rw [he] at h; simp at h
    · exact absurd hs (by simp)
  · rw [jcsChar_plain hc] at h
    split at h
    · simp at h
    · split at h
      · simp at h
      · rename_i h1 _; simp at h; exact h1 h.1

/-- The characters of a string up to its closing quote determine it. -/
private theorem escaped_inj : ∀ {l l' : List Char} {x x' : List Char},
    l.flatMap jcsChar ++ '"' :: x = l'.flatMap jcsChar ++ '"' :: x' → l = l' ∧ x = x'
  | [], [], _, _, h => by simp at h; exact ⟨rfl, h⟩
  | [], d :: _, _, _, h => by
    simp only [List.flatMap_nil, List.nil_append, List.flatMap_cons, List.append_assoc] at h
    cases hd : jcsChar d with
    | nil => simp [jcsChar] at hd; split at hd <;> (try split at hd) <;> (try split at hd) <;> simp_all [jcsControl]
               <;> split at hd <;> simp at hd
    | cons e t =>
      rw [hd] at h
      simp only [List.cons_append, List.cons.injEq] at h
      exact (jcsChar_head_ne_quote d (h.1 ▸ hd)).elim
  | c :: _, [], _, _, h => by
    simp only [List.flatMap_nil, List.nil_append, List.flatMap_cons, List.append_assoc] at h
    cases hc : jcsChar c with
    | nil => simp [jcsChar] at hc; split at hc <;> (try split at hc) <;> (try split at hc) <;> simp_all [jcsControl]
               <;> split at hc <;> simp at hc
    | cons e t =>
      rw [hc] at h
      simp only [List.cons_append, List.cons.injEq] at h
      exact (jcsChar_head_ne_quote c (h.1.symm ▸ hc)).elim
  | c :: l, d :: l', x, x', h => by
    simp only [List.flatMap_cons, List.append_assoc] at h
    obtain ⟨rfl, hr⟩ := jcsChar_inj h
    obtain ⟨rfl, hx⟩ := escaped_inj hr
    exact ⟨rfl, hx⟩

/-- A JSON string's text determines the string, whatever follows. -/
theorem jcsChars_inj {s t : String} {x x' : List Char} (h : jcsChars s ++ x = jcsChars t ++ x') :
    s = t ∧ x = x' := by
  simp only [jcsChars, List.cons_append, List.append_assoc, List.cons.injEq,
    true_and] at h
  obtain ⟨hl, hx⟩ := escaped_inj h
  exact ⟨String.ext hl, hx⟩

/-! ### Numbers -/

/-- The value of a run of decimal digits. -/
def digitsValue (l : List Char) : Nat := l.foldl (fun a c => 10 * a + (c.toNat - 48)) 0

theorem digitsValue_toDigits (n : Nat) : digitsValue (Nat.toDigits 10 n) = n := by
  induction n using Nat.strongRecOn with
  | _ n ih =>
    rw [Nat.toDigits_eq_ite (by decide)]
    split
    · rename_i h
      simp [digitsValue, Nat.toNat_digitChar_sub_48_of_lt_ten h]
    · rename_i h
      have hlt : n / 10 < n := Nat.div_lt_self (by omega) (by decide)
      have := ih (n / 10) hlt
      simp only [digitsValue, List.foldl_append, List.foldl_cons, List.foldl_nil] at this ⊢
      rw [this, Nat.toNat_digitChar_sub_48_of_lt_ten (Nat.mod_lt _ (by decide))]
      omega

/-- Text that does not go on with a digit. -/
def NoDigitNext (r : List Char) : Prop := ∀ c ∈ r.head?, c.isDigit = false

/-- Two runs of digits, each followed by text that does not go on with a
digit, are the same run. -/
theorem digits_inj : ∀ {a b r r' : List Char}, (∀ c ∈ a, c.isDigit = true) → (∀ c ∈ b, c.isDigit = true) →
    NoDigitNext r → NoDigitNext r' → a ++ r = b ++ r' → a = b ∧ r = r'
  | [], [], _, _, _, _, _, _, h => ⟨rfl, by simpa using h⟩
  | [], c :: _, _, _, _, hb, hr, _, h => by
    simp only [List.nil_append, List.cons_append] at h
    have := hr c (by simp [h])
    simp [hb c (by simp)] at this
  | c :: _, [], _, _, ha, _, _, hr', h => by
    simp only [List.nil_append, List.cons_append] at h
    have := hr' c (by simp [← h])
    simp [ha c (by simp)] at this
  | c :: a, d :: b, r, r', ha, hb, hr, hr', h => by
    simp only [List.cons_append, List.cons.injEq] at h
    obtain ⟨rfl, h⟩ := h
    obtain ⟨rfl, hrr⟩ := digits_inj (fun x hx => ha x (by simp [hx])) (fun x hx => hb x (by simp [hx])) hr hr' h
    exact ⟨rfl, hrr⟩

theorem toDigits_inj {n m : Nat} {r r' : List Char} (hr : NoDigitNext r) (hr' : NoDigitNext r')
    (h : Nat.toDigits 10 n ++ r = Nat.toDigits 10 m ++ r') : n = m ∧ r = r' := by
  have hd : ∀ k, ∀ c ∈ Nat.toDigits 10 k, c.isDigit = true :=
    fun k c hc => Nat.isDigit_of_mem_toDigits (by decide) (by decide) hc
  obtain ⟨he, hrr⟩ := digits_inj (hd n) (hd m) hr hr' h
  exact ⟨by rw [← digitsValue_toDigits n, ← digitsValue_toDigits m, he], hrr⟩

/-! ### Values -/

/-- What may follow a value in a payload: nothing, a comma, or the end of the
array or object around it. -/
def Follows (r : List Char) : Prop := ∀ c ∈ r.head?, c = ',' ∨ c = ']' ∨ c = '}'

theorem Follows.noDigit {r : List Char} (h : Follows r) : NoDigitNext r := by
  intro c hc
  rcases h c hc with rfl | rfl | rfl <;> decide

theorem follows_nil : Follows [] := by intro c hc; simp at hc

theorem follows_cons {c : Char} {r : List Char} (h : c = ',' ∨ c = ']' ∨ c = '}') : Follows (c :: r) := by
  intro d hd; simp at hd; exact hd ▸ h

/-- The first character of a value's text tells its kind: `"` a string, a
digit a number, `[` an array, `{` an object. -/
def JValue.firstChar : JValue → Char
  | .str _ => '"'
  | .num n => (Nat.toDigits 10 n).headD '0'
  | .arr _ => '['
  | .obj _ => '{'

theorem JValue.emit_cons (v : JValue) : ∃ t, v.emit = v.firstChar :: t := by
  cases v with
  | str s => exact ⟨_, rfl⟩
  | num n =>
    cases h : Nat.toDigits 10 n with
    | nil => exact absurd h Nat.toDigits_ne_nil
    | cons c t => exact ⟨t, by simp [JValue.emit, JValue.firstChar, h]⟩
  | arr _ => exact ⟨_, rfl⟩
  | obj _ => exact ⟨_, rfl⟩

/-- The constructor of a value, as a number. -/
def JValue.kind : JValue → Nat
  | .str _ => 0
  | .num _ => 1
  | .arr _ => 2
  | .obj _ => 3

/-- A kind for each first character; it is the kind of the value. -/
def charKind (c : Char) : Nat := if c = '"' then 0 else if c = '[' then 2 else if c = '{' then 3 else 1

theorem num_firstChar_digit (n : Nat) : (JValue.num n).firstChar.isDigit = true := by
  simp only [JValue.firstChar]
  cases h : Nat.toDigits 10 n with
  | nil => decide
  | cons c t => exact Nat.isDigit_of_mem_toDigits (b := 10) (n := n) (by decide) (by decide) (by simp [h])

theorem JValue.firstChar_kind (v : JValue) : charKind v.firstChar = v.kind := by
  cases v with
  | num n =>
    have hd := num_firstChar_digit n
    have ne : ∀ c : Char, c.isDigit = false → (JValue.num n).firstChar ≠ c :=
      fun c hc e => by rw [e] at hd; rw [hd] at hc; exact Bool.noConfusion hc
    simp only [charKind, JValue.kind]
    simp only [ne '"' (by decide), ne '[' (by decide), ne '{' (by decide), ite_false]
  | _ => simp [JValue.firstChar, charKind, JValue.kind]

theorem JValue.firstChar_ne (v : JValue) : v.firstChar ≠ ']' ∧ v.firstChar ≠ '}' ∧ v.firstChar ≠ ',' := by
  cases v with
  | num n =>
    have hd := num_firstChar_digit n
    refine ⟨fun e => ?_, fun e => ?_, fun e => ?_⟩ <;> rw [e] at hd <;> exact absurd hd (by decide)
  | _ => simp [JValue.firstChar]

/-- Values whose texts, each followed by what may follow a value, are equal
are equal, and so is what follows. -/
theorem emit_inj_aux {v w : JValue} {r r' : List Char} (hr : Follows r) (hr' : Follows r')
    (h : v.emit ++ r = w.emit ++ r')
    (arr : ∀ vs ws, v = .arr vs → w = .arr ws → JValue.emitItems vs ++ ']' :: r = JValue.emitItems ws ++ ']' :: r' →
      vs = ws ∧ r = r')
    (obj : ∀ fs gs, v = .obj fs → w = .obj gs →
      JValue.emitFields fs ++ '}' :: r = JValue.emitFields gs ++ '}' :: r' → fs = gs ∧ r = r') :
    v = w ∧ r = r' := by
  have hk : v.kind = w.kind := by
    obtain ⟨t, ht⟩ := v.emit_cons
    obtain ⟨t', ht'⟩ := w.emit_cons
    rw [ht, ht'] at h
    simp only [List.cons_append, List.cons.injEq] at h
    rw [← v.firstChar_kind, ← w.firstChar_kind, h.1]
  cases v <;> cases w <;> simp [JValue.kind] at hk
  · rename_i s t
    obtain ⟨rfl, hrr⟩ := jcsChars_inj h
    exact ⟨rfl, hrr⟩
  · rename_i n m
    obtain ⟨rfl, hrr⟩ := toDigits_inj hr.noDigit hr'.noDigit h
    exact ⟨rfl, hrr⟩
  · rename_i vs ws
    simp only [JValue.emit, List.cons_append, List.append_assoc, List.cons.injEq,
      true_and] at h
    obtain ⟨rfl, hrr⟩ := arr vs ws rfl rfl h
    exact ⟨rfl, hrr⟩
  · rename_i fs gs
    simp only [JValue.emit, List.cons_append, List.append_assoc, List.cons.injEq,
      true_and] at h
    obtain ⟨rfl, hrr⟩ := obj fs gs rfl rfl h
    exact ⟨rfl, hrr⟩

theorem more_follows (vs : List JValue) (r : List Char) : Follows (JValue.emitMore vs ++ ']' :: r) := by
  cases vs <;> simp [JValue.emitMore] <;> exact follows_cons (by simp)

theorem moreFields_follows (fs : List (String × JValue)) (r : List Char) :
    Follows (JValue.emitMoreFields fs ++ '}' :: r) := by
  cases fs with
  | nil => exact follows_cons (by simp)
  | cons f fs => obtain ⟨k, v⟩ := f; exact follows_cons (by simp)

mutual
theorem emit_inj : ∀ (v w : JValue) (r r' : List Char), Follows r → Follows r' →
    v.emit ++ r = w.emit ++ r' → v = w ∧ r = r'
  | v, w, r, r', hr, hr', h =>
    emit_inj_aux hr hr' h
      (fun vs ws _hv _ h' => items_inj vs ws r r' h')
      (fun fs gs _hv _ h' => fields_inj fs gs r r' h')
  termination_by v => sizeOf v
  decreasing_by all_goals (simp_wf; subst_vars; simp)

theorem items_inj : ∀ (vs ws : List JValue) (r r' : List Char),
    JValue.emitItems vs ++ ']' :: r = JValue.emitItems ws ++ ']' :: r' → vs = ws ∧ r = r'
  | [], [], _, _, h => ⟨rfl, by simpa [JValue.emitItems] using h⟩
  | [], w :: _, _, _, h => by
    obtain ⟨t, ht⟩ := w.emit_cons
    simp [JValue.emitItems, ht] at h
    exact absurd h.1.symm w.firstChar_ne.1
  | v :: _, [], _, _, h => by
    obtain ⟨t, ht⟩ := v.emit_cons
    simp [JValue.emitItems, ht] at h
    exact absurd h.1 v.firstChar_ne.1
  | v :: vs, w :: ws, r, r', h => by
    simp only [JValue.emitItems, List.append_assoc] at h
    obtain ⟨rfl, h2⟩ := emit_inj v w _ _ (more_follows vs r) (more_follows ws r') h
    obtain ⟨rfl, hrr⟩ := more_inj vs ws r r' h2
    exact ⟨rfl, hrr⟩
  termination_by vs => sizeOf vs
  decreasing_by all_goals simp_wf; omega

theorem more_inj : ∀ (vs ws : List JValue) (r r' : List Char),
    JValue.emitMore vs ++ ']' :: r = JValue.emitMore ws ++ ']' :: r' → vs = ws ∧ r = r'
  | [], [], _, _, h => ⟨rfl, by simpa [JValue.emitMore] using h⟩
  | [], _ :: _, _, _, h => by simp [JValue.emitMore] at h
  | _ :: _, [], _, _, h => by simp [JValue.emitMore] at h
  | v :: vs, w :: ws, r, r', h => by
    simp only [JValue.emitMore, List.cons_append, List.append_assoc, List.cons.injEq, true_and] at h
    obtain ⟨rfl, h2⟩ := emit_inj v w _ _ (more_follows vs r) (more_follows ws r') h
    obtain ⟨rfl, hrr⟩ := more_inj vs ws r r' h2
    exact ⟨rfl, hrr⟩
  termination_by vs => sizeOf vs
  decreasing_by all_goals simp_wf; omega

theorem fields_inj : ∀ (fs gs : List (String × JValue)) (r r' : List Char),
    JValue.emitFields fs ++ '}' :: r = JValue.emitFields gs ++ '}' :: r' → fs = gs ∧ r = r'
  | [], [], _, _, h => ⟨rfl, by simpa [JValue.emitFields] using h⟩
  | [], (k, _) :: _, _, _, h => by simp [JValue.emitFields, jcsChars] at h
  | (k, _) :: _, [], _, _, h => by simp [JValue.emitFields, jcsChars] at h
  | (k, v) :: fs, (k', w) :: gs, r, r', h => by
    simp only [JValue.emitFields, List.append_assoc, List.cons_append] at h
    obtain ⟨rfl, h2⟩ := jcsChars_inj h
    simp only [List.cons.injEq, true_and] at h2
    obtain ⟨rfl, h3⟩ := emit_inj v w _ _ (moreFields_follows fs r) (moreFields_follows gs r') h2
    obtain ⟨rfl, hrr⟩ := moreFields_inj fs gs r r' h3
    exact ⟨rfl, hrr⟩
  termination_by fs => sizeOf fs
  decreasing_by all_goals simp_wf; omega

theorem moreFields_inj : ∀ (fs gs : List (String × JValue)) (r r' : List Char),
    JValue.emitMoreFields fs ++ '}' :: r = JValue.emitMoreFields gs ++ '}' :: r' → fs = gs ∧ r = r'
  | [], [], _, _, h => ⟨rfl, by simpa [JValue.emitMoreFields] using h⟩
  | [], (_, _) :: _, _, _, h => by simp [JValue.emitMoreFields] at h
  | (_, _) :: _, [], _, _, h => by simp [JValue.emitMoreFields] at h
  | (k, v) :: fs, (k', w) :: gs, r, r', h => by
    simp only [JValue.emitMoreFields, List.cons_append, List.append_assoc, List.cons.injEq, true_and] at h
    obtain ⟨rfl, h2⟩ := jcsChars_inj h
    simp only [List.cons.injEq, true_and] at h2
    obtain ⟨rfl, h3⟩ := emit_inj v w _ _ (moreFields_follows fs r) (moreFields_follows gs r') h2
    obtain ⟨rfl, hrr⟩ := moreFields_inj fs gs r r' h3
    exact ⟨rfl, hrr⟩
  termination_by fs => sizeOf fs
  decreasing_by all_goals simp_wf; omega
end

/-- A value's text determines the value. -/
theorem JValue.emit_inj {v w : JValue} (h : v.emit = w.emit) : v = w :=
  (Amqhora.emit_inj v w [] [] follows_nil follows_nil (by simpa using h)).1

/-- Two payloads with the same RFC 8785 text are the same value once the
fields of every object are sorted by key: a signature over the text is a
signature over the value. -/
theorem JValue.render_inj {v w : JValue} (h : v.render = w.render) : v.normal = w.normal := by
  apply JValue.emit_inj
  have := congrArg String.toList h
  simpa [JValue.render, String.toList_ofList] using this

end Amqhora
