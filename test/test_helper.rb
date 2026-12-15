# Tests never touch the real network, real inference or real data: the LLM,
# search and fetcher are the fakes below, and the DB is a temporary file or
# :memory:. Run them all with
#   bundle exec ruby -Ilib -Itest -e 'Dir["test/*_test.rb"].each { require File.expand_path(_1) }'
ENV["TZ"] = "Asia/Tokyo"
require "minitest/autorun"
require "tmpdir"
require_relative "../lib/mio"

module TestHelpers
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

  # Inference endpoint stand-in: returns queued responses and records requests.
  class FakeLLM
    attr_reader :requests

    def initialize(*responses)
      @responses = responses
      @requests = []
    end

    def chat(messages:, tools: nil, think: false)
      @requests << { messages: messages.map { _1.transform_keys(&:to_s) }, tools: tools, think: think }
      @responses.shift or raise "no more fake responses"
    end
  end

  # The tavily toolset, as its practice defines it (web search is no longer built in).
  TAVILY = Mio::Practices.find("tavily").toolset

  # The researcher the tavily practice proposes: web search and page reading.
  RESEARCH_SPEC = Mio::Practices.find("tavily").mindsets.first
  SEARCHING_RESEARCH = Mio::Mindsets::Mindset.new(name: "research", prompt: RESEARCH_SPEC["prompt"],
                                                  description: RESEARCH_SPEC["description"],
                                                  toolsets: [TAVILY.toolset, Mio::Mindsets::FETCH])
  # The same without web search: page reading only.
  READING_RESEARCH = Mio::Mindsets::Mindset.new(name: "research", prompt: RESEARCH_SPEC["prompt"],
                                                description: RESEARCH_SPEC["description"], toolsets: [Mio::Mindsets::FETCH])

  # The family's Mindsets as a Worker sees them: these are active.
  ActiveMindsets = Struct.new(:active_all)

  # A Worker that runs tasks' outside jobs with `factory` (mindset =>
  # Research); by default the family has the searching researcher.
  def outside_worker(db:, factory:, documents:, mindsets: ActiveMindsets.new([SEARCHING_RESEARCH]), logger: Logger.new(File::NULL), **kw)
    Mio::Worker.new(db: db, agent_factory: nil, hub: Mio::Hub.new, logger: logger, documents: documents, research_factory: factory,
                    mindsets: mindsets, **kw)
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
      { title: "Page", text: "This is the body." }
    end
  end

  ORIGIN = "https://mio.example.net"

  # Settings for Config.new, with the required auth.origin filled in
  # (unless the test gives its own auth).
  def config_values(values = {}) = { "auth" => { "origin" => ORIGIN } }.merge(values.transform_keys(&:to_s))

  # The defaults, with auth.origin.
  def default_config = Mio::Config.new(config_values)

  # A family member signed in without the passkey ceremony (auth_test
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
  # signed-in family member named `name`.
  def signed_in_app(db:, name: "Emma", **kw)
    _, token = sign_in_user(db, name)
    SignedIn.new(Mio::App.new(db: db, auth: Mio::Auth.new(db: db, origin: ORIGIN), **kw), token)
  end

  def tool_call(name, args) = { "message" => { "content" => "", "tool_calls" => [{ "function" => { "name" => name, "arguments" => args } }] } }
  def answer(text) = { "message" => { "content" => text } }

  # The family's chat on `db` (Chats), with its sessions.
  def chats_for(db, sessions: Mio::Sessions.new(db: db)) = Mio::Chats.new(db: db, sessions: sessions)

  # A family message in the chat, as POST /api/messages gives it; its record.
  def say(chats, text, name: "Emma") = chats.post_message(text, speaker: "user:1", speaker_name: name, user_id: 1)

  # What Mio said in the same session as `rec`, as if the chat had answered.
  def mio_said(db, rec, text)
    db.add_record(session_id: rec["session_id"], role: "assistant", origin: "model", content: text, said: true)
  end

  # A family message and the answer to it; the message's record.
  def exchange(db, chats, text, reply, name: "Emma")
    rec = say(chats, text, name: name)
    mio_said(db, rec, reply)
    rec
  end

  # The records of a session, as [role, content] pairs.
  def transcript(db, session) = db.session_records([session]).map { [_1["role"], _1["content"]] }
end
