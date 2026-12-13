#!/usr/bin/env bash
# Lint only modules touched by the PR; retain the app-wide lint for build-wide changes.
set -euo pipefail
BASE_SHA="${BASE_SHA:-}"
BASE_REF="${BASE_REF:-main}"
# Word-splitting of the *task* list is never wanted: a module path derived from a PR-controlled
# file name may contain glob metacharacters, and pathname expansion would substitute a working-tree
# match for the module path. Globbing is off for the whole script; splitting stays intact.
set -f
GRADLE_ARGS="${GRADLE_ARGS:---no-daemon --max-workers=2 --stacktrace --console=plain}"
# Lint reports must never be restored from the build cache: a report cached from another commit
# would report success without re-running lint. `-Pandroid.lint.useBuildCache=false` neutralises
# the `--build-cache` the workflow passes in GRADLE_ARGS — the flag is deliberately left on for
# lint's upstream dependency/model tasks, which are safe to reuse.
LINT_ARGS="${GRADLE_ARGS} -Pandroid.lint.useBuildCache=false "
LINT_ARGS="${LINT_ARGS}-Dorg.gradle.jvmargs=-Xmx2g -XX:MaxMetaspaceSize=1024m -XX:+UseSerialGC"

# `BASE_REF` reaches `git fetch` as a refspec, so it must not be able to look like an option or a
# refspec operator. Reject anything outside the conservative ref-name alphabet (and a leading "-").
case "$BASE_REF" in
  -*|*..*|*[!A-Za-z0-9._/-]*)
    echo "::error::invalid BASE_REF: $BASE_REF"
    exit 1
    ;;
esac

valid_commit() { [ -n "$1" ] && git cat-file -e -- "$1^{commit}" 2>/dev/null; }
fail() { echo "::error::$1"; exit 1; }

# Fetch the base branch in full. A shallow fetch can make `git merge-base` fail or return a base
# that is not an ancestor of HEAD, which would under-report changed files and silently skip lint.
# The fetch must never be allowed to fail quietly: a stale cached `origin/<base>` would otherwise
# pass the ancestor check while pointing at an old commit.
fetch_base() {
  git fetch --no-tags origin "+refs/heads/${BASE_REF}:refs/remotes/origin/${BASE_REF}" \
    || fail "cannot fetch base ref ${BASE_REF}"
  valid_commit "refs/remotes/origin/${BASE_REF}" || fail "fetched base ${BASE_REF} is not a commit"
}

# The base is only trustworthy when it is the true merge-base of HEAD and the base branch. Any
# ancestor of HEAD also passes `--is-ancestor`, including this PR's own head commit, which makes
# `git diff BASE_SHA..HEAD` empty and silently turns the gate off. So: always resolve the base from
# the fetched branch, and accept a caller-supplied BASE_SHA only when it is exactly that commit.
resolve_base() {
  fetch_base
  true_base="$(git merge-base HEAD -- "refs/remotes/origin/${BASE_REF}" 2>/dev/null || true)"
  valid_commit "$true_base" || fail "cannot determine merge-base with origin/${BASE_REF}"
  if [ -n "$BASE_SHA" ] && [ "$BASE_SHA" != "$true_base" ]; then
    fail "BASE_SHA ${BASE_SHA} is not the merge-base ${true_base} of HEAD and origin/${BASE_REF}"
  fi
  BASE_SHA="$true_base"
  git merge-base --is-ancestor -- "$BASE_SHA" HEAD 2>/dev/null \
    || fail "base ${BASE_SHA} is not an ancestor of HEAD"
}

# Pure classifier for one changed path -> "<kind> <module|->". Kept side-effect free and shell-only
# (no python on the CI image) so `scripts/tests/ci-android-lint-classify.test.sh` can assert every
# branch against a fixture list instead of exercising them only on a live CI run.
#   kind: build-wide | catalog | ignore | unowned | module
classify_path() {
  local f="$1" d
  case "$f" in
    build.gradle.kts|settings.gradle.kts|gradle.properties|\
    gradle/*|buildSrc/*|plugins/*|gradlew|gradlew.bat|config/*)
      echo "build-wide -"; return 0;;
  esac
  case "$f" in
    */libs.versions.toml|libs.versions.toml)
      echo "catalog -"; return 0;;
  esac
  case "$f" in
    *.kt|*.kts|*.java|*.xml) ;;
    *) echo "ignore -"; return 0;;
  esac
  d="$(dirname "$f")"
  while [ "$d" != "." ] && [ ! -f "$d/build.gradle.kts" ]; do d="$(dirname "$d")"; done
  if [ "$d" = "." ]; then echo "unowned -"; return 0; fi
  # The module path becomes an unquoted word in the Gradle argv, so a name with whitespace or shell
  # metacharacters would split into extra arguments (extra tasks, `-P`/`--init-script` flags) and
  # could weaken the gate. `*?[]` are harmless here because globbing is disabled above, and they are
  # legal file-name characters; everything that survives word splitting is rejected.
  case "$d" in
    *[!A-Za-z0-9._/*?@+=,-]*) echo "unsafe $d"; return 0;;
  esac
  echo "module $d"
}

# Every module that can run `:module:lintDebug` applies one of these ids, and every id that grants
# the lint task is matched here:
#   io.element.jvm-library        -> applies com.android.lint directly (pure-JVM modules)
#   io.element.android-library    -> applies com.android.library
#   io.element.android-compose-*  -> apply com.android.library / com.android.application
# plus modules applying the com.android.* ids directly. A module reaching lint through a new
# convention plugin must be added here; the fallback below keeps a miss from turning into a
# silent skip.
LINT_TASK_FILTER='io\.element\.(android[.-]|jvm-library)|com\.android\.(library|application)'
# Modules that legitimately have no lint task at all: plain `kotlin.jvm` libraries and AAR artifact
# stubs with no source. A change in one of these cannot be linted, so it must not be reported as a
# skip of real lint either — but any *other* module without lint is a real gate hole, not this.
NO_LINT_MODULES=" codegen libraries/rustsdk libraries/textcomposer/lib plugins tests/detekt-rules "

lint_task_for() { # <module> -> prints ":path:task" or nothing when the module has no lint task
  local m="$1"
  case "$NO_LINT_MODULES" in *" $m "*) return 0;; esac
  if [ "$m" = "app" ]; then
    printf '%s' ':app:lintGplayDebug'
  elif grep -qE "$LINT_TASK_FILTER" "$m/build.gradle.kts"; then
    printf ':%s:lintDebug' "$(printf '%s' "$m" | tr / :)"
  fi
}

app_wide() { # <reason>
  echo "$1: running :app:lintGplayDebug"
  # shellcheck disable=SC2086
  ./gradlew :app:lintGplayDebug $LINT_ARGS
  exit 0
}

resolve_base

# Deleted paths cannot own a module: a removed build.gradle.kts would attribute its siblings'
# sources to the parent and schedule a task that does not exist.
changed="$(git diff --name-only --diff-filter=d "$BASE_SHA" HEAD)"
echo "Changed files: $(printf '%s\n' "$changed" | grep -c . || true)"

# POSIX `local` so the loop body can run in the current shell without clobbering the accumulators.
classify_batch() {
  local f kind mod
  modules=""
  unowned=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    read -r kind mod <<<"$(classify_path "$f")"
    case "$kind" in
      build-wide|catalog) app_wide "Build-wide change ($f)";;
      unowned) unowned=1;;
      unsafe) fail "unsafe module path for ${f}: only [A-Za-z0-9._/-] is allowed";;
      module) case " $modules " in *" $mod "*) ;; *) modules="$modules $mod";; esac;;
    esac
  done <<<"$changed"
}
classify_batch

# A lintable file that no module owns (top-level scripts, tooling) cannot be attributed to a
# module. Treat that as build-wide rather than exiting 0 with an empty task list, which is how a
# relevant change could otherwise pass silently.
if [ "$unowned" = "1" ]; then
  app_wide "Lintable file outside any module"
fi

# A module without a lint task must never be skipped silently — that is how a relevant change could
# pass a gate that used to be app-wide. Only the known-no-lint modules above are exempt.
for m in $modules; do
  case "$NO_LINT_MODULES" in *" $m "*) continue;; esac
  [ -n "$(lint_task_for "$m")" ] \
    || fail "module ${m} has no lint task and is not in NO_LINT_MODULES; refusing to skip lint"
done

tasks=""
seen_app=0
check_app=0
for m in $modules; do
  t="$(lint_task_for "$m")"
  [ -n "$t" ] || continue
  case "$t" in
    :app:lintGplayDebug) seen_app=1;;
    # Lint is NOT module-isolated: :app consumes every library's resources, strings and manifest,
    # and tools/lint/lint.xml rules (UnusedResources, MissingTranslation, DataExtractionRules) only
    # fire in the consuming module. Re-check :app alongside any library lint so an app-level
    # regression introduced by a library change still fails.
    *) check_app=1;;
  esac
  case " $tasks " in *" $t "*) ;; *) tasks="$tasks $t";; esac
done
if [ "$check_app" = "1" ] && [ "$seen_app" = "0" ]; then
  tasks="$tasks :app:lintGplayDebug"
fi
if [ -z "$tasks" ]; then
  echo "No lintable Android modules changed (success)."
  exit 0
fi
echo "Gradle tasks:$tasks"
# One invocation shares configuration/dependency work across all touched modules. Build-cache reuse
# is disabled for lint reports: a cached report from another commit would report success without
# re-running lint, which defeats the gate this narrowing exists to preserve.
# shellcheck disable=SC2086
./gradlew $tasks --continue $LINT_ARGS
