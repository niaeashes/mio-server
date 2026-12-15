require_relative "test_helper"

# Priorities and workers: which worker takes which job, and a lower job
# given up when a higher one comes.
class WorkerTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @dir = Dir.mktmpdir
    @documents = Mio::Documents.new(File.join(@dir, "documents"))
    @chats = chats_for(@db)
  end

  def teardown
    @workers&.each { |w| w.instance_variable_get(:@thread)&.kill; w.instance_variable_get(:@watcher)&.kill }
    FileUtils.rm_rf(@dir)
  end

  def queue_task(question = "Weather in Tokyo")
    task = @db.add_task(scope: "external", proposed: { "question" => question }, origin: "chat")
    @db.cleanse_task(task["id"], { "question" => question, "urls" => [] })
    @db.queue_task(task["id"], input: Mio::Prompts.task_input({ "question" => question }))
    task["id"]
  end

  # Runs the chat as a stand-in (it answers and takes its events) and any
  # other job with the Agent on `llm`; says which it ran.
  class Runner
    def initialize(db, ran, agent) = (@db, @ran, @agent = db, ran, agent)

    def run(job, mindset)
      @ran << job["id"]
      return @agent.run(job, mindset) unless mindset.name == "chat"
      @db.take_events(job["session"])
      @db.add_record(session_id: job["session"], role: "assistant", origin: "model", content: "Hello", said: true)
    end
  end

  # A model whose first call hangs until it is interrupted; the calls after
  # answer at once: the task's job writes its result, the check judges it.
  class HangingLLM
    include TestHelpers
    attr_reader :calls

    def initialize(entered) = (@entered, @calls = entered, 0)

    def chat(**)
      @calls += 1
      if @calls == 1
        @entered << true
        sleep
      end
      [write_document("# Weather\n## Conclusion\nSunny"), answer("Done"),
       tool_call("judge_document", { "verdict" => "checked" }), answer("Done")][@calls - 2] or raise "no more"
    end
  end

  def worker(takes, ran: [], llm: FakeLLM.new)
    agent = lambda do
      Mio::Agent.new(db: @db, llm: Mio::Inferences::Meter.new(llm, db: @db, name: "local"), tools: Mio::Tools.new(db: @db, documents: @documents),
                     persona: Mio::Persona.new(""), config: default_config)
    end
    w = Mio::Worker.new(db: @db, agent_factory: ->(*) { Runner.new(@db, ran, agent.call) }, hub: Mio::Hub.new, logger: Logger.new(File::NULL),
                        documents: @documents, chats: @chats, takes: takes, mindsets: ActiveMindsets.new([WEB_READING]))
    (@workers ||= []) << w
    w
  end

  def wait_until(seconds = 5)
    deadline = Time.now + seconds
    sleep 0.01 until yield || Time.now > deadline
    assert yield, "timed out"
  end

  def test_the_highest_priority_first_and_only_what_a_worker_takes
    queue_task
    say(@chats, "Hi") # the chat: high
    assert_equal %w[high middle], [@db.latest_chat_job["priority"], @db.job(1)["priority"]]
    assert_equal "chat", @db.claim_job(priorities: %w[high middle])["mindset"] # newer, but higher
    assert_nil @db.claim_job(priorities: %w[high])
    assert_equal 1, @db.claim_job(priorities: %w[middle low])["id"]
    assert_raises(ArgumentError) { @db.enqueue(mindset: "assistant", input: "x", priority: "urgent") }
    assert_raises(ArgumentError) { worker(%w[urgent]) }
  end

  # The chat comes while a task's outside job waits on its model: the job
  # is given up, the chat answered, and the job runs again from where it was.
  def test_a_middle_job_is_given_up_for_the_chat_and_resumes
    entered = Queue.new
    ran = []
    llm = HangingLLM.new(entered)
    id = queue_task
    w = worker(%w[high middle], ran: ran, llm: llm).start
    entered.pop # the outside job is in its model call
    outside = @db.job(1)
    assert_equal ["running", "middle"], outside.values_at("status", "priority")

    say(@chats, "Hi")
    w.wake
    chat = @db.latest_chat_job
    wait_until { ran.include?(chat["id"]) }
    # Then the task's job again, its check after it, and the task is done.
    wait_until { @db.task(id)["status"] == "done" }
    assert_equal 5, llm.calls
    assert_equal "done", @db.job(1)["status"]
    assert_equal [1, chat["id"], 1], ran.first(3) # given up for the chat, then run again
    assert_equal "checked", @documents.locate(@db.task(id)["document"])
    assert_equal 2, @db.inferences(job_id: 1).size # the call given up is not recorded
  end

  # A worker for the chat only leaves tasks to the others, and nothing cuts in.
  def test_a_high_only_worker_leaves_tasks_alone
    queue_task
    w = worker(%w[high])
    say(@chats, "Hi")
    w.send(:tick)
    assert_equal "queued", @db.job(1)["status"]
    assert_equal "waiting", @db.latest_chat_job["status"]
  end

  def test_workers_in_mio_yml
    assert_equal [%w[high middle low]], Mio::Config.new(config_values).workers
    two = Mio::Config.new(config_values("workers" => [{ "takes" => %w[middle high] }, { "takes" => %w[low middle] }]))
    assert_equal [%w[high middle], %w[middle low]], two.workers # the highest first
    e = assert_raises(Mio::Config::Error) { Mio::Config.new(config_values("workers" => [{ "takes" => %w[middle] }])) }
    assert_includes e.message, "at least one worker must take high"
    assert_raises(Mio::Config::Error) { Mio::Config.new(config_values("workers" => [{ "takes" => %w[high urgent] }])) }
    assert_raises(Mio::Config::Error) { Mio::Config.new(config_values("workers" => [])) }
  end
end
