# kotoshu-server

Self-hostable HTTP API wrapping the [Kotoshu](https://github.com/kotoshu/kotoshu) spell checker.

## Status

Self-hostable JSON API over Rack/Sinatra + Puma: check (single and
batch), suggest, detect, post-correct (ASR transcripts and OCR text),
languages, Prometheus metrics, optional API-key auth and token-bucket
rate limits. Pre-warms languages on boot. Designed
as the deployment surface for non-Ruby SDKs (`kotoshu-py`, `kotoshu-js`,
`kotoshu-go`). The endpoints and the LanguageTool-compatible surface are
in [`docs/LANGUAGETOOL-COMPATIBILITY.md`](docs/LANGUAGETOOL-COMPATIBILITY.md)
and `openapi.yaml`.

## Install

```bash
gem install kotoshu-server   # >= 0.1.1 (the 0.1.0 gem was empty — a gemspec file-list bug)
kotoshu-server
```

Or run from source:

```bash
cd kotoshu-server && bundle install && bundle exec exe/kotoshu-server
```

## Run

```bash
# Default: localhost:9292, English pre-warmed
kotoshu-server

# Custom port + multi-language pre-warm
KOTOSHU_SERVER_PORT=8080 \
KOTOSHU_SERVER_LANGUAGES="en de fr" \
  kotoshu-server
```

## Semantic models (opt-in)

By default the server is dictionary-only — exactly the 0.1.0
behavior. Semantic reranking is a boot-time opt-in; the server never
downloads a model implicitly:

```bash
KOTOSHU_SERVER_LANGUAGES="en de" \
KOTOSHU_SERVER_MODEL_LANGS="en" \
  kotoshu-server
```

- `KOTOSHU_SERVER_MODEL_LANGS` — languages the pre-warm thread sets
  up with spelling + semantic model (space separated). Unset means no
  models, no downloads, no behavior change.
- `KOTOSHU_SERVER_MODEL_TIER` — model tier to set up and resolve:
  `fluency` (default), `full`, or `mini`.

**Requires kotoshu >= 0.7.0.** Model tiers, the resource registry,
and the confidence cascade ship in the 0.7.0 cut. The gemspec keeps
its `kotoshu ~> 0.6` constraint (dependency floors are the owner's
decision), so the server checks the *installed* gem instead: setting
`KOTOSHU_SERVER_MODEL_LANGS` with an older kotoshu fails fast at
boot with a clear error, and explicit `"model": true` requests
return 503.

Once a language has a model set up, `POST /v1/check` accepts an
optional `"model": true|false` flag (default: whether the language
has a model set up server-side). With it on, each error's
suggestions are reranked by the semantic analyzer; the gem's
confidence cascade (`KOTOSHU_SEMANTIC_CASCADE_THRESHOLD`) decides per
word whether the ONNX rerank actually runs. `GET /v1/languages`
reports `"model": {"en": true}` per cached language.

Memory and latency: budget roughly 15 MB resident per language at
the default fluency tier (the full tier is far larger), plus
one-time model load on the first model-enabled request. Listing the
language in `KOTOSHU_SERVER_MODEL_LANGS` warms it at boot instead.


## Grammar checking (rules, bundled)

`POST /v1/check` accepts an optional `"grammar": true` flag. Grammar
checking is rule-only: the rule tiers bundle with the gem for
fourteen languages, no setup step and no downloads. The response
gains `grammar_errors` — each carries the `rule_id`, the character
`start_offset` and `end_offset`, the `message`, and the
`suggestions` array.

```bash
curl -X POST http://127.0.0.1:9292/v1/check \
  -H "Content-Type: application/json" \
  -d '{"text": "Das ist der Standart.", "language": "de", "grammar": true}'
```

Requires kotoshu >= 1.0.9 (the release that ships the rule tiers);
on older gems the flag is ignored.

### Rule packs (`profile` / `rules`)

A named rule pack selects the tier (issues #524, #530): `"profile": "iso"`
(ISO/IEC house style), `"oiml"` (OIML SMART writing style), `"legal"`
(legal drafting) or `"plain"` (plain language with readability scores).
`"rules"` takes a pack name or a comma-separated list (or array) of rule
ids. Either implies `grammar: true`. Findings keep the existing
`grammar_errors` shape and add `severity`, `line`, `column`, `rationale`
and, where the rule has one, the advisory `wcag` relation; the response
echoes `profile`, and for `plain` carries the document and per-paragraph
`readability` scores (advisory heuristics). An unknown profile or rule
id answers 422 (`unknown_rule_profile`); a kotoshu gem without the
rule-pack surface answers 422 (`rule_profiles_not_available`) rather
than silently ignoring the selection. AsciiDoc/Markdown sources are
checked on prose only (code blocks and attributes skipped).

```bash
curl -X POST http://127.0.0.1:9292/v1/check \
  -H "Content-Type: application/json" \
  -d '{"text": "The device must work.", "language": "en", "profile": "iso"}'
```

`/v1/check/batch` accepts `profile`/`rules` as request defaults or per
item. `/v2/check` accepts the same selection as `kotoshuProfile` /
`kotoshuRules` alongside `kotoshuGrammar=true`.

## Neural grammar correction (models)

`POST /v1/check` accepts `"grammar_model": true` to run the neural
grammar model (the GECToR-style tagger) for the language; the
response gains `grammar_corrected` (the corrected text) and
`grammar_edits` (each with character `start_offset`/`end_offset`,
`before`, `after`, `label` and `confidence`). The default is whether a
grammar model is present server-side — list the language in
`KOTOSHU_SERVER_GRAMMAR_LANGS` and the pre-warm thread downloads its
model from `kotoshu/grammar-<lang>` into the gem cache
(`<cache>/grammar/<lang>`). A `grammar_model: true` request without a
model, or on a kotoshu gem without `Kotoshu.grammar_correct`, answers
422 with a hint; when the optional `onnxruntime` gem is not installed
it answers 503. The Docker image installs `onnxruntime` explicitly.

```bash
curl -X POST http://127.0.0.1:9292/v1/check \
  -H "Content-Type: application/json" \
  -d '{"text": "He go to school.", "language": "en", "grammar_model": true}'
```

The grammar models are research models (CC-BY-NC-SA-4.0) and roughly
0.2–0.85 GB each; decode latency is 0.06–0.25 s/sentence at 4 rounds on
x86-64 (see the grammar models page for the per-model measurements).

## Language detection

`POST /v1/detect` reports which engine answered in the `engine`
field:

- `"lid-176"` — the 176-language lid.176 model served through the
  kotoshu native extension (kotoshu >= 0.10.0). The model is set up
  lazily on the first detect — one download, never at boot, and
  never at all under `KOTOSHU_OFFLINE=1` without a cache (Docker
  defaults to offline).
- `"heuristic"` — the 7-language character-set heuristic (en, de,
  es, fr, pt, ru, ja), the fallback whenever lid-176 cannot serve:
  kotoshu < 0.10.0, a pure-Ruby install or `KOTOSHU_BACKEND=ruby`,
  or the model missing after a failed setup.

Set `KOTOSHU_DETECT=heuristic` to pin the heuristic regardless of
the installed gem — the 0.1.1 behavior, byte for byte.

## Post-correction for ASR and OCR

`POST /v1/postcorrect` post-corrects an ASR transcript or OCR text with
the language dictionary: script-aware tokenisation, the original OCR
confusion table and cross-script look-alike table, dictionary-gated
diacritic restoration (fr, de, es, vi, tr, pl), the dictionary edit
sweep, and dictionary-gated joins and splits. `source` is required:
`asr` treats whitespace-delimited text; `ocr` treats line/region-delimited
text and enables the OCR confusion table (`rn`/`m`, `0`/`o`, `1`/`l`/`i`,
`5`/`s`, `8`/`b`, ...). `vocabulary` lists protected terms that are
never corrected; over HTTP the terms are sent inline (a bare string is
one term), not as a file path.

Only tokens that are not dictionary words are changed: real-word
corrections are disabled (no calibrated contextual layer ships), there
is no punctuation restoration, apostrophe tokens are left unchanged, and
join/split are dictionary-gated. Every response carries a `limits` list
stating these boundaries, and `realWordCorrections` is always `false`.

The response is the same JSON shape as `kotoshu postcorrect --format json`:
`source`, `language`, `input`, `corrected`, `changed`, `editCount`,
`tokenCount`, `realWordCorrections`, `limits`, and `edits` with character
and UTF-8 byte offsets, 1-based `line`/`column`, `before`, `after`,
`kind` (`ocr_confusion`, `homoglyph`, `diacritic`, `edit_sweep`, `merge`,
`split`), `rule`, heuristic `confidence`, `distance` and up to three
`alternatives`.

```bash
curl -X POST http://localhost:9292/v1/postcorrect \
  -H "Content-Type: application/json" \
  -d '{"text": "he11o wrold", "source": "ocr", "language": "en"}'
```

```json
{"source":"ocr","language":"en","input":"he11o wrold","corrected":"hello world",
"changed":true,"editCount":2,"tokenCount":2,"realWordCorrections":false,
"limits":["real-word corrections are disabled: ...","no punctuation restoration",
"tokens containing an apostrophe are left unchanged",
"a join requires a single-space gap and a dictionary word; a split requires two dictionary words"],
"edits":[{"start":0,"end":5,"byteStart":0,"byteEnd":5,"line":1,"column":1,
"before":"he11o","after":"hello","kind":"ocr_confusion","rule":"ocr:1->l+ocr:1->l",
"confidence":0.6052,"distance":2,"alternatives":[{"text":"hello","confidence":0.6052}]},
{"start":6,"end":11,"byteStart":6,"byteEnd":11,"line":1,"column":7,
"before":"wrold","after":"world","kind":"edit_sweep","rule":"edit_sweep:symspell",
"confidence":0.6667,"distance":1,"alternatives":[{"text":"world","confidence":0.6667}]}]}
```

`language` defaults to `KOTOSHU_SERVER_DEFAULT_LANG` (`en`). Missing or
non-string `text`, a `source` other than `asr`/`ocr`, or a non-string
`vocabulary`/`language` answers 400 `invalid_request`. An unset-up
language answers 422 `resource_not_setup` with a hint; a kotoshu gem
older than 1.0.25 (no `Kotoshu.postcorrect`) answers 422
`postcorrect_not_available`.

## Endpoints

| Method | Path | Body | Returns |
|---|---|---|---|
| `GET` | `/` | — | service metadata |
| `GET` | `/v1/health` | — | `{ status, ready, timestamp }` |
| `GET` | `/v1/version` | — | `{ server, kotoshu, ruby }` |
| `GET` | `/v1/languages` | — | `{ cached, supported, model }` |
| `POST` | `/v1/check` | `{ text, language?, format?, model?, grammar?, grammar_model?, profile?, rules? }` | `{ file, word_count, errors: [...], grammar_errors: [...], profile?, readability?, grammar_corrected?, grammar_edits?: [...] }` |
| `POST` | `/v1/check/batch` | `{ texts: [ string \| { text, language?, format?, model?, grammar?, grammar_model?, profile?, rules? } ], language?, format?, model?, grammar?, grammar_model?, profile?, rules? }` | `{ results: [{ index, status, result \| error }], count, failed }` |
| `POST` | `/v1/suggest` | `{ word, language?, max? }` | `{ word, suggestions: [...] }` |
| `POST` | `/v1/detect` | `{ text }` | `{ language, confidence, engine }` |
| `POST` | `/v1/postcorrect` | `{ text, source: "asr" \| "ocr", language?, vocabulary? }` | `{ source, language, input, corrected, changed, editCount, tokenCount, realWordCorrections, limits, edits: [...] }` |
| `GET` | `/metrics` | — | Prometheus text exposition 0.0.4 |
| `GET` | `/v2/languages` | — | LanguageTool-language list shape `[{ name, code, longCode, isVariant }]` |
| `POST` | `/v2/check` | form-encoded `text=…&language=en-US` or JSON `{ text, language, enabledRules?, disabledRules?, enabledCategories?, disabledCategories?, enabledOnly?, level?, preferredVariants?, kotoshuGrammar?, kotoshuProfile?, kotoshuRules? }` | `{ software, language, matches: [...], warnings: {} }` |

Each `error` and `suggestion` mirrors the lutaml-model serialization
(`word`, `distance`, `confidence`, `source`).

## Batch checks

`POST /v1/check/batch` checks many texts in one request. `texts` holds
strings (checked with the top-level options) or objects that override
them per item (`language`, `format`, `model`, `grammar`, `grammar_model`,
`profile`, `rules`).
A failing item does not fail the batch — it carries its own `status` and
`error` object:

```bash
curl -X POST http://localhost:9292/v1/check/batch \
  -H 'Content-Type: application/json' \
  -d '{"texts": ["helo wrold", {"text": "ciaoo", "language": "it"}]}'
```

```json
{"results":[
  {"index":0,"status":200,"result":{"file":null,"word_count":2,"errors":[...]}},
  {"index":1,"status":200,"result":{"file":null,"word_count":1,"errors":[...]}}
],"count":2,"failed":0}
```

The batch is bounded by `KOTOSHU_SERVER_BATCH_MAX_ITEMS` (default 100
items; over the limit answers 400 `batch_too_large`) and by the request
body limit (default 1 MiB; over the limit answers 413
`payload_too_large`). One batch request consumes one token from the rate
limiter.

## LanguageTool-compatible API

Editor plugins built for LanguageTool — the VS Code LanguageTool
extension, LTeX and other clients — speak the LanguageTool JSON API.
`kotoshu-server` implements the subset they need over the same engine as
the `/v1` routes:

- `POST /v2/check` takes the LanguageTool form encoding
  (`text=…&language=en-US`) or JSON, and returns `{ software, language,
  matches, warnings }`. Each match carries `message`, `shortMessage`,
  `replacements[]` (`{ value }`), `offset`, `length`, `context`,
  `sentence`, `type` and `rule` (id `KOTOSHU_SPELLING`, `issueType`
  `misspelling`, category `TYPO`).
- `POST /v2/check` accepts `language=en-US` or `language=auto`; with
  `auto`, `preferredVariants=en-US,de-DE` picks the matching variant of
  the detected language.
- Grammar findings from the rule-based `Kotoshu.grammar_check` are added
  when the request sets `kotoshuGrammar=true`; they carry `issueType`
  `grammar` and the grammar rule id.
- Rule and category filters follow LanguageTool: `disabledRules` and
  `disabledCategories` always remove matches; `enabledRules` and
  `enabledCategories` are a whitelist only when `enabledOnly=true`.
  `level` is accepted and has no effect (kotoshu has no picky tier).
- `GET /v2/languages` returns `Kotoshu.supported_languages` in the
  LanguageTool list shape (`name`, `code`, `longCode`, `isVariant`).

Not implemented: the `/v2/words` personal-dictionary endpoints and the
optional `premiumHint` / `buildDate` / `status` response fields.
Unknown request fields are accepted and ignored. The full field-by-field
support table and a sample client are in
[`docs/LANGUAGETOOL-COMPATIBILITY.md`](docs/LANGUAGETOOL-COMPATIBILITY.md);
the conformance suite is `spec/lt_conformance_spec.rb`.

```bash
curl -X POST http://localhost:9292/v2/check \
  -d 'text=helo wrold&language=en-US'
```

## Production hardening

All of this is off by default, so the server behaves exactly as before
until configured.

- **API-key auth** — set `KOTOSHU_SERVER_API_KEYS="key-one key-two"`.
  Every API route then requires `Authorization: Bearer <key>` or
  `X-API-Key: <key>`; a missing or invalid key answers 401 with
  `WWW-Authenticate: Bearer`. `/`, `/v1/health` and `/v1/version` stay
  public for Kubernetes probes; `/metrics` stays public unless
  `KOTOSHU_SERVER_METRICS_REQUIRE_AUTH=1`. Keys are compared as SHA-256
  digests and are never logged.
- **Rate limits** — set `KOTOSHU_SERVER_RATE_LIMIT` (requests per second)
  and optionally `KOTOSHU_SERVER_RATE_BURST` (bucket capacity, default
  the ceiling of the rate). Each client has one token bucket: the bucket
  is keyed by a digest of the API key when auth is on, otherwise by the
  client address. Over the limit answers 429 with `Retry-After`. The
  operational routes (`/`, `/v1/health`, `/v1/version`, `/metrics`) are
  not limited.
- **Request limits** — `KOTOSHU_SERVER_MAX_BODY_BYTES` (default 1 MiB)
  bounds every request body before Sinatra parses form parameters; over
  the limit answers 413 `payload_too_large`. `KOTOSHU_SERVER_BATCH_MAX_ITEMS`
  (default 100) bounds `/v1/check/batch`.
- **Structured request logs** — one JSON line per request on stderr:
  `ts`, `event`, `request_id`, `method`, `path`, `endpoint`, `status`,
  `duration_ms`, and when known `client`, `auth` and `items` (batch).
  Every response carries `X-Request-Id`: a well-formed incoming value is
  echoed, anything else is replaced by a UUID.
- **Prometheus metrics** — `GET /metrics` returns text exposition 0.0.4:
  `kotoshu_server_requests_total{method,endpoint,status}`,
  `kotoshu_server_request_duration_seconds` (histogram by method and
  route), `kotoshu_server_model_load_seconds{model}` (histogram;
  `model="semantic"` is the semantic analyzer construction,
  `model="grammar"` the first grammar-correct call on a language, which
  constructs the ONNX tagger), `kotoshu_server_resident_memory_bytes`
  (process RSS) and `kotoshu_server_info{version,kotoshu_version}`.

```bash
KOTOSHU_SERVER_API_KEYS="secret-key" \
KOTOSHU_SERVER_RATE_LIMIT=20 KOTOSHU_SERVER_RATE_BURST=40 \
  kotoshu-server

curl -H 'Authorization: Bearer secret-key' http://localhost:9292/metrics
```

The full security, rate-limit and limit environment is validated at boot;
a malformed value fails startup with a clear message.

## curl examples

```bash
# Check a document
curl -X POST http://localhost:9292/v1/check \
  -H "Content-Type: application/json" \
  -d '{"text":"helo wrold","language":"en"}'

# Suggestions for one word
curl -X POST http://localhost:9292/v1/suggest \
  -H "Content-Type: application/json" \
  -d '{"word":"helo","language":"en","max":3}'

# Detect language
curl -X POST http://localhost:9292/v1/detect \
  -H "Content-Type: application/json" \
  -d '{"text":"bonjour le monde"}'

# Post-correct OCR text
curl -X POST http://localhost:9292/v1/postcorrect \
  -H "Content-Type: application/json" \
  -d '{"text":"he11o wrold","source":"ocr","language":"en"}'
```

## Docker

```bash
docker build -t kotoshu-server .

docker run --rm -p 9292:9292 \
  -e KOTOSHU_SERVER_LANGUAGES="en de" \
  kotoshu-server
```

The image targets `linux/amd64`; on an arm64 host build it with
`docker build --platform linux/amd64 -t kotoshu-server .`. Healthcheck
probes `/v1/health` every 30s.

### Kubernetes (Helm) and air-gapped installs

A Helm chart lives in [`deploy/helm/kotoshu-server`](deploy/helm/kotoshu-server/README.md):
Deployment, Service, HTTP probes on `/v1/health`, optional cache PVC, optional
API-key Secret, Prometheus pod annotations and a `values-airgap.yaml` example.
For a network-isolated cluster build the image with the dictionaries and,
optionally, the neural grammar models baked into the cache, then load the
tarball (`image.pullPolicy=Never`):

```bash
docker build \
  --build-arg KOTOSHU_SERVER_VERSION=1.2.6 \
  --build-arg KOTOSHU_PREWARM_LANGS="en de" \
  --build-arg KOTOSHU_PREWARM_GRAMMAR_LANGS="en" \
  -t kotoshu-server:1.2.6 .
```

`KOTOSHU_PREWARM_GRAMMAR_LANGS` is optional (0.2–0.85 GB per model). The
image default `KOTOSHU_OFFLINE=1` already refuses downloads at request time;
the build-time pre-warm is the only network access. The image also installs
the `onnxruntime` gem (neural grammar and semantic models) and carries a
CycloneDX 1.6 SBOM of its installed gem set at `/app/sbom.cdx.json`.

Verified 2027-01-01: the 1.2.4 image built with these arguments (on an arm64
host with `--platform linux/amd64`), saved, checksummed, loaded and run with
`--network none` answered `/v1/health` (`ready: {en, de}`), `/v1/check`
with `grammar_model: true` returned `grammar_corrected` and `grammar_edits`,
`/v2/check` answered, and `/app/sbom.cdx.json` listed the 117 installed gems.
kotoshu-server 1.2.5 adds `POST /v1/check/batch`, API-key auth, token-bucket
rate limits, request-size limits, structured request logs, `GET /metrics` and
the `/v2/check` rule/category filters and `preferredVariants`; Helm chart
0.2.0 adds the matching values and `values-airgap.yaml`. kotoshu-server 1.2.6
adds `POST /v1/postcorrect` for ASR transcripts and OCR text (kotoshu >= 1.0.25)
and the chart appVersion is 1.2.6.

## Configuration

| Env var | Default | Purpose |
|---|---|---|
| `KOTOSHU_SERVER_PORT` | `9292` | Listen port |
| `KOTOSHU_SERVER_BIND` | `0.0.0.0` | Bind address |
| `KOTOSHU_SERVER_LANGUAGES` | `en` | Languages to pre-warm on boot |
| `KOTOSHU_SERVER_MODEL_LANGS` | unset | Languages to set up with a semantic model (requires kotoshu >= 0.7) |
| `KOTOSHU_SERVER_MODEL_TIER` | `fluency` | Model tier for `KOTOSHU_SERVER_MODEL_LANGS` |
| `KOTOSHU_SERVER_GRAMMAR_LANGS` | unset | Languages whose neural grammar model is downloaded at boot (requires a kotoshu gem with `Kotoshu.grammar_correct`) |
| `KOTOSHU_SERVER_LAZY` | `0` | Skip pre-warm; load on first request |
| `KOTOSHU_SERVER_DEFAULT_LANG` | `en` | When client omits `language` |
| `KOTOSHU_SERVER_LOG_LEVEL` | `info` | `debug`/`info`/`warn`/`error` |
| `KOTOSHU_DETECT` | `auto` | `heuristic` pins /v1/detect to the heuristic engine |
| `KOTOSHU_OFFLINE` | `1` (in Docker) | Never trigger downloads |
| `KOTOSHU_SERVER_API_KEYS` | unset | Space- or comma-separated API keys; unset disables auth |
| `KOTOSHU_SERVER_METRICS_REQUIRE_AUTH` | `0` | `1` requires an API key on `/metrics` when auth is enabled |
| `KOTOSHU_SERVER_RATE_LIMIT` | `0` | Requests per second per client; `0` disables rate limiting |
| `KOTOSHU_SERVER_RATE_BURST` | rate ceiling | Token bucket capacity per client |
| `KOTOSHU_SERVER_MAX_BODY_BYTES` | `1048576` | Maximum request body size in bytes (413 above) |
| `KOTOSHU_SERVER_BATCH_MAX_ITEMS` | `100` | Maximum items in one `/v1/check/batch` request |

## OpenAPI

The full OpenAPI 3.1 spec is at [`openapi.yaml`](./openapi.yaml). Use
`openapi-generator` to spin up SDKs in Rust / .NET / Java.

## License

BSD-2-Clause, same as Kotoshu.
