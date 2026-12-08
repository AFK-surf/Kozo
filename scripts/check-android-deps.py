#!/usr/bin/env python3
"""Check that android/invar/build.gradle.kts matches invar's fetch-android-compile-jars.py versions.

Runs in <0.05s with stdlib only so PR CI catches AndroidX/Media3/WebKit version drift immediately
instead of waiting for a release tag's Gradle build.
"""

import ast
import re
import sys
from pathlib import Path

IMPL_RE = re.compile(r'implementation\s*\(\s*"([^:"]+):([^:"]+):([^"]+)"\s*\)')
# Maven AAR artifact names that Gradle KMP resolves through their parent coordinates.
MAVEN_TO_GRADLE = {
    ("androidx.window", "window-core-android"): ("androidx.window", "window-core"),
}
# Pulled transitively by androidx.core / androidx.window in Gradle.
TRANSITIVE_IN_GRADLE = {
    ("androidx.annotation", "annotation-jvm"),
}


def parse_invar_artifacts(text: str) -> dict[tuple[str, str], str]:
    tree = ast.parse(text)
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id == "ARTIFACTS":
                    raw = ast.literal_eval(node.value)
                    out: dict[tuple[str, str], str] = {}
                    for entry in raw:
                        group, artifact, version = entry[0], entry[1], entry[2]
                        key = MAVEN_TO_GRADLE.get((group, artifact), (group, artifact))
                        out[key] = version
                    return out
    raise ValueError("ARTIFACTS tuple not found in fetch-android-compile-jars.py")


def strip_kotlin_comments(text: str) -> str:
    """Strip Kotlin // line comments and /* ... */ (nested) block comments while preserving string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == '"':
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                i += 1
                if c == '\\' and i < n:
                    out.append(text[i])
                    i += 1
                elif c == '"':
                    break
        elif ch == '/' and i + 1 < n and text[i + 1] == '/':
            i += 2
            while i < n and text[i] != '\n':
                i += 1
        elif ch == '/' and i + 1 < n and text[i + 1] == '*':
            depth = 1
            i += 2
            while i < n and depth > 0:
                if text[i] == '/' and i + 1 < n and text[i + 1] == '*':
                    depth += 1
                    i += 2
                elif text[i] == '*' and i + 1 < n and text[i + 1] == '/':
                    depth -= 1
                    i += 2
                else:
                    if text[i] == '\n':
                        out.append('\n')
                    i += 1
        else:
            out.append(ch)
            i += 1
    return ''.join(out)


def parse_gradle_deps(text: str) -> tuple[dict[tuple[str, str], str], list[str]]:
    cleaned = strip_kotlin_comments(text)
    out: dict[tuple[str, str], str] = {}
    errors: list[str] = []
    for m in IMPL_RE.finditer(cleaned):
        key = (m.group(1), m.group(2))
        ver = m.group(3)
        if key in out:
            errors.append(
                f"duplicate dependency {key[0]}:{key[1]} ({out[key]} and {ver}) in android/invar/build.gradle.kts"
            )
        else:
            out[key] = ver
    return out, errors


def check_texts(gradle_text: str, invar_text: str) -> list[str]:
    want = parse_invar_artifacts(invar_text)
    got, errors = parse_gradle_deps(gradle_text)
    for key, ver in sorted(want.items()):
        if key in TRANSITIVE_IN_GRADLE:
            continue
        if key not in got:
            errors.append(f"missing {key[0]}:{key[1]}:{ver} in android/invar/build.gradle.kts")
        elif got[key] != ver:
            errors.append(
                f"version mismatch for {key[0]}:{key[1]}: gradle has {got[key]}, invar requires {ver}"
            )
    for key, ver in sorted(got.items()):
        if key not in want:
            errors.append(f"unexpected {key[0]}:{key[1]}:{ver} not in invar fetch-android-compile-jars.py")
    return errors


def self_test() -> int:
    invar_sample = '''
ARTIFACTS = (
    ("androidx.core", "core", "1.16.0", "aar", "a", "b"),
    ("androidx.window", "window-core-android", "1.5.1", "aar", "a", "b"),
    ("androidx.annotation", "annotation-jvm", "1.9.1", "jar", "a", "b"),
    ("androidx.webkit", "webkit", "1.14.0", "aar", "a", "b"),
)
'''
    good_gradle = '''
dependencies {
    implementation("androidx.core:core:1.16.0")
    implementation("androidx.window:window-core:1.5.1")
    implementation("androidx.webkit:webkit:1.14.0")
}
'''
    assert check_texts(good_gradle, invar_sample) == [], "expected matching deps to pass"
    stale_gradle = good_gradle.replace("1.14.0", "1.12.1")
    errs = check_texts(stale_gradle, invar_sample)
    assert any("androidx.webkit:webkit" in e and "1.12.1" in e and "1.14.0" in e for e in errs), errs
    missing_gradle = '\n'.join(l for l in good_gradle.splitlines() if "webkit" not in l)
    errs2 = check_texts(missing_gradle, invar_sample)
    assert any("missing androidx.webkit:webkit:1.14.0" in e for e in errs2), errs2
    # Line-commented dependency must not satisfy required artifact.
    line_comment_gradle = good_gradle.replace(
        'implementation("androidx.webkit:webkit:1.14.0")',
        '// implementation("androidx.webkit:webkit:1.14.0")',
    )
    errs3 = check_texts(line_comment_gradle, invar_sample)
    assert any("missing androidx.webkit:webkit:1.14.0" in e for e in errs3), errs3
    # Block-commented dependency must not satisfy required artifact.
    block_comment_gradle = good_gradle.replace(
        'implementation("androidx.webkit:webkit:1.14.0")',
        '/* implementation("androidx.webkit:webkit:1.14.0") */',
    )
    errs4 = check_texts(block_comment_gradle, invar_sample)
    assert any("missing androidx.webkit:webkit:1.14.0" in e for e in errs4), errs4
    # Duplicate (group, artifact) declaration must be rejected instead of last-write-wins.
    dup_gradle = good_gradle.replace(
        'implementation("androidx.webkit:webkit:1.14.0")',
        'implementation("androidx.webkit:webkit:1.12.1")\n    implementation("androidx.webkit:webkit:1.14.0")',
    )
    errs5 = check_texts(dup_gradle, invar_sample)
    assert any("duplicate dependency androidx.webkit:webkit" in e for e in errs5), errs5
    # Inline block comment between `implementation` and `(` leaves whitespace; must still be matched & caught.
    spaced_dup_gradle = good_gradle.replace(
        'implementation("androidx.webkit:webkit:1.14.0")',
        'implementation("androidx.webkit:webkit:1.14.0")\n    implementation /* note */ ("androidx.webkit:webkit:1.15.0")',
    )
    errs6 = check_texts(spaced_dup_gradle, invar_sample)
    assert any("duplicate dependency androidx.webkit:webkit" in e for e in errs6), errs6
    print("check-android-deps self-test: ok")
    return 0


def main() -> int:
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        return self_test()
    if len(sys.argv) != 3:
        print("usage: check-android-deps.py <build.gradle.kts> <fetch-android-compile-jars.py>", file=sys.stderr)
        return 2
    gradle_path = Path(sys.argv[1])
    invar_path = Path(sys.argv[2])
    errors = check_texts(gradle_path.read_text(encoding="utf-8"), invar_path.read_text(encoding="utf-8"))
    if errors:
        for e in errors:
            print(f"android-deps: {e}", file=sys.stderr)
        return 1
    print("android-deps: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
