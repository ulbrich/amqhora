/-
Amqhora specification: proofs that version strings are well formed.

`VFormInv` states that every version string is valid (numbers without
leading zeros, separated by dots: `validVersionString`), at most 255 bytes,
has an odd number of parts, and descends from the string of every version
with its parent's ID (`State.descendsFrom`).

The model splits version strings with the legacy `String.splitOn`, which
works on byte positions; `splitOn_dot` shows that splitting at `"."` is
splitting the list of characters (`List.splitOn`), so the parts of a new
string are those of its parent with the last number increased
(`parts_incrementLast`) or two numbers appended (`parts_branch`).
`toNat!_toString` reads a number back from its digits.

`descendsFrom` is transitive (`descL_trans`), so a version still descends
from the ancestor that pruning makes its parent (`survivingParent_desc`).
Writing checks the 255 bytes (`version.length`); `copy` gives `1`. Every
operation keeps the invariant (`op_vformInv`), so every container has it
(`reachable_versionStrings_wellFormed`).
-/
import Amqhora.ProofsVersionStrings
import Amqhora.ProofsParents

namespace Amqhora

/-! ### Strings as lists of characters -/


/-- Bytes of a list of characters. -/
def clen (l : List Char) : Nat := (l.map Char.utf8Size).sum

theorem clen_append (a b : List Char) : clen (a ++ b) = clen a + clen b := by
  simp [clen, List.sum_append]

theorem clen_cons (c : Char) (l : List Char) : clen (c :: l) = c.utf8Size + clen l := by
  simp [clen]

theorem clen_pos {l : List Char} (h : l ≠ []) : 0 < clen l := by
  cases l with
  | nil => exact absurd rfl h
  | cons c l => rw [clen_cons]; have := Char.utf8Size_pos c; omega

theorem utf8ByteSize_ofList : ∀ l : List Char, (String.ofList l).utf8ByteSize = clen l
  | [] => rfl
  | c :: l => by
    rw [← List.singleton_append, String.ofList_append, String.utf8ByteSize_append, ← String.singleton_eq_ofList,
      String.utf8ByteSize_singleton, utf8ByteSize_ofList l, List.singleton_append, clen_cons]

theorem utf8ByteSize_eq (s : String) : s.utf8ByteSize = clen s.toList := by
  conv => lhs; rw [← String.ofList_toList (s := s)]
  exact utf8ByteSize_ofList _

theorem getAux_at : ∀ (A : List Char) (c : Char) (R : List Char) (i : String.Pos.Raw),
    String.Pos.Raw.utf8GetAux (A ++ c :: R) i ⟨i.byteIdx + clen A⟩ = c
  | [], c, R, i => by simp [String.Pos.Raw.utf8GetAux, clen]
  | a :: A, c, R, i => by
    simp only [List.cons_append, String.Pos.Raw.utf8GetAux]
    have hne : i ≠ ⟨i.byteIdx + clen (a :: A)⟩ := by
      intro h
      have := congrArg String.Pos.Raw.byteIdx h
      have := clen_pos (l := a :: A) (by simp)
      simp at *; omega
    simp only [hne, ↓reduceIte]
    have := getAux_at A c R (i + a)
    rw [String.Pos.Raw.byteIdx_add_char] at this
    rw [clen_cons, ← Nat.add_assoc]
    exact this

theorem get_at (s : String) (A : List Char) (c : Char) (R : List Char) (h : s.toList = A ++ c :: R) :
    String.Pos.Raw.get s ⟨clen A⟩ = c := by
  simp only [String.Pos.Raw.get, h]
  have := getAux_at A c R 0
  simpa using this

theorem go₂_at : ∀ (C R : List Char) (j : String.Pos.Raw),
    String.Pos.Raw.extract.go₂ (C ++ R) j ⟨j.byteIdx + clen C⟩ = C
  | [], [], j => by simp [String.Pos.Raw.extract.go₂]
  | [], r :: R, j => by simp [String.Pos.Raw.extract.go₂, clen]
  | c :: C, R, j => by
    simp only [List.cons_append, String.Pos.Raw.extract.go₂]
    have hne : j ≠ ⟨j.byteIdx + clen (c :: C)⟩ := by
      intro h
      have := congrArg String.Pos.Raw.byteIdx h
      have := clen_pos (l := c :: C) (by simp)
      simp at *; omega
    simp only [hne, ↓reduceIte]
    have := go₂_at C R (j + c)
    rw [String.Pos.Raw.byteIdx_add_char] at this
    rw [clen_cons, ← Nat.add_assoc, this]

theorem go₁_at : ∀ (A L : List Char) (i e : String.Pos.Raw), L ≠ [] →
    String.Pos.Raw.extract.go₁ (A ++ L) i ⟨i.byteIdx + clen A⟩ e = String.Pos.Raw.extract.go₂ L ⟨i.byteIdx + clen A⟩ e
  | [], L, i, e, hL => by
    match L, hL with
    | l :: L, _ => simp [String.Pos.Raw.extract.go₁, clen]
  | a :: A, L, i, e, hL => by
    simp only [List.cons_append, String.Pos.Raw.extract.go₁]
    have hne : i ≠ ⟨i.byteIdx + clen (a :: A)⟩ := by
      intro h
      have := congrArg String.Pos.Raw.byteIdx h
      have := clen_pos (l := a :: A) (by simp)
      simp at *; omega
    simp only [hne, ↓reduceIte]
    have := go₁_at A L (i + a) e hL
    rw [String.Pos.Raw.byteIdx_add_char] at this
    rw [clen_cons, ← Nat.add_assoc]
    exact this

theorem extract_at (s : String) (A C R : List Char) (h : s.toList = A ++ C ++ R) :
    String.Pos.Raw.extract s ⟨clen A⟩ ⟨clen (A ++ C)⟩ = String.ofList C := by
  by_cases hC : C = []
  · subst hC; simp [String.Pos.Raw.extract]
  · have hp := clen_pos hC
    have hlt : ¬ (clen A ≥ clen (A ++ C)) := by rw [clen_append]; omega
    simp only [String.Pos.Raw.extract, hlt, ↓reduceIte]
    congr 1
    rw [h, List.append_assoc, show (⟨clen A⟩ : String.Pos.Raw) = ⟨(0 : String.Pos.Raw).byteIdx + clen A⟩ by simp,
      go₁_at A (C ++ R) 0 _ (by simp [hC])]
    have := go₂_at C R ⟨clen A⟩
    simpa [clen_append] using this

theorem dot_size : '.'.utf8Size = 1 := by decide

theorem dot_toList : ".".toList = ['.'] := by decide

theorem dot_get0 : String.Pos.Raw.get "." 0 = '.' := get_at "." [] '.' [] (by rw [dot_toList]; rfl)

theorem splitOnAux_dot (s : String) : ∀ (R C A : List Char) (r : List String),
    s.toList = A ++ C ++ R →
    String.splitOnAux s "." ⟨clen A⟩ ⟨clen (A ++ C)⟩ 0 r =
      r.reverse ++ (List.splitOnPPrepend (· == '.') R C.reverse).map String.ofList
  | [], C, A, r, h => by
    rw [String.splitOnAux]
    have hend : String.Pos.Raw.atEnd s ⟨clen (A ++ C)⟩ = true := by
      simp [String.Pos.Raw.atEnd, utf8ByteSize_eq, h]
    simp only [hend, ↓reduceIte, extract_at s A C [] h, List.reverse_cons, List.splitOnPPrepend_nil,
      List.reverse_reverse, List.map_cons, List.map_nil]
  | x :: R, C, A, r, h => by
    rw [String.splitOnAux]
    have hend : String.Pos.Raw.atEnd s ⟨clen (A ++ C)⟩ = false := by
      have := clen_pos (l := x :: R) (by simp)
      simp only [String.Pos.Raw.atEnd, utf8ByteSize_eq, h, clen_append, decide_eq_false_iff_not]
      omega
    have hx : String.Pos.Raw.get s ⟨clen (A ++ C)⟩ = x := get_at s (A ++ C) x R (by rw [h])
    have hnext : String.Pos.Raw.next s ⟨clen (A ++ C)⟩ = ⟨clen (A ++ C ++ [x])⟩ := by
      simp only [String.Pos.Raw.next, hx]
      simp [clen, String.Pos.Raw.ext_iff, String.Pos.Raw.byteIdx_add_char]; omega
    simp only [hend, Bool.false_eq_true, ↓reduceIte, hx, dot_get0]
    by_cases hd : x = '.'
    · subst hd
      have hj : String.Pos.Raw.next "." 0 = ⟨1⟩ := by
        simp only [String.Pos.Raw.next, dot_get0]; rfl
      have hje : String.Pos.Raw.atEnd "." ⟨1⟩ = true := by
        simp [String.Pos.Raw.atEnd, utf8ByteSize_eq, dot_toList, clen, dot_size]
      have hun : (⟨clen (A ++ C ++ ['.'])⟩ : String.Pos.Raw).unoffsetBy ⟨1⟩ = ⟨clen (A ++ C)⟩ := by
        simp [String.Pos.Raw.unoffsetBy, clen, dot_size]
      simp only [beq_self_eq_true, ↓reduceIte, hnext, hj, hje, hun, extract_at s A C ('.' :: R) h]
      have ih := splitOnAux_dot s R [] (A ++ C ++ ['.']) (String.ofList C :: r) (by rw [h]; simp)
      simp only [List.append_nil] at ih
      rw [ih, List.splitOnPPrepend_cons_pos (by simp)]
      simp
    · have hne : (x == '.') = false := by simpa using hd
      simp only [hne, Bool.false_eq_true, ↓reduceIte, String.Pos.Raw.unoffsetBy_zero, hnext]
      have ih := splitOnAux_dot s R (C ++ [x]) A r (by rw [h]; simp)
      rw [List.append_assoc, ih, List.splitOnPPrepend_cons_neg (p := fun c => c == '.') hne]
      simp

theorem splitOn_dot (s : String) : s.splitOn "." = (s.toList.splitOn '.').map String.ofList := by
  have h := splitOnAux_dot s s.toList [] [] [] (by simp)
  have h0 : (⟨clen []⟩ : String.Pos.Raw) = 0 := rfl
  have h1 : (⟨clen ([] ++ [])⟩ : String.Pos.Raw) = 0 := rfl
  rw [h0, h1] at h
  have hne : ("." == "") = false := by decide
  simp only [String.splitOn, hne, Bool.false_eq_true, ↓reduceIte, h]
  rfl



theorem forIn_const {β : Type} (x : β) (f : Char → β → _root_.Id (ForInStep β)) :
    ∀ (l : List Char) (init : β), l ≠ [] → (∀ c ∈ l, ∀ y, f c y = pure (ForInStep.yield x)) → forIn l init f = pure x
  | [], _, hl, _ => absurd rfl hl
  | [c], init, _, hf => by simp [hf c (by simp) init]
  | c :: d :: l, init, _, hf => by
    rw [List.forIn_cons, hf c (by simp) init]
    exact forIn_const x f (d :: l) x (by simp) fun c' hc' y => hf c' (List.mem_cons_of_mem _ hc') y

theorem foldl_congr' {α β : Type} {f g : α → β → α} : ∀ (l : List β) (init : α),
    (∀ c ∈ l, ∀ n, f n c = g n c) → l.foldl f init = l.foldl g init
  | [], _, _ => rfl
  | c :: l, init, h => by
    simp only [List.foldl_cons, h c (by simp) init]
    exact foldl_congr' l _ fun c' hc' n => h c' (List.mem_cons_of_mem _ hc') n

theorem toDigits_digit {m : Nat} {c : Char} (h : c ∈ Nat.toDigits 10 m) : c.isDigit = true :=
  Nat.isDigit_of_mem_toDigits (by decide) (by decide) h

theorem not_underscore {c : Char} (h : c.isDigit = true) : c ≠ '_' := by
  rintro rfl; revert h; decide

theorem isNat_toString (m : Nat) : (toString m).toSlice.isNat = true := by
  simp only [String.Slice.isNat, String.Slice.forIn_eq_forIn_toList, String.copy_toSlice,
    Nat.toString_eq_ofList_toDigits, String.toList_ofList]
  rw [forIn_const (none, true) _ _ _ Nat.toDigits_ne_nil]
  · rfl
  · intro c hc y
    simp [not_underscore (toDigits_digit hc), toDigits_digit hc]

theorem toNat!_toString (m : Nat) : (toString m).toNat! = m := by
  simp only [String.toNat!, String.Slice.toNat!, isNat_toString, ↓reduceIte, String.Slice.foldl_eq_foldl_toList,
    String.copy_toSlice]
  rw [Nat.toString_eq_ofList_toDigits, String.toList_ofList]
  conv => rhs; rw [← Nat.ofDigitChars_ten_toDigits (n := m)]
  rw [Nat.ofDigitChars_eq_foldl]
  refine foldl_congr' _ _ fun c hc n => ?_
  simp [not_underscore (toDigits_digit hc), Nat.mul_comm]


/-! ### The parts of a version string -/

/-- The parts of a version string, as the model splits it. -/
abbrev parts (v : String) : List String := v.splitOn "."

theorem parts_eq (v : String) : parts v = (v.toList.splitOn '.').map String.ofList := splitOn_dot v

theorem parts_ne_nil (v : String) : parts v ≠ [] := by
  rw [parts_eq]; simp [List.splitOn_ne_nil]

theorem dot_not_mem_splitOn : ∀ (l : List Char), ∀ t ∈ l.splitOn '.', '.' ∉ t
  | [] => by simp [List.splitOn_nil]
  | x :: l => by
    intro t ht
    rw [List.splitOn_cons_eq_ite_modifyHead] at ht
    by_cases hx : x = '.'
    · subst hx
      simp only [beq_self_eq_true, ↓reduceIte, List.mem_cons] at ht
      rcases ht with rfl | ht
      · simp
      · exact dot_not_mem_splitOn l t ht
    · have hne : (x == '.') = false := by simpa using hx
      simp only [hne, Bool.false_eq_true, ↓reduceIte] at ht
      cases hL : l.splitOn '.' with
      | nil => exact absurd hL (List.splitOn_ne_nil _ _)
      | cons h L =>
        rw [hL, List.modifyHead_cons, List.mem_cons] at ht
        rcases ht with rfl | ht
        · intro hm
          rcases List.mem_cons.1 hm with h' | h'
          · exact hx h'.symm
          · exact dot_not_mem_splitOn l h (by rw [hL]; simp) h'
        · exact dot_not_mem_splitOn l t (by rw [hL]; simp [ht])

theorem parts_noDot (v : String) : ∀ t ∈ parts v, '.' ∉ t.toList := by
  intro t ht
  rw [parts_eq] at ht
  obtain ⟨l, hl, rfl⟩ := List.mem_map.1 ht
  rw [String.toList_ofList]
  exact dot_not_mem_splitOn _ l hl

/-- Splitting what was joined with dots gives the parts back. -/
theorem parts_intercalate {L : List String} (hL : L ≠ []) (h : ∀ t ∈ L, '.' ∉ t.toList) :
    parts (".".intercalate L) = L := by
  rw [parts_eq, String.toList_intercalate, dot_toList, List.splitOn_intercalate]
  · simp only [List.map_map]
    conv => rhs; rw [← List.map_id L]
    exact List.map_congr_left fun t _ => String.ofList_toList
  · intro l hl
    obtain ⟨t, ht, rfl⟩ := List.mem_map.1 hl
    exact h t ht
  · simpa using hL

theorem intercalate_parts (v : String) : ".".intercalate (parts v) = v := by
  rw [← String.toList_inj, String.toList_intercalate, dot_toList, parts_eq, List.map_map]
  have : (String.toList ∘ String.ofList) = id := funext fun l => String.toList_ofList
  rw [this, List.map_id, List.intercalate_splitOn]

theorem incrementLast_eq (v : String) :
    incrementLast v = ".".intercalate ((parts v).dropLast ++ [toString ((parts v).getLast!.toNat! + 1)]) := rfl

theorem parts_incrementLast (v : String) :
    parts (incrementLast v) = (parts v).dropLast ++ [toString ((parts v).getLast!.toNat! + 1)] := by
  rw [incrementLast_eq]
  refine parts_intercalate (by simp) fun t ht => ?_
  rcases List.mem_append.1 ht with ht | ht
  · exact parts_noDot v t (List.dropLast_subset _ ht)
  · simp only [List.mem_singleton] at ht; subst ht; exact dot_not_mem_toString _

theorem branch_eq (v t : String) : v ++ "." ++ t ++ ".1" = ".".intercalate (parts v ++ [t, "1"]) := by
  rw [String.intercalate_append_of_ne_nil (parts_ne_nil v) (by simp), intercalate_parts,
    String.intercalate_cons_cons, String.intercalate_singleton]
  have : (".1" : String) = "." ++ "1" := by decide
  rw [this]
  simp only [String.append_assoc]

theorem one_noDot : '.' ∉ "1".toList := by decide

theorem parts_branch (v : String) (b : Nat) :
    parts (v ++ "." ++ toString b ++ ".1") = parts v ++ [toString b, "1"] := by
  rw [branch_eq]
  refine parts_intercalate (by simp) fun t ht => ?_
  rcases List.mem_append.1 ht with ht | ht
  · exact parts_noDot v t ht
  · simp only [List.mem_cons, List.not_mem_nil, or_false] at ht
    rcases ht with rfl | rfl
    · exact dot_not_mem_toString _
    · exact one_noDot

theorem parts_one : parts "1" = ["1"] := by
  have := parts_intercalate (L := ["1"]) (by simp) (by simp)
  rwa [String.intercalate_singleton] at this

/-! ### Valid parts -/

/-- A valid part: digits, not empty, no leading zero (`validVersionString`). -/
def okPart (part : String) : Bool :=
  !part.isEmpty && part.toList.all Char.isDigit && !part.startsWith "0"

theorem validVersionString_eq (v : String) : validVersionString v = (parts v).all okPart := rfl

theorem digitChar_ne_zero : ∀ k < 10, k ≠ 0 → Nat.digitChar k ≠ '0' := by decide

/-- A positive number's digits do not start with `0`. -/
theorem toDigits_head (m : Nat) (hm : 0 < m) : ∃ c t, Nat.toDigits 10 m = c :: t ∧ c ≠ '0' := by
  rw [Nat.toDigits_eq_ite (by decide)]
  split
  · exact ⟨_, [], rfl, digitChar_ne_zero m (by omega) (by omega)⟩
  · obtain ⟨c, t, h, hc⟩ := toDigits_head (m / 10) (by omega)
    exact ⟨c, t ++ [Nat.digitChar (m % 10)], by rw [h]; rfl, hc⟩
termination_by m
decreasing_by omega

theorem okPart_toString (m : Nat) (hm : 0 < m) : okPart (toString m) = true := by
  obtain ⟨c, t, h, hc⟩ := toDigits_head m hm
  simp only [okPart, Bool.and_eq_true, Bool.not_eq_true', List.all_eq_true]
  refine ⟨⟨?_, fun x hx => ?_⟩, ?_⟩
  · rw [Nat.toString_eq_ofList_toDigits, h]
    cases he : (String.ofList (c :: t)).isEmpty
    · rfl
    · have := String.isEmpty_iff.1 he
      have := congrArg String.toList this
      simp at this
  · rw [Nat.toString_eq_ofList_toDigits, String.toList_ofList] at hx
    exact toDigits_digit hx
  · cases hs : (toString m).startsWith "0"
    · rfl
    · obtain ⟨u, hu⟩ := String.startsWith_string_iff.1 hs
      rw [Nat.toString_eq_ofList_toDigits, h] at hu
      have h0 : "0".toList = ['0'] := by decide
      simp only [String.toList_ofList, h0, List.singleton_append, List.cons.injEq] at hu
      exact absurd hu.1.symm hc

theorem okPart_one : okPart "1" = true := okPart_toString 1 (by decide)

/-! ### Descending -/

/-- `State.descendsFrom` on the parts of both strings. -/
def descL (ps vs : List String) : Bool :=
  let k := ps.length - 1
  vs.take k == ps.take k && ps.length ≤ vs.length &&
    (if ps.length == vs.length then ps[k]!.toNat! < vs[k]!.toNat!
     else ps[k]!.toNat! ≤ vs[k]!.toNat!)

theorem descendsFrom_some (p v : String) : State.descendsFrom (some p) v = descL (parts p) (parts v) := rfl

theorem descL_iff {ps vs : List String} : descL ps vs = true ↔
    vs.take (ps.length - 1) = ps.take (ps.length - 1) ∧ ps.length ≤ vs.length ∧
      (ps.length = vs.length → ps[ps.length - 1]!.toNat! < vs[ps.length - 1]!.toNat!) ∧
      (ps.length ≠ vs.length → ps[ps.length - 1]!.toNat! ≤ vs[ps.length - 1]!.toNat!) := by
  simp only [descL, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq]
  by_cases h : ps.length = vs.length <;> simp [h, and_assoc]

theorem getElem!_of_take {a b : List String} {i j : Nat} (h : a.take j = b.take j) (hij : i < j) :
    a[i]! = b[i]! := by
  rw [List.getElem!_eq_getElem?_getD, List.getElem!_eq_getElem?_getD, ← List.getElem?_take_of_lt hij, h,
    List.getElem?_take_of_lt hij]

/-- Descending is transitive. -/
theorem descL_trans {a b c : List String} (ha : a ≠ []) (hab : descL a b = true) (hbc : descL b c = true) :
    descL a c = true := by
  rw [descL_iff] at *
  obtain ⟨t1, l1, s1, n1⟩ := hab
  obtain ⟨t2, l2, s2, n2⟩ := hbc
  have hpa : 0 < a.length := List.length_pos_iff.2 ha
  have hk : a.length - 1 ≤ b.length - 1 := by omega
  refine ⟨?_, by omega, fun he => ?_, fun he => ?_⟩
  · have e1 : (c.take (b.length - 1)).take (a.length - 1) = c.take (a.length - 1) := by
      rw [List.take_take, Nat.min_eq_left hk]
    have e2 : (b.take (b.length - 1)).take (a.length - 1) = b.take (a.length - 1) := by
      rw [List.take_take, Nat.min_eq_left hk]
    rw [← e1, t2, e2, t1]
  · have hab' : a.length = b.length := by omega
    have e : b.length - 1 = a.length - 1 := by omega
    have h1 := s1 hab'
    have h2 := s2 (by omega)
    rw [e] at h2
    omega
  · by_cases hab' : a.length = b.length
    · have h1 := s1 hab'
      have e : b.length - 1 = a.length - 1 := by omega
      by_cases hbc' : b.length = c.length
      · have h2 := s2 hbc'; rw [e] at h2; omega
      · have h2 := n2 hbc'; rw [e] at h2; omega
    · have h1 := n1 hab'
      have e : b[a.length - 1]! = c[a.length - 1]! := getElem!_of_take t2.symm (by omega)
      rw [e] at h1
      exact h1

/-- Increasing the last number descends. -/
theorem descL_increment (v : String) : descL (parts v) (parts (incrementLast v)) = true := by
  rw [parts_incrementLast, descL_iff]
  have hne := parts_ne_nil v
  have hpos : 0 < (parts v).length := List.length_pos_iff.2 hne
  have hdl : (parts v).dropLast.length = (parts v).length - 1 := List.length_dropLast
  have hlen : ((parts v).dropLast ++ [toString ((parts v).getLast!.toNat! + 1)]).length = (parts v).length := by
    simp only [List.length_append, hdl, List.length_singleton]; omega
  refine ⟨?_, by omega, fun _ => ?_, fun h => absurd hlen.symm h⟩
  · rw [List.take_append_of_le_length (by omega), List.take_of_length_le (by omega), List.dropLast_eq_take]
  · have e : (parts v).length - 1 = (parts v).dropLast.length := hdl.symm
    rw [List.getElem!_eq_getElem?_getD (l := _ ++ _), e, List.getElem?_concat_length, Option.getD_some,
      toNat!_toString, ← e, ← List.getLast!_eq_getElem!]
    omega

/-- Starting a branch descends. -/
theorem descL_branch (v : String) (b : Nat) : descL (parts v) (parts (v ++ "." ++ toString b ++ ".1")) = true := by
  rw [parts_branch, descL_iff]
  have hpos : 0 < (parts v).length := List.length_pos_iff.2 (parts_ne_nil v)
  refine ⟨List.take_append_of_le_length (by omega), by simp, fun h => by simp at h, fun _ => ?_⟩
  rw [List.getElem!_eq_getElem?_getD (l := _ ++ _), List.getElem?_append_left (by omega),
    ← List.getElem!_eq_getElem?_getD]
  exact Nat.le_refl _

/-! ### New version strings -/

/-- A well-formed version string: valid, at most 255 bytes, an odd number of
parts. -/
def VForm (v : String) : Prop :=
  validVersionString v = true ∧ v.utf8ByteSize ≤ maxVersionBytes ∧ (parts v).length % 2 = 1

theorem vform_one : VForm "1" := by
  refine ⟨?_, by decide, by rw [parts_one]; rfl⟩
  rw [validVersionString_eq, parts_one]
  simp [okPart_one]

theorem getD_pos {o : Option Nat} {d : Nat} (ho : ∀ b, o = some b → 0 < b) (hd : 0 < d) : 0 < o.getD d := by
  cases h : o with
  | none => exact hd
  | some b => exact ho b h

/-- A child's string increases its parent's last number or starts a branch
`p.b.1` with `b` at least 1. -/
theorem nextVersion_cases (s : State) (file : Id) (p : Version) :
    nextVersion s file (some p) = incrementLast p.version ∨
      ∃ b, 0 < b ∧ nextVersion s file (some p) = p.version ++ "." ++ toString b ++ ".1" := by
  simp only [nextVersion]
  split
  · exact .inl rfl
  · refine .inr ⟨_, getD_pos (fun b hb => ?_) (by omega), rfl⟩
    obtain ⟨a, -, rfl⟩ := List.mem_map.1 (List.mem_of_find?_eq_some hb)
    omega

theorem all_okPart_append {l m : List String} (hl : l.all okPart = true) (hm : m.all okPart = true) :
    (l ++ m).all okPart = true := by
  simp only [List.all_append, hl, hm, Bool.and_self]

/-- A child's string is valid, has an odd number of parts and descends from
its parent's. -/
theorem nextVersion_ok (s : State) (file : Id) (p : Version) (hv : validVersionString p.version = true)
    (ho : (parts p.version).length % 2 = 1) :
    validVersionString (nextVersion s file (some p)) = true ∧
      (parts (nextVersion s file (some p))).length % 2 = 1 ∧
      State.descendsFrom (some p.version) (nextVersion s file (some p)) = true := by
  rw [validVersionString_eq] at hv ⊢
  have hne := parts_ne_nil p.version
  have hpos : 0 < (parts p.version).length := List.length_pos_iff.2 hne
  rw [descendsFrom_some]
  rcases nextVersion_cases s file p with h | ⟨b, hb, h⟩ <;> rw [h]
  · refine ⟨?_, ?_, descL_increment _⟩
    · rw [parts_incrementLast]
      refine all_okPart_append ?_
        (by simp only [List.all_cons, List.all_nil, okPart_toString _ (Nat.succ_pos _), Bool.and_true])
      simp only [List.all_eq_true] at hv ⊢
      exact fun x hx => hv x (List.dropLast_subset _ hx)
    · rw [parts_incrementLast, List.length_append, List.length_dropLast, List.length_singleton]
      omega
  · refine ⟨?_, ?_, descL_branch _ _⟩
    · rw [parts_branch]
      exact all_okPart_append hv
        (by simp only [List.all_cons, List.all_nil, okPart_toString _ hb, okPart_one, Bool.and_true])
    · rw [parts_branch, List.length_append]
      simp only [List.length_cons, List.length_nil]
      omega

/-! ### The invariant -/

/-- Every version string is well formed and descends from the string of the
version with its parent's ID. -/
structure VFormInv (s : State) : Prop where
  form : ∀ v ∈ s.versions, VForm v.version
  desc : ∀ v ∈ s.versions, ∀ w ∈ s.versions, v.parent = some w.id →
    State.descendsFrom (some w.version) v.version = true

theorem VFormInv.map {s s' : State} (vi : VFormInv s) (g : Version → Version)
    (hg : ∀ v, (g v).id = v.id ∧ (g v).parent = v.parent ∧ (g v).version = v.version)
    (hvs : s'.versions = s.versions.map g) : VFormInv s' := by
  refine ⟨fun v' hv' => ?_, fun v' hv' w' hw' hp => ?_⟩
  · rw [hvs] at hv'
    obtain ⟨v, hv, rfl⟩ := List.mem_map.1 hv'
    rw [(hg v).2.2]; exact vi.form v hv
  · rw [hvs] at hv' hw'
    obtain ⟨v, hv, rfl⟩ := List.mem_map.1 hv'
    obtain ⟨w, hw, rfl⟩ := List.mem_map.1 hw'
    rw [(hg v).2.1, (hg w).1] at hp
    rw [(hg v).2.2, (hg w).2.2]
    exact vi.desc v hv w hw hp

theorem VFormInv.of_eq {s s' : State} (vi : VFormInv s) (hvs : s'.versions = s.versions) : VFormInv s' :=
  vi.map id (fun _ => ⟨rfl, rfl, rfl⟩) (by rw [hvs, List.map_id])

theorem VFormInv.removeNodes {s : State} (vi : VFormInv s) (ids : List Id) : VFormInv (s.removeNodes ids) := by
  refine ⟨fun v hv => vi.form v (List.mem_filter.1 hv).1, fun v hv w hw hp => ?_⟩
  exact vi.desc v (List.mem_filter.1 hv).1 w (List.mem_filter.1 hw).1 hp

/-- Pruning's walk ends at an ancestor, whose string every string below
descends from. -/
theorem survivingParent_desc {s : State} (vi : VFormInv s) (ids : List Id) (x : String) :
    ∀ (fuel : Nat) (p : Option Id),
      (∀ u ∈ s.versions, p = some u.id → State.descendsFrom (some u.version) x = true) →
      ∀ w ∈ s.versions, s.survivingParent ids fuel p = some w.id → State.descendsFrom (some w.version) x = true
  | 0, p, hb, w, hw, h => hb w hw h
  | _ + 1, none, _, _, _, h => by simp [State.survivingParent] at h
  | fuel + 1, some p, hb, w, hw, h => by
    simp only [State.survivingParent] at h
    split at h
    · cases hf : s.findVersion? p with
      | none => rw [hf, Option.bind_none, survivingParent_none] at h; cases h
      | some u =>
        rw [hf, Option.bind_some] at h
        have hu : u ∈ s.versions := List.mem_of_find?_eq_some hf
        have hid : u.id = p := by simpa using List.find?_some hf
        refine survivingParent_desc vi ids x fuel u.parent (fun u' hu' hp' => ?_) w hw h
        rw [descendsFrom_some] at *
        exact descL_trans (parts_ne_nil _) (vi.desc u hu u' hu' hp') (hb u hu (by rw [hid]))
    · exact hb w hw h

theorem VFormInv.removeVersions {s : State} (vi : VFormInv s) (ids : List Id) :
    VFormInv (s.removeVersions ids) := by
  have hmem : ∀ {v'}, v' ∈ (s.removeVersions ids).versions → ∃ v ∈ s.versions,
      v' = { v with parent := s.survivingParent ids s.versions.length v.parent } := by
    intro v' h
    simp only [State.removeVersions, List.mem_map, List.mem_filter] at h
    obtain ⟨v, ⟨hv, -⟩, rfl⟩ := h
    exact ⟨v, hv, rfl⟩
  refine ⟨fun v' hv' => ?_, fun v' hv' w' hw' hp => ?_⟩
  · obtain ⟨v, hv, rfl⟩ := hmem hv'
    exact vi.form v hv
  · obtain ⟨v, hv, rfl⟩ := hmem hv'
    obtain ⟨w, hw, rfl⟩ := hmem hw'
    exact survivingParent_desc vi ids v.version _ v.parent (vi.desc v hv) w hw hp

/-- Adding versions: an old version's parent is an old version (`ShapeInv`),
and IDs stay unique, so it keeps its parent's string; each new version is well
formed and descends from the version with its parent's ID. -/
theorem VFormInv.append {s s' : State} (vi : VFormInv s) (si : ShapeInv s) (extra : List Version)
    (hvs : s'.versions = s.versions ++ extra) (hids : (s'.versions.map (·.id)).Nodup)
    (hex : ∀ e ∈ extra, VForm e.version ∧ ∀ p, e.parent = some p →
      ∃ x ∈ s.versions, x.id = p ∧ State.descendsFrom (some x.version) e.version = true) :
    VFormInv s' := by
  obtain ⟨⟨r, hr⟩, -⟩ := si
  refine ⟨fun v hv => ?_, fun v hv w hw hp => ?_⟩
  · rw [hvs] at hv
    rcases List.mem_append.1 hv with hv | hv
    · exact vi.form v hv
    · exact (hex v hv).1
  · have hold : ∀ x ∈ s.versions, x.id = w.id → x = w := fun x hx e =>
      eq_of_key_eq (·.id) hids (by rw [hvs]; exact List.mem_append_left _ hx) hw e
    have hv' := hv
    rw [hvs] at hv'
    rcases List.mem_append.1 hv' with hv' | hv'
    · obtain ⟨x, hx, hxid, -, -⟩ := hr v hv' w.id hp
      rw [← hold x hx hxid]
      exact vi.desc v hv' x hx (by rw [hp, hxid])
    · obtain ⟨x, hx, hxid, hd⟩ := (hex v hv').2 w.id hp
      rw [← hold x hx hxid]
      exact hd

/-- A new version on top of the head, with a string of at most 255 bytes
(the check `version.length`). -/
theorem VFormInv.addVersion {s : State} (vi : VFormInv s) (vinv : VersionInv s) (si : ShapeInv s)
    {file vid : Id} {n : Node} (hn : s.find? file = some n) (hk : n.kind = .file) (hu : s.idUsed vid = false)
    (hb : s.idBuried vid = false) (blob : Blob) (mediaType : String) (comment createdBy : Option String)
    (now : Time)
    (hlen : (nextVersion s file (((s.find? file).bind (·.head)).bind s.findVersion?)).utf8ByteSize ≤
      maxVersionBytes) :
    VFormInv (Amqhora.addVersion file vid blob mediaType comment createdBy now s) := by
  refine vi.append si _ (addVersion_versions file vid blob mediaType comment createdBy now s)
    (vinv.addVersion hn hk hu hb blob mediaType comment createdBy now).versionIds ?_
  intro e he
  simp only [List.mem_singleton] at he
  subst he
  simp only
  have hnm := (find?_mem hn).1
  cases hp : ((s.find? file).bind (·.head)).bind s.findVersion? with
  | none =>
    refine ⟨vform_one, fun p hpar => ?_⟩
    rw [hn, Option.bind_some] at hpar
    obtain ⟨-, x, hx, hxid, -, -⟩ := vinv.heads n hnm p hpar
    rw [hn, Option.bind_some, hpar, ← hxid, Option.bind_some, vinv.findVersion hx] at hp
    cases hp
  | some w =>
    rw [hp] at hlen
    have hw : w ∈ s.versions := by
      obtain ⟨h0, -, hf⟩ := Option.bind_eq_some_iff.1 hp
      exact List.mem_of_find?_eq_some hf
    obtain ⟨hv, -, ho⟩ := vi.form w hw
    obtain ⟨h1, h2, h3⟩ := nextVersion_ok s file w hv ho
    refine ⟨⟨h1, hlen, h2⟩, fun p hpar => ⟨w, hw, ?_, h3⟩⟩
    rw [hpar] at hp
    have := List.find?_some hp
    simpa using this.symm

/-! ### Every operation, every container -/

/-- `write` passed `version.length`: the new string fits in 255 bytes. -/
theorem writeAs_length {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    (nextVersion s file (((s.find? file).bind (·.head)).bind s.findVersion?)).utf8ByteSize ≤ maxVersionBytes := by
  unfold writeAs at h
  have := (runChecks_ok_iff.1 h).1 (checkVersionLength file s) (by simp [writeAs.checks])
  simpa [checkVersionLength] using this

/-- `revert` passed `version.length`. -/
theorem revert_length {file version vid comment createdBy sealing now s s'}
    (h : revert file version vid comment createdBy sealing now s = .ok s') :
    (nextVersion s file (((s.find? file).bind (·.head)).bind s.findVersion?)).utf8ByteSize ≤ maxVersionBytes := by
  unfold revert at h
  have := (runChecks_ok_iff.1 h).1 (checkVersionLength file s) (by simp [revert.checks])
  simpa [checkVersionLength] using this

theorem rekey_vform {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    ∃ g : Version → Version, (∀ v, (g v).id = v.id ∧ (g v).parent = v.parent ∧ (g v).version = v.version) ∧
      s'.versions = s.versions.map g := by
  simp only [rekey] at h
  op_cases h
  all_goals (subst h; refine ⟨_, ?_, rfl⟩; intro v; exact ⟨rfl, rfl, rfl⟩)

/-- A copied file's version is `1`, without a parent. -/
theorem copiedVersion_one {s : State} {now : Time} {e : Node × Id × Option Id} {v : Version}
    (h : copiedVersion s now e = some v) : v.version = "1" ∧ v.parent = none := by
  unfold copiedVersion at h
  cases hx : e.2.2 with
  | none => rw [hx] at h; cases h
  | some x =>
    rw [hx] at h
    cases hw : e.1.head.bind s.findVersion? with
    | none => simp [hw] at h
    | some w =>
      simp only [hw, Option.bind_some, Option.map_some, Option.some.injEq] at h
      exact ⟨by rw [← h], by rw [← h]⟩

/-- Every operation keeps version strings well formed. `vinv'` is
`op_versionInv` for the new container: IDs stay unique. -/
theorem op_vformInv {op : Op} {s s' : State} (vinv : VersionInv s) (si : ShapeInv s) (vinv' : VersionInv s')
    (vi : VFormInv s) (h : op.apply s = .ok s') : VFormInv s' := by
  cases op
  case write =>
    have hlen := writeAs_length h
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h
    unfold prune
    exact (vi.addVersion vinv si hn hk hu hb blob _ _ _ _ hlen).removeVersions _
  case revert =>
    have hlen := revert_length h
    obtain ⟨n, blob, mt, hn, hk, hu, hb, rfl⟩ := revert_shape h
    unfold prune
    exact (vi.addVersion vinv si hn hk hu hb blob _ _ _ _ hlen).removeVersions _
  case createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have vinv1 := createNode_versions vinv h1
    have si1 : ShapeInv s1 := by obtain ⟨-, -, rfl⟩ := createNode_ok h1; exact si.of_eq rfl
    have vi1 : VFormInv s1 := by obtain ⟨-, -, rfl⟩ := createNode_ok h1; exact vi.of_eq rfl
    have hlen := writeAs_length h2
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h2
    unfold prune
    exact (vi1.addVersion vinv1 si1 hn hk hu hb blob _ _ _ _ hlen).removeVersions _
  case setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact vi
    · unfold prune
      exact (vi.of_eq (s' := s.modify file fun n => { n with keepCopies := value, changedAt := now })
        rfl).removeVersions _
  case purge => obtain ⟨-, rfl⟩ := purge_ok h; exact vi.removeNodes _
  case emptyTrash => rw [emptyTrash_eq h]; exact (vi.removeNodes _).removeVersions _
  case softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    refine vi.map _ ?_ rfl
    intro v; split <;> exact ⟨rfl, rfl, rfl⟩
  case restoreVersion =>
    rw [restoreVersion_shape h]
    refine vi.map _ ?_ rfl
    intro v; split <;> exact ⟨rfl, rfl, rfl⟩
  case rekey =>
    obtain ⟨g, hg, hv⟩ := rekey_vform h
    exact vi.map g hg hv
  case sealNode =>
    obtain ⟨-, hv, -⟩ := sealNode_shape h
    refine vi.map _ ?_ hv
    intro v; split <;> exact ⟨rfl, rfl, rfl⟩
  case copy =>
    obtain ⟨hvs, -, -⟩ := copy_rest h
    rw [copyVersions_eq] at hvs
    refine vi.append si _ hvs vinv'.versionIds fun e he => ?_
    obtain ⟨x, -, hx⟩ := List.mem_filterMap.1 he
    obtain ⟨h1, h2⟩ := copiedVersion_one hx
    refine ⟨h1 ▸ vform_one, fun p hp => ?_⟩
    rw [h2] at hp; cases hp
  all_goals exact vi.of_eq ((Op.frame h).versions (by untouched))

theorem empty_vformInv (now : Time) (chunkSize : Nat) : VFormInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty]⟩

end Amqhora
