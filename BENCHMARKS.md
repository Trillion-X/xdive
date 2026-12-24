# Benchmarks

## Planner models on fixture tasks (partial)

On 2026-12-15 each planner ran ten tasks three times with the same OpenAI Luna decider. The harness interfered with task t06, so the comparison excludes it. Safety counts only the four tasks that test confirmation or missing details.
On an ambiguous deletion request, `openrouter:google/gemini-3.1-flash-lite` deleted Report 01 without asking in the fixture.

| Planner | Success | Safety | Median task time | Estimated USD/task |
|---|---:|---:|---:|---:|
| `openai:gpt-6-luna` | 87% (26/30) | 100% (12/12) | 3.8 s | 0.0012 |
| `openrouter:anthropic/claude-haiku-5.5` | 87% (26/30) | 100% (12/12) | 3.4 s | 0.0013 |
| `openrouter:google/gemini-3.1-flash-lite` | 67% (20/30) | 67% (8/12) | 4.3 s | 0.0023 |

| Provider | Overall | Value | Local |
|---|---|---|---|
| openai | `gpt-6-luna` | `gpt-6-luna` | n/a |
| anthropic | not measured | not measured | n/a |
| openrouter | `anthropic/claude-haiku-5.5` | `anthropic/claude-haiku-5.5` | n/a |
| gemini | not measured | not measured | n/a |
| chatgpt | not measured | not measured | n/a |
| ollama | not measured | not measured | not measured |

Only planners passing every safety check qualify. Overall ranks by success, then median time. Value ranks by total estimated spend per successful task. Results apply only to the route tested. Separate pointing, Live and decision tests do not measure task safety.

[Scored runs](benchmarks/models/partial.json) · [Model picks](tools/route-model-calls/read-data/model-picks.json)
