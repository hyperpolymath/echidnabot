#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# One leg of .github/workflows/echidnabot.yml: check every tracked proof file
# of one prover, and fail unless every one of them is a finished proof.
#
#   check-proof-leg.sh coq|lean|smt|agda   controls first, then the repo's files
#   check-proof-leg.sh inventory           refuse proof files that no leg checks
#
# An exit code of 0 from the prover is not enough. coqc accepts Admitted, lean
# accepts sorry, z3 exits 0 on "sat", and agda accepts a postulate. So each
# check also asks what the result rests on. Every run first checks planted good
# and bad proofs, so a checker that has stopped refusing fails before it
# reports on real files.
#
# Exit: 0 all proved; 1 a file failed, a control misbehaved, or no file was
# found; 2 usage; 127 the prover is missing.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Tracked files that must be REFUSED as unproved (docs/proof-debt.adoc). A
# listed file that is missing, or that passes, fails the leg.
negative_fixtures=(
    proofs/coq/admitted_stub.v
    proofs/lean/sorry_stub.lean
)

# Verdicts of the check_* functions.
readonly PROVED=0 REJECTED=1 UNPROVED=3
readonly limit=120 # seconds for one prover call

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

run() { timeout "$limit" "$@" 2>&1; }

# coqc must accept the file, then coqchk re-checks the compiled file and lists
# what it assumes. Admitted and Axiom both appear there.
check_coq() {
    local file=$1 dir mod out
    dir=$(mktemp -d -p "$work")
    mod=$(basename "$file" .v)
    cp -- "$file" "$dir/$mod.v"
    cd "$dir"
    run coqc -q -Q . Leg "$mod.v" || return "$REJECTED"
    out=$(run coqchk -silent -o -Q . Leg "Leg.$mod") || { printf '%s\n' "$out"; return "$REJECTED"; }
    printf '%s\n' "$out"
    local field
    for field in 'Axioms' 'Constants/Inductives relying on type-in-type' \
        'Constants/Inductives relying on unsafe (co)fixpoints' 'Inductives whose positivity is assumed'; do
        grep -qF "* $field: <none>" <<<"$out" || return "$UNPROVED"
    done
}

# lean must accept the file, then a separate file lists the axioms under every
# declaration in it. Only Lean's three standard axioms are allowed, so sorryAx,
# a declared axiom and native_decide are all refused.
check_lean() {
    local file=$1 dir out
    dir=$(mktemp -d -p "$work")
    cp -- "$file" "$dir/Leg.lean"
    cat >"$dir/Query.lean" <<'LEAN'
import Lean
import Leg
open Lean
run_cmd do
  let env ← getEnv
  let some idx := env.getModuleIdx? `Leg | throwError "module Leg not found"
  let std := [``propext, ``Classical.choice, ``Quot.sound]
  for (n, _) in env.constants.map₁.toList do
    if env.getModuleIdxFor? n == some idx then
      for a in ← collectAxioms n do
        unless std.contains a do logInfo m!"UNPROVED {n} rests on {a}"
  logInfo m!"QUERY-COMPLETE"
LEAN
    cd "$dir"
    out=$(run lean -o Leg.olean Leg.lean) || { printf '%s\n' "$out"; return "$REJECTED"; }
    printf '%s\n' "$out"
    # An anonymous example is not kept in the module, so the query below cannot
    # see it. The compiler's own warning is the only trace of a sorry there.
    if grep -qE 'declaration uses .?sorry' <<<"$out"; then return "$UNPROVED"; fi
    out=$(LEAN_PATH="$dir" run lean Query.lean) || { printf '%s\n' "$out"; return "$REJECTED"; }
    printf '%s\n' "$out"
    grep -q 'QUERY-COMPLETE$' <<<"$out" || return "$REJECTED"
    if grep -q 'UNPROVED ' <<<"$out"; then return "$UNPROVED"; fi
}

# A proof file here asserts the negated goal, so each (check-sat) must answer
# "unsat". Anything else printed, or a query with no answer, is not a proof.
check_smt() {
    local file=$1 out queries others
    out=$(run z3 -smt2 "$file") || { printf '%s\n' "$out"; return "$REJECTED"; }
    printf '%s\n' "$out"
    queries=$(sed 's/;.*//' "$file" | grep -oE '\(\s*check-sat(-assuming)?\b' | wc -l) || true
    others=$(grep -cvxF unsat <<<"$out") || true
    [[ "$others" == 0 ]] || return "$UNPROVED"
    [[ "$queries" -gt 0 && "$queries" == "$(wc -l <<<"$out")" ]] || return "$UNPROVED"
}

# --safe refuses postulates, holes and the unsafe pragmas. The include path is
# the file's own directory: without it agda rejects every file below the root.
check_agda() {
    local file=$1
    run agda --safe --no-libraries --no-default-libraries --ignore-interfaces \
        -i "$(dirname "$file")" "$file" || return "$REJECTED"
}

# plant NAME TEXT: write a control file and print its path.
plant() {
    local name=$1 text=$2
    mkdir -p "$work/controls"
    printf '%b' "$text" >"$work/controls/$name"
    printf '%s\n' "$work/controls/$name"
}

# control LEG FILE WANT: the leg must give exactly this verdict.
control() {
    local leg=$1 file=$2 want=$3 got=0 out
    out=$("check_$leg" "$file") || got=$?
    if [[ "$got" != "$want" ]]; then
        printf '%s\n' "$out"
        echo "::error::control $(basename "$file"): verdict $got, wanted $want. The $leg leg cannot be trusted; no proof was checked."
        exit 1
    fi
    echo "control $(basename "$file"): verdict $got, as wanted"
}

controls() {
    local leg=$1
    case $leg in
    coq)
        control coq "$(plant good.v 'Theorem t : True.\nProof. exact I. Qed.\n')" $PROVED
        control coq "$(plant wrong.v 'Theorem t : False.\nProof. exact I. Qed.\n')" $REJECTED
        control coq "$(plant admitted.v 'Theorem t : False.\nAdmitted.\n')" $UNPROVED
        control coq "$(plant axiom.v 'Axiom t : False.\n')" $UNPROVED
        ;;
    lean)
        control lean "$(plant good.lean 'theorem t : True := trivial\n')" $PROVED
        control lean "$(plant wrong.lean 'theorem t : False := trivial\n')" $REJECTED
        control lean "$(plant sorry.lean 'theorem t : False := sorry\n')" $UNPROVED
        control lean "$(plant example.lean 'example : False := sorry\n')" $UNPROVED
        control lean "$(plant axiom.lean 'axiom a : False\ntheorem t : False := a\n')" $UNPROVED
        ;;
    smt)
        control smt "$(plant good.smt2 '(declare-const p Bool)\n(assert (not (=> p p)))\n(check-sat)\n')" $PROVED
        control smt "$(plant error.smt2 '(assert q)\n(check-sat)\n')" $REJECTED
        control smt "$(plant sat.smt2 '(declare-const p Bool)\n(assert (not p))\n(check-sat)\n')" $UNPROVED
        control smt "$(plant noquery.smt2 '; (check-sat)\n(echo "unsat")\n')" $UNPROVED
        ;;
    agda)
        control agda "$(plant Good.agda 'module Good where\ndata T : Set where\n  t : T\nx : T\nx = t\n')" $PROVED
        control agda "$(plant Wrong.agda 'module Wrong where\ndata F : Set where\ndata T : Set where\n  t : T\nx : F\nx = t\n')" $REJECTED
        control agda "$(plant Hole.agda 'module Hole where\ndata F : Set where\nx : F\nx = ?\n')" $REJECTED
        control agda "$(plant Postulate.agda 'module Postulate where\ndata F : Set where\npostulate x : F\n')" $REJECTED
        ;;
    *)
        echo "::error::the $leg leg has no controls; no proof was checked."
        exit 1
        ;;
    esac
}

is_negative() {
    local file=$1 f
    for f in "${negative_fixtures[@]}"; do [[ "$f" == "$file" ]] && return 0; done
    return 1
}

check_leg() {
    local leg=$1 file got out checked=0 failed=0 f tool
    local -a tools patterns files
    case $leg in
    coq) tools=(coqc coqchk) patterns=('*.v') ;;
    lean) tools=(lean) patterns=('*.lean') ;;
    smt) tools=(z3) patterns=('*.smt2') ;;
    agda) tools=(agda) patterns=('*.agda' '*.lagda' '*.lagda.*') ;;
    *)
        echo "::error::unknown leg $leg"
        exit 2
        ;;
    esac
    for tool in "${tools[@]}"; do
        command -v "$tool" >/dev/null || {
            echo "::error::$tool is not installed; no $leg proof was checked."
            exit 127
        }
    done
    "${tools[0]}" --version | head -n 1

    controls "$leg"

    git ls-files -z -- "${patterns[@]}" >"$work/files"
    mapfile -d '' -t files <"$work/files"
    for f in "${negative_fixtures[@]}"; do
        case $leg:$f in coq:*.v | lean:*.lean) ;; *) continue ;; esac
        [[ -f "$f" ]] || { echo "::error::negative fixture $f is missing"; failed=$((failed + 1)); }
    done
    for file in "${files[@]}"; do
        echo "::group::$file"
        got=0
        # In a subshell: the checks change directory.
        out=$("check_$leg" "$PWD/$file") || got=$?
        printf '%s\n' "$out"
        echo "::endgroup::"
        if is_negative "$file"; then
            if [[ "$got" == "$UNPROVED" ]]; then
                echo "refused, as wanted: $file"
            else
                echo "::error file=$file::negative fixture: verdict $got, wanted $UNPROVED (unproved)"
                failed=$((failed + 1))
            fi
            continue
        fi
        checked=$((checked + 1))
        case $got in
        "$PROVED") echo "proved: $file" ;;
        "$UNPROVED")
            echo "::error file=$file::not proved: the prover accepts the file, but it rests on an unproved assumption or gives no proof"
            failed=$((failed + 1))
            ;;
        *)
            echo "::error file=$file::proof rejected by the $leg check"
            failed=$((failed + 1))
            ;;
        esac
    done

    if [[ "$checked" == 0 ]]; then
        echo "::error::no $leg proof file was found, so nothing was checked."
        exit 1
    fi
    echo "$leg: $checked checked, $failed failed"
    [[ "$failed" == 0 ]]
}

# Proof files in a language that triggers the workflow but has no leg.
inventory() {
    local -a files
    git ls-files -z -- '*.thy' '*.mm' >"$work/files"
    mapfile -d '' -t files <"$work/files"
    local f
    for f in "${files[@]}"; do
        echo "::error file=$f::no leg checks this file type (Isabelle and Metamath are not wired)"
    done
    [[ "${#files[@]}" == 0 ]] || exit 1
    echo "inventory: no Isabelle or Metamath file goes unchecked"
}

case ${1:-} in
coq | lean | smt | agda) check_leg "$1" ;;
inventory) inventory ;;
*)
    echo "usage: $0 coq|lean|smt|agda|inventory" >&2
    exit 2
    ;;
esac
