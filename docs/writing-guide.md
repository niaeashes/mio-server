# Writing Guide: tool results

Every built-in tool (`Tool.define`) returns text that a model reads. That text decides what the model then says. When the text gives only the mechanics, the model says the mechanics. Here is what happened when the results gave only the mechanics:

- `reply` said only what to do next ("answer only NOTHING_TO_SAY"). It did not say the users already had the message, so the chat sent it again in other words (cooo-17).
- `create_task` (now `start_task`) said "Created task #N … comes later as an event". The chat told the users "I registered it" and "I'll get it as an event" (cooo-19).
- `get_task` showed a finished setup task whose result said "once the key is entered, it looks things up". The chat told the users the task was "paused, waiting for the key" (cooo-20).

Follow this guide whenever you add or change a tool, and also for any other text a model reads the same way.

## What this covers

- The result of every built-in tool, errors included.
- Results that a tool's resume gives once the users did what its call waited for:
  - `Tools#choice_resumed`: the result of `ask_choice` (the choice, or `Tools::NOT_CHOSEN`).
  - `Tools#user_asked`: the result of a task's `ask_user`, from the chat's `answer_task`.
- `Agent::CUT_CALL`.
- Events, which reach the chat as the result of `fetch_events` (`Tools.events_text`).
- What `get_task` says about a task and what came of it.

Some results carry no second part on purpose:

- `read_recipe` and `web_fetch`: the router and a task's job read them as material, and nothing of them reaches the users as it is.
- The result of a task's `ask_user` from the chat's `answer_task`: it is the users' own answer.
- A history search with no hit ("There is no conversation …"): there is nothing to pass on.

## The two parts

A result has two parts, in this order.

1. **What happened (for the model).** The facts the model decides on: what was done, what was not, and what happens next and when. Use the model's own words here (task, event, Mindset, the tool names). Keep it plain and true. Do not tell the model to do something unless a fact makes it necessary.
2. **What to tell the users, and what not to.** This is a line that starts with a label:
   - `For the users:` in the result of a tool the chat uses.
   - `In your final answer:` in the result of a tool that only a task's job uses. A task's job never talks to the users. The chat reads its final answer (`get_task`) and passes it on, so this part says what that answer should state.

   Write what happened as the users see it, and how to say it in their words. Also write what not to say:
   - Anything the users already have. If they saw it or did it themselves, do not tell it back to them.
   - Anything that is only the inner workings (see the list below).
   - Anything that is not known yet, such as a result that has not come.

The chat's prompt (`Mindsets::CHAT_PROMPT`) explains the label once: follow it, and a result without it is for the model alone. So the label must always be spelled the same way.

### Writing the second part

- Start from what the users see. "They chose it with the button." "What they asked about is being looked up." "They entered the key themselves."
- Give the words to use, or an example in quotes ("I'll look up the plot of episode 160"). Do not give a fixed sentence to repeat: the chat speaks in its own character and in the users' language.
- Say plainly when there is nothing to tell. "They already have this message: do not say it again." "Nothing to tell: answer only NOTHING_TO_SAY."
- Name the inner words to leave out when the result is likely to tempt the model to use them. That is the case when part 1 uses them.
- Keep it to one to three sentences. It is read on every call.

## Inner words

These words are how Mio works inside. The users do not know them, and the chat must not say them. Part 1 may use them. Part 2 tells the chat what to say instead.

| Inner word | What the users hear instead |
| --- | --- |
| task, start_task, "registered" | what is being looked up or done: "I'll look up …", "I'm setting it up" |
| task finished / failed | the answer itself, or that it could not be done and why |
| event, fetch_events, "woken" | nothing: just tell the news ("It's done: …", "Emma entered the key") |
| job, queue, worker, session | nothing |
| Mindset, router | what Mio can or cannot do: "I can look things up on the Web now" |
| toolset, MCP, recipe | the service by its name: "the Tavily search service" |
| credential, slot, request_credential | "an API key for …", "the key" |
| tool names (reply, get_task …) | nothing |
| status words (queued, running, done, failed) | "still working on it", "done", "couldn't be done" |
| "paused", "waiting" for a task that has ended | never: an ended task does not wait. Say what the users can do and what Mio will do then. |

## Errors

An error result has the same two parts.

- **Errors in the call** (a missing argument, a wrong name, a format) are for the model alone. They need no second part. The shared rule covers them: a result without `For the users:` is the model's to put right, and the users hear of it only when what they asked for cannot be done. Start these with `Error:` and say how to put the call right.
- **Errors that change what the users get** need a `For the users:` part: what could not be done, in their words, and what not to promise. Some examples:
  - A limit was reached.
  - Something is not set up.
  - The users' answer reached nothing.
  - A call was cut off, so it is not known whether it ran.

## Examples

`reply` (cooo-17)

- Bad: `Sent to the users. Your turn goes on: call the tool for what you told them you would do. When nothing is left to do or say, answer only NOTHING_TO_SAY.`
  This gives only the next step. Nothing says the users now have the message, so the closing answer says it again.
- Good: `Sent: it is in the chat, before the users now. Your turn goes on: call the tool for what you told them you would do.` followed by `For the users: they already have this message; do not say it again, in these or other words. When the tools are called and nothing new is left to tell, answer only NOTHING_TO_SAY (nothing more is sent).`

`start_task`, formerly `create_task` (cooo-19)

- Bad: `Created task #3f9a2c1e: Plot of Pokémon episode 160. The result does not come back here; it comes later as an event.`
  This gives only the mechanics. The chat says "I registered it; I'll get it as an event".
- Good: `Task #3f9a2c1e started: Plot of Pokémon episode 160. Its result does not come back in this turn: an event says when it ends, and until then it is not known how it goes (it may turn out Mio is not set up for it).` followed by `For the users: say what is being looked up or done, in their words ("I'll look up when the winter break starts"), and that you will tell them when you know; promise no outcome. If you said so with reply already, say nothing more about it. Do not speak of tasks, events or registering.`

`get_task` for a setup task that has ended (cooo-20)

- Bad: only the setup's own answer ("Once the key is entered, it looks things up on the Web").
  The chat reads this as the task waiting for the key.
- Good: the same answer, followed by `For the users: it is over: nothing of it is paused or waiting, and it does not go on by itself. Tell them what came of it as it bears on what they asked (read the conversation it was asked in). If it says something is still needed from them (a key, a choice), tell them what to do, and that you will take up what they asked once it is done. Do not speak of tasks, events, Mindsets or toolsets.` Since cooo-24, a setup task waits for the key itself: its `request_credential` result is what the user did (entered it or chose not to, as the chat gives it with `answer_task`, checked against whether the key is there), and the setup then tries the toolset (`try_toolset`) and says whether it works (`set_toolset_status`), so it ends saying whether it works, not that a key is still to come.

## Checklist for a new or changed tool

- [ ] Every result that is not an error in the call has both parts.
- [ ] Part 2 starts with `For the users:` (a tool the chat uses) or `In your final answer:` (a tool only a task's job uses).
- [ ] Part 2 says what the users already have, if anything, and does not tell it again.
- [ ] Part 2 uses no inner word except to name one that must not be said.
- [ ] An error that changes what the users get has a `For the users:` part.
- [ ] A new event kind has its line in `Tools::EVENT_NOTES`.
