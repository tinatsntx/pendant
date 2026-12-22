#!/bin/sh
# Builds the website into _site/: the pages here, the artwork from docs/brand/, and the commit in each footer.
#   sh site/build.sh, then open _site/index.html
set -eu
cd "$(dirname "$0")/.."

commit="${GITHUB_SHA:-$(git rev-parse HEAD)}"
case "$commit" in
  *[!0-9a-f]* | '') echo "Not a commit ID: $commit" >&2; exit 1 ;;
esac
short="$(printf '%.7s' "$commit")"

rm -rf _site
mkdir -p _site/brand _site/lifelog _site/demo
cp -R site/css site/img _site/
cp site/lifelog/*.js site/lifelog/*.css _site/lifelog/
cp -R site/demo/demo.js site/demo/files.json site/demo/archive _site/demo/
cp docs/brand/pendant-keeper-logo.svg docs/brand/pendant-keeper-app-icon.png _site/brand/

for page in site/*.html site/lifelog/index.html site/demo/index.html; do
  sed -e "s/@@COMMIT@@/$commit/g" -e "s/@@COMMIT_SHORT@@/$short/g" "$page" > "_site/${page#site/}"
done

# grep exits 1 when it finds nothing, and higher when it could not look.
found=0
grep -l '@@' _site/*.html _site/*/*.html || found=$?
case "$found" in
  0) echo 'A placeholder was left in the pages listed above.' >&2; exit 1 ;;
  1) ;;
  *) echo 'Could not check the pages for placeholders.' >&2; exit 1 ;;
esac
echo "Built _site/ from $short"
