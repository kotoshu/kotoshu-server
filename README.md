# kotoshu-server

Self-hostable HTTP API wrapping the [Kotoshu](https://github.com/kotoshu/kotoshu) spell checker.

## Status

MVP. Six endpoints over JSON. Rack/Sinatra + Puma. Pre-warms
languages on boot. Designed as the deployment surface for non-Ruby
SDKs (`kotoshu-py`, `kotoshu-js`, `kotoshu-go`).

See `TODO.impl/64-http-api-and-sdks.md` for the full plan.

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

## Endpoints

| Method | Path | Body | Returns |
|---|---|---|---|
| `GET` | `/` | — | service metadata |
| `GET` | `/v1/health` | — | `{ status, ready, timestamp }` |
| `GET` | `/v1/version` | — | `{ server, kotoshu, ruby }` |
| `GET` | `/v1/languages` | — | `{ cached, supported, model }` |
| `POST` | `/v1/check` | `{ text, language?, format?, model?, grammar?, grammar_model? }` | `{ file, word_count, errors: [...], grammar_errors: [...], grammar_corrected?, grammar_edits?: [...] }` |
| `POST` | `/v1/suggest` | `{ word, language?, max? }` | `{ word, suggestions: [...] }` |
| `POST` | `/v1/detect` | `{ text }` | `{ language, confidence, engine }` |
| `GET` | `/v2/languages` | — | LanguageTool-language list shape `[{ name, code, longCode, isVariant }]` |
| `POST` | `/v2/check` | form-encoded `text=…&language=en-US` or JSON `{ text, language, kotoshuGrammar? }` | `{ software, language, matches: [...], warnings: [] }` |

Each `error` and `suggestion` mirrors the lutaml-model serialization
(`word`, `distance`, `confidence`, `source`).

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
- `POST /v2/check` accepts `language=en-US` or `language=auto` (detected
  with `Kotoshu.detect_language`).
- Grammar findings from the rule-based `Kotoshu.grammar_check` are added
  when the request sets `kotoshuGrammar=true`; they carry `issueType`
  `grammar` and the grammar rule id.
- `GET /v2/languages` returns `Kotoshu.supported_languages` in the
  LanguageTool list shape (`name`, `code`, `longCode`, `isVariant`).

Not implemented: the LanguageTool rule/category filters (`enabledRules`,
`disabledRules`, `enabledCategories`, `disabledCategories`), the
`/v2/words` personal-dictionary endpoints, and the `premiumHint` /
`buildDate` fields. Those request fields are accepted and ignored.

```bash
curl -X POST http://localhost:9292/v2/check \
  -d 'text=helo wrold&language=en-US'
```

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
Deployment, Service, HTTP probes on `/v1/health`, and an optional cache PVC.
For a network-isolated cluster build the image with the dictionaries and,
optionally, the neural grammar models baked into the cache, then load the
tarball (`image.pullPolicy=Never`):

```bash
docker build \
  --build-arg KOTOSHU_PREWARM_LANGS="en de" \
  --build-arg KOTOSHU_PREWARM_GRAMMAR_LANGS="en" \
  -t kotoshu-server:1.2.4 .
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

## OpenAPI

The full OpenAPI 3.1 spec is at [`openapi.yaml`](./openapi.yaml). Use
`openapi-generator` to spin up SDKs in Rust / .NET / Java.

## License

BSD-2-Clause, same as Kotoshu.
