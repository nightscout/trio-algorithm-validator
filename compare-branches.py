#!/usr/bin/env python3
"""Prove (or disprove) that two versions of the Trio oref algorithm agree.

Checks out each revision in ./Trio, rebuilds the CLI against it, replays the
corpus, and diffs the two output trees:

    ./compare-branches.py dev perf/oref-swift --limit 5
    ./compare-branches.py dev perf/oref-swift --input /path/to/corpus
    ./compare-branches.py 77135c16 dev --function meal --function iob

Because it switches branches in ./Trio, it refuses to start unless that
checkout is clean, and it puts the original branch back when it finishes --
including after a failure or a Ctrl-C.

Both runs pass --strip-nondeterministic, and the diff additionally ignores
whatever keys the output manifests declare nondeterministic, so a clean
result means the two algorithms agree on every record.

Exit codes: 0 equivalent, 1 mismatches (or per-record failures), 2 setup error.
"""
import argparse
import json
import shutil
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parent
TRIO = REPO / "Trio"
BINARY = REPO / ".build" / "release" / "oref-validator"


class SetupError(Exception):
    """Something about the environment or arguments makes the run impossible."""


def git(*args, check=True):
    result = subprocess.run(
        ["git", "-C", str(TRIO), *args], capture_output=True, text=True, check=False
    )
    if check and result.returncode != 0:
        raise SetupError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout.strip()


def current_ref():
    """The branch ./Trio is on, or its commit when the HEAD is detached."""
    branch = git("symbolic-ref", "--quiet", "--short", "HEAD", check=False)
    return branch or git("rev-parse", "HEAD")


def build_and_run(revision, tree, options):
    """Check out `revision`, rebuild, replay the corpus. Returns the exit code."""
    print(f"\n=== {revision}", flush=True)
    git("checkout", revision)
    commit = git("rev-parse", "--short", "HEAD")
    print(f"    {git('log', '--oneline', '-1', 'HEAD')}", flush=True)

    build = subprocess.run(["./build.sh"], cwd=REPO, capture_output=True, text=True, check=False)
    if build.returncode != 0:
        sys.stderr.write(build.stdout)
        sys.stderr.write(build.stderr)
        raise SetupError(f"build failed against {revision}")
    if not BINARY.is_file():
        raise SetupError(f"build produced no binary at {BINARY}")

    # Emptied unless resuming, so that what gets compared is what this
    # invocation produced. Leftovers from a run with a different --function,
    # --limit, or commit would otherwise read as agreement.
    if tree.exists() and not options.resume:
        shutil.rmtree(tree)
    tree.mkdir(parents=True, exist_ok=True)

    command = [
        str(BINARY),
        "run",
        "--input",
        str(options.input),
        "--output",
        str(tree),
        "--strip-nondeterministic",
    ]
    if options.limit is not None:
        command += ["--limit", str(options.limit)]
    if options.jobs is not None:
        command += ["--jobs", str(options.jobs)]
    for function in options.function:
        command += ["--function", function]
    if options.resume:
        command.append("--resume")
    if options.quiet:
        command.append("--quiet")

    result = subprocess.run(command, check=False)
    if result.returncode == 2:
        raise SetupError(f"oref-validator failed to run against {revision}")
    if commit not in load_manifest(tree).get("trio", {}).get("commit", commit):
        print(f"warning: manifest commit does not match {commit}", file=sys.stderr)
    return result.returncode


# --------------------------------------------------------------------------
# diffing the two trees
# --------------------------------------------------------------------------


def load_manifest(tree):
    path = tree / "manifest.json"
    if not path.is_file():
        return {}
    with path.open() as handle:
        return json.load(handle)


def ignored_keys(manifests):
    """Union of the nondeterministic keys the two runs declare."""
    envelope = set()
    per_function = defaultdict(set)
    for manifest in manifests:
        envelope.update(manifest.get("nondeterministicEnvelopeKeys", []))
        for function, keys in manifest.get("nondeterministicKeys", {}).items():
            per_function[function].update(keys)
    return envelope, per_function


def records(tree):
    return {
        path.relative_to(tree): path
        for path in tree.rglob("*.json")
        if path.name != "manifest.json"
    }


def canonical(envelope, envelope_keys, per_function):
    envelope = dict(envelope)
    for key in envelope_keys:
        envelope.pop(key, None)
    output = envelope.get("output")
    if isinstance(output, dict):
        output = dict(output)
        for key in per_function.get(envelope.get("function"), set()):
            output.pop(key, None)
        envelope["output"] = output
    return envelope


def differing_paths(left, right, prefix=""):
    """Dotted paths of the leaves where two decoded envelopes disagree."""
    if isinstance(left, dict) and isinstance(right, dict):
        for key in sorted(set(left) | set(right)):
            child = f"{prefix}.{key}" if prefix else key
            yield from differing_paths(left.get(key), right.get(key), child)
    elif isinstance(left, list) and isinstance(right, list):
        if len(left) != len(right):
            yield f"{prefix}[] (length {len(left)} vs {len(right)})"
        else:
            for index, (a, b) in enumerate(zip(left, right)):
                yield from differing_paths(a, b, f"{prefix}[{index}]")
    elif left != right:
        yield prefix or "<record>"


def value_at(envelope, dotted):
    """Best-effort lookup of a path produced by differing_paths."""
    if dotted.startswith("<") or not dotted:
        return envelope
    current = envelope
    for part in dotted.split("."):
        name, bracket, index = part.partition("[")
        if name and isinstance(current, dict):
            current = current.get(name)
        elif name:
            return None
        if bracket:
            index = index.rstrip("]")
            if index.isdigit() and isinstance(current, list):
                position = int(index)
                current = current[position] if position < len(current) else None
            else:
                return current
    return current


def compare(tree_a, tree_b):
    """Diff two output trees. Returns (mismatches, summary)."""
    manifest_a, manifest_b = load_manifest(tree_a), load_manifest(tree_b)
    envelope_keys, per_function = ignored_keys([manifest_a, manifest_b])

    files_a, files_b = records(tree_a), records(tree_b)
    shared = sorted(set(files_a) & set(files_b))

    identical = 0
    mismatches = []
    statuses = Counter()
    for relative in shared:
        raw_a = files_a[relative].read_bytes()
        raw_b = files_b[relative].read_bytes()
        if raw_a == raw_b:
            # The common case, and the cheap one: no parsing needed.
            identical += 1
            continue
        try:
            left, right = json.loads(raw_a), json.loads(raw_b)
        except json.JSONDecodeError as error:
            mismatches.append((relative, {"unparseable": str(error)}, {}))
            continue
        status_pair = (left.get("status"), right.get("status"))
        left = canonical(left, envelope_keys, per_function)
        right = canonical(right, envelope_keys, per_function)
        if left == right:
            identical += 1
        else:
            statuses[status_pair] += 1
            mismatches.append((relative, left, right))

    summary = {
        "trio_a": manifest_a.get("trio", {}),
        "trio_b": manifest_b.get("trio", {}),
        "counts_a": manifest_a.get("counts", {}).get("byFunction", {}),
        "counts_b": manifest_b.get("counts", {}).get("byFunction", {}),
        "shared": len(shared),
        "identical": identical,
        "only_a": sorted(str(path) for path in set(files_a) - set(files_b)),
        "only_b": sorted(str(path) for path in set(files_b) - set(files_a)),
        "statuses": statuses,
        "envelope_keys": sorted(envelope_keys),
        "output_keys": {function: sorted(keys) for function, keys in per_function.items()},
    }
    return mismatches, summary


def report(mismatches, summary, tree_a, tree_b, examples):
    print()
    print("=" * 72)
    print(f"A  {tree_a.name}  {summary['trio_a']}")
    print(f"B  {tree_b.name}  {summary['trio_b']}")
    print(
        f"ignoring envelope keys {summary['envelope_keys']}, "
        f"output keys {summary['output_keys']}"
    )
    print("-" * 72)
    print(
        f"records compared: {summary['shared']}   "
        f"identical: {summary['identical']}   differing: {len(mismatches)}"
    )
    if summary["only_a"]:
        print(f"only in A: {len(summary['only_a'])} (e.g. {summary['only_a'][:3]})")
    if summary["only_b"]:
        print(f"only in B: {len(summary['only_b'])} (e.g. {summary['only_b'][:3]})")
    for function in sorted(set(summary["counts_a"]) | set(summary["counts_b"])):
        left = summary["counts_a"].get(function, {})
        right = summary["counts_b"].get(function, {})
        if left != right:
            print(f"per-status counts differ for {function}: A={left} B={right}")

    if not mismatches:
        print("\nEQUIVALENT: every compared record matches.")
        return

    by_function = Counter(str(relative).split("/")[0] for relative, _, _ in mismatches)
    print(f"\nmismatches by input type: {dict(by_function)}")
    if summary["statuses"]:
        print(f"status pairs among mismatching records (A,B): {dict(summary['statuses'])}")

    keys = Counter()
    for _, left, right in mismatches:
        for path in differing_paths(left, right):
            keys[path] += 1
    print("\ndiffering keys (record count):")
    for path, count in keys.most_common(25):
        print(f"  {count:7d}  {path}")

    print(f"\nfirst {min(examples, len(mismatches))} example(s):")
    for relative, left, right in mismatches[:examples]:
        print(f"\n  {relative}")
        for path in list(differing_paths(left, right))[:8]:
            print(f"    {path}")
            print(f"      A: {json.dumps(value_at(left, path))[:160]}")
            print(f"      B: {json.dumps(value_at(right, path))[:160]}")


# --------------------------------------------------------------------------
# entry point
# --------------------------------------------------------------------------


def slugify(revision):
    return "".join(character if character.isalnum() else "-" for character in revision).strip("-")


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Compare two versions of the Trio oref algorithm over a corpus.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("revision_a", metavar="A", help="branch, tag or commit")
    parser.add_argument("revision_b", metavar="B", help="branch, tag or commit")
    parser.add_argument(
        "--limit", type=int, help="records per (function, timezone); omit for the whole corpus"
    )
    parser.add_argument(
        "--input",
        type=Path,
        default=REPO / "fixed_bug_inputs",
        help="corpus root (default: ./fixed_bug_inputs)",
    )
    parser.add_argument(
        "--output", type=Path, default=REPO / "output", help="output trees go here (default: ./output)"
    )
    parser.add_argument("--jobs", type=int, help="parallel workers per run")
    parser.add_argument(
        "--function",
        action="append",
        default=[],
        metavar="NAME",
        help="restrict to one input type; repeatable (iob, meal, autosens, determineBasal)",
    )
    parser.add_argument(
        "--resume", action="store_true", help="keep existing output trees and fill in the gaps"
    )
    parser.add_argument(
        "--examples", type=int, default=3, help="mismatching records to print in full"
    )
    parser.add_argument("--quiet", action="store_true", help="less chatter")
    return parser.parse_args(argv)


def main(argv):
    options = parse_args(argv)

    if not options.input.is_dir():
        raise SetupError(f"corpus not found: {options.input}")
    if not (TRIO / ".git").exists():
        raise SetupError(f"not a git checkout: {TRIO}")

    for revision in (options.revision_a, options.revision_b):
        if not git("rev-parse", "--verify", "--quiet", f"{revision}^{{commit}}", check=False):
            raise SetupError(f"not a revision in {TRIO}: {revision}")

    # Switching branches under uncommitted work would either fail halfway or
    # quietly mix that work into both sides of the comparison.
    dirty = git("status", "--porcelain")
    if dirty:
        raise SetupError(
            f"{TRIO} has uncommitted changes; commit or stash them first:\n{dirty}"
        )

    slug_a, slug_b = slugify(options.revision_a), slugify(options.revision_b)
    if slug_a == slug_b:
        # Running one revision against itself is a useful determinism check.
        slug_a, slug_b = f"{slug_a}-a", f"{slug_b}-b"
    tree_a, tree_b = options.output / slug_a, options.output / slug_b

    original = current_ref()
    failures = 0
    try:
        failures += 1 if build_and_run(options.revision_a, tree_a, options) else 0
        failures += 1 if build_and_run(options.revision_b, tree_b, options) else 0
    finally:
        restored = git("checkout", original, check=False)
        if current_ref() != original:
            print(
                f"warning: could not restore {TRIO} to {original}: {restored}", file=sys.stderr
            )

    mismatches, summary = compare(tree_a, tree_b)
    report(mismatches, summary, tree_a, tree_b, options.examples)

    if mismatches:
        detail = options.output / f"mismatches-{slug_a}-vs-{slug_b}.json"
        with detail.open("w") as handle:
            json.dump(
                [
                    {"record": str(relative), "a": left, "b": right}
                    for relative, left, right in mismatches
                ],
                handle,
                indent=2,
                sort_keys=True,
            )
        print(f"\nfull mismatch detail: {detail}")
    print(f"output trees: {tree_a}  {tree_b}")

    if mismatches or summary["only_a"] or summary["only_b"]:
        return 1
    return 1 if failures else 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except SetupError as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(2)
    except KeyboardInterrupt:
        print("\ninterrupted", file=sys.stderr)
        sys.exit(2)
