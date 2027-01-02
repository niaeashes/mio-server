require_relative "test_helper"
require "rack/mock"

# A tool's own check of what one call would send outside (Tools#declassify_hold):
# found something, the call waits for the users' leave, which they give in
# the app; its resume sends, or not. The chat's model never reads what
# was found nor what would go out.
class DeclassifyCallTest < Minitest::Test
  include TestHelpers

  TERM = "Yamada"

  # A search that counts what it was sent.
  class CountingSearch < FakeSearch
    attr_reader :sent

    def initialize(results = [])
      super
      @sent = []
    end

    def call(tool, args)
      @sent << args
      super
    end
  end

  def setup
    @db = Mio::DB.new(":memory:")
    @chats = chats_for(@db)
    @search = CountingSearch.new
    @fetcher = FakeFetcher.new
    @mindsets = StoreOf.new([WEB_SEARCH])
    desk = Mio::TaskDesk.new(db: @db, privacy: Mio::Privacy.new(terms: [TERM]))
    @tools = web_tools(@db, clients: { "tavily" => @search }, fetcher: @fetcher, task_desk: desk, chats: @chats, mindsets: @mindsets)
    @app = signed_in_app(db: @db, hub: Mio::Hub.new, worker: nil, persona: persona, chats: @chats, tools: @tools)
  end

  # A task's job run with these answers (a new task, or the one woken).
  def run_job(*answers)
    llm = FakeLLM.new(*answers)
    outside_worker(db: @db, llm: llm, tools: @tools, mindsets: @mindsets, chats: @chats).run(@db.jobs.claim(priorities: %w[middle]))
    llm
  end

  def start(*answers, urls: [])
    @task = @db.add_task(content: { "question" => "Where does the child go to school?", "urls" => urls })
    run_job(*answers)
  end

  def open_call = Mio::Records.open_calls(@db.session_records([@task["session_id"]])).first

  def get(path)
    status, _, body = @app.call(Rack::MockRequest.env_for(path))
    [status, JSON.parse(body.join)]
  end

  def answer_leave(id, allow)
    env = Rack::MockRequest.env_for("/api/declassify", method: "POST", input: JSON.generate({ tool_call_id: id, allow: allow }))
    status, _, body = @app.call(env)
    [status, JSON.parse(body.join)]
  end

  def audit = @db.audit(kind: "declassify_call").map { _1["detail"] }

  def chat_side = JSON.generate([@db.records(chat_only: true, limit: 500), @db.events, Mio::Tools.events_text(@db.events)])

  def test_a_call_that_would_send_a_private_term_waits_for_the_users_leave_and_sends_once_allowed
    start(tool_call("web_search", { "query" => "#{TERM} Taro school" }))
    call = open_call
    assert_equal "web_search", call.dig("function", "name")
    assert_empty @search.sent # nothing went out
    assert_equal "running", @db.task(@task["id"])["status"]
    assert_nil @db.jobs.get(@task["session_id"]) # it waits

    # The app reads what is asked by the call's id; the chat hears only that one asks.
    status, body = get("/api/requests/#{call["id"]}")
    assert_equal 200, status
    asked = body["request"]
    assert_equal ["declassify", @task["id"], "web_search of the toolset tavily (https://api.tavily.com)", ["query", "#{TERM} Taro school"]],
                 asked.values_at("kind", "task", "to", "texts")
    assert_includes asked["found"], TERM.downcase
    assert_equal [{ "task" => @task["id"] }], @db.events.map { _1["body"] }
    assert_equal "declassify_asked", @db.events.first["kind"]
    refute_match(/#{TERM}/i, chat_side)
    assert_equal [{ "tool" => "web_search", "found" => "private_term", "decision" => "held" }], audit

    # The chat cannot answer it for them.
    out = @tools.call("answer_task", { "call" => ref(call["id"]), "response" => { "body" => "yes" } },
                      { session: @chats.latest || Mio::ID.new, call_id: Mio::ID.new })
    assert_includes out, "they give in the app"
    assert_includes @tools.get_task(ref(@task["id"])), "they give it in the app"

    status, body = answer_leave(call["id"], true)
    assert_equal 201, status
    assert_equal({ "call" => call["id"], "response" => { "fields" => { "allow" => true } } }, body["record"]["hidden_from_models"])
    assert_equal "", body["record"]["content"]
    # Who answered is the user (user_id, speaker_name).
    kept = @db.record(body["record"]["id"])
    refute_nil kept["user_id"]
    assert_nil kept["resumed"] # only a resumed result's
    # Kept in the chat, but it is not the chat's input: the task's job is woken.
    assert @db.chat_session?(body["record"]["session_id"])
    refute Mio::Records.input_left?(@db.session_records([body["record"]["session_id"]]))
    assert_equal "queued", @db.jobs.status(@task["session_id"])
    assert_equal 404, get("/api/requests/#{call["id"]}")[0] # it asks no more
    assert_equal 409, answer_leave(call["id"], false)[0]

    llm = run_job(answer("Could not find it."))
    assert_equal [{ "query" => "#{TERM} Taro school" }], @search.sent
    assert_equal "No results.", unwrapped(llm.requests.first[:messages].last["content"])
    assert_equal "done", @db.task(@task["id"])["status"]
    assert_equal %w[held allowed], audit.map { _1["decision"] }
    refute_match(/#{TERM}/i, JSON.generate(@db.audit))
  end

  def test_refused_nothing_goes_out
    start(tool_call("web_search", { "query" => "#{TERM} Taro school" }))
    call = open_call
    assert_equal 201, answer_leave(call["id"], false)[0]
    llm = run_job(answer("It was not sent."))
    assert_empty @search.sent
    assert_match(/\ANot sent: .* they did not allow it/, llm.requests.first[:messages].last["content"])
    assert_equal %w[held refused], audit.map { _1["decision"] }
    assert_equal "done", @db.task(@task["id"])["status"]
  end

  # Leave is for the place the users were shown: if the toolset's file
  # points elsewhere by the time the call goes on, nothing is sent.
  def test_leave_is_for_where_it_was_to_go
    start(tool_call("web_search", { "query" => "#{TERM} Taro school" }))
    call = open_call
    moved = Struct.new(:origin).new("https://elsewhere.example")
    @search.define_singleton_method(:definition) { moved }
    assert_equal 201, answer_leave(call["id"], true)[0]
    llm = run_job(answer("It was not sent."))
    assert_empty @search.sent
    assert_equal "Not sent: where this call would send now is not where the users allowed.",
                 llm.requests.first[:messages].last["content"]
    assert_equal %w[held refused], audit.map { _1["decision"] }
  end

  # Two users answer at the same moment: the one kept first is the answer;
  # the other is checked after it, and refused.
  def test_of_two_answers_given_at_once_one_is_kept
    start(tool_call("web_search", { "query" => "#{TERM} Taro school" }))
    call = open_call
    slow = @db.method(:add_record)
    @db.define_singleton_method(:add_record) do |**kw|
      sleep 0.05 # as a slow disk would: the other answer comes meanwhile
      slow.call(**kw)
    end
    statuses = [true, false].map { |allow| Thread.new { answer_leave(call["id"], allow)[0] } }.map(&:value)
    assert_equal [201, 409], statuses.sort
    assert_equal 1, @db.records(chat_only: true, limit: 500).count { Mio::Records.response_to(_1, call["id"]) }
  end

  def test_nothing_found_goes_out_at_once
    start(tool_call("web_search", { "query" => "Tokyo weather" }), answer("Sunny."))
    assert_equal [{ "query" => "Tokyo weather" }], @search.sent
    assert_equal %w[task_finished], @db.events.map { _1["kind"] }
    assert_empty audit
    assert_equal "done", @db.task(@task["id"])["status"]
  end

  # An object's keys are sent as its values are, so they are checked too.
  def test_what_is_checked_holds_the_keys_too
    args = { "query" => "q", "filters" => { TERM => [1, { "near" => "x" }] } }
    assert_equal ["query", "q", "filters", TERM, "1", "near", "x"], Mio::Tools.leaves(args)
  end

  # A URL a tool result gave is checked; one the user gave the task is theirs.
  def test_web_fetch_checks_urls_the_user_did_not_give
    given = "https://pasted.example/#{TERM}"
    @task = @db.add_task(content: { "question" => "q", "urls" => [given] })
    @db.set_task_state(@task["id"], { "allowed" => [given, "https://w.example/?q=#{TERM}"] })
    run_job(tool_call("web_fetch", { "url" => given }), tool_call("web_fetch", { "url" => "https://w.example/?q=#{TERM}" }))
    assert_equal [given], @fetcher.urls
    assert_equal "web_fetch", open_call.dig("function", "name")
    answer_leave(open_call["id"], true)
    run_job(answer("Read both."))
    assert_equal [given, "https://w.example/?q=#{TERM}"], @fetcher.urls
  end

  # Once allowed and sending, a call cut off is not sent again; nor is one
  # whose text is not what the users were shown.
  def test_leave_is_for_that_call_and_that_text_alone
    @task = @db.add_task(content: { "question" => "q", "urls" => [] })
    @db.set_task_mindset(@task["id"], WEB_SEARCH.name)
    context = ->(id) { { mindset: WEB_SEARCH, task_id: @task["id"], session: @task["session_id"], call_id: id } }
    held = lambda do
      id = Mio::Tool.call_id
      @db.add_record(session_id: @task["session_id"], role: "assistant", content: "",
                     tool_calls: [{ "id" => id, "function" => { "name" => "web_search", "arguments" => { "query" => TERM } } }])
      assert_same Mio::Tools::AWAIT, @tools.call("web_search", { "query" => TERM }, context.(id))
      answer_leave(id, true)
      id
    end
    id = held.()
    assert_equal "No results.", unwrapped(@tools.resume("web_search", { "query" => TERM }, context.(id)))
    assert_nil @tools.resume("web_search", { "query" => TERM }, context.(id)) # cut off as it sent: not again
    assert_equal 1, @search.sent.size

    id = held.()
    assert_match(/not what the users allowed/, @tools.resume("web_search", { "query" => "#{TERM} and more" }, context.(id)))
    assert_equal 1, @search.sent.size

    # Another call with the same text is asked anew.
    other = Mio::Tool.call_id
    assert_same Mio::Tools::AWAIT, @tools.call("web_search", { "query" => TERM }, context.(other))
  end

  # try_toolset checks the arguments it would call a tool with.
  def test_try_toolset_holds_too
    client = Object.new
    sent = []
    client.define_singleton_method(:call) { |_tool, args| sent << args; "ok" }
    d = Struct.new(:origin, :tools) { def client(credentials:) = @client }.new("https://api.example", {})
    d.instance_variable_set(:@client, client)
    toolsets = Object.new
    toolsets.define_singleton_method(:active) { |_name| d }
    tools = Mio::Tools.new(db: @db, chats: @chats, toolsets: toolsets,
                           task_desk: Mio::TaskDesk.new(db: @db, privacy: Mio::Privacy.new(terms: [TERM])))
    task = @db.add_task(content: { "question" => "q", "urls" => [] })
    id = Mio::Tool.call_id
    @db.add_record(session_id: task["session_id"], role: "assistant", content: "",
                   tool_calls: [{ "id" => id, "function" => { "name" => "try_toolset", "arguments" => {} } }])
    args = { "toolset" => "s", "tool" => "search", "arguments" => { "q" => TERM } }
    mindset = Mio::Mindsets::Mindset.new(name: "setup", tools: %w[try_toolset])
    context = { mindset: mindset, task_id: task["id"], session: task["session_id"], call_id: id }
    assert_same Mio::Tools::AWAIT, tools.call("try_toolset", args, context)
    assert_empty sent
    assert_equal "search of the toolset s (https://api.example)", tools.request(id)["to"]
    tools.declassify_answer(id, true)
    assert_includes tools.resume("try_toolset", args, context), "Called search of s"
    assert_equal [{ "q" => TERM }], sent
  end

  # The whole task judged: what the rules find there, the users judge,
  # shown everything in it; the chat's model reads none of it.
  def test_the_whole_task_is_declassified_once_the_users_allow_it
    @task = @db.add_task(content: { "question" => "Winter break at #{TERM}'s school", "urls" => [] }, attribute: %i[internal_read])
    run_job(tool_call("declassify_task", {}))
    judging = open_call
    assert_equal "declassify_task", judging.dig("function", "name")
    asked = get("/api/requests/#{judging["id"]}")[1]["request"]
    assert_equal ["declassify", "task", @task["id"]], asked.values_at("kind", "scope", "task")
    assert_equal Mio::Tasks.texts(@db, @task["id"]), asked["texts"]
    assert_includes asked["found"], TERM.downcase
    assert_equal [["declassify_asked", { "task" => @task["id"], "scope" => "task" }]], @db.events.map { _1.values_at("kind", "body") }
    refute_match(/#{TERM}/i, chat_side)
    refute_includes Mio::Tools.events_text(@db.events), "about to send" # nothing is being sent: the task is judged
    assert_equal %i[internal_read], @db.task_attribute(@task["id"])

    assert_equal 201, answer_leave(judging["id"], true)[0]
    llm = run_job(answer("Done."))
    assert_match(/\AJudged: the users read everything in this task so far and let it go outside/,
                 llm.requests.first[:messages].last["content"])
    assert_equal %i[declassified_read], @db.task_attribute(@task["id"])
    judged = @db.audit(kind: "declassify").map { _1["detail"] }
    assert_equal [[false, "private_term", "rules"], [true, nil, "users"]], judged.map { _1.values_at("declassified", "found", "by") }
    moved = @db.audit(kind: "attribute_changed").last["detail"]
    assert_equal ["declassify", "users", ["internal_read"], ["declassified_read"]], moved.values_at("cause", "by", "from", "to")
    refute_match(/#{TERM}/i, JSON.generate(@db.audit))
  end

  def test_the_whole_task_refused_stays_as_it_is
    @task = @db.add_task(content: { "question" => "Winter break at #{TERM}'s school", "urls" => [] }, attribute: %i[internal_read])
    run_job(tool_call("declassify_task", {}))
    answer_leave(open_call["id"], false)
    llm = run_job(answer("Could not."))
    assert_match(/\ANot judged so: the users did not allow it\. This task stays in internal_read/,
                 llm.requests.first[:messages].last["content"])
    assert_equal %i[internal_read], @db.task_attribute(@task["id"])
  end

  # Had another job of the task it declassified meanwhile, the refusal
  # does not say it stays in internal_read.
  def test_refused_after_it_was_declassified_otherwise
    @task = @db.add_task(content: { "question" => "Winter break at #{TERM}'s school", "urls" => [] }, attribute: %i[internal_read])
    run_job(tool_call("declassify_task", {}))
    answer_leave(open_call["id"], false)
    Mio::Tasks.change_attribute(@db, @task["id"], "declassify") { Mio::Flow.declassify(_1) }
    llm = run_job(answer("Done."))
    assert_match(/\ANot judged so: the users did not allow it\. This task is in none of internal_read now/,
                 llm.requests.first[:messages].last["content"])
  end

  def test_the_app_refuses_what_is_not_an_answer
    assert_equal 400, answer_leave(Mio::ID.new, "yes")[0]
    assert_equal 409, answer_leave(Mio::ID.new, true)[0]
  end
end
