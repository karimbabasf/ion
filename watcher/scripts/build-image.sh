#!/usr/bin/env bash
# Step 1 of the reproducible enclave build, on any linux/arm64 Docker host (Apple Silicon runs it
# natively): builds the image from a clean cache and writes out/ion-watcher-image.tar plus the
# sha256 of the tar and of the binary inside it. Step 2 is host/build-eif.sh on the Nitro host.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p out
docker buildx build --no-cache --pull=false --platform linux/arm64 \
  --build-arg SOURCE_DATE_EPOCH=0 \
  --output "type=docker,name=ion-watcher:g2,dest=out/ion-watcher-image.tar,rewrite-timestamp=true" \
  . >out/build-image.log 2>&1 || { tail -40 out/build-image.log; exit 1; }
python3 - <<'PY'
import hashlib, io, json, tarfile
t = tarfile.open("out/ion-watcher-image.tar")
manifest = json.load(t.extractfile("manifest.json"))
layer = tarfile.open(fileobj=io.BytesIO(t.extractfile(manifest[0]["Layers"][-1]).read()))
binary = layer.extractfile("ion-watcher").read()
image = hashlib.sha256(open("out/ion-watcher-image.tar", "rb").read()).hexdigest()
print(json.dumps({"image_tar_sha256": image, "binary_sha256": hashlib.sha256(binary).hexdigest(),
                  "binary_bytes": len(binary), "config": manifest[0]["Config"]}))
PY
