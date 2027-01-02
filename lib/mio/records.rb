require "json"

module Mio
  # The record (the records table): what every LLM session is made of, one
  # entry at a time, as it happened: the user's messages, what the model
  # said, its tool calls and their results. Nothing is ever changed or taken
  # back. The chat in the app is drawn from it (GET /api/records): showing
  # a tool call or an event as a card (a task registered, a credential
  # asked for) is the app's work. What is sent to a model is chosen from
  # it (Agent).
  #
  # The conversation is what was said in the chat: a user message (the
  # chat's user records), or what Mio said (the chat's assistant records
  # with content, tool calls or not). Nothing else is said: a result, an
  # answer with nothing in it, another job's records (DB::SAID).
  #
  # A record may hold a part hidden from models (hidden_from_models: a JSON
  # object) beside its content: what the users gave that the models must
  # not read, while that they gave it is in the content (what they wrote
  # in place of a text Endorse refused, say). No model is sent it: what a
  # model reads of a record is its content and tool calls
  # (Agent.llm_message), and the history tools and their index read
  # content only. The server's code reads it (DB#record,
  # DB#session_records: a tool's resume is given the session's records),
  # and so do the users' apps (json). Hidden from models is all it is: no
  # place for a secret, nor kept any more privately than the rest of the
  # record. What may be kept nowhere (a credential's value) stays out of
  # the record, as before.
  module Records
    # The model chose to say nothing (Prompts::NOTHING_TO_SAY): the same as
    # saying nothing, so it is kept as empty content.
    def self.silent?(content) = content.to_s.include?(Prompts::NOTHING_TO_SAY)

    # Whether a record of the chat was said (the same as DB::SAID, for one
    # already read).
    def self.said_in_chat?(r) = %w[user assistant].include?(r["role"]) && !r["content"].to_s.strip.empty?

    # A user record with nothing in it is what the users did, not what they
    # wrote: it is input (the chat goes on from it), but nothing of it is
    # sent to a model. What they did is in its part hidden from models, for
    # the tool whose call waited for it to read and tell as that call's
    # result: {"call" => the call's id, "response" => a Response
    # (response)} (Chats#choose, Chats#respond). It is input only
    # for the session whose call it answers (input_left?): one kept in the
    # chat for a task's call is that task's to read.
    def self.act?(r) = r["role"] == "user" && r["content"].to_s.empty?

    # The Response a record gives the call of this id (an act's), or nil.
    def self.response_to(r, call_id)
      return nil unless act?(r) && r.dig("hidden_from_models", "call") == call_id
      response(r.dig("hidden_from_models", "response"))
    end

    # A Response (what the users gave a call that waited for them:
    # Tools::RESPONSE_SCHEMA) as a Hash with every part ({body, fields,
    # declined}), or nil: not one, or nothing in it.
    def self.response(value)
      value = (JSON.parse(value) rescue nil) if value.is_a?(String)
      return nil unless value.is_a?(Hash)
      fields = value["fields"]
      fields = (JSON.parse(fields) rescue nil) if fields.is_a?(String)
      out = { "body" => value["body"].to_s.strip, "fields" => fields.is_a?(Hash) ? fields : {},
              "declined" => [true, "true"].include?(value["declined"]) }
      out["body"].empty? && out["fields"].empty? && !out["declined"] ? nil : out
    end

    # The calls of the session's last request with tool calls that have no
    # result yet, in the order they were made, each with the id of its
    # record (record_id) and since: the record after which it began (its
    # request's, or the result of the call before it there). records: a
    # session's, in id order. The calls of a request run one after another
    # (Agent), each once the one before has its result, so the first is
    # the one that began: once a job has run, it waits (for the users, say:
    # ask_choice, ask_user, request_credential); before, a crash may have
    # cut it off. The others have not begun (waiting_call).
    def self.open_calls(records)
      open = []
      since = nil
      records.each do |r|
        if r["role"] == "assistant" && r["tool_calls"]
          open = r["tool_calls"].map { _1.merge("record_id" => r["id"]) }
          since = r["id"]
        elsif r["role"] == "tool" && open.first&.dig("id") == r["tool_call_id"]
          open.shift
          since = r["id"]
        elsif r["role"] == "tool"
          open.reject! { _1["id"] == r["tool_call_id"] }
        end
      end
      open.empty? ? open : [open.first.merge("since" => since), *open.drop(1)]
    end

    # The call the session waits on (open_calls: the one that began), or
    # nil.
    def self.waiting_call(records) = open_calls(records).first

    # Whether the session (its records, in id order) has input it has not
    # answered: it ends with a user message, or with a tool result while no
    # call is open (open_calls: while one waits, only its result is input,
    # and once it is there the call waits no more). A user message is input
    # even then: the call's tool says what it comes to (ask_choice's closes).
    # What the users did (act?) is input when it answers one of its calls.
    def self.input_left?(records)
      last = records.last
      case last&.dig("role")
      when "user" then !act?(last) || open_calls(records).any? { response_to(last, _1["id"]) }
      when "tool" then open_calls(records).empty?
      else false
      end
    end

    KEYS = %w[id session_id role content tool_calls tool_call_id name user_id speaker_name hidden_from_models created_at].freeze

    # A record as the API gives it (to the users' apps: what it holds
    # hidden from models too, which is the users' own).
    def self.json(r) = r.slice(*KEYS)
  end
end
