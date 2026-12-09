# opencode

As of 2026-12-09, opencode v2.5.0; local help beats the docs (which describe V2). `mini` launched, briefed and corrected via hc (v2.3.0); root session via the API checked live (v2.5.0); `--auto` and first-run prompts untested.

- **Detect:** `command -v opencode || test -x ~/.opencode/bin/opencode` (the installer's dir, often off PATH: then launch by full path). `opencode --version`.
- **Native:** tool `subagent`; subagents `general`, `explore`; primaries `build`, `plan`. `experimental.subagent_depth` defaults to 1, so a child usually does grandchild steps itself. Per-call model undocumented; agent config may pin one (UNVERIFIED), else the session model, reported. Foreground switch: unknown.

## hc launch

```bash
# <opencode> = the path Detect found.
<opencode> mini --model <provider/model>#<variant>   # default
<opencode> --auto <directory>                        # go-ahead only, untested
```

- **mini** (default): applies the routed model and effort; unattended only if the `permissions` config allows what the child needs. `#<variant>` rejected → the nearest accepted variant, or no suffix; report the effort that applied. `mini --agent <name>` picks a configured agent (UNVERIFIED).
- **--auto:** approves everything not explicitly denied, and has no `--model`, so it runs the configured default model and effort. Only when permissions don't cover the task, and only after telling the user and getting a go-ahead before the session's first one; the report names the model that ran. No go-ahead → current harness, native, reported.
- Banned for children: `opencode run`. `--standalone` runs a private server so env and config apply. `--auto` is in local help only.

IDs are `provider/model`. **Resolve a short name against `opencode models`** (once per session), never by guessing a provider: it matches any listed `<provider>/<short name>`. Several → a direct provider (`anthropic`, `openai`, `google`, `xai`) over a gateway (`opencode-go`, `opencode`). A `-free` or `-contributor` ID only when the user names it. Not listed under any provider = unsupported here, next tier entry. Never the same family's smaller model in its place (`gpt-6-luna` for `gpt-6-astra`): that drops a tier. Locally (2026-12-09) only `opencode-go/*` and `xai/*` are authed: `opencode-go` carries `claude-haiku-5-5`, `gpt-6-luna`, `gemini-4-argon` and others, so the judgment tier lands on `xai/grok-4.7`. More providers need `opencode auth`.

| Short name                           | Matches in `opencode models`                                     |
| ------------------------------------ | ---------------------------------------------------------------- |
| haiku                                | `*/claude-haiku-5-5` (`opencode-go/claude-haiku-5-5` listed)     |
| sonnet, opus, fable                  | `*/claude-sonnet-5-5`, `*/claude-opus-5-5`, `*/claude-fable-5-2` |
| gpt-6-luna, gpt-6.1-sol, gpt-6-astra | `*/<short name>` (`opencode-go/gpt-6-luna` listed)               |
| gemini-4-*                           | `*/<short name>`                                                 |
| grok-4.7                             | `*/grok-4.7` (`xai/grok-4.7` beats `opencode-go/grok-4.7`)       |

- **Effort:** append `#<variant>` (`openai/gpt-6.1-sol#high`): low `#low`, medium no suffix (or `#medium` if the default is higher), high `#high`, xhigh `#xhigh`. A variant the model's catalog doesn't list → the nearest listed one, or no suffix if it lists none; report the effort that applied. TUI: `ctrl+t` cycles.
- **Permissions:** `permissions` config allow / deny / ask; `deny` always enforced. Trust prompt: unknown. **Status to hc:** none (`null`). Busy text `esc interrupt`.
- **Skills:** `~/.config/opencode/skills`, `~/.claude/skills`, `~/.agents/skills`, and per project (walking up) `.opencode/skills`, `.claude/skills`, `.agents/skills`, so the usual symlink works. Reads CLAUDE.md when AGENTS.md is absent. `disable-model-invocation` and `/orchestrate`: unknown.
- **Hook:** a plugin's session `prompt` hook (edits text, can't reject; signature unknown) in `.opencode/plugins/` or `~/.config/opencode/plugins/` (S).

## Root session

Where `runners/hc.md` Root session says the harness file decides. Never a `--task` (Herdr appends it as a positional arg, opencode reads it as a directory: "No directory or command named …") and never `--prompt` (a new session's TUI submits it before loading config, so it runs on the built-in free default: "Model unavailable: opencode/…-free"). Instead three steps, in order: 1 and 2 in the foreground (2 needs 1's id, 3 needs 2's terminal id), 3 in the harness's background mode, with the `read` lines at its top when it runs as its own shell (never a new `id`):

```bash
IFS= read -r -d '' task <<'TASK' || :
<first message>
TASK
id=ses_$(printf '%012x' $(( $(date +%s) * 4096000 )) | tail -c 12)$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 14)
# 1. Create the session on its model, in its folder (id must start with ses_; a uuid is refused).
<opencode> api --standalone POST /api/session -d "$(jq -nc --arg id "$id" --arg p '<provider>' --arg m '<model>' --arg d '<dir>' \
  '{id:$id, model:{providerID:$p, id:$m}, location:{directory:$d}}')"
# 2. Open the tab on it: no --task.
herdr-app do tab.new --space '<space id>' --name '<name>' --folder '<dir>' \
  --argv "$(jq -nc --arg o '<opencode>' --arg id "$id" '[$o,"--standalone","--session",$id]')" --focus false
# 3. First message once the TUI reports idle. Exit 10 = not idle yet, nothing typed; retry up to 30 s.
for _ in $(seq 30); do hc send --if idle '<terminal id from step 2>' "${task%$'\n'}"; rc=$?; [ $rc -eq 10 ] || break; sleep 1; done; echo "send exit $rc"
```

- Step 1 prints the session JSON: check its `model` before step 2. The root TUI reports status to hc (`mini` doesn't), which is what `--if idle` needs; a plain `hc send` right after `tab.new` types into the tab's login shell and is lost, still exit 0.
- **Model:** the user's, if they named one. Else the `model` in the opencode config (`~/.config/opencode/opencode.json`, then the project's), if set: skip `model` in step 1. Else the judgment tier resolved as above, and the confirmation names the model and that a config `model` would change it. Step 3 exit not 0 → `hc read <t>`, tell the user; the tab stays.
