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
  # - credential_requested / credential_set / credential_revoked /
  #   credential_declined: a key's state changed (Credentials::Store).
  # - credential_used: a key went out on a request (Credentials::Store).
  # - tool_denied: Flow refused a task's tool call (Agent#authorize).
  # - llm_denied: no endpoint in llms may be given what a job holds, and
  #   it was stopped before anything was sent (Agent#endpoint).
  # - declassify / endorse: whether a whole task may cross / be taken in
  #   (Tasks.declassify, Tasks.endorse).
  # - attribute_changed: a task's Attribute (Flow) moved on, from what to
  #   what and by what: created, tool_call, declassify or endorse
  #   (Tasks.change_attribute).
  module Audit
    KINDS = %w[credential_requested credential_set credential_revoked credential_declined credential_used
               tool_denied llm_denied declassify endorse attribute_changed].freeze

    # Appends one row. where: session / task / tool_call, over the
    # context's.
    def self.record(db, kind, detail = {}, **where)
      raise ArgumentError, "audit kind: #{kind}" unless KINDS.include?(kind)
      ctx = Inferences.context.merge(where)
      db.add_audit(kind: kind, detail: detail, session: ctx[:session], task_id: ctx[:task], tool_call_id: ctx[:tool_call])
    end
  end
end
