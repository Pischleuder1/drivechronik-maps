#!/usr/bin/env bash
set -euo pipefail

COUNTRY="${1:-dk}"
WORK_ROOT="${WORK_ROOT:-$PWD/.map-build}"
UPSTREAM_COMMIT="${UPSTREAM_COMMIT:-7adf3bbc34576a3c7e70e069670f404152d88f9e}"

case "$COUNTRY" in
  de)
    COUNTRY_NAME="Deutschland"
    AREA="germany"
    LANGUAGES="de,en"
    OUTPUT_NAME="germany.pmtiles"
    ;;
  dk)
    COUNTRY_NAME="Dänemark"
    AREA="denmark"
    LANGUAGES="da,en,de"
    OUTPUT_NAME="denmark.pmtiles"
    ;;
  nl)
    COUNTRY_NAME="Niederlande"
    AREA="netherlands"
    LANGUAGES="nl,en,de"
    OUTPUT_NAME="netherlands.pmtiles"
    ;;
  *)
    echo "Unsupported country: $COUNTRY" >&2
    exit 2
    ;;
esac

SRC="$WORK_ROOT/planetiler-openmaptiles"
OUT="$PWD/build/maps/$COUNTRY"
CACHE="$WORK_ROOT/data"
PBF_URL="https://download.geofabrik.de/europe/$AREA-latest.osm.pbf"
PBF="$CACHE/sources/$AREA.osm.pbf"

rm -rf "$SRC"
mkdir -p "$OUT" "$CACHE/sources"

# Fetch the current regional extract directly, without Planetiler's Geofabrik index.
# Only move the input into place once the published checksum matches.
download_pbf() {
  local expected actual attempt
  for attempt in 1 2 3; do
    echo "Downloading $PBF_URL (attempt $attempt/3)"
    rm -f "$PBF.partial" "$PBF.md5.partial"

    if curl -fL --retry 2 --retry-all-errors --retry-delay 5 \
        --connect-timeout 20 --max-time 3600 \
        -o "$PBF.partial" "$PBF_URL" \
      && curl -fL --retry 2 --retry-all-errors --retry-delay 5 \
        --connect-timeout 20 --max-time 60 \
        -o "$PBF.md5.partial" "$PBF_URL.md5" \
      && test -s "$PBF.partial"; then
      expected="$(awk 'NR == 1 {print tolower($1)}' "$PBF.md5.partial")"
      actual="$(md5sum "$PBF.partial" | awk '{print $1}')"
      if [[ "$expected" =~ ^[0-9a-f]{32}$ ]] && [[ "$actual" == "$expected" ]]; then
        mv -f "$PBF.partial" "$PBF"
        rm -f "$PBF.md5.partial"
        echo "Verified Geofabrik PBF checksum: $actual"
        return 0
      fi
      echo "Geofabrik checksum mismatch (extract may have changed during download)." >&2
    else
      echo "Geofabrik extract or checksum download failed." >&2
    fi
    rm -f "$PBF.partial" "$PBF.md5.partial"
    if [ "$attempt" -lt 3 ]; then
      sleep 15
    fi
  done
  echo "Unable to download a verified OSM extract from $PBF_URL" >&2
  return 1
}

download_pbf

git clone --filter=blob:none https://github.com/openmaptiles/planetiler-openmaptiles.git "$SRC"
git -C "$SRC" checkout "$UPSTREAM_COMMIT"
git -C "$SRC" apply "$PWD/scripts/patches/drivechronik-map.patch"

(
  cd "$SRC"
  ./mvnw -B -ntp -DskipTests=true clean package

  JAR="$(find target -maxdepth 1 -type f -name '*with-deps.jar' -print -quit)"
  test -n "$JAR"

  java -Xmx6g -jar "$JAR" \
    --area="$AREA" \
    --osm_url="$PBF_URL" \
    --osm_path="$PBF" \
    --download \
    --download_dir="$CACHE/sources" \
    --tmpdir="$CACHE/tmp-$COUNTRY" \
    --output="$OUT/$OUTPUT_NAME" \
    --force \
    --maxzoom=14 \
    --render_maxzoom=14 \
    --languages="$LANGUAGES" \
    --exclude_layers=poi,mountain_peak,aeroway \
    --output_layerstats=true \
    --layer_stats="$OUT/${OUTPUT_NAME%.pmtiles}.layerstats.tsv.gz"
)

sha256sum "$OUT/$OUTPUT_NAME" | tee "$OUT/$OUTPUT_NAME.sha256"
stat -c '%s' "$OUT/$OUTPUT_NAME" | tee "$OUT/$OUTPUT_NAME.size"

cat > "$OUT/build-info.txt" <<EOF
country=$COUNTRY
countryName=$COUNTRY_NAME
area=$AREA
pbfUrl=$PBF_URL
languages=$LANGUAGES
upstreamCommit=$UPSTREAM_COMMIT
output=$OUTPUT_NAME
EOF

# Prepare release assets. Files above 1 GiB are split into parts.
mkdir -p "$OUT/release"
rm -f "$OUT/release/"*

SIZE="$(stat -c '%s' "$OUT/$OUTPUT_NAME")"
LIMIT=1073741824

if [ "$SIZE" -gt "$LIMIT" ]; then
  split -b "$LIMIT" -d -a 2 \
    "$OUT/$OUTPUT_NAME" \
    "$OUT/release/$OUTPUT_NAME.part"
else
  cp "$OUT/$OUTPUT_NAME" "$OUT/release/$OUTPUT_NAME"
fi

# Verify that the parts reconstruct the original map exactly.
cat "$OUT/release/"* | sha256sum | awk '{print $1}' \
  | grep -Fx "$(sha256sum "$OUT/$OUTPUT_NAME" | awk '{print $1}')"

echo "Release assets:"
for f in "$OUT"/release/*; do
  sha256sum "$f"
  stat -c '%n %s bytes' "$f"
done

echo "Built $OUT/$OUTPUT_NAME"
