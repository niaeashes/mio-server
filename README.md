# mio

A character-driven agent shared by a family (one per household).
Chat (iOS / macOS app) → Agent Loop (Ruby, on a Mac at home or similar) → the inference endpoints set in `mio.yml` (Ollama's `/api/chat` or any OpenAI-compatible API).

The agent replies in the language the user writes in: the prompts are in English with a "reply in the user's language" rule, so conversations in Japanese (or any other language) still work.

This repository contains only the server. The iOS / macOS apps will be distributed separately on the App Store (in preparation) and are not included here. The apps talk to the server only through a JSON API and SSE, so you can also write your own client.

The system is split into the **inside**, which holds the family's data, and the **outside**, which talks to the outside world. The only boundary between them is the task: the only things that cross to the outside are a task's cleansed question / queries / urls. The outside has no access to the DB, the conversation history, the persona or the list of private terms.

## License

See [LICENSE](LICENSE).
