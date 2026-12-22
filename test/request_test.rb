require_relative "test_helper"
require "rack/mock"

# What a waiting call asks the users for (Tool's request): the app reads it
# by the call's id; the chat's model is told only that it asks, and what
# kind of thing.
class RequestTest < Minitest::Test
  include TestHelpers

  SECRET = "the text from outside that the chat must not read"

  def setup
    @db = Mio::DB.new(":memory:")
    @chats = chats_for(@db)
    @tools = Mio::Tools.new(db: @db, chats: @chats)
    @app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, chats: @chats, tools: @tools)
    @task = @db.add_task(content: { "question" => "Check something" })
  end

  def get(path)
    status, _, body = @app.call(Rack::MockRequest.env_for(path))
    [status, JSON.parse(body.join)]
  end

  # A task's call, recorded as a job records it.
  def call(name, id: Mio::Tool.call_id, args: {})
    @db.add_record(session_id: @task["session_id"], role: "assistant", content: "",
                   tool_calls: [{ "id" => id, "function" => { "name" => name, "arguments" => args } }])
    id
  end

  # A tool that asks the users to approve what it found: what it found is
  # kept in its memo before it waits, and the chat hears only that it asks.
  def approving
    handler = lambda do |_args, context|
      remember(context, { "found" => SECRET })
      @chats.post_event("approval_requested", { "task" => context[:task_id], "kind" => "approval" }, call: context[:call_id])
      Mio::Tools::AWAIT
    end
    request = ->(_args, context) { (m = memo(context)) && { kind: "approval", found: m["found"] } }
    with_tool("ask_user", handler: handler, request: request) { yield }
  end

  def test_the_app_reads_what_a_call_asks_by_its_id
    approving do
      id = call("ask_user")
      assert_nil @tools.request(id) # before it ran, it asks nothing
      out = @tools.call("ask_user", {}, { mindset: Mio::Mindsets::Mindset.new(name: "m", tools: %w[ask_user]), task_id: @task["id"],
                                          session: @task["session_id"], call_id: id })
      assert_same Mio::Tools::AWAIT, out

      status, body = get("/api/requests/#{id}")
      assert_equal 200, status
      assert_equal({ "tool_call_id" => id, "task" => @task["id"], "kind" => "approval", "found" => SECRET }, body["request"])
      assert_equal [200, { "requests" => [{ "tool_call_id" => id, "task" => @task["id"], "kind" => "approval" }] }], get("/api/requests")
      # Nothing the chat reads holds it: the event says only that it asks.
      assert_equal [{ "task" => @task["id"], "kind" => "approval" }], @db.events.map { _1["body"] }
      refute_includes JSON.generate(@db.records(limit: 500)), SECRET

      # Once the call has its result, it asks no more.
      @db.add_record(session_id: @task["session_id"], role: "tool", tool_call_id: id, name: "ask_user", content: "Approved.")
      assert_equal 404, get("/api/requests/#{id}")[0]
      assert_equal [200, { "requests" => [] }], get("/api/requests")
    end
  end

  # A call of a tool without a request, or one there is not, asks nothing.
  def test_a_call_that_asks_nothing_is_not_found
    id = call("status")
    assert_equal 404, get("/api/requests/#{id}")[0]
    assert_equal 404, get("/api/requests/#{Mio::ID.new}")[0]
    assert_equal [200, { "requests" => [] }], get("/api/requests")
  end

  # What a tool's request gives must say its kind.
  def test_a_request_without_a_kind_is_refused
    with_tool("ask_user", request: ->(_args, _context) { { "found" => "x" } }) do
      id = call("ask_user")
      assert_raises(ArgumentError) { @tools.request(id) }
    end
  end
end
