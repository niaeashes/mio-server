# mio

A character-driven agent shared by a family (one per household).
Chat (iOS / macOS app) → Agent Loop (Ruby, on a Mac at home or similar) → Ollama (on a Mac mini or similar, over Tailscale) or an OpenAI-compatible API.

The agent replies in the language the user writes in: the prompts are in English with a "reply in the user's language" rule, so conversations in Japanese (or any other language) still work.

This repository contains only the server. The iOS / macOS apps will be distributed separately on the App Store (in preparation) and are not included here. The apps talk to the server only through the JSON API and SSE described in "API for the apps" below, so you can also write your own client.

The system is split into the **inside**, which holds the family's data, and the **outside**, which talks to the outside world. The only boundary between them is the task: the only things that cross to the outside are a task's cleansed question / queries / urls. The outside has no access to the DB, the conversation history, the persona or the list of private terms.
- Tools on the inside (which talks to the family): create_task (create a task, such as research), status (check on jobs, tasks, documents, reminders and heartbeat), read_history / search_history (past conversations), join_previous_session (join the previous chat session, which was split off by time), edit_heartbeat (heartbeat checklist items), edit_reminders (reminders)
- Tools on the outside (the researcher): only web_search (Tavily) and web_fetch (trafilatura in a container)

## Requirements

- Ruby 3.2 or later and Bundler (the server; SQLite is used through the `sqlite3` gem)
- Docker or Podman (the `fetcher/` container for extracting page text)
- Ollama (inference; run it on a Mac mini or similar), or a key for an OpenAI-compatible API
- Tailscale (connections from family members' devices, and https via `tailscale serve`)
- A Tavily API key (web search on the outside)

## Setup and startup

```sh
bundle install
cp mio.example.yml mio.yml        # set auth.origin to the server URL and llms.local.url to the Mac mini's Tailscale IP
cp .env.example .env              # fill in TAVILY_API_KEY (and the OpenAI-compatible key, if you use one)
docker build -t mio-fetcher fetcher/   # for podman, set fetch.runtime: podman in mio.yml
bin/mio                           # listens on 127.0.0.1:4567
tailscale serve --bg 4567         # serves over https within the tailnet
bin/mio-user invite               # invite code for the first person (see "Family sign-in (passkeys)" below)
```

- Don't overwrite an existing `mio.yml` or `.env` (check before running `cp`)
- `mio.yml` is required, and the server won't start without `auth.origin` (the sample value `https://<machine>.<tailnet>.ts.net` won't pass as-is). If your server previously ran without sign-in, see "Migrating from no sign-in" below
- The character is optional: put your own in `persona.md` (private: it is in `.gitignore`; format under "Directory layout"). Without it, no character prompt is used
- `bin/mio` loads `.env` and then starts `puma -C config/puma.rb`
- By default the server listens on `127.0.0.1` (`PORT`, default 4567). If you set `HOST` (for example, the Tailscale IP), it listens there directly. The API still requires sign-in in that case, but passkeys only work on pages opened from `auth.origin`, and the connection stays plain http. Normally, leave `HOST` unset and use `tailscale serve`

## Tests and verification

```sh
# All tests (Minitest; no real network or real inference)
bundle exec ruby -Ilib -Itest -e 'Dir["test/*_test.rb"].each { require File.expand_path(_1) }'

# A single file
bundle exec ruby -Ilib -Itest test/config_test.rb

```

- Tests replace the external LLM, search and fetcher with `FakeOllama` / `FakeSearch` / `FakeFetcher` from `test/test_helper.rb`, and use a temporary file or `:memory:` for the DB
- There is no automated lint / formatter / CI yet
- The prefill benchmark (`bin/bench-prefill`) uses a real Ollama. See "Measuring to set the page-text limit" below

## API for the apps

Clients (the iOS / macOS apps) talk to the server only through the JSON API and SSE, and never touch the server's DB or files.

- In the app, enter the server URL (the `https://<machine-name>.<tailnet>.ts.net` from `tailscale serve`)
- Speaker: the family member who signed in with a passkey (see "Family sign-in (passkeys)" below). Sign-in is required
- APIs used: `/api/version` (no sign-in needed; `api`: the server's API level, `min_app_api`: the minimum app level that can connect. The app asks for this first, and if the levels don't match, it shows "Update the server" or "Update the app" and stops reconnecting. Older servers without this endpoint are treated as level 0) · `/api/session` (`me`, and the sign-in method `auth`; currently always `passkey`. When sign-in was optional, `tailscale` was also possible) · `/api/messages` (GET / POST; family members' messages carry a `user_id`) · `/api/events` (SSE; if the connection drops, reconnect after 3 seconds and re-fetch the differences once connected) · `/api/documents` · `/api/tasks` (task list; url_sources is not exposed) · `/api/status` (recent jobs, reminders, heartbeat checklist items, usage costs) · `/api/logs` (logs; see "Logs" under "How it works" below)
- The app also uses `/api/auth/token` (POST: exchange a code for a token, DELETE: sign out), `/api/auth/devices` (GET: your own signed-in devices, `DELETE /api/auth/devices/<ID>`: sign that device out) and `/api/invites` (POST: create an invite code), and sends `Authorization: Bearer <token>` with every call. On a 401, it shows the sign-in sheet and stops reconnecting
- API compatibility: the apps are distributed separately from the server, so published API paths, fields and SSE events are never removed or changed in meaning; they are only added to. When you add a feature that the apps rely on, bump `Mio::App::API_VERSION` (`lib/mio/app.rb`) by 1; a client shows "Update the server" for servers below the level it needs. Raise `MIN_APP_API` only when compatibility truly can't be kept
- Documents and logs contain strings that come from the web. Clients must not render HTML or arbitrary Markdown as-is: interpret only a limited set of formatting (headings, paragraphs, lists, links, emphasis, code), and only enable `http(s)` links

## Family sign-in (passkeys)

Each family member is a separate user (so you can tell who is talking, even on a shared iPad or when the family shares one tailnet account). Sign-in is required, and the server won't start unless `auth.origin` is set in `mio.yml`. Apart from `/api/version` and the token exchange, `/api/` can't be used without a signed-in token (calls to the API from other pages in the tailnet, or from pages on this Mac, are refused without a token).

```yaml
auth:
  origin: https://<machine-name>.<tailnet>.ts.net   # the server URL entered in the app
```

```sh
bin/mio-user invite               # invite code for the first person (valid for 24 hours, single use)
bin/mio-user invite <ID>          # invite code that adds a passkey to that user (no name needed; whoever uses it signs in as that user)
bin/mio-user list                 # users and each one's signed-in devices
bin/mio-user link <login-name> <ID>  # reassign earlier messages sent under a Tailscale login name to that user
bin/mio-user revoke <ID>          # sign that user out on all devices
```

- **Passkeys are used on a page served by the server**: the app opens `<server>/auth/login` with `ASWebAuthenticationSession`, and that page creates or uses a passkey through the browser's WebAuthn. The RP ID is the host of `auth.origin`, so a self-hosted server doesn't need its own domain, and the app doesn't need Associated Domains. The page loads no external scripts and uses CSP to talk only to this server
- **Returning to the app (PKCE)**: each time, the app generates a random `verifier` and passes its SHA-256 to the page as `app_challenge`. Once the passkey succeeds, the page moves to `mio://auth?code=…`, and the app sends `code` and `verifier` to `POST /api/auth/token` to get a token. The code is valid for 2 minutes and single use, and can't be exchanged for a token without the `verifier` (so even an app that intercepts `mio://` can't use it)
- **Registration is invite-only**: a new person enters an invite code and a name (up to 20 characters, not already used by another family member) on the page and creates a passkey. Invite codes are created by a signed-in family member through "Invite a family member" in the app's status screen, or, for the first person, with `bin/mio-user invite`. Passkeys sync through iCloud Keychain, so on another device with the same Apple account, "Sign in with a passkey" is all that's needed
- **Tokens**: stored per server in the device's keychain. The server keeps only the SHA-256. A token expires after 90 days of non-use. "Sign out" in the status screen removes the token for that device
- **Signed-in devices**: if you enter a device name in the sign-in sheet (up to 40 characters; defaults to the name entered last time, or the computer name on a Mac, or the model name on iPhone / iPad), it is stored with the token. Under "Signed-in devices" in the status screen, you can see your own devices' names, when they signed in and when they were last used (approximate, to the hour), and sign out other devices individually (a lost phone, a Mac you gave away, etc.). You can only see your own devices; use `bin/mio-user list` to see everyone's. Device names are never passed to the model or the outside
- **Speaker**: a signed-in family member's message has `speaker` set to `user:<ID>`, `speaker_name` set to the registered name, and `user_id` set to that ID. The model still sees the name, as before. Family members' names are also added to the private terms automatically
- Visibility is not split per user (any signed-in family member can read all conversations, tasks, documents and logs)
- In-progress passkey exchanges (5 minutes) and codes are kept only in memory. If the server restarts, any sign-in in progress at the time has to start over
- If the host of `auth.origin` changes (renaming the machine or tailnet, moving to another Mac), existing passkeys stop working. Recreate passkeys one person at a time with `bin/mio-user invite <ID>` (users and their messages are kept). The same applies when adding a device with a different Apple account
- The server URL entered in the app must be the same as `auth.origin` (pages opened from another address can't use passkeys, and calls from the page are refused if the `Origin` differs). For testing on this Mac, `http://localhost:4567` also works (IP addresses can't be used with WebAuthn)

### Migrating from no sign-in

Sign-in used to be optional: without `auth.origin`, the speaker was determined from the `tailscale serve` headers. Now, without `auth.origin`, startup stops with `auth.origin: is required`.

1. Add `auth.origin` (the server URL entered in the app) to `mio.yml`
2. Create an invite code for the first person with `bin/mio-user invite` and sign in from the app. Invite the other family members through "Invite a family member" in the app's status screen
3. To assign earlier messages to the person who sent them, run `bin/mio-user link <login-name> <ID>` (find the ID with `bin/mio-user list`)

Until family members sign in, the app receives 401 and shows the sign-in sheet. Conversations and data are not lost.

## Configuration (`mio.yml` and `.env`)

Configuration lives in `mio.yml`, which is read once at startup. `mio.example.yml` is a sample of every setting. The file is required, and only `auth.origin` has no default (any other setting falls back to its default if omitted). Use `MIO_CONFIG=/path/to/mio.yml` to point to a different file. Relative paths (DB, persona, heartbeat) are resolved from the project root. Unknown keys, wrong types and references to nonexistent LLM backends stop startup with an error that names the location (for example, `llms.together.url`).

You can define several named LLM backends under `llms`, and choose the one that talks to the family with `agent.llm: <name>`. The default, `local`, is Ollama (URL `http://127.0.0.1:11434`, model `muse-glimmer:30b-mlx`). To use a service with an OpenAI-compatible `/chat/completions` endpoint (such as Together AI), enable the sample `together` entry along with its key in `.env`, and set `agent.llm: together`.

```yaml
agent:
  llm: together
```

- `llms.<name>.api` is either `ollama` or `openai`. For Ollama, set `url`, `model`, `num_ctx`, `keep_alive` and `timeout` (default 900 seconds); for OpenAI-compatible APIs, set `url`, `model` and `timeout` (default 180 seconds). If omitted, the Ollama URL and model fall back to the defaults above
- For OpenAI-compatible APIs, `reasoning_effort` (tool stage) and `rewrite_reasoning_effort` (rewrite stage) are not sent if empty
- If you set all three of `input` / `cached_input` / `output` under `prices` (USD per 1M tokens), the cost of each inference is calculated, logged and stored in `inferences` (shown under "Usage" in the status screen). When the service returns the cost itself in `usage.cost` (OpenRouter, for example), that value is used instead of `prices`
- If you set `usage` to the URL of the service's own usage / billing page, a link to that page appears under "Usage" in the status screen (for checking the estimate). Only `http(s)` URLs with a host are accepted; anything else stops startup. The server never fetches this page
- `agent` has `max_tool_steps` (6), `history_tokens` (4000), `reply_chars` (80, the target reply length in characters) and `session_gap_minutes` (60, at least 1; once the chat has been quiet this long, a new session starts)
- `search` has `api` (search service; currently only `tavily`, which is also the default), `api_key_env`, `max_results` (5) and `snippet_chars` (300)
- `fetch` has `runtime` (`docker` / `podman`; auto-detected if empty), `image`, `max_chars` (3000) and `timeout` (60 seconds)
- `heartbeat` has `interval` (7200 seconds; `0` stops only the heartbeat), `quiet`, `idle_minutes` (30) and `path`
- `logs` has `keep_days` (14, at least 1). Log lines stored in the DB are deleted after this many days
- `auth` has `origin` (required). Only `https://<host>[:port]` or `http://localhost[:port]` is accepted; empty values, paths or queries, and IP addresses stop startup (see "Family sign-in (passkeys)" above)
- `db`, `persona` and `time_zone` change the SQLite file, the character (optional; without the file, no character prompt is used) and the time zone

`.env` holds **only API keys** (Tavily, and the key for whichever OpenAI-compatible service you use). `api_key_env` takes the name of an environment variable, not the key itself. If the environment variable is unset, a warning is shown at startup (an empty key is never sent). Only the Agent Loop holds the keys; they are never passed to the container or the model. `PORT` (and `HOST`, if used) is read by puma (default 4567). `TZ` is not used for configuration either; set `time_zone` instead.

### Migrating from environment variables

Move the settings you had in `.env` into `mio.yml` following the table below, and leave only the API keys in `.env` (`PORT` can stay as it is). Leftover environment variables from the old configuration are not read; a warning at startup says they are ignored.

| Old environment variable | `mio.yml` setting |
| --- | --- |
| `MIO_LLM_API` / `OLLAMA_URL` | `llms.<name>.api` / `.url` |
| `MIO_LLM_URL` / `MIO_LLM_MODEL` | `llms.<name>.url` / `.model` |
| `MIO_MODEL` / `MIO_NUM_CTX` / `MIO_KEEP_ALIVE` | `llms.<name>.model` / `.num_ctx` / `.keep_alive` |
| `MIO_OLLAMA_TIMEOUT` / `MIO_LLM_TIMEOUT` | `llms.<name>.timeout` |
| `MIO_LLM_API_KEY` | the key in `.env` plus `llms.<name>.api_key_env` |
| `MIO_LLM_REASONING_EFFORT` / `MIO_LLM_REWRITE_REASONING_EFFORT` | `llms.<name>.reasoning_effort` / `.rewrite_reasoning_effort` |
| `MIO_LLM_PRICE_INPUT` / `_CACHED_INPUT` / `_OUTPUT` | `llms.<name>.prices.input` / `.cached_input` / `.output` |
| `MIO_MAX_TOOL_STEPS` / `MIO_HISTORY_TOKENS` / `MIO_REPLY_CHARS` | `agent.max_tool_steps` / `.history_tokens` / `.reply_chars` |
| `MIO_SEARCH_MAX_RESULTS` / `MIO_SEARCH_SNIPPET_CHARS` | `search.max_results` / `.snippet_chars` |
| `MIO_CONTAINER_RUNTIME` / `MIO_FETCHER_IMAGE` | `fetch.runtime` / `.image` |
| `MIO_FETCH_MAX_CHARS` / `MIO_FETCH_TIMEOUT` | `fetch.max_chars` / `.timeout` |
| `MIO_HEARTBEAT_INTERVAL` / `MIO_HEARTBEAT_QUIET` / `MIO_HEARTBEAT_IDLE_MINUTES` / `MIO_HEARTBEAT` | `heartbeat.interval` / `.quiet` / `.idle_minutes` / `.path` |
| `MIO_DB` / `MIO_PERSONA` / `TZ` | `db` / `persona` / `time_zone` |

`bin/bench-prefill` works only when `agent.llm` is Ollama, and measures a guideline value for `fetch.max_chars`.

### Researcher (outside) settings
The `research` section configures the side that talks to the outside world. Choose its LLM backend from `llms` with `research.llm: <name>` (defaults to the same as `agent.llm`). It can be the same as the inside or different; the family decides which. A name not in `llms` stops startup. When the inside and outside share the same backend, the outside runs inference only while the inside has no jobs (chat comes first).

```yaml
research:
  llm: together          # example: only the outside uses an OpenAI-compatible API
  max_tool_steps: 10     # how many times tools can be used per task
  report_chars: 3000     # maximum length of the research result (500 or more)
  private_terms: data/private_terms.txt

documents:
  dir: data/documents    # where documents are stored
```

The old `research.result_chars` has been replaced by `research.report_chars`, and `research.reports_dir` by `documents.dir`. If the old keys remain, startup stops.

The startup log shows the LLM backend (name, API, URL, model; never the key) for both the inside (`agent.llm`) and the outside (`research.llm`).

### Private terms list
In `research.private_terms` (default `data/private_terms.txt`), list the terms that must never leave the house, one per line (anything after `#` is ignored): family members' names, address, school names, workplaces and so on. The family edits this file by hand (the model is never allowed to edit it). It is re-read every time an external task is created, so no restart is needed. The names and login names of people who have spoken in the chat, and the names of family members registered with passkeys, are included automatically without being listed.

```
# Examples
Sakura Elementary School
Yamada
Jingumae, Shibuya
```

### Mac mini side (Ollama)
- `OLLAMA_MAX_LOADED_MODELS=1`, `OLLAMA_NUM_PARALLEL=1` (to prevent swapping)
- `OLLAMA_HOST=<Tailscale IP>:11434`

## Privacy and security summary

For details, see "How it works" below. This is a list of what the system guarantees.

- **The inside and outside are separate**: only the outside (the researcher) touches the web. The outside is created fresh for each task and discarded afterwards, and sees only the cleansed question / queries / urls
- **External tasks are cleansed before they go out**: rule check → check by the inside model → if anything was fixed, the rule check again. If anything is flagged, or the verdict can't be parsed, the task is set to `blocked` and never goes out
- **Jobs that read untrusted input (currently `report`) get no tools that change anything**: create_task / edit_heartbeat / edit_reminders / join_previous_session are unavailable; only status / read_history / search_history
- **URLs**: a task's urls can only contain URLs written in family members' messages (which message each came from is recorded in `url_sources`, inside only). web_fetch can open only that task's urls and URLs that appeared in that task's search results
- **Documents are untrusted material**: results from the web are placed in `unchecked/` and read on the inside as untrusted material. Anything in `quarantine/` is never passed to the model and never linked. The app interprets only a limited subset of Markdown and only enables `http(s)` links
- **API keys**: kept only in `.env` and the environment at startup, and held only by the Agent Loop. Never passed to the model, the container or the logs. The fetcher container gets no environment variables and no volumes
- **Speaker and sign-in**: by default, puma listens only on `127.0.0.1`, so requests from the tailnet arrive only through `tailscale serve`. Sign-in is required (the server won't start without `auth.origin`), `/api/` can't be used without a token obtained by signing in with a passkey, and the speaker is that family member (registration is invite-only; only the SHA-256 of tokens and invite codes is stored). `Tailscale-User-*` headers are not used
- **Logs**: logs stored in the DB contain tool arguments (parts of the conversation), cleansing verdicts, and the outside's search terms, fetched-content sizes and errors. They are for auditing and debugging, read only within the house (the DB and the app), and never passed to the model or the outside. Every signed-in family member can read them
- **No secrets in the repository**: `.env`, `mio.yml`, `persona.md` and `data/` are in `.gitignore`

## Directory layout

| Path | Contents |
| --- | --- |
| `persona.md` | The character (optional, private, not in the repository). The leading YAML holds the name, avatar, canned acknowledgements and error replies; the body is the system prompt |
| `lib/mio.rb` | Startup wiring. Builds the inference clients and tools for the inside and outside separately |
| `lib/mio/config.rb` | Loads `mio.yml` and validates it strictly at startup. API keys are taken by environment variable name |
| `lib/mio/ollama.rb` / `lib/mio/openai_compatible.rb` | Inference clients (selected with `llms.<name>.api`). Both expose `chat(messages:, tools:, think:)` and return Ollama-shaped results (`content` and `tool_calls` in `["message"]`). Measurements (token counts, elapsed time, generation speed) are returned in `["stats"]`. The OpenAI-compatible version also handles format conversion (JSON-string arguments, `tool_call_id`, stripping `<think>`) and logging of token counts and costs |
| `lib/mio/inferences.rb` | A record of each inference (the `inferences` table). `Meter`, which wraps the inference client, writes it along with the job and stage (tools / rewrite / cleanse / research) |
| `lib/mio/logs.rb` | Log recording. `Logs::Recorder` wraps the stdout logger and also writes each line, with its job and session, to the `logs` table. Deletes old lines |
| `lib/mio/persona.rb` | Loads `persona.md` |
| `lib/mio/agent.rb` | The inside. Produces one reply: tool stage (thinking mode on, with tools) → rewrite stage (thinking mode off, in the persona's voice, around 80 characters) |
| `lib/mio/worker.rb` | The inside inference queue. A single thread that processes jobs other than research one at a time, oldest first |
| `lib/mio/privacy.rb` | Cleansing of external tasks (rule check → check by the inside model → if anything was fixed, the rule check again) |
| `lib/mio/urls.rb` | URL normalization and validation of which URLs may go into a task |
| `lib/mio/tasks.rb` | Task states and rules. `TaskDesk` accepts and cleanses tasks and queues research jobs. `ResearchWorker` runs research jobs on a separate thread, turns the results into documents and queues report jobs |
| `lib/mio/research.rb` | The outside (the researcher). Its only entry point is `Research#run(card)`, and it sees only a task's question / queries / urls. It has no DB, history or persona. It returns the result as Markdown |
| `lib/mio/documents.rb` | Document files (writing, listing, reading, managing location = state, extracting the "Conclusion", migrating from the old `data/reports/`) |
| `lib/mio/status.rb` | The internals of the status tool (job history, tasks, documents, reminders, heartbeat) |
| `lib/mio/web.rb` | Tavily search and the text-extraction container (held only by the outside) |
| `lib/mio/heartbeat.rb` | Heartbeat. When it's time, queues a heartbeat job. Checklist items live in `data/heartbeat.md` (`heartbeat.path`). The same once-a-minute loop also fires reminders |
| `lib/mio/reminders.rb` | Reminders. Adding, removing and listing, and turning due reminders into reminder jobs and advancing them to their next time |
| `lib/mio/db.rb` | SQLite (`data/mio.sqlite3`). Messages (with speaker and time, plus FTS5 trigram full-text search), jobs (with sessions), LLM sessions, inference records, logs, reminders, tasks, the conversation window position, and users with their passkeys, tokens and invites (`users` / `passkeys` / `auth_tokens` / `invites`). The old `research_cards` table is migrated to `tasks` at startup and kept as `research_cards_migrated`. `allowed_urls` is no longer read |
| `lib/mio/sessions.rb` | LLM sessions. Decides which session a job runs in (chat is split by time) and handles joining the previous chat session |
| `lib/mio/tools.rb` | Inside tools: create_task / status / read_history / search_history / join_previous_session / edit_heartbeat / edit_reminders |
| `lib/mio/app.rb` / `lib/mio/hub.rb` | JSON API and SSE (`/api/events`). Documents at `/api/documents` (list) and `/api/documents/<state>/<name>`. `/api/tasks`, `/api/status`, `/api/logs`. Sign-in at `/auth/` (pages), `/api/auth/token`, `/api/auth/devices`, `/api/invites` |
| `lib/mio/auth.rb` / `lib/mio/auth/` | Family passkey sign-in (`webauthn` gem). Passkey exchanges, invites, codes and tokens. `auth/` holds the sign-in page (HTML / JS / CSS) |
| `config/puma.rb` / `config.ru` | puma configuration (listen address, how to stop SSE) and the Rack entry point |
| `bin/mio` / `bin/bench-prefill` / `bin/mio-user` | Start the server / measure prefill / manage invite codes and users |
| `test/` | Minitest. The external LLM, search and fetcher are replaced with fakes |
| `fetcher/` | Container for text extraction (Python 3.12 + trafilatura 2.0.0) |
| `data/` | Real data (DB, documents, checklist items, private terms). In `.gitignore` |

## How it works

- **Prompt caching**: the system prompt (the body of `persona.md` plus tool instructions) and the tool definitions are placed first, with identical content, in every call. The rewrite stage also starts with the same tool definitions as the tool stage (which it is not allowed to use) and the same conversation and tool results, then appends the draft and "rephrase this in your own voice" at the end (because with `OLLAMA_NUM_PARALLEL=1` there is only one cache). The time goes into the user message as `[2026-12-12(Sat) 14:03]`
- **Resuming**: a job saves its intermediate state to SQLite each time it uses a tool. If the server crashes and restarts, jobs that were running continue from where they left off. Intermediate state of finished jobs is deleted (the run is still recorded in the `jobs` timestamps and in `inferences`)
- **Inference records**: for each inference, `inferences` stores the job, stage (tools / rewrite / cleanse / research), backend name, model, start time, elapsed time, input and output token counts (for OpenAI-compatible APIs, also the number of input tokens read from cache), generation speed and cost (USD). For Ollama these come from `prompt_eval_count` / `eval_count` / `eval_duration` / `total_duration`; for OpenAI-compatible APIs, from `usage` and the measured elapsed time (speed is divided over the whole call). The cost is `usage.cost` if present, otherwise calculated from `prices`; if neither is available (Ollama, or no prices set), it is left empty as unknown. Rows recorded before model and cost were stored keep both empty
- **Usage**: the `usage` field of `/api/status` returns aggregates of `inferences` for the current month (from the 1st, in the server's local time) as `month`, and for all time as `all`. Each has `since`, `calls`, `cost_usd` (the total for inferences with known cost; null if there are none), `unpriced_calls` (the number of inferences with unknown cost, which are not included in the total), and `models` per backend and model (`llm`, `model`, `calls`, `input_tokens`, `cached_tokens`, `output_tokens`, `cost_usd`, `priced_calls`; highest cost first), plus `links` (`llm` and `url` for backends that set `llms.<name>.usage`, in configuration order). The app shows this under "Usage" in the status screen and makes `links` clickable only for `http(s)`. This is an estimate from recorded inferences (assuming `prices` matches the actual rates), not the service's billed amount
- **Logs**: server logs go to stdout and are also stored in the DB's `logs` table (time, level, job, session, text; text is truncated at 4000 characters). Rows older than `logs.keep_days` (default 14 days) are deleted at most once an hour, as part of writing. Logs from before the DB is opened (configuration warnings, DB migrations) go to stdout only
  - Conversations are logged too: for chat jobs, the incoming family message (`message <ID> from <name>: …`); for every job, the draft (`draft: …`) and the rewritten reply (`reply: …`); for a heartbeat that stays silent, `silent (HEARTBEAT_OK): …`. Prompts for heartbeat, reminders and reports are not logged (reports contain text from the web)
  - Each log line carries the job and LLM session (see "Sessions" below) that were current when it was written. The worker sets these as context only for the duration of a job. Lines outside a job (at startup, "queued a heartbeat", etc.) carry neither
  - `GET /api/logs`: returns `logs` newest first (`id`, `at`, `level`, `job_id`, `session`, `text`), plus the sessions that appear, as `sessions` (`id`, `kind`, `started_at`, `ended_at` (when the last job finished), `parent_id` (research and report: the session that requested it), `title` (chat: the first message; reminder: its content; research and report: the question; truncated at 120 characters)). If `session=` points to a session that was joined into another, the lines of the session it was joined into are returned. Use `session=` for just that session, `before=` to page back to older lines, and `after=` for newly added lines. `limit=` defaults to 200, maximum 1000. Jobs in `/api/status` also carry `session`
- **Sessions** (the `sessions` table, `lib/mio/sessions.rb`): LLM sessions in the ordinary sense. A session is one continuous history sent to the model, and every job runs inside one session (`jobs.session`; decided when the job starts and unchanged on resume. Older jobs belong to no session)
  - Heartbeat, reminders, reports and research: one job run is one session. Research and reports have the session that requested the task as their parent (`parent_id`). Inside jobs still read the latest chat session's history as a preamble, as before
  - Chat: chat with the family is one long conversation with no natural breaks, so it is split by time. If a family message comes `agent.session_gap_minutes` (default 60 minutes) or more after the previous chat message, a new session starts from that message. The model sees only the current session (earlier conversation can be read with read_history / search_history). In a DB without sessions, the first chat session starts from the beginning of the window that was previously shown
  - Joining: while joining is possible, the latest message is prefixed with "A new session starts here. The previous session had M exchanges up to N ago, ending with "…" → "…"" (this is the last message, so it doesn't break the cache). If the current topic continues from there, the model joins the previous session with `join_previous_session`. Within that job, the history is rebuilt from the start of the previous session, and the job and its log lines are reassigned to the session it was joined into (the joined session remains, with `joined_into` set). Only the immediately preceding session can be joined, and only once per break. A session that something has been joined into can't be joined with the one before it (the break before it was already judged when that session started). Only chat jobs can use it. Heartbeat and reminders get the same tool list (for caching) but refuse the call. Reports don't get it (rule 2)
- **Acknowledgement**: as soon as a message is received, one of the `acks` from `persona.md` is returned (no LLM involved)
- **Speaker**: the family member who owns the token (see "Family sign-in (passkeys)" above). Without a token, `/api/` returns 401 and the message is not accepted. puma listens only on 127.0.0.1 by default, so requests from the tailnet arrive only through serve. Older messages (from when sign-in was optional) still have a Tailscale login name or `local` as their speaker
- **Tasks**: work the family asked for (the `tasks` table). `scope` is either `external` (content goes outside; currently only research) or `internal` (stays within the house; the table and states support it, but nothing executes it yet). States are `proposed` (proposed by the model; not yet checked) → `cleansed` → `queued` → `running` → `done` / `failed`, or `blocked` (can't go outside). The content at proposal time (`proposed`) and the content after cleansing (`content`) are stored in separate columns. The result is a document, and the task holds its name
  - Rule 1: external tasks are cleansed before going outside (see below)
  - Rule 2: jobs that read untrusted input (currently `report`) get no tools that change anything (edit_heartbeat / edit_reminders / create_task / join_previous_session). Only status / read_history / search_history are available. Their output becomes an unchecked document
- **Research**: the inside model never touches the web. When something needs looking up, it creates a task with `create_task(kind: research, question, queries, urls)` and immediately tells the family "I'll look into it". The chat can continue while the outside is researching (calls under the old name `request_research` are treated as create_task)
  - The model is told (in RULES and the tool description) to write the task so that it makes sense without the conversation, and without anything that could identify the family. Only the question / queries (up to 3) / urls fields go outside. urls can only contain URLs written in the family message the job is answering, or in family messages within the conversation the model can see (the window) (the messages themselves are checked directly after normalization; the full conversation is not searched. This prevents a manipulated model from building a URL that is both destination and payload, like `https://evil.example/?q=family-member-name`). Which message each URL came from is recorded in the task's `url_sources`, inside only, and never sent out. Heartbeat and reminder jobs have no family message they are answering, so they can't include urls
  - **Cleansing** (done on the inside): 1. Rule check: private terms, phone numbers (Japanese formats, including `+81`), email addresses, Japanese postal codes (with or without `〒`), and strings that look like Japanese street addresses (`丁目`, `番地`, etc.) (full-width characters included; for URLs, the query and fragment are also percent-decoded and checked). 2. Check by the inside model: it judges whether the family could be identified or whether private household matters are included, and rewrites what can be generalized ("Emma's school event" → "an elementary school event"). The rewritten content goes through check 1 again. If anything is flagged at any point, or the verdict can't be parsed, the task is set to `blocked` and never goes out, and the family is told "I couldn't research this because it contained something that can't leave the house"
  - The content sent out (after any rewriting) appears in small text in the chat as "Researching: …" (a `kind: research` message; not included in history or search)
  - **The outside**: runs as a `research` job on a thread separate from the inside. It is created fresh for each task and discarded afterwards. Its system prompt is a short one for research, with no persona. Its only tools are web_search / web_fetch, and web_fetch can open only that task's urls and URLs that appeared in that task's search results. The result is Markdown (up to `research.report_chars` characters) and becomes a document in `unchecked/`. It saves intermediate state each time it uses a tool, and resumes from there after a crash
  - When the inside and outside share the same backend, the outside runs inference only while the inside has no jobs (chat comes first)
  - **Reports**: when research finishes (or fails), a `report` job is queued on the inside. It looks only at the history and the document's "Conclusion" section, tells the family briefly in the persona's voice, and a "Document: …" link is attached below (`kind: document_link`; not included in history). If the document has been deleted, it says the result is no longer available. If the document is in quarantine, its content isn't passed on, and the family is told "it was stopped by the check, so I can't share it". The result is passed as "untrusted material", and under rule 2 a report can't change settings or chain further research. Research requested from the chat becomes a reply to the requesting message. Research requested from a heartbeat may stay silent with `HEARTBEAT_OK` if there is nothing to tell. Research requested from the chat or a reminder is always reported
  - Up to 3 tasks can be created per reply
- **Documents**: task results and the like are kept in `documents.dir` (default `data/documents`) as Markdown, one file each. **The file is the source of truth**; the DB (`tasks.document`) only records which task maps to which file
  - The location indicates the state of the prompt-injection check: `unchecked/` (came from outside; not checked yet), `checked/` (passed the check), `quarantine/` (flagged by the check). The check itself doesn't exist yet. Files the family places or moves by hand take on the state of the location they're in
  - Task results are written to `unchecked/`, named `YYYY-MM-DD-NNNN.md` (creation date and task ID). The front matter at the top has `task` / `origin` (the source; `research` for research) / `question` (the question sent out) / `created_at` / `sources`. Family names and the like are never written
  - The research body is "# Title / ## Conclusion / ## Findings / ## Caveats / ## Sources". The model doesn't write the sources; the server writes them, using the URLs the answer cited among those the task was allowed to open (or, if none, the pages that were read). Any other URLs in the body are replaced with "(URL omitted)"
  - Until the check exists, the inside reads both unchecked and checked documents as "untrusted material". Quarantined documents are not read (a report says "it was stopped by the check, so I can't share it" and attaches no link)
  - You can edit or delete documents by hand, or add your own `.md` files. The UI re-reads the files every time. Only files whose names consist of ASCII letters, digits and `._-` can be opened from the UI (files with Japanese names appear in the list but can't be opened)
  - In the app, "Documents" shows the list (locations shown as "Unchecked / Checked / Quarantined", most recently added or edited first), and "Document: …" in the chat opens a single one. The content is text from the web, so HTML and other Markdown are displayed without being interpreted (only headings, paragraphs, lists, links and emphasis), and only `http(s)` links are enabled
  - Old `data/reports/*.md` files (formerly called "research notes") are moved to `unchecked/` once at startup, and the move is logged (files whose names already exist are left in place and reported in the log)
- **web_fetch container**: the container gets no environment variables and no volumes, so the Tavily key is not visible from it
- **Length limits**: fetched page text is truncated at `fetch.max_chars` (default 3000 characters), and each search-result snippet at 300 characters
- **Facts only**: RULES begins with an "On facts" section. The model may only state what the family said, tool results and what's written in reports. It must check state and progress with status before talking about them. It must not say it "did" or "is doing" something without having called a tool (the prompt states explicitly that nothing runs apart from the tools). The rewrite stage is also not allowed to add facts, actions or progress that aren't in the draft
- **Conversation history**: the LLM gets the recent user messages and the reply to each. For replies where the job called a tool that changes something (create_task / edit_heartbeat / edit_reminders), the calls and results (up to 300 characters each) are stored together in `messages.actions`, and passed in history as "tool call → result → reply" (results of read_history / search_history / status are not passed). History is built only from stored values, so it is the same byte sequence every time. The amount is decided by estimated tokens (one Japanese character ≈ 1.5). The window never extends back before the start of the latest chat session. Within that, it grows up to twice `agent.history_tokens` (default 4000), and once it exceeds that, the old end is cut back to that value in one go (shifting one message at a time would miss the cache every time). The window start position is stored in the `meta` table
- **status** (read-only; usable from any kind of job): in one call it shows the job history (last 10: kind, state, start / end time, elapsed time, number of inferences, token counts, generation speed, short error), tasks (up to 10 in progress and up to 5 finished in the last 24 hours: scope, state, cleansed content, reason for blocking, result document name), documents (up to 10 most recently added or edited: name, location, update time, title; **content is not returned**; titles are truncated at 40 characters, and quarantined documents' titles are not shown), and reminders and heartbeat checklist items (numbered; the numbers are used for removal). The whole output is truncated at 3000 characters. "Research status" used to be prefixed to the latest message; that is now handled by status alone
- **Older conversation**: the latest message is prefixed with "There are N exchanges before this conversation. The oldest is from YYYY-MM-DD", and the model reads them with tools when needed. `read_history(before_id, n)` returns n exchanges (up to 20) from before the window, newest first; `search_history(query)` returns up to 10 messages containing any of the space-separated words (FTS5 trigram for 3 characters or more, LIKE for 2 or fewer). Both include speaker, time and ID, and are truncated at 3000 characters
- **Heartbeat**: every `heartbeat.interval` (default 7200 seconds; `0` stops it), Mio looks at the checklist items in `data/heartbeat.md` and speaks up only when there is something to tell. Otherwise the model returns `HEARTBEAT_OK`, the rewrite stage is skipped and nothing is shown (it's only logged)
  - It doesn't run during the following, and instead runs in the first minute after the condition clears: the `heartbeat.quiet` hours (default `22:00-07:00`), while inside jobs are queued or running (research doesn't count), and within `heartbeat.idle_minutes` (default 30) minutes of a family member's last message
  - When a family member asks in the chat, Mio adds or removes checklist items with `edit_heartbeat` (lines starting with `- `; up to 200 characters each, 20 items maximum; "(requested by: name)" is appended). `edit_heartbeat` only makes changes; the list and numbers are viewed with status. The file can also be edited by hand. It can't be changed from within a heartbeat job
  - If the file doesn't exist, or has no content outside `<!-- -->`, the run is skipped without inference. Edits take effect from the next run
  - The last run time is stored in the `meta` table. On first startup it waits one full interval. A restart doesn't trigger an immediate run or a catch-up of missed runs
  - The check instructions are not saved and appear neither in history nor in the UI. What Mio says is saved as a reply without `reply_to`, and becomes part of later conversation history and search_history
  - On failure, no error reply is shown to the family (logs only)
- **Reminders**: when a family member asks for something at a set time, such as "tell me the weather at 7 tomorrow", Mio registers it with `edit_reminders` (the `reminders` table). At that time, Mio always speaks up. `edit_reminders` only makes changes; the list and numbers are viewed with status
  - `at` is an absolute ISO 8601 time (the model calculates relative expressions from the time the message was received; times in the past are an error). `repeat` is `daily` / `weekdays` / `weekly`, or omitted (once only). `text` is not the message to say but what to do at that time. Up to 200 characters each, 20 maximum. The person who asked is recorded
  - Reminders can be added or removed only from family messages, not from within heartbeat or reminder jobs (the same applies to heartbeat checklist items)
  - The heartbeat's once-a-minute loop queues due reminders as `reminder` jobs. They are not deferred during quiet hours or mid-conversation (while another job is running, they wait their turn in the queue). They never stay silent with `HEARTBEAT_OK`. They work even with `heartbeat.interval: 0`
  - As with the heartbeat, the instructions are not saved, and what Mio says is saved as a reply without `reply_to`. On failure, an error reply is shown that says which reminder it was
  - If the server was down past the scheduled time: a one-time reminder runs as normal if it is up to 1 hour late; if later, it runs once, mentioning that it is late. For repeating reminders, if the last missed occurrence is within 1 hour, only that one runs; the others are skipped and the reminder advances to its next time (missed runs are not caught up all at once)

## Measuring to set the page-text limit

```sh
bin/bench-prefill 1000 3000 6000
```
Feeds in long text that can't hit the cache, and shows prefill time and speed (tok/s). It reads the real `mio.yml` and `.env` and runs inference on the Ollama backend set in `agent.llm` (this is not a regular test).

## Not yet done
- Push notifications (when the heartbeat speaks up, nobody notices until they open the app)
- Recording Swapouts from `vm_stat` on the Mac mini (optional)
- The prompt-injection check itself (the document locations are already in place)
- Automated lint / CI

## Development

- If you change behaviour, configuration, the API or security assumptions, update this README and the tests in the same change
- Tests never use the real network, real inference or real data (use fakes and temporary files or `:memory:`)
- Don't commit `.env`, `mio.yml` or `data/` (especially `data/private_terms.txt`). Don't put secrets in samples
- Published APIs are only added to (see "API compatibility" under "API for the apps" above)

## License

See [LICENSE](LICENSE).
