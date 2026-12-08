#!/usr/bin/env bash
# Run from the repository root on the trusted Debian download host.
set -euo pipefail

COUNTRY="${1:-dk}"
MONTH="$(date -u +%Y-%m)"
REPO="Pischleuder1/drivechronik-maps"
ROOT="${OSM_CACHE_ROOT:-$PWD/.osm-cache}"
case "$COUNTRY" in
  de) AREA=germany ;;
  dk) AREA=denmark ;;
  nl) AREA=netherlands ;;
  *) echo "Unsupported country: $COUNTRY" >&2; exit 2 ;;
esac
TAG="osm-source-$COUNTRY-$MONTH"
DIR="$ROOT/$COUNTRY/$MONTH"
PBF="$DIR/$AREA.osm.pbf"
command -v gh >/dev/null
gh auth status --hostname github.com
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  echo "Source release $TAG already exists. Not overwriting it." >&2
  exit 1
fi

# Do not use the release fallback when preparing the original source.
OSM_SOURCE_REPO="" OSM_CACHE_ROOT="$ROOT" bash scripts/prepare-osm.sh "$COUNTRY" "$MONTH"
STAGE="$(mktemp -d "$DIR/.upload.XXXXXX")"
trap 'rm -rf -- "$STAGE"' EXIT
cp "$DIR/source-info.txt" "$STAGE/source-info.txt"
printf '%s  %s\n' "$(sha256sum "$PBF" | awk '{print $1}')" "$AREA.osm.pbf" > "$STAGE/source.sha256"
# Each release asset must remain below GitHub's per-file limit.
split -b 1073741824 -d -a 3 "$PBF" "$STAGE/$AREA.osm.pbf.part"
parts=("$STAGE/$AREA.osm.pbf.part"*)
test -s "${parts[0]}"
test "$(cat "${parts[@]}" | sha256sum | awk '{print $1}')" = "$(awk '{print $1}' "$STAGE/source.sha256")"

cat > "$STAGE/notes.md" <<EOF
Verified raw OSM input for DriveChronik map and routing builds.
This is a source-only prerelease, not an installable map or routing package.

Source: https://download.geofabrik.de/europe/$AREA-latest.osm.pbf
Data: © OpenStreetMap contributors; extract provided by Geofabrik.
License: Open Database License 1.0 (ODbL).
https://www.openstreetmap.org/copyright
https://opendatacommons.org/licenses/odbl/1-0/

$(cat "$STAGE/source-info.txt")

The numbered parts reconstruct the unmodified PBF file.
EOF
# gh creates a draft while uploading assets, then publishes the release.
gh release create "$TAG" \
  "$STAGE/source-info.txt" "$STAGE/source.sha256" "${parts[@]}" \
  --repo "$REPO" --target main --prerelease --latest=false \
  --title "OSM source $COUNTRY $MONTH" --notes-file "$STAGE/notes.md"
gh release view "$TAG" --repo "$REPO" --json url,isDraft,isPrerelease,assets \
  --jq '{url,isDraft,isPrerelease,assets:[.assets[]|{name,size}]}'
echo "Published verified source: $TAG"
