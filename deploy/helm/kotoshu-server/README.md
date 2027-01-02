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
| `auth.enabled` | `false` | Require an API key on every API route (`KOTOSHU_SERVER_API_KEYS`) |
| `auth.apiKeys` | `[]` | Plaintext keys rendered into a Secret created by the chart |
| `auth.existingSecret` | `""` | Name of an existing Secret holding the keys (takes precedence over `apiKeys`) |
| `auth.secretKey` | `api-keys` | Key inside the Secret |
| `metrics.prometheusAnnotations` | `true` | Add the Prometheus scrape annotations to the pod |
| `metrics.requireAuth` | `false` | `KOTOSHU_SERVER_METRICS_REQUIRE_AUTH` — require an API key on `/metrics` when auth is enabled |
| `metrics.annotations` | scrape / path / port | Pod annotations added when `prometheusAnnotations` is true |
| `rateLimit.requestsPerSecond` | `0` | `KOTOSHU_SERVER_RATE_LIMIT`; 0 disables limiting |
| `rateLimit.burst` | `0` | `KOTOSHU_SERVER_RATE_BURST`; 0 uses the ceiling of the rate |
| `limits.maxBodyBytes` | `1048576` | `KOTOSHU_SERVER_MAX_BODY_BYTES`; 413 above |
| `limits.batchMaxItems` | `100` | `KOTOSHU_SERVER_BATCH_MAX_ITEMS`; `/v1/check/batch` |
| `service.type` / `service.port` | `ClusterIP` / `9292` | Service |
| `persistence.enabled` | `false` | Mount a PVC at the cache path (`/root/.cache/kotoshu`) |
| `persistence.size` | `2Gi` | PVC size |
| `resources` | 100m / 256Mi requests, 4Gi limit | Container resources |
| `livenessProbe` / `readinessProbe` | HTTP `/v1/health` | Probes (the image healthcheck probes it too) |

## Authentication, rate limits and metrics

All three are off (or open) by default, so an upgrade changes no
behaviour until the values are set.

**API-key auth.** With `auth.enabled=true`, every API route requires
`Authorization: Bearer <key>` or `X-API-Key: <key>`; `/`, `/v1/health`
and `/v1/version` stay public for the probes. Provide the keys through
an existing Secret (recommended):

```bash
kubectl create secret generic kotoshu-api-keys \
  --from-literal=api-keys="$(openssl rand -hex 24)"

helm upgrade --install kotoshu deploy/helm/kotoshu-server \
  --set auth.enabled=true \
  --set auth.existingSecret=kotoshu-api-keys
```

or let the chart create the Secret from `auth.apiKeys` (the values then
hold plaintext keys — keep them out of version control). The server
never logs the keys.

**Rate limits.** `rateLimit.requestsPerSecond` sets a per-client token
bucket (one bucket per API-key digest when auth is on, otherwise per
client address); over the limit answers 429 with `Retry-After`.
`/v1/health`, `/v1/version`, `/` and `/metrics` are outside the limiter.
A batch request (`/v1/check/batch`) counts as one request.

**Metrics.** The pod carries `prometheus.io/scrape=true`,
`prometheus.io/path=/metrics` and `prometheus.io/port=9292` annotations
by default. `GET /metrics` returns request counts and latency histograms
by method and route, model load histograms (`semantic`, `grammar`), the
process RSS gauge and a build info gauge. The endpoint is public by
default; set `metrics.requireAuth=true` to require an API key — the
scrape then needs the bearer token (for example a ServiceMonitor with
`authorization.credentials`).

## Air-gapped install

The image bakes the language resources into its cache at build time, so the
pod needs no network. Build on a connected host:

```bash
docker build \
  --build-arg KOTOSHU_SERVER_VERSION=1.2.6 \
  --build-arg KOTOSHU_PREWARM_LANGS="en de" \
  --build-arg KOTOSHU_PREWARM_GRAMMAR_LANGS="en" \
  -t kotoshu-server:1.2.6 .
```

On an arm64 host add `--platform linux/amd64`: the image targets x86-64 Linux.

`KOTOSHU_PREWARM_LANGS` sets up the spelling dictionaries (and frequency
lists); `KOTOSHU_PREWARM_GRAMMAR_LANGS` fetches the neural grammar models
(0.2–0.85 GB each — leave it empty for a smaller image).

Save, checksum, transfer, load:

```bash
docker save kotoshu-server:1.2.6 | gzip > kotoshu-server-1.2.6.tar.gz
sha256sum kotoshu-server-1.2.6.tar.gz > kotoshu-server-1.2.6.tar.gz.sha256
# on the air-gapped host
sha256sum -c kotoshu-server-1.2.6.tar.gz.sha256
docker load < kotoshu-server-1.2.6.tar.gz
```

A ready-to-edit example lives in
[`values-airgap.yaml`](values-airgap.yaml): loaded image with
`pullPolicy=Never`, baked languages and grammar languages, offline mode,
API-key auth from an existing Secret, Prometheus annotations, a rate
limit, and memory sized for the grammar model. Create the Secret and
install:

```bash
kubectl create secret generic kotoshu-api-keys \
  --from-literal=api-keys="$(openssl rand -hex 24)"
helm install kotoshu deploy/helm/kotoshu-server \
  -f deploy/helm/kotoshu-server/values-airgap.yaml
```

Leave `persistence.enabled=false` with a baked image: a fresh PVC would
hide the cache baked into the image. If the cache is not baked into the
image, enable persistence and let the first boot download into the PVC
(that boot needs network) — or seed the volume from a connected host.

Memory: one loaded grammar model costs roughly 0.86–1.25 GB RSS, and
the English large model 3.3 GB (measured on the shipped artifacts; see
the grammar models page and the migration guide). The container memory
limit must cover the base server plus every grammar model loaded at the
same time; `values-airgap.yaml` sets 6Gi for one English model.

## Upgrading

- **0.1.x → 0.2.0** (chart version): adds `auth`, `metrics`,
  `rateLimit` and `limits` values, the optional Secret and the
  `values-airgap.yaml` example. Defaults reproduce 0.1.x behaviour
  (auth off, rate limit off, 1 MiB body limit, 100 batch items,
  Prometheus annotations on). The new values need kotoshu-server 1.2.5
  or newer in the image; a 1.2.4 image ignores the new environment
  variables but still serves traffic and passes the probes.
- **Baked images**: the cache is baked into the image, so a new image
  brings its own dictionaries and models. Keep `persistence.enabled=false`
  unless you manage the cache volume yourself. With persistence enabled,
  the PVC survives the upgrade and keeps the previously downloaded
  resources; a language or grammar model newly added to
  `languages`/`grammarLangs` downloads at boot (needs network).
- **API keys**: rotating the keys means updating the Secret; pods pick up
  the new value on the next rollout (`kubectl rollout restart deployment`).
- **Rate limits and metrics**: changing `rateLimit.*`, `metrics.*` or
  `limits.*` triggers a normal Deployment rollout; the token buckets
  reset with the pods.

## What is verified

- `helm lint` and `helm template` run in the server CI (the Helm chart
  job), including the `values-airgap.yaml` example.
- The air-gapped image (kotoshu-server 1.2.4, `--platform linux/amd64`) was
  built, saved, checksummed, loaded and run with `--network none` on
  2027-01-01: `/v1/health` reported `ready: {en, de}`, `/v1/check` with
  `grammar_model: true` returned `grammar_corrected` and `grammar_edits`,
  `/v2/check` answered, `/app/sbom.cdx.json` listed the 117 installed gems,
  and a language that was not baked in answered 422 without network access.
- The LanguageTool compatibility probe (17 schema checks) passes against
  the kotoshu-server 1.2.4 image; the 1.2.5 features (batch, auth, rate
  limits, metrics, request limits, `/v2` filters) and the 1.2.6
  `POST /v1/postcorrect` endpoint are covered by the server spec suite.
- Not run: a `helm install` against a live Kubernetes cluster.
