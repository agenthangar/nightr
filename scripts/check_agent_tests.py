"""Require the selected regression tests to run and pass in CI."""
import sys
import xml.etree.ElementTree as ET


def require_tests(report, required):
    remaining = set(required)
    for case in ET.parse(report).iter("testcase"):
        name = case.get("name", "").removesuffix("()")
        if name not in required:
            continue
        if any(case.find(tag) is not None for tag in ("skipped", "failure", "error")):
            sys.exit(f"Required test did not pass: {name}")
        remaining.discard(name)
    if remaining:
        sys.exit(f"Missing required tests: {', '.join(sorted(remaining))}")


if __name__ == "__main__":
    require_tests(sys.argv[1], sys.argv[2:])
