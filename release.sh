#!/usr/bin/env bash
#
# Cut a Gist Answers plugin release from a production build zip.
#
# Usage: ./release.sh [--dry-run] [--yes] [--notes "text"] <path/to/build.zip>
#
#   --dry-run   Check the zip and build the stripped zip in a temp folder.
#               Moves nothing, and does no git or GitHub step.
#   --yes       Skip the prompt before the commit, push, tag and release.
#   --notes     Release notes. Default: the readme.txt changelog entry for
#               the version.
#
# Reads the version and changelog from the zip, then:
#   1. unzips it and removes the dev files listed in README.md
#      ("Leave out dev dependencies, tests, and CI files")
#   2. checks that it is a production build: environment stamp, Gist URLs,
#      no unfilled placeholders or devint/staging URLs
#   3. moves the zip to production/with-dependencies/gist-answers-wp-plugin-<v>.zip
#   4. zips the stripped files as production/gist-answers-wp-plugin-<v>.zip
#   5. commits both zips and pushes main
#   6. creates and pushes tag v<v>
#   7. creates the GitHub Release with the stripped zip as gist-answers.zip

set -euo pipefail

PLUGIN=gist-answers
REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
PROD_DIR="$REPO_ROOT/production"
DEPS_DIR="$PROD_DIR/with-dependencies"

die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

usage() { sed -n '3,11p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

DRY_RUN=0
ASSUME_YES=0
NOTES=""
NOTES_SET=0
INPUT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -y|--yes)  ASSUME_YES=1 ;;
    --notes)   [ $# -ge 2 ] || die "--notes needs a value"; NOTES="$2"; NOTES_SET=1; shift ;;
    -h|--help) usage 0 ;;
    -*)        die "unknown option: $1" ;;
    *)         [ -z "$INPUT" ] || die "give only one zip file"; INPUT="$1" ;;
  esac
  shift
done

[ -n "$INPUT" ] || usage 1
[ -f "$INPUT" ] || die "no such file: $INPUT"
INPUT="$(cd "$(dirname "$INPUT")" && pwd)/$(basename "$INPUT")"

for cmd in git gh zip unzip; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd is not installed"
done

TMP_BASE="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${TMP_BASE%/}/gist-release.XXXXXX")"
if [ "$DRY_RUN" -eq 1 ]; then
  info "Dry run: work files are kept in $WORK"
else
  trap 'rm -rf "$WORK"' EXIT
fi

# --- Check the zip's layout -------------------------------------------------

info "Checking $INPUT"
ENTRIES="$(unzip -Z1 "$INPUT")" || die "not a readable zip: $INPUT"

STRAY="$(printf '%s\n' "$ENTRIES" | grep -v -e "^$PLUGIN/" -e '^__MACOSX/' || true)"
if [ -n "$STRAY" ]; then
  printf '%s\n' "$STRAY" | head -5 >&2
  die "the zip must hold exactly one top-level folder, $PLUGIN/ (if it holds another zip, unzip that one first)"
fi
grep -qx "$PLUGIN/$PLUGIN.php" <<<"$ENTRIES" || die "$PLUGIN/$PLUGIN.php is missing"
grep -qx "$PLUGIN/readme.txt"   <<<"$ENTRIES" || die "$PLUGIN/readme.txt is missing"

# --- Read the version and changelog from the zip ---------------------------

MAIN_PHP="$(unzip -p "$INPUT" "$PLUGIN/$PLUGIN.php" | tr -d '\r')"
README_TXT="$(unzip -p "$INPUT" "$PLUGIN/readme.txt" | tr -d '\r')"

HEADER_VERSION="$(printf '%s\n' "$MAIN_PHP" \
  | sed -nE 's/^[[:space:]]*\*[[:space:]]*Version:[[:space:]]*([^[:space:]]+).*/\1/p' | head -1)"
CONST_VERSION="$(printf '%s\n' "$MAIN_PHP" \
  | sed -nE "s/.*define\([[:space:]]*'GIST_ANSWERS_VERSION'[[:space:]]*,[[:space:]]*'([^']+)'.*/\1/p" | head -1)"
STABLE_TAG="$(printf '%s\n' "$README_TXT" \
  | sed -nE 's/^Stable tag:[[:space:]]*([^[:space:]]+).*/\1/p' | head -1)"

echo "    Version header:       ${HEADER_VERSION:-<missing>}"
echo "    GIST_ANSWERS_VERSION: ${CONST_VERSION:-<missing>}"
echo "    readme Stable tag:    ${STABLE_TAG:-<missing>}"

[ -n "$HEADER_VERSION" ] && [ -n "$CONST_VERSION" ] && [ -n "$STABLE_TAG" ] \
  || die "could not find all three version strings"
[ "$HEADER_VERSION" = "$CONST_VERSION" ] && [ "$HEADER_VERSION" = "$STABLE_TAG" ] \
  || die "the three version strings do not match"
VERSION="$HEADER_VERSION"
grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<<"$VERSION" || die "version '$VERSION' is not X.Y.Z"
TAG="v$VERSION"

if [ "$NOTES_SET" -eq 0 ]; then
  # Lines under "= X.Y.Z =" in the "== Changelog ==" section, blank edges trimmed.
  NOTES="$(printf '%s\n' "$README_TXT" | awk -v v="$VERSION" '
    /^== Changelog ==/        { inlog = 1; next }
    inlog && /^== /           { exit }
    inlog && $0 == "= " v " =" { grab = 1; next }
    grab && /^= /             { exit }
    grab                      { lines[++n] = $0 }
    END {
      s = 1; while (s <= n && lines[s] ~ /^[[:space:]]*$/) s++
      e = n; while (e >= s && lines[e] ~ /^[[:space:]]*$/) e--
      for (i = s; i <= e; i++) print lines[i]
    }')"
  [ -n "$NOTES" ] || die "readme.txt has no changelog entry for $VERSION (pass --notes to give one)"
fi

VERSIONED_NAME="$PLUGIN-wp-plugin-$VERSION.zip"
DEPS_ZIP="$DEPS_DIR/$VERSIONED_NAME"
PROD_ZIP="$PROD_DIR/$VERSIONED_NAME"

# --- Unzip and strip dev files -------------------------------------------------

info "Removing dev dependencies, tests and CI files"
STAGE="$WORK/stage"
mkdir -p "$STAGE"
unzip -q "$INPUT" -d "$STAGE"
rm -rf "$STAGE/__MACOSX"
BUILD="$STAGE/$PLUGIN"

(
  cd "$BUILD"
  # Named in README.md under "What goes in gist-answers.zip".
  rm -rf .github bin tests node_modules \
         phpunit.xml.dist playwright.config.ts \
         package.json package-lock.json composer.json composer.lock \
         versions.env README.md
  # .phpcs.xml*, .git*, .editorconfig and every other top-level dotfile.
  find . -mindepth 1 -maxdepth 1 -name '.*' -exec rm -rf {} +
  # Stray macOS and node files anywhere in the tree.
  find . -name .DS_Store -type f -delete
  find . -name node_modules -type d -prune -exec rm -rf {} +
)

# --- Check that it is a production build -----------------------------------------
# The source repo's build workflow (.github/scripts/prepare-ci-release.php) stamps
# the environment into gist-answers.php and fills in the Gist URLs per environment.
# This runs on the stripped files, because the tests mention the other environments.

info "Checking that this is a production build"
EXPECTED_API_BASE_URL='https://cms.gist.ai/api/cms/v1'
EXPECTED_CMS_BASE_URL='https://cms.gist.ai/pages'
EXPECTED_WIDGET_SCRIPT_ORIGIN='https://cdn.gist.ai'
URLS_PHP="$BUILD/includes/Plugin/GistURLs.php"
[ -f "$URLS_PHP" ] || die "includes/Plugin/GistURLs.php is missing"

BUILD_ENVIRONMENT="$(sed -nE \
  "s/.*define\([[:space:]]*'GIST_ANSWERS_BUILD_ENVIRONMENT'[[:space:]]*,[[:space:]]*'([^']*)'.*/\1/p" \
  "$BUILD/$PLUGIN.php" | head -1)"
url_const() {
  sed -nE "s/.*const[[:space:]]+$1[[:space:]]*=[[:space:]]*'([^']*)'.*/\1/p" "$URLS_PHP" | head -1
}
API_BASE_URL="$(url_const API_BASE_URL)"
CMS_BASE_URL="$(url_const CMS_BASE_URL)"
WIDGET_SCRIPT_ORIGIN="$(url_const WIDGET_SCRIPT_ORIGIN)"

echo "    Build environment:    ${BUILD_ENVIRONMENT:-<missing>}"
echo "    API base URL:         ${API_BASE_URL:-<missing>}"
echo "    CMS base URL:         ${CMS_BASE_URL:-<missing>}"
echo "    Widget script origin: ${WIDGET_SCRIPT_ORIGIN:-<missing>}"

NOT_PROD=""
[ "$BUILD_ENVIRONMENT" = "production" ] \
  || NOT_PROD="${NOT_PROD}  GIST_ANSWERS_BUILD_ENVIRONMENT is '${BUILD_ENVIRONMENT}', not 'production'"$'\n'
[ "$API_BASE_URL" = "$EXPECTED_API_BASE_URL" ] \
  || NOT_PROD="${NOT_PROD}  API_BASE_URL is '${API_BASE_URL}', not '$EXPECTED_API_BASE_URL'"$'\n'
[ "$CMS_BASE_URL" = "$EXPECTED_CMS_BASE_URL" ] \
  || NOT_PROD="${NOT_PROD}  CMS_BASE_URL is '${CMS_BASE_URL}', not '$EXPECTED_CMS_BASE_URL'"$'\n'
[ "$WIDGET_SCRIPT_ORIGIN" = "$EXPECTED_WIDGET_SCRIPT_ORIGIN" ] \
  || NOT_PROD="${NOT_PROD}  WIDGET_SCRIPT_ORIGIN is '${WIDGET_SCRIPT_ORIGIN}', not '$EXPECTED_WIDGET_SCRIPT_ORIGIN'"$'\n'

# Placeholders the build should have filled in, and the devint and staging hosts.
LEFTOVERS="$(cd "$BUILD" && grep -rlaE \
  'AUTOFILL|(development|staging)\.prorata\.ai|cdn\.(development|staging)\.gist\.ai' . || true)"
[ -z "$LEFTOVERS" ] \
  || NOT_PROD="${NOT_PROD}  Unfilled placeholders or devint/staging URLs in:"$'\n'"$(sed 's/^\.\//    /' <<<"$LEFTOVERS")"$'\n'

if [ -n "$NOT_PROD" ]; then
  printf '%s' "$NOT_PROD" >&2
  die "this is not a production build; download the -production artifact"
fi

# --- Pre-flight: nothing about this release may exist yet ------------------

cd "$REPO_ROOT"

# An untracked zip left by an earlier run that stopped at the prompt is rebuilt.
if git ls-files --error-unmatch "production/$VERSIONED_NAME" >/dev/null 2>&1; then
  die "production/$VERSIONED_NAME is already committed; never reuse a version"
fi
if git ls-files --error-unmatch "production/with-dependencies/$VERSIONED_NAME" >/dev/null 2>&1; then
  die "production/with-dependencies/$VERSIONED_NAME is already committed; never reuse a version"
fi
[ ! -e "$DEPS_ZIP" ] || [ "$DEPS_ZIP" = "$INPUT" ] \
  || die "$DEPS_ZIP already exists (to rerun with it, pass that path as the zip)"

if [ "$DRY_RUN" -eq 0 ]; then
  info "Checking git and GitHub"
  BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  [ "$BRANCH" = "main" ] || die "check out main first (on $BRANCH)"
  git diff --quiet && git diff --cached --quiet || die "commit or stash your changes first"

  git fetch --quiet --tags origin main
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
    || die "local main is not the same as origin/main; pull or push first"

  git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists locally"
  [ -z "$(git ls-remote --tags origin "refs/tags/$TAG")" ] || die "tag $TAG already exists on origin"

  gh auth status >/dev/null 2>&1 || die "gh is not logged in (run: gh auth login)"
  gh release view "$TAG" >/dev/null 2>&1 && die "GitHub Release $TAG already exists"
fi

# --- Move the original zip into production/with-dependencies ---------------

if [ "$DRY_RUN" -eq 1 ]; then
  PROD_ZIP="$WORK/$VERSIONED_NAME"
else
  mkdir -p "$DEPS_DIR"
  if [ "$INPUT" != "$DEPS_ZIP" ]; then
    info "Moving the build to ${DEPS_ZIP#$REPO_ROOT/}"
    mv "$INPUT" "$DEPS_ZIP"
  fi
fi

# --- Rezip ---------------------------------------------------------------------

info "Zipping ${PROD_ZIP#$REPO_ROOT/}"
rm -f "$PROD_ZIP"   # zip adds to an existing archive instead of replacing it
(cd "$STAGE" && zip -qrX "$PROD_ZIP" "$PLUGIN")

# Check the result.
LEFT="$(unzip -Z1 "$PROD_ZIP" | grep -E \
  "^$PLUGIN/(\.[^/]*|bin|tests|node_modules)(/|$)|^$PLUGIN/(phpunit\.xml\.dist|playwright\.config\.ts|package\.json|package-lock\.json|composer\.json|composer\.lock|versions\.env|README\.md)$" \
  || true)"
[ -z "$LEFT" ] || { printf '%s\n' "$LEFT" >&2; die "dev files are still in the zip"; }
PROD_ENTRIES="$(unzip -Z1 "$PROD_ZIP")"
grep -qx "$PLUGIN/$PLUGIN.php" <<<"$PROD_ENTRIES" || die "$PLUGIN.php is missing from the rebuilt zip"

BEFORE="$(printf '%s\n' "$ENTRIES" | grep -cv '/$' || true)"
AFTER="$(unzip -Z1 "$PROD_ZIP" | grep -cv '/$' || true)"
echo "    $BEFORE files in the build, $AFTER in the release zip"
echo "    Top level of the release zip:"
unzip -Z1 "$PROD_ZIP" | awk -F/ 'NF > 1 && $2 != "" { print $2 }' | sort -u | sed 's/^/      /'

# The release asset must be named exactly gist-answers.zip.
ASSET_DIR="$WORK/asset"
mkdir -p "$ASSET_DIR"
ASSET="$ASSET_DIR/$PLUGIN.zip"
cp "$PROD_ZIP" "$ASSET"

# --- Summary and confirmation -----------------------------------------------

echo
echo "Release:  $TAG"
echo "Title:    Gist Answers $VERSION"
echo "Commit:   production/$VERSIONED_NAME"
echo "          production/with-dependencies/$VERSIONED_NAME"
echo "Asset:    $PLUGIN.zip"
echo "Notes:"
printf '%s\n' "$NOTES" | sed 's/^/  | /'
echo

if [ "$DRY_RUN" -eq 1 ]; then
  info "Dry run done. Release zip: $PROD_ZIP"
  exit 0
fi

if [ "$ASSUME_YES" -eq 0 ]; then
  printf 'Commit, push, tag %s and publish the GitHub Release? A tag cannot be reused. [y/N] ' "$TAG"
  read -r REPLY
  case "$REPLY" in
    y|Y|yes|YES) ;;
    *) echo "Stopped; nothing was committed or pushed."
       echo "The build is in ${DEPS_ZIP#$REPO_ROOT/} and the release zip in ${PROD_ZIP#$REPO_ROOT/}."
       echo "To rerun: $0 ${DEPS_ZIP#$REPO_ROOT/}"
       exit 1 ;;
  esac
fi

# --- Commit, tag, release ----------------------------------------------------

info "Committing and pushing main"
git add "production/$VERSIONED_NAME" "production/with-dependencies/$VERSIONED_NAME"
git commit -m "Add $VERSION release"
git push origin main

info "Tagging $TAG"
git tag -a "$TAG" -m "Gist Answers Wordpress Plugin $TAG release"
git push origin "$TAG"

info "Creating the GitHub Release"
gh release create "$TAG" "$ASSET" \
  --title "Gist Answers $VERSION" \
  --notes "$NOTES"

echo
gh release view "$TAG"
