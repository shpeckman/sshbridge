require "./spec_helper"

private def job(id : Int32, state : SSHBridge::Job::State) : SSHBridge::Job
  job = SSHBridge::Job.remote("mainframe", %w(make -j8))
  job.id = id
  job.state = state
  job
end

describe SSHBridge::Events do
  it "sends every topic first, then only the ones that changed" do
    peers = %(["a"])
    events = SSHBridge::Events.new({"peers" => -> { peers }, "jobs" => -> { "[]" }}, 10.milliseconds)
    client, server = UNIXSocket.pair
    client.read_timeout = 5.seconds
    spawn { events.serve(server) }

    client.gets.should eq(%({"topic":"peers","data":["a"]}))
    client.gets.should eq(%({"topic":"jobs","data":[]}))
    peers = %(["a","b"])
    client.gets.should eq(%({"topic":"peers","data":["a","b"]}))
  ensure
    client.try &.close
  end

  it "stops reading topics once the last client left and serves the next one" do
    reads = 0
    events = SSHBridge::Events.new({"peers" => -> { (reads += 1).to_s }}, 5.milliseconds)
    client, server = UNIXSocket.pair
    done = Channel(Nil).new
    spawn { events.serve(server); done.send(nil) }
    client.gets
    client.close
    done.receive
    sleep 50.milliseconds
    before = reads
    sleep 50.milliseconds
    reads.should eq(before)

    client, server = UNIXSocket.pair
    client.read_timeout = 5.seconds
    spawn { events.serve(server) }
    client.gets.should eq(%({"topic":"peers","data":#{before + 1}}))
  ensure
    client.try &.close
  end

  it "keeps streaming the other topics when one fails" do
    events = SSHBridge::Events.new({"shares" => -> : String { raise "broken" }, "jobs" => -> { "[]" }}, 10.milliseconds)
    client, server = UNIXSocket.pair
    client.read_timeout = 5.seconds
    spawn { events.serve(server) }
    client.gets.should eq(%({"topic":"jobs","data":[]}))
  ensure
    client.try &.close
  end
end

describe SSHBridge::JobEvent do
  it "names the outcome only of an ended job" do
    JSON.parse(SSHBridge::JobEvent.new(job(3, :running)).to_json)["outcome"]?.should be_nil
    failed = job(4, :failed)
    failed.exit_code = 2
    event = JSON.parse(SSHBridge::JobEvent.new(failed).to_json)
    event["outcome"].should eq("exit 2")
    event["state"].should eq("failed")
    event["label"].should eq("run mainframe: make -j8")
  end
end

describe SSHBridge::Job do
  it "shows a run's title for its command, on one short line" do
    job = SSHBridge::Job.remote("pc", %w(bash -c x), "make\n  -j8")
    job.label.should eq("run pc: make -j8")
    job.fresh.label.should eq("run pc: make -j8")
    SSHBridge::Job.from_json(job.to_json).label.should eq("run pc: make -j8")
    job.same?(SSHBridge::Job.remote("pc", %w(bash -c x))).should be_true

    SSHBridge::Job.remote("pc", %w(true), "x" * 500).title.not_nil!.size.should eq(SSHBridge::Job::TITLE_MAX)
    SSHBridge::Job.remote("pc", %w(uptime -p), " ").label.should eq("run pc: uptime -p")
  end
end

describe "sshbridge run" do
  it "takes a label before the command" do
    inv = SSHBridge::CLI.find("run").not_nil!.parse(["-d", "--label=a b", "mainframe", "ls", "--label"]).not_nil!
    inv.value("label").should eq("a b")
    inv.args.should eq(%w(mainframe ls --label))
  end
end

describe "sshbridge events" do
  it "describes each topic in one line per item" do
    event = {topic: "jobs", data: [SSHBridge::JobEvent.new(job(5, :running))]}
    SSHBridge::CLI.event_lines(JSON.parse(event.to_json)).should eq({"job 5" => "job 5: running, run mainframe: make -j8"})
    input = JSON.parse(%({"topic":"input","data":{"active":"mainframe"}}))
    SSHBridge::CLI.event_lines(input).values.should eq(["input: mainframe"])
    SSHBridge::CLI.event_lines(JSON.parse(%({"topic":"input","data":null}))).should be_empty
  end
end
