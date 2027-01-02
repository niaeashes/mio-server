module Mio
  class Tools
    # Talking to the users in the middle of the chat's turn (the answer at
    # its end is the other way): a message (reply), or options to choose
    # from, waited on (ask_choice).

    MAX_OPTIONS = 6
    # What an ask_choice asks the users (Tool's request: its kind).
    CHOICE = "choice"
    OPTION_NAME = /\A[a-z0-9][a-z0-9_-]{0,39}\z/

    # The result of an ask_choice the users answered by writing instead
    # of choosing (their message follows it).
    NOT_CHOSEN = "Not chosen: the user wrote a message instead (it follows).\n" +
                 for_users("answer their message; ask again only if it still needs their choice.")

    Tool.define "reply", status: "Replying", ops: %i[internal_write], chat_only: true,
      description: "Sends a message to the users now, and your turn goes on. Use it only for a few words before something you go on to do " \
                   "in this turn (\"I'll look that up now\"), then call the tool that does it. A question to them, or anything that closes " \
                   "what you have to say, goes in your answer at the end, not here. Your answer is sent too; do not repeat in it what you sent.",
      parameters: {
        type: "object",
        properties: { text: { type: "string", description: "The message, as it is to be shown to them" } },
        required: %w[text],
      } do |args, context|
      reply(args["text"].to_s, context)
    end

    Tool.define "ask_choice", status: "Asking to choose", ops: %i[internal_write], chat_only: true,
      description: "Asks the users to choose one of a few options, and waits for it: the app shows the question with a button for each option, " \
                   "and this call's result says which they chose. Nothing goes on until they choose (or write a message instead). " \
                   "Put in each option what they need to know to choose (what it is, what it costs them). Do not ask the same in words too.",
      parameters: {
        type: "object",
        properties: {
          question: { type: "string", description: "What they are to choose, as a question" },
          options: { type: "array", description: "2 to #{MAX_OPTIONS} options", items: {
            type: "object",
            properties: {
              name: { type: "string", description: "Its name, the result when it is chosen: lowercase letters, digits, - and _" },
              label: { type: "string", description: "What its button says" },
              about: { type: "string", description: "What it is and what it costs them, in a sentence or two (optional)" },
            },
            required: %w[name label],
          } },
          recommended: { type: "string", description: "The name of the option you recommend (optional)" },
          why: { type: "string", description: "Why you recommend it, in a sentence (with recommended)" },
        },
        required: %w[question options],
      },
      resume: ->(_args, context) { choice_resumed(context) },
      request: ->(args, context) { choice_request(args, context) } do |args, context|
      ask_choice(args, context)
    end

    # The text itself reaches the users as the content of the call's record
    # (Agent#step), so it is drawn and read back as anything else said.
    def reply(text, context)
      return "Error: reply works only in the chat" unless self.class.chat?(context)
      return "Error: text is empty" if text.strip.empty? || Records.silent?(text)
      "Sent: it is in the chat, before the users now. Your turn goes on: call the tool for what you told them you would do.\n" +
        Tools.for_users("they already have this message; do not say it again, in these or other words. When the tools are called " \
                        "and nothing new is left to tell, answer only #{Prompts::NOTHING_TO_SAY} (nothing more is sent).")
    end

    # The call waits for the users (AWAIT) when it is whole; else an error
    # result, and the model may ask again.
    def ask_choice(args, context)
      return "Error: ask_choice works only in the chat" unless self.class.chat?(context)
      return "Error: question is empty" if args["question"].to_s.strip.empty?
      options = args["options"]
      options = (JSON.parse(options) rescue nil) if options.is_a?(String)
      unless options.is_a?(Array) && (2..MAX_OPTIONS).cover?(options.size)
        return "Error: options: a list of 2 to #{MAX_OPTIONS} options, each {name, label, about}"
      end
      names = options.map { _1.is_a?(Hash) ? _1["name"].to_s : "" }
      bad = options.find { !_1.is_a?(Hash) || !OPTION_NAME.match?(_1["name"].to_s) || _1["label"].to_s.strip.empty? }
      return "Error: options: each needs a name (lowercase letters, digits, - and _) and a label" if bad
      return "Error: options: the names must differ" unless names.uniq.size == names.size
      rec = args["recommended"].to_s
      return "Error: recommended: the name of one of the options" unless rec.empty? || names.include?(rec)
      AWAIT
    end

    # It waits until the users answer it, the first way they do after it:
    # their choice (choice_answer keeps it in the chat) is its result; a
    # message they wrote closes it instead (NOT_CHOSEN).
    def choice_resumed(context)
      r = self.class.answer_after(context[:records], { "id" => context[:call_id], "since" => context[:since] })
      return AWAIT unless r
      response = Records.response_to(r, context[:call_id])
      return NOT_CHOSEN unless (option = response&.dig("fields", "option"))
      "#{r["speaker_name"] || "The user"} chose #{option}.\n" +
        Tools.for_users("they chose it themselves with the button: do not tell them back what they chose, nor the question. Go on with it.")
    end

    # What the app shows while the users have not answered (Tool's request):
    # the question and its options (kind choice), as the chat's model gave
    # them; POST /api/choices answers it.
    def choice_request(args, context)
      return nil if self.class.answered_after?(context[:records], { "id" => context[:call_id], "since" => context[:since] })
      { "kind" => CHOICE, "question" => args["question"].to_s, "options" => args["options"], "recommended" => args["recommended"],
        "why" => args["why"] }.compact
    end

    # The users choose for the chat's ask_choice (POST /api/choices):
    # choice, the name of one of its options. Kept in the chat as what they
    # did (Chats#respond), and the chat is woken; the call's result is
    # choice_resumed's. Only the chat alive now is waited on. Returns the
    # record; NoOption for a name it did not give, NotWaiting when the chat
    # does not wait for this choice (now).
    def choice_answer(call_id, choice, speaker_name: nil, user_id: nil)
      why = "the chat is not waiting for this choice"
      answer_waiting(call_id.to_s, CHOICE, { "fields" => { "option" => choice.to_s } }, why, speaker_name:, user_id:) do |call, asked|
        raise NotWaiting, why unless call["session_id"] == @chats.current
        names = Array(asked["options"]).filter_map { _1["name"] if _1.is_a?(Hash) }
        raise NoOption, "there is no option #{choice.to_s.inspect}" unless names.include?(choice.to_s)
      end
    end

    # What answers an ask_choice call (open_calls' {id, since}) in the
    # session (its records): the first user record after it began that is
    # a message they wrote or a Response to it, or nil.
    def self.answer_after(records, call)
      records.find do |r|
        r["role"] == "user" && r["id"] > call["since"] && (Records.said_in_chat?(r) || Records.response_to(r, call["id"]))
      end
    end

    def self.answered_after?(records, call) = !answer_after(records, call).nil?
  end
end
