#!/usr/bin/env bash
# Step 1 of the reproducible enclave build, on any linux/arm64 Docker host (Apple Silicon runs it
# natively): builds the image from a clean cache and writes the image tar plus the sha256 of the
# tar and of the binary inside it. Step 2 is host/build-eif.sh on the Nitro host.
#   scripts/build-image.sh [devnet|staging|mainnet]    default devnet
# devnet keeps its old names (out/ion-watcher-image.tar, image ion-watcher:g2); other profiles get
# out/ion-watcher-<profile>-image.tar and image ion-watcher:<profile>.
set -euo pipefail
cd "$(dirname "$0")/.."
profile="${1:-devnet}"
case "$profile" in
  devnet) tar=out/ion-watcher-image.tar; name=ion-watcher:g2 ;;
  staging|mainnet) tar="out/ion-watcher-$profile-image.tar"; name="ion-watcher:$profile" ;;
  *) echo "usage: $0 [devnet|staging|mainnet]" >&2; exit 2 ;;
esac
mkdir -p out
docker buildx build --no-cache --pull=false --platform linux/arm64 \
  --build-arg SOURCE_DATE_EPOCH=0 --build-arg "PROFILE=$profile" \
  --output "type=docker,name=$name,dest=$tar,rewrite-timestamp=true" \
  . >"out/build-image-$profile.log" 2>&1 || { tail -40 "out/build-image-$profile.log"; exit 1; }
TAR="$tar" python3 - <<'PY'
import hashlib, io, json, os, tarfile
tar = os.environ["TAR"]
t = tarfile.open(tar)
manifest = json.load(t.extractfile("manifest.json"))
layer = tarfile.open(fileobj=io.BytesIO(t.extractfile(manifest[0]["Layers"][-1]).read()))
binary = layer.extractfile("ion-watcher").read()
image = hashlib.sha256(open(tar, "rb").read()).hexdigest()
print(json.dumps({"image_tar_sha256": image, "binary_sha256": hashlib.sha256(binary).hexdigest(),
                  "binary_bytes": len(binary), "config": manifest[0]["Config"]}))
PY
