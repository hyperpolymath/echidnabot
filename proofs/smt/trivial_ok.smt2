; SPDX-License-Identifier: MPL-2.0
; Dogfood fixture: trivial passing SMT proof, the identity schema of the
; Coq, Lean and Agda fixtures. The goal is negated, so "unsat" is the proof.
(set-logic QF_UF)
(declare-const p Bool)
(assert (not (=> p p)))
(check-sat)
