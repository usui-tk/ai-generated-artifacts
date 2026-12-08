"""Check each complete suite against the pinned Bats TAP/JUnit formats."""

import argparse
import json
from pathlib import Path
import re
import sys
from xml.etree import ElementTree


SUITE = "builder-test-cli.bats"
EXPECTED_CASES = frozenset({
    "cli_help", "cli_version", "cli_guest_catalog", "cli_host_catalog",
    "cli_abort_no_apply", "cli_publish_no_apply", "cli_smoke_no_apply",
})
TAP_ROW = re.compile(r"(ok|not ok) ([1-9][0-9]*) ([a-z][a-z0-9_]*)(?: # (.*))?")
SUITE_NAME = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*-test-[a-z0-9]+(?:-[a-z0-9]+)*\.bats")
CASE_NAME = re.compile(r"test_[a-z0-9_]+")


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate Bats inventory key: {key!r}")
        result[key] = value
    return result


def regression_suites():
    path = Path(__file__).resolve().with_name("harness-catalog-regressions.json")
    catalog = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
    if catalog["schema"] != 2:
        raise ValueError("Unsupported Bats inventory schema")
    suites = catalog["suites"]
    for suite, entry in suites.items():
        if not SUITE_NAME.fullmatch(suite) or suite == SUITE or entry["tier"] not in {"harness-gate", "regression"}:
            raise ValueError(f"Invalid Bats regression suite: {suite!r}")
        cases = entry["cases"]
        if not isinstance(cases, list) or not cases:
            raise ValueError(f"Expected a nonempty list of Bats cases: {suite!r}")
        if any(not isinstance(case, str) or not CASE_NAME.fullmatch(case) for case in cases):
            raise ValueError(f"Invalid Bats case name in {suite!r}")
        if len(set(cases)) != len(cases):
            raise ValueError(f"Duplicate Bats case in {suite!r}")
    return suites


def register(cases, expected, name, state):
    if name not in expected or name in cases:
        raise ValueError(f"Unexpected or duplicate Bats case: {name!r}")
    cases[name] = state


def junit_cases(path, suite_name, expected):
    root = ElementTree.parse(path).getroot()
    if root.tag != "testsuites" or len(root) != 1:
        raise ValueError("Expected a single Bats JUnit suite")
    suite = root[0]
    if suite.tag != "testsuite" or suite.get("name") != suite_name:
        raise ValueError(f"Unexpected Bats JUnit suite: {suite.get('name')!r}")

    cases = {}
    for case in suite:
        if case.tag != "testcase" or case.get("classname") != suite_name:
            raise ValueError("Unexpected element or class in the Bats JUnit suite")
        name = case.get("name")
        tags = [child.tag for child in case]
        allowed_tags = {"system-out", "system-err", "failure", "error", "skipped"}
        if len(tags) != len(set(tags)) or set(tags) - allowed_tags or any(len(child) for child in case):
            raise ValueError(f"Unknown or duplicate JUnit result elements for {name!r}")
        outcomes = set(tags) & {"failure", "error", "skipped"}
        if len(outcomes) > 1:
            raise ValueError(f"Conflicting JUnit outcomes for {name!r}")
        register(cases, expected, name, next(iter(outcomes), "pass"))

    states = list(cases.values())
    totals = {"tests": len(states), "failures": states.count("failure"), "errors": states.count("error"),
              "skipped": states.count("skipped")}
    if any(suite.get(key) != str(value) for key, value in totals.items()):
        raise ValueError("Bats JUnit totals disagree with individual test outcomes")
    return cases


def tap_cases(path, expected, contract):
    lines = path.read_text(encoding="utf-8", errors="replace").split("\n")
    if not lines or lines[0] != f"1..{len(expected)}":
        raise ValueError(f"Bats TAP plan does not contain the complete {contract} contract")

    cases = {}
    for line in lines[1:]:
        if not line or line.startswith("# "):
            continue
        match = TAP_ROW.fullmatch(line)
        if not match or int(match[2]) != len(cases) + 1:
            raise ValueError(f"Unexpected Bats TAP result: {line!r}")
        directive = match[4] or ""
        state = "failure" if match[1] == "not ok" else "pass"
        if directive == "skip" or directive.startswith("skip "):
            if state != "pass":
                raise ValueError("A failed Bats TAP result cannot also be skipped")
            state = "skipped"
        register(cases, expected, match[3], state)
    return cases


def validate(directory, status, suite_name=SUITE):
    expected = EXPECTED_CASES if suite_name == SUITE else set(regression_suites()[suite_name]["cases"])
    contract = "CLI" if suite_name == SUITE else suite_name
    junit = junit_cases(directory / "report.xml", suite_name, expected)
    tap = tap_cases(directory / "report.tap", expected, contract)
    if set(junit) != expected or set(tap) != expected:
        raise ValueError(f"The Bats reports do not contain all expected {contract} cases")
    normalized = {name: "failure" if state == "error" else state for name, state in junit.items()}
    if tap != normalized:
        raise ValueError("TAP and JUnit disagree on Bats case outcomes")

    states = list(tap.values())
    failures = states.count("failure")
    if status != int(bool(failures)):
        raise ValueError(f"Bats exit status {status} disagrees with the reports ({failures} failed)")
    return states.count("pass"), failures, states.count("skipped")


def report_root(directory):
    project = Path(__file__).resolve().parents[1]
    checkout = project
    for parent in (project, *project.parents):
        git_dir = parent / ".git"
        if git_dir.is_file() or (git_dir / "HEAD").is_file():
            checkout = parent
            break
    directory = directory.resolve()
    if directory.is_relative_to(checkout):
        raise ValueError("Bats report directory must be outside the checkout")
    return directory


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    output = commands.add_parser("report-root")
    output.add_argument("directory", type=Path)
    verdict = commands.add_parser("validate")
    verdict.add_argument("directory", type=Path)
    verdict.add_argument("status", type=int)
    verdict.add_argument("--suite", default=SUITE)
    suites = commands.add_parser("suites")
    suites.add_argument("tier", choices=("harness-gate", "regression"))
    args = parser.parse_args()
    try:
        if args.command == "report-root":
            print(report_root(args.directory))
        elif args.command == "suites":
            names = [name for name, entry in regression_suites().items() if entry["tier"] == args.tier]
            if not names:
                raise ValueError(f"No Bats suites for {args.tier}")
            print(*names, sep="\n")
        else:
            print(*validate(args.directory, args.status, args.suite))
    except (OSError, ElementTree.ParseError, RuntimeError, ValueError, KeyError, TypeError, AttributeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
