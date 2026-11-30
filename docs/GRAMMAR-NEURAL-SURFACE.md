# Design note — serving the neural grammar models

## The finding

The 1.1.0 release exposes grammar RULES on `POST /v1/check` (the
`grammar: true` flag runs `Kotoshu.grammar_check`, which loads the
bundled YAML rule tiers). The NEURAL grammar models — the fifteen
deberta-era rungs published on Hugging Face (kotoshu/grammar-*),
every one gated on fixed held-out benchmarks — are not reachable
from this server: they load only through the Ruby gem's serving path
in a consumer's own process.

A verified end-to-end probe (2026-11-30) confirms the spell path and
the rule path work on a clean runner, and that the neural surface is
the missing piece: the rules ship, the models do not load.

## Why it matters

The server exists as the deployment surface for the non-Ruby SDKs
(kotoshu-py, kotoshu-js, kotoshu-go). Today those SDKs reach the
spell and semantic surfaces only. The measured grammar shelf —
F0.5 0.98 on French, 0.91 on Urdu, 0.80 on German and Italian —
requires embedding the Ruby gem in every consumer process, which the
non-Ruby SDKs cannot do.

## The proposed mechanism (matches the semantic-model pattern)

- `KOTOSHU_SERVER_GRAMMAR_LANGS="de fr"` — languages whose grammar
  model pre-warms at boot: the artifact downloads from
  kotoshu/grammar-<lang> (the shipped fp16 ONNX + labels + pieces +
  charsmap, exactly what the gem serves), and the decoder loads
  through onnxruntime.
- `POST /v1/check` gains `"grammar_model": true|false` (default: on
  when the language has a grammar model server-side), returning
  neural `grammar_edits` alongside the rule `grammar_errors`.
- Latency and memory are documented, not hidden: the measured decode
  is 0.26–6.0 seconds per sentence at 4 rounds on x86-64 runners,
  and roughly 0.9–1.2 GB resident per loaded model.

## The costs

- The server's bundle carries onnxruntime (already a soft dependency
  for the semantic surface — the same pattern).
- One-time model downloads at boot per configured language
  (226–350 MB each).
- The server gemspec's kotoshu dependency floor moves to the
  grammar-capable line (`>= 1.0.9` — the probe verified the facade
  works there), which is a dependency decision for the owner.

## The alternative

Keep the neural models Ruby-only and have the SDKs treat grammar as
an HTTP call to a self-hosted server. This works today for Ruby
consumers only, and leaves the measured shelf unreachable from the
SDKs the server was designed to serve.
