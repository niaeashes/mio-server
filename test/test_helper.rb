# Tests never touch the real network, real inference or real data: the LLM,
# search and fetcher are the fakes below, and the DB is a temporary file or
# :memory:. Run them all with
#   bundle exec ruby -Ilib -Itest -e 'Dir["test/*_test.rb"].each { require File.expand_path(_1) }'
ENV["TZ"] = "Asia/Tokyo"
require "minitest/autorun"
require "tmpdir"
require_relative "../lib/mio"

module TestHelpers
  # What came from outside, out of the envelope it is given in (Endorse.envelope).
  def unwrapped(text) = text.to_s.sub(/<<outside \h+: [^\n]*>>\n/, "").sub(/\n<<end outside \h+>>/, "")

  def persona
    Mio::Persona.new(<<~MD)
      ---
      name: Testy
      acks: [Got it]
      error_message: Sorry!
      ---
      You are Testy.
    MD
  end

  # Inference endpoint stand-in: returns queued responses and records requests
  # (with the Mindset each was made as).
  class FakeLLM
    attr_reader :requests

    def initialize(*responses)
      @responses = responses
      @requests = []
    end

    def chat(messages:, tools: nil, think: false, mindset: nil)
      @requests << { messages: messages.map { _1.transform_keys(&:to_s) }, tools: tools, think: think, mindset: mindset&.name }
      @responses.shift or raise "no more fake responses"
    end
  end

  # The tavily toolset as a user would add it (web search is not built in).
  TAVILY_DEFINITION = YAML.safe_load_file(File.join(__dir__, "fixtures", "tavily.yml"))
  TAVILY = Mio::HTTPToolset.new(TAVILY_DEFINITION)

  WEB_SEARCH_PROMPT = <<~MD.strip
    Look into the task's question on the Web with the tools you have, and write what you found.
    - Between Conclusion and Sources, write these two sections:

    ## Findings
    - (Bullet points)
    ## Caveats
    - (What could not be found out. If none, "None")
  MD
  WEB_SEARCH_DESCRIPTION = "Looks into a question on the Web and writes what it found"
  # A Mindset with web search and page reading.
  WEB_SEARCH = Mio::Mindsets::Mindset.new(name: "web-search", prompt: WEB_SEARCH_PROMPT, description: WEB_SEARCH_DESCRIPTION,
                                          tools: %w[web_fetch], toolsets: [TAVILY.toolset])
  # The same without web search: page reading only.
  WEB_READING = Mio::Mindsets::Mindset.new(name: "web-reading", prompt: WEB_SEARCH_PROMPT, description: WEB_SEARCH_DESCRIPTION,
                                           tools: %w[web_fetch])

  # A Mindset that may ask for a credential.
  KEYS = Mio::Mindsets::Mindset.new(name: "keys", tools: %w[request_credential])

  # The Mindsets as a Worker sees them (Mindsets::Store#all, #get).
  StoreOf = Struct.new(:all) do
    def get(name) = all.find { _1.name == name }
  end

  # Stands in for the Agent: gives the Mindset a job runs with (and the job)
  # to a block.
  class RunWith
    def initialize(&blk) = @blk = blk
    def run(job, mindset) = @blk.call(mindset, job)
  end

  # Tools whose toolsets' clients are these (by default the tavily toolset:
  # a search with no results) and with a fetcher.
  def web_tools(db, clients: { "tavily" => FakeSearch.new([]) }, fetcher: FakeFetcher.new, **kw)
    Mio::Tools.new(db: db, clients: clients, fetcher: fetcher, **kw)
  end

  # A Worker for tasks' jobs, run by an Agent on `llm` with these tools (by
  # default web_tools), or, with `factory`, handed to it (mindset =>
  # anything; it may raise). By default the user has the web search
  # Mindset.
  def outside_worker(db:, llm: nil, factory: nil, tools: nil, mindsets: StoreOf.new([WEB_SEARCH]),
                     logger: Logger.new(File::NULL), sessions: nil, clock: -> { Time.now }, **kw)
    agent_factory =
      if factory
        ->(*) { RunWith.new { |m, _| factory.call(m) } }
      else
        tools ||= web_tools(db)
        lambda do |on_status, on_record|
          Mio::Agent.new(db: db, llm: llm, tools: tools, persona: Mio::Persona.new(""), config: Mio::Config.new(config_values),
                         logger: logger, on_status: on_status, on_record: on_record, sessions: sessions, clock: clock)
        end
      end
    Mio::Worker.new(db: db, agent_factory: agent_factory, hub: Mio::Hub.new, logger: logger, mindsets: mindsets, **kw)
  end

  # Stands in for the tavily toolset's client (HTTPToolset::Client).
  class FakeSearch
    def initialize(results) = @results = results
    def definition = TestHelpers::TAVILY
    def call(_tool, _args) = @results.map { _1.transform_keys(&:to_s) }
  end

  class FakeFetcher
    attr_reader :urls

    def initialize = @urls = []

    def fetch(url)
      @urls << url
      "This is the body."
    end
  end

  ORIGIN = "https://mio.example.net"

  # Settings for Config.new, with the required auth.origin filled in
  # (unless the test gives its own auth).
  def config_values(values = {}) = { "auth" => { "origin" => ORIGIN } }.merge(values.transform_keys(&:to_s))

  # The defaults, with auth.origin.
  def default_config = Mio::Config.new(config_values)

  # A user signed in without the passkey ceremony (auth_test
  # covers that): [user, bearer token].
  def sign_in_user(db, name = "Emma")
    code_hash = SecureRandom.hex(32)
    db.add_invite(code_hash: code_hash, expires_at: (Time.now + 3600).iso8601(3))
    invite = db.usable_invite(code_hash, at: Time.now.iso8601(3))
    user = db.register_user(invite_id: invite["id"], name: name, webauthn_id: SecureRandom.hex(8),
                            credential_id: SecureRandom.hex(8), public_key: "test", sign_count: 0)
    token = SecureRandom.urlsafe_base64(32)
    db.add_auth_token(user_id: user["id"], token_hash: OpenSSL::Digest::SHA256.hexdigest(token))
    [user, token]
  end

  # Calls the app with a bearer token, as the app does.
  SignedIn = Struct.new(:app, :token) do
    def call(env) = app.call(env.merge("HTTP_AUTHORIZATION" => "Bearer #{token}"))
  end

  # An App as the server builds it (sign-in is required), called as a
  # signed-in user named `name`.
  def signed_in_app(db:, name: "Emma", **kw)
    _, token = sign_in_user(db, name)
    SignedIn.new(Mio::App.new(db: db, auth: Mio::Auth.new(db: db, origin: ORIGIN), **kw), token)
  end

  def tool_call(name, args) = { "message" => { "content" => "", "tool_calls" => [{ "function" => { "name" => name, "arguments" => args } }] } }
  def answer(text) = { "message" => { "content" => text } }

  # The Setup of these stores, as Mio.boot makes the one the App and the
  # Tools share.
  def setup_for(db, credentials:, toolsets: nil, mindsets: nil, chats: nil)
    Mio::Setup.new(db: db, toolsets: toolsets, credentials: credentials, mindsets: mindsets, chats: chats)
  end

  # The user's chat on `db` (Chats), with its sessions.
  def chats_for(db, sessions: Mio::Sessions.new(db: db)) = Mio::Chats.new(db: db, sessions: sessions)

  # A user message in the chat, as POST /api/messages gives it; its record.
  def say(chats, text, name: "Emma") = chats.post_message(text, user_id: "1", speaker_name: name)

  # What Mio said in the same session as `rec`, as if the chat had answered.
  def mio_said(db, rec, text)
    db.add_record(session_id: rec["session_id"], role: "assistant", content: text)
  end

  # A user message and the answer to it; the message's record.
  def exchange(db, chats, text, reply, name: "Emma")
    rec = say(chats, text, name: name)
    mio_said(db, rec, reply)
    rec
  end

  # The records of a session, as [role, content] pairs.
  def transcript(db, session) = db.session_records([session]).map { [_1["role"], _1["content"]] }

  # An id as a model is shown it ("#" and its last digits).
  def ref(id) = Mio::Tools.ref(id)

  # A built-in tool changed for a test (Data#with), put back after.
  def with_tool(name, **changes)
    all = Mio::Tool.instance_variable_get(:@all)
    at = all.index { _1.name == name }
    orig = all[at]
    all[at] = orig.with(**changes)
    yield orig
  ensure
    all[at] = orig if at
  end

  # The n-th task made (from 1), or nil.
  def nth_task(db, n) = db.tasks(limit: 1000).reverse[n - 1]
end
