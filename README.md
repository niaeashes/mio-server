# mio

A character-driven agent shared by its users (one per household).
Chat (iOS / macOS app) → Agent Loop (Ruby, on a Mac at home or similar) → the inference endpoints set in `mio.yml`.

The agent replies in the language the user writes in: the prompts are in English with a "reply in the user's language" rule, so conversations in Japanese (or any other language) still work.

This repository contains only the server. The iOS / macOS apps will be distributed separately on the App Store (in preparation) and are not included here. The apps talk to the server only through a JSON API and SSE, so you can also write your own client.

Work that reaches the outside world is done by tasks, and a task's job sees only its task (its question / urls): not the DB, the conversation history, the persona or the list of private terms. What a task may do follows from its attribute, which what it does moves on (Flow; each change is kept in the audit): one that holds the user's data cannot query outside (it may only open the URLs the user gave it), and what it was given holds the user's data unless it is **declassified** (Declassify: for now, when privacy's fixed rules, such as the private terms, phone numbers and addresses, find nothing in it). One that has brought in what was written outside cannot change Mio's settings, unless what came in is **endorsed** (Endorse).

## License

See [LICENSE](LICENSE).
