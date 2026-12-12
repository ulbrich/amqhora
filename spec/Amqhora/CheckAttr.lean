/-
Amqhora specification: the simp set `checks`, which unfolds an operation's
list of checks and its effect (`Check.lean`). It is declared in a file of its
own, as Lean requires before the attribute can be used.
-/
import Lean.Meta.Tactic.Simp.RegisterCommand

/-- The check lists and effects of the operations, which `op_cases` unfolds. -/
register_simp_attr checks

/-- The named effects of operations that others build on (`createNode.effect`,
`writeAs.effect`), which `op_cases` unfolds after the checks. -/
register_simp_attr effects
