module Mio
  # The internal audit (the audit table): what was decided or done inside
  # that may need checking later, kept for good (unlike the log, Logs).
  #
  # - Appended only; the table refuses a change or a delete.
  # - What happened only: who, with which tool, to where, and what was
  #   decided and why. Never a secret, nor anything of the users' (what
  #   they wrote, what a model wrote from it, a private term found in it).
  #   Each kind's detail is built from named fields, never from a text as
  #   it came.
  # - Where it happened: the session, the task and the tool call, taken
  #   from Inferences.context (Worker and Agent#call_tool set them), not
  #   the job, which is only for while it runs.
  #
  # Kinds:
  # - credential_requested / credential_set / credential_revoked: a key
  #   was asked for, entered or removed (Credentials::Store).
  # - credential_used: a key went out on a request (Credentials::Store).
  # - tool_denied: Flow refused a task's tool call (Agent#authorize).
  # - llm_denied: no endpoint in llms may be given what a job holds, and
  #   it was stopped before anything was sent (Agent#endpoint).
  # - declassify / endorse: whether a whole task may cross / be taken in
  #   (Tasks.declassify, Tasks.endorse), and who judged it (by: rules, or
  #   users when the rules found something and they were asked:
  #   Tools#judge_task). The attribute_changed that follows says by too.
  # - declassify_call: a tool's own check of what one call would send
  #   outside found something (Tools#declassify_hold): what kind of thing
  #   (Privacy#match), and the decision: held (the users are asked),
  #   allowed or refused.
  # - endorse_call: a tool's own check of what one call took in from
  #   outside found something (Tools#endorse_hold): the decision only,
  #   held (the users are asked), dropped, rewritten or accepted.
  # - attribute_changed: a task's Attribute (Flow) moved on, from what to
  #   what and by what: created, tool_call, declassify or endorse
  #   (Tasks.change_attribute).
  # - session_joined: a chat session was joined to the one before it, from
  #   then on it continues that one (Sessions#join_previous; DB#joined?).
  # - toolset_tried: a job called one of a toolset's tools with try_toolset
  #   and what came back was taken in, so it may say the toolset works
  #   (Tools#try_toolset, set_toolset_status).
  # - toolset_saved / mindset_saved: a job wrote a toolset's file (where
  #   it reaches; pinned: how many tools its server listed, when
  #   try_toolset pinned them) or a Mindset's (made or replaced) with
  #   save_toolset / save_mindset; the users' own edits carry who made
  #   them in the file.
  #
  # session_joined and toolset_tried are read back as what they say: the
  # code goes by them, not by the wording of a result.
  module Audit
    KINDS = %w[credential_requested credential_set credential_revoked credential_used
               tool_denied llm_denied declassify declassify_call endorse endorse_call attribute_changed session_joined toolset_tried
               toolset_saved mindset_saved].freeze

    # Appends one row. where: session / task / tool_call, over the
    # context's.
    def self.record(db, kind, detail = {}, **where)
      raise ArgumentError, "audit kind: #{kind}" unless KINDS.include?(kind)
      ctx = Inferences.context.merge(where)
      db.add_audit(kind: kind, detail: detail, session: ctx[:session], task_id: ctx[:task], tool_call_id: ctx[:tool_call])
    end

    # Whether the session has a row of this kind whose detail holds these
    # values.
    def self.in_session?(db, session, kind, **detail)
      return false unless session
      db.audit(kind: kind, session: session).any? { |r| detail.all? { |k, v| r["detail"][k.to_s] == v } }
    end
  end
end
