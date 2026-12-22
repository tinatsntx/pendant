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
mkdir -p _site/brand
cp -R site/css site/img _site/
cp docs/brand/pendant-keeper-logo.svg docs/brand/pendant-keeper-app-icon.png _site/brand/

for page in site/*.html; do
  sed -e "s/@@COMMIT@@/$commit/g" -e "s/@@COMMIT_SHORT@@/$short/g" "$page" > "_site/$(basename "$page")"
done

if grep -rq '@@' _site --include='*.html'; then
  echo 'A placeholder was left in a page.' >&2
  exit 1
fi
echo "Built _site/ from $short"
