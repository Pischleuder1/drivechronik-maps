#!/usr/bin/env bash
set -euo pipefail

COUNTRY="$1"
MONTH="$2"
ROOT="${OSM_CACHE_ROOT:-$PWD/.osm-cache}"
case "$COUNTRY" in
  de) AREA=germany ;;
  dk) AREA=denmark ;;
  nl) AREA=netherlands ;;
  *) echo "Unsupported country: $COUNTRY" >&2; exit 2 ;;
esac
[[ "$MONTH" =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ ]]
URL="https://download.geofabrik.de/europe/$AREA-latest.osm.pbf"
DIR="$ROOT/$COUNTRY/$MONTH"
PBF="$DIR/$AREA.osm.pbf"
META="$DIR/source-info.txt"
mkdir -p "$DIR"

verify_source() {
  local expected actual downloaded
  local PBF="${1:-$PBF}" META="${2:-$META}"
  test -s "$PBF" && test -s "$META" || return 1
  grep -Fxq "pbfUrl=$URL" "$META" || return 1
  grep -Fxq "pbfSourceMonth=$MONTH" "$META" || return 1
  downloaded="$(sed -n 's/^pbfDownloadedAtUtc=//p' "$META")"
  [[ "$downloaded" == "$MONTH"-* ]] || return 1
  expected="$(sed -n 's/^pbfMd5=//p' "$META")"
  [[ "$expected" =~ ^[0-9a-f]{32}$ ]] || return 1
  actual="$(md5sum "$PBF" | awk '{print $1}')"
  [[ "$actual" == "$expected" ]] || return 1
  echo "Verified Geofabrik PBF checksum: $actual"
}

# Exact month and country only. Never fall back to an older extract.
if [[ -e "$PBF" || -e "$META" ]]; then
  if verify_source; then
    echo "OSM cache HIT: $COUNTRY/$MONTH"
    cat "$META"
    exit 0
  fi
  echo "Invalid OSM cache: $DIR; remove the invalid cache before retrying." >&2
  exit 1
fi

echo "OSM cache MISS: $COUNTRY/$MONTH"
# Do not create a new monthly cache with an extract downloaded in another month.
[[ "$(date -u +%Y-%m)" == "$MONTH" ]] || exit 1
trap 'rm -f "$PBF.partial" "$PBF.md5.partial" "$META.partial"' EXIT
# Prefer IPv4 for the first two attempts; retain automatic address selection
# as a fallback. Log DNS and connection details to diagnose runner failures.
echo "Geofabrik DNS addresses:"
getent ahostsv4 download.geofabrik.de || true
getent ahostsv6 download.geofabrik.de || true
for attempt in 1 2 3; do
  curl_family=(-4)
  family_label="IPv4"
  if [[ "$attempt" == 3 ]]; then
    curl_family=()
    family_label="automatic"
  fi
  echo "Downloading $URL (attempt $attempt/3, $family_label)"
  rm -f "$PBF.partial" "$PBF.md5.partial" "$META.partial"
  if curl "${curl_family[@]}" -fL --verbose --retry 2 --retry-all-errors --retry-delay 5 \
      --connect-timeout 20 --max-time 3600 \
      -o "$PBF.partial" "$URL" \
    && curl "${curl_family[@]}" -fL --verbose --retry 2 --retry-all-errors --retry-delay 5 \
      --connect-timeout 20 --max-time 60 \
      -o "$PBF.md5.partial" "$URL.md5" \
    && test -s "$PBF.partial"; then
    expected="$(awk 'NR == 1 {print tolower($1)}' "$PBF.md5.partial")"
    actual="$(md5sum "$PBF.partial" | awk '{print $1}')"
    if [[ "$expected" =~ ^[0-9a-f]{32}$ ]] && [[ "$actual" == "$expected" ]]; then
      downloaded="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      [[ "$downloaded" == "$MONTH"-* ]] || exit 1
      printf '%s\n' "pbfUrl=$URL" "pbfSourceMonth=$MONTH" \
        "pbfDownloadedAtUtc=$downloaded" "pbfMd5=$actual" > "$META.partial"
      mv -f "$PBF.partial" "$PBF"
      mv -f "$META.partial" "$META"
      echo "Verified Geofabrik PBF checksum: $actual"
      cat "$META"
      exit 0
    fi
    echo "Geofabrik checksum mismatch (extract may have changed during download)." >&2
  else
    echo "Geofabrik extract or checksum download failed." >&2
  fi
  if [ "$attempt" -lt 3 ]; then sleep 15; fi
done
echo "Direct Geofabrik download failed." >&2
rm -f "$PBF.partial" "$PBF.md5.partial" "$META.partial"

# A trusted repository release can provide the same verified public OSM data
# when the hosted runner cannot reach Geofabrik. Never use another month.
if [[ -n "${OSM_SOURCE_REPO:-}" ]] && command -v gh >/dev/null; then
  TAG="osm-source-$COUNTRY-$MONTH"
  STAGE="$(mktemp -d "$DIR/.fallback.XXXXXX")"
  trap 'rm -rf -- "$STAGE"; rm -f "$PBF.partial" "$PBF.md5.partial" "$META.partial"' EXIT
  echo "Trying Debian-provided OSM source: $OSM_SOURCE_REPO/$TAG"
  if [[ "$(gh release view "$TAG" --repo "$OSM_SOURCE_REPO" --json isDraft --jq '.isDraft')" == false ]] &&
     gh release download "$TAG" --repo "$OSM_SOURCE_REPO" \
       --pattern 'source-info.txt' --pattern 'source.sha256' \
       --pattern "$AREA.osm.pbf.part*" --dir "$STAGE"; then
    shopt -s nullglob
    parts=("$STAGE/$AREA.osm.pbf.part"*)
    shopt -u nullglob
    if (( ${#parts[@]} > 0 )); then
      cat "${parts[@]}" > "$PBF.partial"
      expected_sha="$(awk 'NR == 1 {print tolower($1)}' "$STAGE/source.sha256")"
      actual_sha="$(sha256sum "$PBF.partial" | awk '{print $1}')"
      if [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] &&
         [[ "$expected_sha" == "$actual_sha" ]] &&
         verify_source "$PBF.partial" "$STAGE/source-info.txt"; then
        mv -f "$PBF.partial" "$PBF"
        mv -f "$STAGE/source-info.txt" "$META"
        echo "OSM release fallback VERIFIED: $TAG"
        cat "$META"
        exit 0
      fi
    fi
    echo "OSM release fallback integrity verification failed." >&2
  fi
fi
echo "Unable to obtain a verified OSM extract for $COUNTRY/$MONTH" >&2
exit 1
