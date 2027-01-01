# LanguageTool compatibility

kotoshu-server answers the two LanguageTool HTTP endpoints that editor
clients use — `POST /v2/check` and `GET /v2/languages` — in the
LanguageTool 6.x JSON shape, over the same engine as the native `/v1`
routes. This file is the field-by-field support table the conformance
suite in `spec/lt_conformance_spec.rb` enforces. The migration guide for
operators (endpoint mapping, option mapping, model/memory sizing, known
gaps, air-gapped checklist) lives on the website at
`/docs/clients/migrate-from-languagetool`.

## Endpoints

| LanguageTool endpoint | kotoshu-server | Notes |
|---|---|---|
| `POST /v2/check` | `POST /v2/check` | Form-encoded (`text=…&language=en-US`) or JSON body. Same path, same response shape. |
| `GET /v2/languages` | `GET /v2/languages` | Same path; entries carry `name`, `code`, `longCode`, `isVariant`. |
| — (batching is calls to `/v2/check`) | `POST /v1/check/batch` | Native batch endpoint: many texts in one request with per-item results and errors. |
| `GET /v2/words`, `PUT /v2/words`, `DELETE /v2/words` | not implemented | The personal dictionary API is not exposed. The kotoshu gem's personal dictionary is a local file, not an HTTP resource. |
| `GET /v2/download/…`, `/v2/admin/…`, `/v2/info` | not implemented | kotoshu-server has no rule/ngram download endpoints; resources are pre-warmed at boot (`KOTOSHU_SERVER_LANGUAGES`, `KOTOSHU_SERVER_GRAMMAR_LANGS`). |
| — | `GET /v1/health`, `GET /v1/version`, `GET /metrics` | Native operational endpoints for probes, version and Prometheus. |

## `POST /v2/check` request fields

Unknown request fields are accepted and ignored (LanguageTool clients
send fields such as `motherTongue` and `dicts` that kotoshu does not
use). List fields accept comma- or whitespace-separated values.

| Field | Support | Behaviour |
|---|---|---|
| `text` | supported | Required. Missing or non-string `text` answers 400 (`invalid_request`). |
| `language` | supported | LanguageTool code (`en`, `en-US`, `de-DE`), case-insensitive; the base language selects the dictionary and grammar resources. `auto` runs `Kotoshu.detect_language` on the text and adds `language.detectedLanguage`. Unknown codes answer 422 (`resource_not_setup`). |
| `preferredVariants` | supported with `language=auto` | Comma-separated variants (e.g. `en-US,de-DE`). When the detected base language matches one of them, that variant is reported as `language.code`. Ignored for an explicit `language`. |
| `enabledRules` | supported | Comma-separated rule IDs. A whitelist only when `enabledOnly=true` (the LanguageTool default is every rule on); otherwise accepted and ignored. |
| `disabledRules` | supported | Comma-separated rule IDs to drop from `matches` (`KOTOSHU_SPELLING` for spelling, or a grammar rule id such as `EN_SV_AGREEMENT_3SG`). Disabled wins over enabled. |
| `enabledCategories` | supported | Comma-separated category IDs (`TYPOS`, `GRAMMAR`). A whitelist only when `enabledOnly=true`. |
| `disabledCategories` | supported | Comma-separated category IDs to drop from `matches`. |
| `enabledOnly` | supported | `true` switches `enabledRules` / `enabledCategories` to whitelist semantics; a match outside both lists is dropped, and with both lists empty nothing is reported. Default `false`. |
| `level` | accepted, no effect | `default` and `picky` behave identically — kotoshu has no picky rule tier. |
| `kotoshuGrammar` | kotoshu extension | `true` adds rule-based grammar findings (`Kotoshu.grammar_check`) with `rule.issueType = "grammar"` and the grammar rule id. Off by default. |

## `POST /v2/check` response fields

| Field | Support | Value |
|---|---|---|
| `software.name` | supported | `"Kotoshu"` |
| `software.version` | supported | server version (e.g. `1.2.5`) |
| `software.apiVersion` | supported | `1` |
| `software.premium` | supported | `false` |
| `software.buildDate`, `software.premiumHint`, `software.status` | not emitted | Optional in LanguageTool; absent here. |
| `language.name` | supported | Language name (e.g. `"English"`). |
| `language.code` | supported | The resolved code (`en-US`, `en`, …). |
| `language.detectedLanguage` | supported for `language=auto` | `{ name, code }`; absent for an explicit language. |
| `matches[]` | supported | Sorted by `offset`, then `length`. Empty array when clean. |
| `matches[].message`, `shortMessage` | supported | Human-readable message; `shortMessage` is `"Spelling"` or `"Grammar"`. |
| `matches[].replacements[]` | supported | `{ "value": "…" }`; up to five spelling suggestions, all grammar suggestions. |
| `matches[].offset`, `length` | supported | **UTF-16 code units** (Java string semantics), counted in `text`. |
| `matches[].context` | supported | `{ text, offset, length }`: the sentence segment (leading whitespace trimmed) and the match offset inside it in UTF-16 units. |
| `matches[].sentence` | supported | The sentence around the match (split on `.`, `!`, `?`, newline). |
| `matches[].type.typeName` | supported | `"Other"` for spelling and grammar matches. |
| `matches[].rule.id` | supported | `KOTOSHU_SPELLING` for spelling; the grammar rule id (e.g. `EN_SV_AGREEMENT_3SG`) for rule-based grammar findings. |
| `matches[].rule.description`, `issueType` | supported | Spelling: `issueType = "misspelling"`; grammar: `issueType = "grammar"`. |
| `matches[].rule.category` | supported | `{ id: "TYPOS", name: "Possible Typo" }` for spelling; `{ id: "GRAMMAR", name: "Grammar" }` for grammar. |
| `matches[].ignoreForIncompleteSentence` | supported | `false`. |
| `matches[].rule.subId`, `rule.url`, `rule.tags`, `rule.isPremium` | not emitted | Optional in LanguageTool; absent here. |
| `warnings.incompleteResults` | supported | `false`. |
| `warnings` as an array | not applicable | LanguageTool 6.x returns the object shape above; kotoshu does too. |

## `GET /v2/languages` response fields

| Field | Support | Value |
|---|---|---|
| `name` | supported | The language's English name. |
| `code` | supported | The registered language code (e.g. `en-US`, `de-DE`, `it`). |
| `longCode` | supported | Equal to `code`. |
| `isVariant` | supported | `true` when the code carries a region/script subtag (`-` or `_`). |

## Error responses

Errors use the kotoshu JSON envelope (`{ "error", "message", "hint"? }`),
not LanguageTool's HTML error page:

| Status | `error` | When |
|---|---|---|
| 400 | `invalid_request` | Missing `text`; malformed JSON body. |
| 401 | `unauthorized` | `KOTOSHU_SERVER_API_KEYS` is set and no valid key was sent. |
| 413 | `payload_too_large` | Body exceeds `KOTOSHU_SERVER_MAX_BODY_BYTES` (default 1 MiB). |
| 422 | `resource_not_setup` | Unknown language, or a language whose dictionary is not set up. |
| 429 | `rate_limited` | Token bucket exhausted (`KOTOSHU_SERVER_RATE_LIMIT`); carries `Retry-After`. |

## Conformance suite

`spec/lt_conformance_spec.rb` validates every response against JSON
Schemas in `spec/fixtures/languagetool/` (`check-response.schema.json`,
`languages-response.schema.json`, Draft 2020-12) and exercises the
request fields above: form and JSON bodies, base and variant codes,
`auto` + `preferredVariants`, UTF-16 offsets (including an astral-plane
emoji), clean and empty text, every rule/category filter, `level`,
`kotoshuGrammar`, and the error statuses.

```bash
bundle exec rspec spec/lt_conformance_spec.rb
```

## Sample client

Form-encoded, the encoding LanguageTool clients send:

```bash
curl -X POST http://localhost:9292/v2/check \
  -d 'text=helo wrold&language=en-US'
```

Python (standard library only):

```python
import json
import urllib.parse
import urllib.request

body = urllib.parse.urlencode({"text": "helo wrold", "language": "en-US"}).encode()
request = urllib.request.Request(
    "http://localhost:9292/v2/check",
    data=body,
    headers={"Content-Type": "application/x-www-form-urlencoded"},
)
with urllib.request.urlopen(request) as response:
    result = json.load(response)

for match in result["matches"]:
    replacements = [r["value"] for r in match["replacements"]]
    print(match["offset"], match["length"], match["message"], replacements)
```

JavaScript (fetch):

```javascript
const body = new URLSearchParams({ text: "helo wrold", language: "en-US" });
const response = await fetch("http://localhost:9292/v2/check", {
  method: "POST",
  headers: { "Content-Type": "application/x-www-form-urlencoded" },
  body,
});
const result = await response.json();
console.log(result.matches);
```

With API-key auth enabled, add `Authorization: Bearer <key>` (or
`X-API-Key: <key>`) to every request. Native clients should prefer
`POST /v1/check`, `POST /v1/check/batch` and `GET /v1/languages`; see
the [README](../README.md) and `openapi.yaml`.
