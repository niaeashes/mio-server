require_relative "test_helper"

# Priorities and workers: which worker takes which job, and a lower job
# given up when a higher one comes.
class WorkerTest < Minitest::Test
  include TestHelpers

  def setup
    @db = Mio::DB.new(":memory:")
    @chats = chats_for(@db)
  end

  def teardown
    @workers&.each { |w| w.instance_variable_get(:@thread)&.kill; w.instance_variable_get(:@watcher)&.kill }
  end

  # A task, queued; the task.
  def queue_task(question = "Weather in Tokyo") = @db.add_task(content: { "question" => question, "urls" => [] })

  # Runs the chat as a stand-in (it answers and takes its events) and any
  # other job with the Agent on `llm`; says which it ran.
  class Runner
    def initialize(db, ran, agent) = (@db, @ran, @agent = db, ran, agent)

    def run(job, mindset)
      @ran << job["session"]
      return @agent.run(job, mindset) unless mindset.name == "chat"
      @db.take_events(job["session"])
      @db.add_record(session_id: job["session"], role: "assistant", content: "Hello")
    end
  end

  # A model whose first call hangs until it is interrupted; the calls after
  # answer at once: the task's job looks something up, then ends.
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
      [tool_call("web_fetch", { "url" => "https://x.example/" }), answer("Done")][@calls - 2] or raise "no more"
    end
  end

  def worker(takes, ran: [], llm: FakeLLM.new)
    agent = lambda do
      Mio::Agent.new(db: @db, llm: Mio::Inferences::Meter.new(llm, db: @db, name: "local"), tools: Mio::Tools.new(db: @db),
                     persona: Mio::Persona.new(""), config: default_config)
    end
    w = Mio::Worker.new(db: @db, agent_factory: ->(*) { Runner.new(@db, ran, agent.call) }, hub: Mio::Hub.new, logger: Logger.new(File::NULL),
                        chats: @chats, takes: takes, mindsets: StoreOf.new([WEB_READING]))
    (@workers ||= []) << w
    w
  end

  def wait_until(seconds = 5)
    deadline = Time.now + seconds
    sleep 0.01 until yield || Time.now > deadline
    assert yield, "timed out"
  end

  def test_the_highest_priority_first_and_only_what_a_worker_takes
    task = queue_task
    say(@chats, "Hi") # the chat: high
    assert_equal %w[high middle], [@db.jobs.get(@chats.current)["priority"], @db.jobs.get(task["session_id"])["priority"]]
    assert_equal "chat", @db.jobs.claim(priorities: %w[high middle])["mindset"] # newer, but higher
    assert_nil @db.jobs.claim(priorities: %w[high])
    assert_equal [task["session_id"], task["id"]], @db.jobs.claim(priorities: %w[middle low]).values_at("session", "task_id")
    assert_raises(ArgumentError) { worker(%w[urgent]) }
  end

  # The chat comes while a task's outside job waits on its model: the job
  # is given up, the chat answered, and the job runs again from where it was.
  def test_a_middle_job_is_given_up_for_the_chat_and_resumes
    entered = Queue.new
    ran = []
    llm = HangingLLM.new(entered)
    task = queue_task
    outside = task["session_id"]
    w = worker(%w[high middle], ran: ran, llm: llm).start
    entered.pop # the outside job is in its model call
    assert_equal ["running", "middle"], @db.jobs.get(outside).values_at("status", "priority")

    say(@chats, "Hi")
    w.wake
    chat = @chats.current
    wait_until { ran.include?(chat) }
    # Then the task's job again, and the task is done.
    wait_until { @db.task(task["id"])["status"] == "done" }
    assert_equal 3, llm.calls
    assert_nil @db.jobs.get(outside) # it ended with the task
    assert_equal [outside, chat, outside], ran.first(3) # given up for the chat, then run again
    assert_equal 2, @db.inferences(session: outside).size # the call given up is not recorded
  end

  # A worker for the chat only leaves tasks to the others, and nothing cuts in.
  def test_a_high_only_worker_leaves_tasks_alone
    task = queue_task
    w = worker(%w[high])
    say(@chats, "Hi")
    w.send(:tick)
    assert_equal "queued", @db.jobs.status(task["session_id"])
    assert_equal "waiting", @chats.state["state"]
  end

  # A task's job whose task cannot be read fails and goes: it is not kept
  # failed as a chat is, to run again whenever its session is woken.
  def test_a_tasks_job_whose_task_is_gone_goes
    task = queue_task
    @db.instance_variable_get(:@db).execute("DELETE FROM tasks WHERE id = ?", [task["id"]])
    worker(%w[middle]).send(:tick)
    assert_nil @db.jobs.get(task["session_id"])
    # Only the chat's job stays failed.
    other = queue_task("another")["session_id"]
    @db.jobs.claim
    @db.jobs.fail(other, "x")
    assert_nil @db.jobs.get(other)
  end

  # A session gets the chat's job only when woken as the chat, and only if
  # no task has it; a task's only when its task is there. Anything else
  # gets no job, never the chat's Mindset.
  def test_a_session_runs_only_as_what_it_is_woken_as
    task = queue_task
    @db.jobs.finish(task["session_id"])
    refute @db.jobs.wake(task["session_id"], chat: true)
    assert_nil @db.jobs.get(task["session_id"])

    gone = queue_task("gone")
    @db.jobs.finish(gone["session_id"])
    @db.instance_variable_get(:@db).execute("DELETE FROM tasks WHERE id = ?", [gone["id"]])
    refute @db.jobs.wake(gone["session_id"])
    assert_nil @db.jobs.get(gone["session_id"])

    other = Mio::ID.new # no task's
    assert @db.jobs.wake(other, chat: true)
    assert_equal ["chat", Mio::Mindsets::CHAT.name], @db.jobs.get(other).values_at("kind", "mindset")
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
