# mio

A character-driven agent shared by its users (one per household).
Chat (iOS / macOS app) → Agent Loop (Ruby, on a Mac at home or similar) → the inference endpoints set in `mio.yml`.

The agent replies in the language the user writes in: the prompts are in English with a "reply in the user's language" rule, so conversations in Japanese (or any other language) still work.

This repository contains only the server. The iOS / macOS apps will be distributed separately on the App Store (in preparation) and are not included here. The apps talk to the server only through a JSON API and SSE, so you can also write your own client.

Work that reaches the outside world is done by tasks, and a task's job is given only its task (its question / urls): not the persona or the list of private terms, and the conversation history only through the tools its Mindset names (search_history / read_messages). What a task may do follows from its attribute, which what it does moves on (Flow; each change is kept in the audit): one that holds the user's data cannot query outside (it may only open the URLs the user gave it), and a task starts holding it, as the chat wrote what it was given. One that has brought in what was written outside cannot change Mio's settings. A task's job may have the whole task judged when a call is refused: **declassified** (Declassify: for now, when privacy's fixed rules, such as the private terms, phone numbers and addresses, find nothing in it) or **endorsed** (Endorse), after which what was refused can be done. Apart from that, a tool that sends something outside (web_fetch to a URL the user did not give, a toolset's tools, try_toolset) checks what that one call would send with the same judgment first: when it finds something, the call waits until the users allow or refuse it in the app, and sends only if they allow it; the chat is told only that it waits. Likewise, a tool that takes something in from outside (web_fetch, a toolset's tools, try_toolset) checks what that one call got back with Endorse's judgment before giving it: when it finds something, the call waits until the users drop it, rewrite it or accept it in the app, and the job gets what they chose; neither the text nor what they wrote reaches the chat's model. Each inference runs on an endpoint of `llms` that may be given what the task holds: one marked `data: private` while it holds the user's data.

## License

See [LICENSE](LICENSE).
