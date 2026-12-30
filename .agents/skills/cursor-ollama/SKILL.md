---
name: cursor-ollama
description: >-
  Bootstrap, manage, or troubleshoot a local Ollama model bridge for Cursor IDE
  (authenticated /v1 gateway + HTTPS tunnel). Use when connecting Cursor to a
  local Ollama model, starting/stopping/checking the bridge, switching the
  Ollama model or context window for Cursor, setting up a static ngrok domain,
  or fixing Cursor Override OpenAI Base URL and Verify errors.
---

# Cursor Ollama Bridge

Connect Cursor IDE to a local Ollama model through an authenticated local OpenAI-compatible gateway (`127.0.0.1:11435`) and an HTTPS tunnel (`ngrok` or `cloudflared`).

## Why Both Gateway and Tunnel Exist

- **Cloud routing**: Cursor sends **Override OpenAI Base URL** requests from `api2.cursor.sh`, so `localhost:11434` is unreachable without a public HTTPS tunnel.
- **GPU & model protection**: Raw Ollama has no authentication and exposes `/api/pull` and `/api/delete`. The bundled gateway enforces a persistent `Bearer` token (`~/.config/cursor-ollama/api_key`) and restricts access to `/v1/*`.
- **Cursor Verify compatibility**: Cursor's **Verify** check often probes with `gpt-4o` or other `gpt-*` names; the gateway maps those probes to the active local Ollama model and exposes a hyphenated alias (`qwen3.5-9b` alongside `qwen3.5:9b`) in case a Cursor build rejects `:` in custom model IDs.

## Workflow

Resolve paths relative to this skill directory (`scripts/cursor-ollama.sh`). Because the bridge talks to `127.0.0.1:11434`, binds `127.0.0.1:11435`, and opens an outbound tunnel, run `scripts/cursor-ollama.sh` outside network-restricted sandboxes when your harness sandboxes shell networking.

### 1. Check Current State First

```bash
scripts/cursor-ollama.sh --status
```

- **Done when**: If `Status: RUNNING` already matches the user's requested model and tunnel mode, return the printed `Model`, `OpenAI API Key`, and `Override OpenAI URL` directly without restarting the tunnel (preserving the existing URL in Cursor).

### 2. Start or Reconfigure the Bridge

When stopped, or when changing `--model`, `--ctx`, `--tunnel`, or `--ngrok-domain`, run in `--daemon` mode so the script detaches cleanly after verification:

```bash
scripts/cursor-ollama.sh --daemon --model <ollama-tag>
```

Common flags (run `scripts/cursor-ollama.sh --help` for the full list):
- `--model <tag>` — target Ollama tag (defaults to `qwen3.5:9b`; pulls automatically if missing).
- `--ngrok-domain <host>` — bind a permanent free static ngrok domain (`<name>.ngrok-free.app`) so the Base URL in Cursor stays fixed across restarts.
- `--tunnel cloudflared` — force a zero-account Cloudflare Quick Tunnel (`*.trycloudflare.com`).
- `--ctx <tokens>` — set `OLLAMA_CONTEXT_LENGTH` when starting Ollama (default `32768`).
- `--stop` — terminate the background tunnel and gateway cleanly.

- **Done when**: The script exits `0`, `scripts/cursor-ollama.sh --status` reports `Status: RUNNING`, and `End-to-end verification passed!` appears (or a follow-up `curl -fsS "<Base URL>/models" -H "Authorization: Bearer <API Key>"` returns HTTP 200 with the model ID).

### 3. Hand Off Exact Cursor Settings

Give the user the four exact fields for **Cursor -> Settings (`Cmd + Shift + J`) -> Models**:

1. **+ Add Model**: `<model>` *(mention `<model-alias>` as fallback if Cursor dislikes `:`)*
2. **OpenAI API Key**: `<API Key>` *(persisted in `~/.config/cursor-ollama/api_key`)*
3. **Override OpenAI Base URL** *(toggle ON)*: `<https://.../v1>` *(already copied to macOS clipboard unless `--no-copy`)*
4. **Click Verify / Save**, then select `<model>` in **Chat**, **Agent/Composer**, or **`Cmd + K`**.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Verify` fails immediately after tunnel creation | Quick-tunnel DNS (`trycloudflare.com`) still propagating | Wait 5–10 seconds, run `curl -fsS "<Base URL>/models" -H "Authorization: Bearer <Key>"` to confirm resolution, then click **Verify** again. |
| `ngrok` exits with `ERR_NGROK_108` (session limit) or missing authtoken | Another `ngrok` agent is active on the account, or `ngrok` is unconfigured | Re-run with `--tunnel cloudflared`. |
| Truncated prompts or ignored file context in Agent/Chat | Running Ollama instance was launched earlier with a small context window | Restart Ollama with a larger context window (`OLLAMA_FLASH_ATTENTION=1 OLLAMA_CONTEXT_LENGTH=32768`) or create a Modelfile setting `PARAMETER num_ctx 32768`. |
| Cursor inline ghost-text (`Cursor Tab`) still uses cloud | `Cursor Tab` uses Cursor's proprietary completion model | Expected behavior — custom OpenAI Base URLs power **Chat**, **Composer/Agent**, and **`Cmd + K`** inline edits. |
