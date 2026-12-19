#!/usr/bin/env python3
"""Verify app/src/main/baseline-prof.txt against the Kotlin sources.

Baseline Profile rules silently stop matching when a class is renamed or
moved, so this check runs in CI before every release assembly (wired as the
Gradle task `verifyBaselineProfile`, a dependency of assembleRelease).

It validates, for every rule:
  * human-readable profile format (class rule or flagged method rule),
  * no duplicates, file non-empty, core startup classes present,
  * every com.marina.marina class still exists in the sources
    (top-level/nested type, Kotlin file facade `XxxKt`, or a generated
    Hilt_/Room _Impl/Dagger _Factory class whose base class exists),
  * every method rule names a method declared in that class's source file
    (<init>/<clinit> excepted).

Library rules (androidx.*, kotlin.*, ...) are format-checked only; their
existence is the libraries' own contract and AGP/profgen drops unknowns.

Exit code 0 = profile matches sources, 1 = problems listed on stderr.
Stdlib only. See docs/baseline-profile.md for regeneration.
"""

import argparse
import re
import sys
from pathlib import Path

APP_PACKAGE_PREFIX = "com/marina/marina/"
REQUIRED_CLASSES = {
    "Lcom/marina/marina/MarinaApp;",
    "Lcom/marina/marina/MainActivity;",
}

CLASS_RULE = re.compile(r"^L(?P<name>[\w/$]+);$")
METHOD_RULE = re.compile(
    r"^(?P<flags>[HSP]+)L(?P<name>[\w/$]+);->(?P<method>[\w$<>]+)\([^)]*\)\S+$"
)
PACKAGE = re.compile(r"^package\s+([\w.]+)", re.MULTILINE)
TYPE_DECL = re.compile(
    r"^[ \t]*(?:(?:public|private|internal|protected|open|final|abstract|"
    r"sealed|data|enum|annotation|value|inner|lateinit)\s+)*"
    r"(?:class|object|interface)\s+([A-Za-z_]\w*)",
    re.MULTILINE,
)
TOP_LEVEL_FUN = re.compile(r"^(?:fun|val|var)\s", re.MULTILINE)


def build_source_index(src_dir: Path):
    """Return (classes, file_text_by_class).

    classes: set of JVM internal names, e.g. com/marina/marina/MainActivity,
    including nested types as Outer$Inner when declared in the same file and
    file facades as XxxKt for files with top-level functions/properties.
    """
    classes = set()
    text_by_class = {}
    for kt_file in sorted(src_dir.rglob("*.kt")):
        text = kt_file.read_text(encoding="utf-8", errors="replace")
        pkg_match = PACKAGE.search(text)
        if not pkg_match:
            continue
        pkg = pkg_match.group(1).replace(".", "/")
        declared = TYPE_DECL.findall(text)
        for name in declared:
            internal = f"{pkg}/{name}"
            classes.add(internal)
            text_by_class.setdefault(internal, text)
            # Nested types share the file; record Outer$Inner for every
            # other declared type so Screen$Login style rules resolve.
            for nested in declared:
                if nested != name:
                    classes.add(f"{internal}${nested}")
                    text_by_class.setdefault(f"{internal}${nested}", text)
        if TOP_LEVEL_FUN.search(text):
            facade = f"{pkg}/{kt_file.stem}Kt"
            classes.add(facade)
            text_by_class.setdefault(facade, text)
    return classes, text_by_class


def class_exists(internal: str, classes: set) -> bool:
    if internal in classes:
        return True
    # Generated classes whose names are a stable convention over a real
    # source class: Hilt_MarinaApp, AppDatabase_Impl, Foo_Factory.
    simple = internal.rsplit("/", 1)[-1]
    pkg = internal.rsplit("/", 1)[0] if "/" in internal else ""
    for prefix, suffix in (("Hilt_", ""), ("", "_Impl"), ("", "_Factory")):
        if prefix and simple.startswith(prefix):
            base = simple[len(prefix):]
        elif suffix and simple.endswith(suffix):
            base = simple[: -len(suffix)]
        else:
            continue
        if base and f"{pkg}/{base}" in classes:
            return True
    return False


def verify(profile_path: Path, src_dir: Path) -> list:
    errors = []
    if not profile_path.is_file():
        return [f"baseline profile not found: {profile_path}"]
    lines = [
        line.strip()
        for line in profile_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if not lines:
        return [f"baseline profile is empty: {profile_path}"]

    seen = set()
    for line in lines:
        if line in seen:
            errors.append(f"duplicate rule: {line}")
        seen.add(line)

    classes, text_by_class = build_source_index(src_dir)
    present_classes = set()

    for line in lines:
        class_match = CLASS_RULE.match(line)
        method_match = METHOD_RULE.match(line)
        if class_match:
            internal, method = class_match.group("name"), None
        elif method_match:
            internal = method_match.group("name")
            method = method_match.group("method")
        else:
            errors.append(f"malformed rule (not HRF class/method rule): {line}")
            continue

        present_classes.add(f"L{internal};")
        if not internal.startswith(APP_PACKAGE_PREFIX):
            continue  # library rule: format check only
        if not class_exists(internal, classes):
            errors.append(
                f"rule references missing/renamed app class: {line} "
                f"(no source type {internal}; regenerate or fix the rule)"
            )
            continue
        if method and method not in ("<init>", "<clinit>"):
            text = text_by_class.get(internal, "")
            if not re.search(rf"\bfun\s+{re.escape(method)}\s*\(", text):
                errors.append(
                    f"rule references missing/renamed method: {line} "
                    f"(no 'fun {method}(' in the class source)"
                )

    for required in sorted(REQUIRED_CLASSES):
        if required not in present_classes:
            errors.append(f"core startup class rule missing: {required}")
    return errors


def main(argv=None) -> int:
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--profile",
        type=Path,
        default=here.parent / "app/src/main/baseline-prof.txt",
    )
    parser.add_argument(
        "--src",
        type=Path,
        default=here.parent / "app/src/main/kotlin",
    )
    args = parser.parse_args(argv)

    errors = verify(args.profile, args.src)
    if errors:
        print("Baseline Profile verification FAILED:", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1
    count = len(
        [l for l in args.profile.read_text(encoding="utf-8").splitlines() if l.strip()]
    )
    print(f"Baseline Profile OK: {count} rules match the Kotlin sources.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
