module Mio
  class Tools
    # A tool's own check of what it is about to send outside: Declassify's
    # judgment, for this call and this text alone. The task is not judged,
    # and its Attribute does not move (declassify_task is that); which job
    # makes the call is not looked at. A tool that sends calls
    # declassify_hold with the texts before it sends them:
    #
    #   held = declassify_hold(context, texts, to: where) and return held
    #   send(...)
    #
    # and resumes and asks with declassify_resumed / declassify_request:
    #
    #   resume: ->(args, context) { declassify_resumed(context, texts) { send(...) } },
    #   request: ->(_args, context) { declassify_request(context) }
    #
    # When nothing is found the call goes on and sends at once. When
    # something is, what was found and what would go out, and where, are
    # kept in the call's memo, and the call waits (AWAIT): the users see it
    # in their app (declassify_request, kind declassify) and allow or refuse
    # it there (declassify_answer: POST /api/declassify). The chat hears
    # only that a call waits for their leave (an event, declassify_asked):
    # neither what was found nor what would go out reaches its model. What
    # the users chose is kept in the chat (Chats#respond); the call's resume
    # reads it, and sends only when they allowed, and only the texts they
    # were shown. Leave is not kept for another call. The audit
    # (declassify_call) says what was decided, with what kind of thing was
    # found (Privacy#match), never what it was. declassify_task asks the
    # users in the same way, for the whole task (Tools#judge_task): the
    # same request (kind declassify, scope task) and answer.

    # What a held call asks the users (Tool's request: its kind).
    DECLASSIFY = "declassify"

    # The users answer a held call (its id), as their app gives it: allow,
    # whether it may go out. Kept in the chat as what they did
    # (Chats#respond), and the call's job is woken; its resume tells the
    # rest. Returns the record; NotWaiting when the call does not wait for
    # this (now).
    def declassify_answer(call_id, allow, speaker_name: nil, user_id: nil)
      response = allow ? { "fields" => { "allow" => true } } : { "declined" => true }
      answer_waiting(call_id, DECLASSIFY, response, "no call waits for leave to send this outside", speaker_name:, user_id:)
    end

    private

    # Before the call sends texts outside (to: where, as the users are to
    # read it): nil when Declassify lets them cross, and the tool sends.
    # Else the call is held and this gives what the tool is to give:
    # AWAIT, or, outside a job (no call to wait on), a refusal.
    def declassify_hold(context, texts, to:)
      texts = Array(texts).map(&:to_s)
      found, why = Declassify.judge(texts, privacy: privacy)
      return nil unless found
      unless context[:session] && context[:call_id] && @chats
        audit_declassify(context, found, "refused")
        return "Not sent: what this call would send outside may hold the users' private data, and there is no one to ask " \
               "whether it may.\n#{Tools.in_answer("say it could not be sent, as it may hold their private data.")}"
      end
      remember(context, { "declassify" => { "state" => "asked", "found" => found, "why" => why, "to" => to.to_s, "texts" => texts } })
      audit_declassify(context, found, "held")
      @chats.post_event("declassify_asked", { "task" => context[:task_id] }.compact, call: context[:call_id])
      AWAIT
    end

    # A held call as its job runs again: AWAIT until the users answer.
    # Allowed, the block sends (texts: what the call would send now, and
    # to: where, each of which must be what they were shown) and its
    # result is the call's; refused, the refusal. nil (cut off): nothing was
    # held (the call stopped as it ran), or it was cut off as it sent once
    # allowed: it is not sent twice.
    def declassify_resumed(context, texts, to: nil)
      held = memo(context)&.dig("declassify") or return nil
      return nil unless held["state"] == "asked"
      r = declassify_response(context[:call_id]) or return AWAIT
      if r["declined"] || r.dig("fields", "allow") != true
        audit_declassify(context, held["found"], "refused")
        return "Not sent: what this call would send outside may hold the users' private data, and they did not allow it.\n" +
               Tools.in_answer("say it was not sent, as they chose; do not try to send it another way.")
      end
      unless Array(texts).map(&:to_s) == held["texts"]
        audit_declassify(context, held["found"], "refused")
        return "Not sent: what this call would send now is not what the users allowed."
      end
      if to && to.to_s != held["to"]
        audit_declassify(context, held["found"], "refused")
        return "Not sent: where this call would send now is not where the users allowed."
      end
      audit_declassify(context, held["found"], "allowed")
      remember(context, { "declassify" => held.merge("state" => "sending") })
      yield
    end

    # What the app shows while a held call waits (Tool's request): what was
    # found (why), where it would go (to), and what would go (texts); for a
    # whole task (declassify_task), scope task.
    def declassify_request(context)
      held = memo(context)&.dig("declassify")
      return nil unless held && held["state"] == "asked" && !declassify_response(context[:call_id])
      { "kind" => DECLASSIFY, "found" => held["why"], "to" => held["to"], "texts" => held["texts"], "scope" => held["scope"] }.compact
    end

    # What the users chose for the call (a Response), or nil: not yet.
    def declassify_response(call_id)
      r = call_id && @db.act_for(call_id)
      r && Records.response_to(r, call_id)
    end

    # The kind of what was found only (Privacy#match), never what it was.
    def audit_declassify(context, found, decision)
      Audit.record(@db, "declassify_call", { "tool" => context[:tool], "found" => found, "decision" => decision }.compact,
                   session: context[:session], task: context[:task_id], tool_call: context[:call_id])
    end
  end
end
