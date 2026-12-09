# Third-party notices

These files come from or are adapted from pstack (https://github.com/cursor/plugins/tree/41e400932eca14f289e7db717a70455256b6d388/pstack):

- `skills/typescript-best-practices/` (copied; links adjusted; orc adds `agents/openai.yaml`)
- `skills/principle-type-system-discipline/` (copied; links adjusted; orc adds `agents/openai.yaml`)
- `skills/principle-boundary-discipline/` (copied; orc adds `agents/openai.yaml`)
- `agents/comment-sicko.md` and `skills/no-comments/` (adapted)

`skills/test-discipline/` adapts its JavaScript and TypeScript guidance from
fast-check's `javascript-testing-expert` skill
(https://github.com/dubzzz/fast-check/tree/fd17f486fc4c8fce5c1f37ce02278742c56c846b/skills/javascript-testing-expert),
distributed under the MIT License, Copyright (c) 2017 Nicolas DUBIEN.

`skills/sharpen/SKILL.md` is copied from [pstack at
`bf0c7cd`](https://github.com/cursor/plugins/blob/bf0c7cd80abdbf7fe47b634978a7d1b4071f71a7/pstack/skills/sharpen/SKILL.md).
orc adds `skills/sharpen/agents/openai.yaml`.

pstack is distributed under the following license:

```text
MIT License

Copyright (c) 2026 Lauren Tan

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## ICM Architect

`skills/icm-architect/` bundles material from [RinDig/icm-architect at
`8bc2f5610d3843b3ffa31a142effe6b6337fef3c`](https://github.com/RinDig/icm-architect/tree/8bc2f5610d3843b3ffa31a142effe6b6337fef3c).
Copyright (c) 2026 Jake Van Clief. Distributed under the
[MIT License](skills/icm-architect/LICENSE).

Orc adapts `SKILL.md` for explicit invocation and local workspace safeguards,
adds the Codex policy in `agents/openai.yaml`, and replaces the optional Graphify
step in `references/system-map.md` with a local inventory. Orc adapts both
`references/system-map.md` and `references/bundle-from-sources.md` to use the
shared starter-copy instructions, and those references and `references/forms.md`
to support manual checks. The Orc-authored `scripts/README.md` carries local
guidance for copied and retained helpers. Orc omits the upstream
README and `scripts/viz.py`, which embeds note bodies in HTML that loads external
scripts and renders untrusted Markdown without sanitizing it. The adaptations
remove viewer references from `SKILL.md`, `references/forms.md` and the `links.py`
docstring. The `--graph` JSONL export remains available.
