# kotoshu-server Helm chart

Installs kotoshu-server — the self-hosted HTTP API for kotoshu — into a
Kubernetes cluster, including air-gapped clusters.

## Install

```bash
helm install kotoshu deploy/helm/kotoshu-server \
  --set languages="en de" \
  --set grammarLangs="en"
```

Port-forward and check:

```bash
kubectl port-forward svc/kotoshu-kotoshu-server 9292:9292
curl http://127.0.0.1:9292/v1/health
curl -X POST http://127.0.0.1:9292/v1/check \
  -H 'Content-Type: application/json' \
  -d '{"text":"helo wrold","language":"en"}'
```

## Values

| Key | Default | Description |
|---|---|---|
| `image.repository` | `kotoshu-server` | Image built from this repository (there is no public registry image) |
| `image.tag` | `latest` | Image tag |
| `image.pullPolicy` | `IfNotPresent` | Use `Never` with a loaded tarball on an air-gapped cluster |
| `languages` | `en` | `KOTOSHU_SERVER_LANGUAGES` — languages pre-warmed at boot |
| `modelLangs` | `""` | `KOTOSHU_SERVER_MODEL_LANGS` — semantic models (kotoshu >= 0.7) |
| `modelTier` | `fluency` | `KOTOSHU_SERVER_MODEL_TIER` |
| `grammarLangs` | `""` | `KOTOSHU_SERVER_GRAMMAR_LANGS` — neural grammar models |
| `lazy` | `false` | `KOTOSHU_SERVER_LAZY` — skip the boot pre-warm |
| `defaultLang` | `en` | `KOTOSHU_SERVER_DEFAULT_LANG` |
| `logLevel` | `info` | `KOTOSHU_SERVER_LOG_LEVEL` |
| `offline` | `true` | `KOTOSHU_OFFLINE` — never download at request time |
| `extraEnv` | `[]` | Extra env entries (`name`/`value` or `valueFrom`) |
| `service.type` / `service.port` | `ClusterIP` / `9292` | Service |
| `persistence.enabled` | `false` | Mount a PVC at the cache path (`/root/.cache/kotoshu`) |
| `persistence.size` | `2Gi` | PVC size |
| `resources` | 100m / 256Mi requests, 4Gi limit | Container resources |
| `livenessProbe` / `readinessProbe` | HTTP `/v1/health` | Probes (the image healthcheck probes it too) |

## Air-gapped install

The image bakes the language resources into its cache at build time, so the
pod needs no network. Build on a connected host:

```bash
docker build \
  --build-arg KOTOSHU_SERVER_VERSION=1.2.4 \
  --build-arg KOTOSHU_PREWARM_LANGS="en de" \
  --build-arg KOTOSHU_PREWARM_GRAMMAR_LANGS="en" \
  -t kotoshu-server:1.2.4 .
```

On an arm64 host add `--platform linux/amd64`: the image targets x86-64 Linux.

`KOTOSHU_PREWARM_LANGS` sets up the spelling dictionaries (and frequency
lists); `KOTOSHU_PREWARM_GRAMMAR_LANGS` fetches the neural grammar models
(0.2–0.85 GB each — leave it empty for a smaller image).

Save, checksum, transfer, load:

```bash
docker save kotoshu-server:1.2.4 | gzip > kotoshu-server-1.2.4.tar.gz
sha256sum kotoshu-server-1.2.4.tar.gz > kotoshu-server-1.2.4.tar.gz.sha256
# on the air-gapped host
sha256sum -c kotoshu-server-1.2.4.tar.gz.sha256
docker load < kotoshu-server-1.2.4.tar.gz
```

Install with the loaded image (leave `persistence.enabled=false`: a fresh
PVC would hide the baked cache):

```bash
helm install kotoshu deploy/helm/kotoshu-server \
  --set image.repository=kotoshu-server \
  --set image.tag=1.2.4 \
  --set image.pullPolicy=Never \
  --set languages="en de" \
  --set grammarLangs="en" \
  --set offline=true
```

If the cache is not baked into the image, enable persistence and let the
first boot download into the PVC (that boot needs network) — or seed the
volume from a connected host.

## What is verified

- `helm lint` and `helm template` run in the server CI (the Helm chart job).
- The air-gapped image (kotoshu-server 1.2.4, `--platform linux/amd64`) was
  built, saved, checksummed, loaded and run with `--network none` on
  2027-01-01: `/v1/health` reported `ready: {en, de}`, `/v1/check` with
  `grammar_model: true` returned `grammar_corrected` and `grammar_edits`,
  `/v2/check` answered, `/app/sbom.cdx.json` listed the 117 installed gems,
  and a language that was not baked in answered 422 without network access.
- Not run: a `helm install` against a live Kubernetes cluster; the server's
  routes, OpenAPI contract and specs live in the parent repository.
