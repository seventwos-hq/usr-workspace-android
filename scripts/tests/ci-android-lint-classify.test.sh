#!/usr/bin/env bash
# Regression tests for scripts/ci-android-lint.sh.
#
# The lint gate is the only thing between a PR and an unlinted merge, so every routing branch
# (build-wide, version catalog, non-source, unowned file, module attribution, app augmentation,
# module-without-lint refusal) and every fail-closed path (option-like BASE_REF, refspec-operator
# BASE_REF, BASE_SHA equal to HEAD) is asserted here against a throwaway git repo driven by a stub
# `gradlew`. Shell only: the CI image ships no python.
set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/ci-android-lint.sh"
[ -f "$SCRIPT" ] || { echo "FATAL: script not found at $SCRIPT"; exit 1; }

fails=0
passes=0
ok()  { passes=$((passes + 1)); }
bad() { fails=$((fails + 1)); echo "FAIL: $*"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
# Never pick up the surrounding checkout's hooks (its pre-commit enforces the real author identity).
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

# A repository shaped like the Android tree for the classifier: real build.gradle.kts files that
# carry the plugin ids it keys on, plus the modules that legitimately have no lint task.
make_repo() {
  local d="$WORK/repo"
  rm -rf "$d"; mkdir -p "$d"; cd "$d" || exit 1
  git init -q -b main .
  # A local bare remote so `git fetch origin` -- which the script requires -- actually works.
  rm -rf "$WORK/origin.git"; git init -q --bare "$WORK/origin.git"
  git remote add origin "$WORK/origin.git"
  mkdir -p modules/app modules/feature modules/annotations codegen tests/detekt-rules \
           libraries/rustsdk scripts
  printf 'include(":app")\n' > settings.gradle.kts
  printf 'id("io.element.android-compose-application")\n' > modules/app/build.gradle.kts
  printf 'id("io.element.android-compose-library")\n' > modules/feature/build.gradle.kts
  printf 'id("io.element.jvm-library")\n' > modules/annotations/build.gradle.kts
  printf 'alias(libs.plugins.kotlin.jvm)\n' > codegen/build.gradle.kts
  printf 'alias(libs.plugins.kotlin.jvm)\n' > tests/detekt-rules/build.gradle.kts
  printf 'configurations.maybeCreate("default")\n' > libraries/rustsdk/build.gradle.kts
  # The stub records the argv it was handed so task selection can be asserted exactly.
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" > "$STUB_OUT"\nexit "${STUB_EXIT:-0}"\n' > gradlew
  chmod +x gradlew
  git add -A && git commit -qm base
  # The base branch stays pinned at the seed commit: in the real world origin/<base> never advances
  # to the PR head, so the diff must always be measured against this commit.
  git push -q -f origin main
  git branch --set-upstream-to=origin/main main >/dev/null 2>&1
  git update-ref refs/heads/base-seed "$(git rev-parse HEAD)"
}

# exec_script <env...> -- runs the real script in the fixture repo, capturing exit/stdout/argv.
# exec_script [env assignments...] -- runs the real script in the fixture repo. STUB_EXIT may be
# overridden by a caller so the "gradle failed" path can be asserted too.
exec_script() {
  rm -f "$WORK/argv"
  ( cd "$WORK/repo" && STUB_OUT="$WORK/argv" STUB_EXIT="${CASE_STUB_EXIT:-0}" BASE_REF=main BASE_SHA="" \
      env "$@" bash "$SCRIPT" > "$WORK/out" 2>&1; echo "$?" > "$WORK/exit" )
}

# run_case <name> <expected-exit> <expected-stdout-regex> <expected-argv-regex|-> <changed paths...>
# Each case runs against the seed commit, so a case only ever sees the paths it changed itself.
run_case() {
  local name="$1" want_exit="$2" want_out="$3" want_task="$4"; shift 4
  local p
  ( cd "$WORK/repo" || exit 1
    git reset -q --hard base-seed
    for p in "$@"; do
      mkdir -p "$(dirname "$p")"
      # Never let a fixture overwrite the stub gradlew the script actually invokes.
      [ "$p" = "gradlew" ] && continue
      echo "x" > "$p"
    done
    git add -A >/dev/null 2>&1
    git commit -qm "$name*x" >/dev/null 2>&1 ) || true
  exec_script
  local got_exit out
  got_exit="$(cat "$WORK/exit")"; out="$(cat "$WORK/out")"
  [ "$got_exit" = "$want_exit" ] || { bad "$name: exit $got_exit, want $want_exit :: $out"; return; }
  grep -qE "$want_out" <<<"$out" || { bad "$name: stdout lacks /$want_out/ :: $out"; return; }
  if [ "$want_task" != "-" ]; then
    [ -f "$WORK/argv" ] || { bad "$name: gradlew never ran"; return; }
    grep -qF -- "$want_task" "$WORK/argv" || { bad "$name: argv [$(cat "$WORK/argv")] lacks [$want_task]"; return; }
  fi
  ok
}

# ------------------------------------------------------------- routing and module attribution
make_repo
run_case "non-source change is ignored"        0 'No lintable Android modules changed' '-' README.md docs/notes.txt
run_case "app manifest lints app"              0 'Gradle tasks:' ':app:lintGplayDebug' modules/app/src/main/AndroidManifest.xml
run_case "library source lints lib + app"      0 'Gradle tasks:' ':modules:feature:lintDebug' modules/feature/src/Foo.kt
grep -qF ':app:lintGplayDebug' "$WORK/argv" 2>/dev/null \
  && ok || bad "library source must also re-lint :app"
run_case "jvm-library module lints"            0 'Gradle tasks:' ':modules:annotations:lintDebug' modules/annotations/src/A.kt
run_case "codegen exempt (no lint task)"       0 'No lintable Android modules changed' '-' codegen/src/Gen.kt
run_case "detekt-rules exempt"                 0 'No lintable Android modules changed' '-' tests/detekt-rules/src/R.kt
run_case "AAR stub exempt"                     0 'No lintable Android modules changed' '-' libraries/rustsdk/matrix.kt

# ------------------------------------------------------------- build-wide escalation
run_case "root build script escalates"         0 'Build-wide change' ':app:lintGplayDebug' build.gradle.kts
run_case "version catalog escalates"           0 'Build-wide change' ':app:lintGplayDebug' gradle/libs.versions.toml
run_case "top-level catalog escalates"         0 'Build-wide change' ':app:lintGplayDebug' libs.versions.toml
# The wrapper is committed, so a change to it is expressed by editing it, not by adding a file.
( cd "$WORK/repo" && git reset -q --hard base-seed && printf '\n# bumped\n' >> gradlew \
    && git add -A && git commit -qm gradlew-bump ) >/dev/null 2>&1
exec_script
[ "$(cat "$WORK/exit")" = 0 ] && grep -q 'Build-wide change (gradlew)' "$WORK/out" \
  && grep -qF ':app:lintGplayDebug' "$WORK/argv" 2>/dev/null && ok \
  || bad "gradle wrapper must escalate app-wide :: $(cat "$WORK/out")"
run_case "plugins/ escalates"                  0 'Build-wide change' ':app:lintGplayDebug' plugins/src/P.kt
run_case "unowned source escalates"            0 '^Lintable file outside any module: running' ':app:lintGplayDebug' stray/Tool.kt

# ------------------------------------------------------------- unmapped module refuses to skip
( cd "$WORK/repo" && git reset -q --hard base-seed && mkdir -p newmod/src \
    && printf 'alias(libs.plugins.kotlin.jvm)\n' > newmod/build.gradle.kts \
    && echo x > newmod/src/N.kt && git add -A && git commit -qm newmod ) >/dev/null 2>&1
exec_script
[ "$(cat "$WORK/exit")" = 1 ] && grep -q 'has no lint task' "$WORK/out" \
  && ok || bad "unmapped module without lint must refuse :: $(cat "$WORK/out")"

# ------------------------------------------------------------- fail-closed base resolution
make_repo
( cd "$WORK/repo" && mkdir -p a && echo x > a/F.kt && git add -A && git commit -qm a ) >/dev/null 2>&1

exec_script BASE_REF='--upload-pack=evil'
[ "$(cat "$WORK/exit")" = 1 ] && grep -q 'invalid BASE_REF' "$WORK/out" \
  && ok || bad "option-like BASE_REF must be rejected :: $(cat "$WORK/out")"

exec_script BASE_REF='main..evil'
[ "$(cat "$WORK/exit")" = 1 ] && grep -q 'invalid BASE_REF' "$WORK/out" \
  && ok || bad "refspec-operator BASE_REF must be rejected :: $(cat "$WORK/out")"

# A base equal to HEAD would yield an empty diff and pass with lint never running: refuse it.
head_sha="$( cd "$WORK/repo" && git rev-parse HEAD )"
exec_script BASE_SHA="$head_sha"
[ "$(cat "$WORK/exit")" = 1 ] \
  && ok || bad "BASE_SHA==HEAD must not produce a zero-file pass :: $(cat "$WORK/out")"

# The supplied SHA must be the true merge-base, not merely some ancestor of the base branch.
# A commit made on top of the merge-base (a newer base tip) is an ancestor of origin/main but is
# not the merge-base, and accepting it is exactly how the diff can shrink.
( cd "$WORK/repo" && git checkout -q -b side HEAD && echo y > a/G.kt && git add -A \
    && git commit -qm side ) >/dev/null 2>&1
side_sha="$( cd "$WORK/repo" && git rev-parse side )"
exec_script BASE_SHA="$side_sha"
[ "$(cat "$WORK/exit")" = 1 ] && grep -q 'is not the merge-base' "$WORK/out" \
  && ok || bad "non-merge-base BASE_SHA must be rejected :: $(cat "$WORK/out")"

# A stale SHA from an unrelated history must be rejected too.
( cd "$WORK/repo" && git checkout -q --orphan orphan && git rm -rqf . && echo q > q.txt \
    && git add -A && git commit -qm orphan ) >/dev/null 2>&1
orph_sha="$( cd "$WORK/repo" && git rev-parse orphan )"
exec_script BASE_SHA="$orph_sha"
[ "$(cat "$WORK/exit")" = 1 ] && grep -qE 'is not the merge-base|not an ancestor|cannot determine merge-base' "$WORK/out" \
  && ok || bad "unrelated BASE_SHA must be rejected :: $(cat "$WORK/out")"

# ------------------------------------------------------------- glob safety
make_repo
( cd "$WORK/repo" && mkdir -p 'weird*dir/src' \
    && printf 'id("io.element.android-library")\n' > 'weird*dir/build.gradle.kts' \
    && echo x > 'weird*dir/src/W.kt' && git add -A && git commit -qm weird ) >/dev/null 2>&1
exec_script
argv="$(cat "$WORK/argv" 2>/dev/null || true)"
[ "$(cat "$WORK/exit")" = 0 ] && ok || bad "glob-named module must not abort (exit=$(cat "$WORK/exit") :: $(cat "$WORK/out"))"
grep -qF 'weird*dir:lintDebug' <<<"$argv" && ok || bad "glob-named module must reach gradle verbatim :: [$argv]"

# A path containing a glob metacharacter is a legal file name; with globbing disabled it must reach
# gradle verbatim rather than be expanded against the working tree.

make_repo
( cd "$WORK/repo" && git reset -q --hard base-seed && mkdir -p 'evil $(touch pwned)/src' \
    && printf 'id("io.element.android-library")\n' > 'evil $(touch pwned)/build.gradle.kts' \
    && echo x > 'evil $(touch pwned)/src/E.kt' && git add -A && git commit -qm evil ) >/dev/null 2>&1
exec_script
[ "$(cat "$WORK/exit")" = 1 ] && grep -q 'unsafe module path' "$WORK/out" \
  && ok || bad "shell-metacharacter module path must be refused :: $(cat "$WORK/out")"

# A failing lint must fail the job: the script must never swallow gradle's non-zero exit.
make_repo
( cd "$WORK/repo" && git reset -q --hard base-seed && mkdir -p modules/feature/src \
    && echo x > modules/feature/src/F.kt && git add -A && git commit -qm "lint-fails" ) >/dev/null 2>&1
CASE_STUB_EXIT=1 exec_script
[ "$(cat "$WORK/exit")" = 1 ] && ok \
  || bad "a failing gradle lint must propagate (exit=$(cat "$WORK/exit") :: $(cat "$WORK/out"))"
CASE_STUB_EXIT=0

echo "----"
echo "ci-android-lint tests: $passes passed, $fails failed"
[ "$fails" -eq 0 ] || exit 1
