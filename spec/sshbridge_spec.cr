require "./spec_helper"
require "file_utils"

describe SSHBridge::Valid do
  it "accepts host names and rejects injection attempts" do
    SSHBridge::Valid.name?("mainframe").should be_true
    SSHBridge::Valid.name?("fedora-laptop").should be_true
    SSHBridge::Valid.name?("Mainframe").should be_false
    SSHBridge::Valid.name?("a b").should be_false
    SSHBridge::Valid.name?("x\nProxyCommand evil").should be_false
    SSHBridge::Valid.name?("-o").should be_false
  end

  it "accepts public keys without comments or options" do
    SSHBridge::Valid.key?(USER_KEY).should be_true
    SSHBridge::Valid.key?("#{USER_KEY} comment").should be_false
    SSHBridge::Valid.key?("command=\"x\" #{USER_KEY}").should be_false
  end

  it "checks users, ports and addresses" do
    SSHBridge::Valid.user?("spaceman").should be_true
    SSHBridge::Valid.user?("root;rm").should be_false
    SSHBridge::Valid.port?(22).should be_true
    SSHBridge::Valid.port?(0).should be_false
    SSHBridge::Valid.address?("192.168.0.42").should be_true
    SSHBridge::Valid.address?("mainframe").should be_false
  end
end

describe SSHBridge::Pairing do
  it "derives the same six-digit code on both sides" do
    code = SSHBridge::Pairing.code("a", "b")
    code.should match(/\A\d{3} \d{3}\z/)
    SSHBridge::Pairing.code("a", "b").should eq(code)
    SSHBridge::Pairing.code("b", "a").should_not eq(code)
  end

  it "pairs two instances over loopback" do
    SpecEnv.with_temp_home do |home|
      config = SSHBridge::Config.from_yaml("name: alpha\npair_port: 24899")
      responder_config = SSHBridge::Config.from_yaml("name: beta\npair_port: 24899")
      codes = Channel(String).new(2)
      result = Channel(SSHBridge::Peer | Exception).new

      spawn do
        peer = SSHBridge::Pairing.new(responder_config) { |_, code| codes.send(code); true }.accept
        result.send(peer)
      rescue ex
        result.send(ex)
      end
      sleep 100.milliseconds

      expect_raises(SSHBridge::Error, /uses this machine's name/) do
        # both instances share one HOME here, so the responder's name is
        # used to prove the self-pairing guard; pair as a distinct name next
        SSHBridge::Pairing.new(SSHBridge::Config.from_yaml("name: beta\npair_port: 24899")) { true }.initiate("127.0.0.1")
      end
      result.receive.should be_a(Exception)

      spawn do
        peer = SSHBridge::Pairing.new(responder_config) { |_, code| codes.send(code); true }.accept
        result.send(peer)
      rescue ex
        result.send(ex)
      end
      sleep 100.milliseconds

      peer = SSHBridge::Pairing.new(config) { |_, code| codes.send(code); true }.initiate("127.0.0.1")
      remote = result.receive.as(SSHBridge::Peer)
      peer.name.should eq("beta")
      remote.name.should eq("alpha")
      peer.address.should eq("127.0.0.1")
      codes.receive.should eq(codes.receive)

      SSHBridge::PeerStore.load.peers.keys.sort.should eq(%w(alpha beta))
      File.read(home / ".ssh" / "authorized_keys").should contain("sshbridge:alpha")
      File.read(SSHBridge::Paths.ssh_config).should contain("Host beta")
    end
  end

  it "aborts when the user rejects the code" do
    SpecEnv.with_temp_home do
      result = Channel(Exception?).new
      spawn do
        SSHBridge::Pairing.new(SSHBridge::Config.from_yaml("name: beta\npair_port: 24898")) { true }.accept
        result.send(nil)
      rescue ex
        result.send(ex)
      end
      sleep 100.milliseconds
      expect_raises(SSHBridge::Error, /rejected here/) do
        SSHBridge::Pairing.new(SSHBridge::Config.from_yaml("name: alpha\npair_port: 24898")) { false }.initiate("127.0.0.1")
      end
      result.receive.not_nil!.message.should match(/rejected by alpha/)
      SSHBridge::PeerStore.load.peers.should be_empty
    end
  end
end

describe SSHBridge::SSH do
  it "strips key comments" do
    SSHBridge::SSH.public_key("#{USER_KEY} user@host\n").should eq(USER_KEY)
  end

  it "renders a pinned host block per peer" do
    SpecEnv.with_temp_home do
      config = SSHBridge::SSH.render([sample_peer])
      config.should contain("Host mainframe\n")
      config.should contain("  HostName 192.168.0.42\n")
      config.should contain("  HostKeyAlias sshbridge-mainframe\n")
      config.should contain("  StrictHostKeyChecking yes\n")
    end
  end

  it "routes over the tailnet when off the LAN" do
    SpecEnv.with_temp_home do
      peer = sample_peer
      peer.tailnet = "100.101.102.103"
      SSHBridge::SSH.render([peer]).should contain("  HostName 192.168.0.42\n")
      peer.via_tailnet = true
      SSHBridge::SSH.render([peer]).should contain("  HostName 100.101.102.103\n")
    end
  end

  it "includes the generated config once" do
    SpecEnv.with_temp_home do |home|
      File.write(home / ".ssh" / "config", "Host other\n") rescue (Dir.mkdir_p(home / ".ssh"); File.write(home / ".ssh" / "config", "Host other\n"))
      2.times { SSHBridge::SSH.include_config }
      lines = File.read_lines(home / ".ssh" / "config")
      lines.first.should eq("Include #{SSHBridge::Paths.ssh_config}")
      lines.count(&.starts_with?("Include")).should eq(1)
      lines.should contain("Host other")
    end
  end
end

describe SSHBridge::Registry do
  it "restricts logins to the peer's subnet and the tailnet" do
    SSHBridge::Registry.from_pattern("192.168.0.42").should eq("192.168.0.*,100.64.0.0/10")
    SSHBridge::Registry.from_pattern("100.101.102.103").should eq("100.64.0.0/10")
    SSHBridge::Registry.authorized_entry(sample_peer).should start_with(%(from="192.168.0.*,100.64.0.0/10",no-agent-forwarding))
  end

  it "adds and removes every trust artifact" do
    SpecEnv.with_temp_home do |home|
      Dir.mkdir_p(home / ".ssh")
      File.write(home / ".ssh" / "authorized_keys", "ssh-ed25519 AAAA other\n")
      SSHBridge::Registry.add(sample_peer)
      SSHBridge::Registry.add(sample_peer("mainframe", "192.168.0.50"))

      keys = File.read_lines(home / ".ssh" / "authorized_keys")
      keys.size.should eq(2)
      File.read(SSHBridge::Paths.known_hosts).should eq("sshbridge-mainframe #{HOST_KEY}\n")
      SSHBridge::PeerStore.load.fetch("mainframe").address.should eq("192.168.0.50")

      stale = keys.map { |line| line.ends_with?("sshbridge:mainframe") ? line.sub("192.168.0.*,", "") : line }
      File.write(home / ".ssh" / "authorized_keys", stale.join { |line| "#{line}\n" })
      SSHBridge::Registry.reauthorize([sample_peer("mainframe", "192.168.0.50")])
      File.read_lines(home / ".ssh" / "authorized_keys").should eq(keys)
      SSHBridge::Registry.remove("mainframe")
      File.read_lines(home / ".ssh" / "authorized_keys").should eq(["ssh-ed25519 AAAA other"])
      File.read(SSHBridge::Paths.known_hosts).should be_empty
      File.read(SSHBridge::Paths.ssh_config).should_not contain("Host mainframe")
      expect_raises(SSHBridge::Error, /not paired/) { SSHBridge::Registry.remove("mainframe") }
    end
  end
end

describe SSHBridge::Beacon do
  it "round-trips and rejects malformed beacons" do
    beacon = SSHBridge::Beacon.new("abcd", "laptop", "spaceman", 22)
    SSHBridge::Beacon.parse?(beacon.to_json).try(&.name).should eq("laptop")
    SSHBridge::Beacon.parse?("garbage").should be_nil
    SSHBridge::Beacon.parse?(%({"v":1,"id":"x","name":"A B","user":"u","port":22})).should be_nil
    SSHBridge::Beacon.parse?(%({"v":2,"id":"x","name":"a","user":"u","port":22})).should be_nil
    SSHBridge::Beacon.parse?(SSHBridge::Beacon.new("abcd", "laptop", "spaceman", 22, "0.1.12").to_json).try(&.version).should eq("0.1.12")
    SSHBridge::Beacon.parse?(%({"v":1,"id":"x","name":"a","user":"u","port":22,"version":"$(x)"})).should be_nil
  end
end

describe SSHBridge::Update do
  it "reads the release version from a release page URL" do
    SSHBridge::Update.release_tag("https://github.com/shpeckman/sshbridge/releases/tag/v0.1.11").should eq("0.1.11")
    SSHBridge::Update.release_tag("https://github.com/shpeckman/sshbridge/releases/tag/vnext").should be_nil
    SSHBridge::Update.release_tag("https://github.com/shpeckman/sshbridge/releases").should be_nil
    SSHBridge::Update.release_tag("").should be_nil
  end

  it "compares release versions numerically" do
    SSHBridge::Update.newer?("0.1.11", "0.1.9").should be_true
    SSHBridge::Update.newer?("0.1.9", "0.1.9").should be_false
    SSHBridge::Update.newer?("junk", "0.1.9").should be_false
  end

  it "allows only the running binary's __install in the sudoers rule" do
    rule = SSHBridge::Update.sudoers_rule.lines.last
    rule.should eq("#{SSHBridge::Paths.username} ALL=(root) NOPASSWD: #{Process.executable_path} __install")
  end

  it "refuses a passwordless rule for a binary the user can write" do
    expect_raises(SSHBridge::Error, /must belong to root/) { SSHBridge::Update.check_root_owned }
  end
end

describe SSHBridge::Config do
  it "uses defaults and validates" do
    SpecEnv.with_temp_home do
      config = SSHBridge::Config.load
      config.discovery_port.should eq(24801)
      config.online_window.should eq(15.seconds)
      config.auto_update.should be_false
      SSHBridge::Config.from_yaml("auto_update: true").auto_update.should be_true
      expect_raises(SSHBridge::Error, /invalid name/) { SSHBridge::Config.from_yaml("name: 'Bad Name'") }
    end
  end
end

describe SSHBridge::Format do
  it "formats durations and tables" do
    SSHBridge::Format.duration(42.seconds).should eq("42s")
    SSHBridge::Format.duration(5.minutes).should eq("5m")
    SSHBridge::Format.duration(3.hours).should eq("3h")
    SSHBridge::Format.duration(49.hours).should eq("2d")
    SSHBridge::Format.ago(nil).should eq("never")
    SSHBridge::Format.table(%w(A BB), [%w(xxx y)]).should eq("A    BB\nxxx  y\n")
  end
end

describe SSHBridge::Service do
  it "renders a unit that runs this binary's daemon" do
    unit = SSHBridge::Service.unit_content
    unit.should contain("ExecStart=#{Process.executable_path} daemon")
    unit.should contain("WantedBy=default.target")
  end
end

describe SSHBridge::Tailnet do
  it "recognizes tailnet addresses" do
    SSHBridge::Tailnet.includes?("100.64.0.1").should be_true
    SSHBridge::Tailnet.includes?("100.127.255.254").should be_true
    SSHBridge::Tailnet.includes?("100.128.0.1").should be_false
    SSHBridge::Tailnet.includes?("192.168.0.42").should be_false
  end
end

describe SSHBridge::Forward do
  it "parses forwards from config.yml" do
    config = SSHBridge::Config.from_yaml(<<-YAML)
      forwards:
        - {peer: mainframe, port: 8080}
        - {peer: mainframe, kind: remote, port: 9000, to: 3000}
        - {peer: other, kind: socks, port: 1080}
      clipboard: false
      YAML
    config.clipboard.should be_false
    config.notifications.should be_true
    forwards = config.forwards("mainframe")
    forwards.size.should eq(2)
    forwards[0].ssh_args.should eq(["-L", "127.0.0.1:8080:localhost:8080"])
    forwards[1].ssh_args.should eq(["-R", "127.0.0.1:9000:localhost:3000"])
    config.forwards("other")[0].ssh_args.should eq(["-D", "127.0.0.1:1080"])
    forwards[0].to_s.should eq("local :8080 -> mainframe:8080")
  end

  it "rejects invalid forwards" do
    expect_raises(SSHBridge::Error, /invalid port/) do
      SSHBridge::Config.from_yaml("forwards: [{peer: mainframe, port: 70000}]")
    end
    expect_raises(SSHBridge::Error, /takes no 'to'/) do
      SSHBridge::Config.from_yaml("forwards: [{peer: mainframe, kind: socks, port: 1080, to: 22}]")
    end
  end
end

describe SSHBridge::RelayMessage do
  it "round-trips through JSON" do
    message = SSHBridge::RelayMessage.new(:notification, "mainframe", app: "Mail", summary: "Hi", body: "there")
    copy = SSHBridge::RelayMessage.from_json(message.to_json)
    copy.kind.notification?.should be_true
    copy.from.should eq("mainframe")
    copy.summary.should eq("Hi")
  end

  it "stores an image's bytes in a private file" do
    data = Bytes[137, 80, 78, 71, 0, 10, 255]
    input = IO::Memory.new
    input << SSHBridge::RelayMessage.new(:image, "mainframe", mime: "image/png", size: data.size.to_i64).to_json << '\n'
    input.write(data)
    input.rewind
    message = SSHBridge::RelayMessage.receive(input)
    message.kind.image?.should be_true
    File.read(message.file).to_slice.should eq(data)
    File.info(message.file).permissions.value.should eq(0o600)
    File.delete(message.file)
  end

  it "rejects a truncated image" do
    input = IO::Memory.new
    input << SSHBridge::RelayMessage.new(:image, "mainframe", mime: "image/png", size: 10_i64).to_json << '\n' << "abc"
    input.rewind
    expect_raises(SSHBridge::Error, /truncated/) { SSHBridge::RelayMessage.receive(input) }
  end

  it "reads an event without a trailing newline" do
    json = SSHBridge::RelayMessage.new(:clipboard, "mainframe", text: "hi").to_json
    SSHBridge::RelayMessage.receive(IO::Memory.new(json)).text.should eq("hi")
  end
end

describe SSHBridge::Clipboard do
  it "puts only cached files on the clipboard" do
    SSHBridge::Clipboard.receive("mainframe", ["/etc/passwd"]).should be_false
    SSHBridge::Clipboard.receive("mainframe", [".cache/sshbridge/clipboard/../../x"]).should be_false
  end

  it "prefers PNG among image types" do
    SSHBridge::Clipboard.image_type(["text/plain", "image/jpeg", "image/png"]).should eq("image/png")
    SSHBridge::Clipboard.image_type(["image/jpeg"]).should eq("image/jpeg")
    SSHBridge::Clipboard.image_type(["text/plain"]).should be_nil
  end
end

describe SSHBridge::Job do
  it "builds rsync argv for send and get" do
    send = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a/b", "/a/c/"], "Downloads")
    send.argv.first.should eq("rsync")
    send.argv.should contain("--no-inc-recursive")
    send.argv.should contain("--compress-choice=zstd")
    send.argv.should contain("--filter=:- .gitignore")
    SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in", all: true).argv.should_not contain("--filter=:- .gitignore")
    send.argv.last(3).should eq(["/a/b", "/a/c/", "pc:Downloads/"])
    send.label.should eq("send b +1 → pc:Downloads")
    get = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Get, "pc", ["x.txt"], "/home/me/in")
    get.argv.last(2).should eq(["pc:x.txt", "/home/me/in/"])
  end

  it "copies a submitted request without its state" do
    request = SSHBridge::Job.from_json(SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a/x.txt"], "y.txt", all: true, delete: true, named: true).to_json)
    request.state = SSHBridge::Job::State::Done
    job = request.fresh
    {job.kind, job.peer, job.paths, job.destination, job.all, job.delete, job.named}.should eq({request.kind, "pc", ["/a/x.txt"], "y.txt", true, true, true})
    job.state.should eq(SSHBridge::Job::State::Queued)
    job.argv.last.should eq("pc:y.txt")
    job.argv.should contain("--delete")
  end

  it "names the copy, compresses off the LAN and reads git's exclude list" do
    named = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a/x.txt"], "y.txt", named: true)
    named.argv.last.should eq("pc:y.txt")
    SSHBridge::Job.transfer(SSHBridge::Job::Kind::Get, "pc", ["x.txt"], "/tmp/y.txt", named: true).argv.last.should eq("/tmp/y.txt")
    argv = named.argv(Path["/tmp/ex"], compress: false)
    argv.should_not contain("--compress")
    argv.should contain("--exclude-from=/tmp/ex")
    argv.should contain("--exclude=.git")
    argv.should_not contain("--filter=:- .gitignore")
    SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in", all: true).argv.should_not contain("--exclude=.git")
  end

  it "deletes into a trash directory fixed at creation" do
    job = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a/"], "in", delete: true)
    trash = job.trash.not_nil!
    trash.should start_with(".sshbridge-trash/")
    job.argv.should contain("--delete")
    job.argv.should contain("--backup-dir=#{trash}")
    job.argv.should contain("--exclude=/.sshbridge-trash/")
    SSHBridge::Job.from_json(job.to_json).trash.should eq(trash)
    SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a/"], "in").argv.should_not contain("--delete")
  end

  it "lists files instead of copying on a dry run" do
    argv = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in").argv(dry_run: true)
    argv.should contain("--dry-run")
    argv.should_not contain("--info=flist2,progress2")
  end

  it "tracks scanning and explains missing sources" do
    job = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Get, "pc", ["nope"], "/tmp")
    job.state = SSHBridge::Job::State::Running
    job.progress(" 1200 files...").should be_true
    job.detail.should eq("scanning 1200 files")
    job.explain(%(rsync: [sender] link_stat "/home/u/nope" failed: No such file or directory (2))).should eq("pc:/home/u/nope: no such file or directory")
    job.explain("connection closed").should eq("connection closed")
    job.skipped = 3
    job.state = SSHBridge::Job::State::Done
    job.detail.should end_with(", 3 ignored by git (-a includes them)")
  end

  it "builds ssh argv for run" do
    job = SSHBridge::Job.remote("pc", ["uptime", "-p"])
    job.argv.first.should eq("ssh")
    job.argv.last(2).should eq(["pc", "'uptime' '-p'"])
    job.label.should eq("run pc: uptime -p")
    job.remote = "runs/x-1"
    job.argv.last.should start_with("'sh' '-c' '")
    job.argv.last.should end_with("'sshbridge' 'runs/x-1' ''\"'\"'uptime'\"'\"' '\"'\"'-p'\"'\"'' '0'")
    job.kill_argv.should_not be_nil
  end

  it "quotes words for POSIX sh and fish" do
    SSHBridge::SSH.quote("it's").should eq(%('it'"'"'s'))
    SSHBridge::SSH.quote("a\\b").should eq(%('a'"\\\\"'b'))
    SSHBridge::SSH.command(["echo $HOME | wc"]).should eq("echo $HOME | wc")
    SSHBridge::SSH.command(["bash", "-c", "echo hi"]).should eq("'bash' '-c' 'echo hi'")
  end

  it "joins dock commands with plain words unquoted" do
    SSHBridge::SSH.command(["echo $HOME | wc"], bare: true).should eq("echo $HOME | wc")
    SSHBridge::SSH.command(["ls", "-la", "*.cr", "it's"], bare: true).should eq(%(ls -la '*.cr' 'it'"'"'s'))
  end

  it "maps the local home to the peer's" do
    home = Path.home.to_s
    SSHBridge::SSH.command(["ls", "#{home}/a b", home, "~/x", "/tmp/#{home}"]).should eq(%('ls' ~/'a b' ~ ~/'x' '/tmp/#{home}'))
    SSHBridge::SSH.command(["cd", "#{home}/src"], bare: true).should eq("cd ~/src")
    SSHBridge::SSH.remote_path("#{home}/x/y").should eq("x/y")
    SSHBridge::SSH.remote_path("~/x").should eq("x")
    SSHBridge::SSH.remote_path(home).should eq(".")
    SSHBridge::SSH.remote_path("/etc/hosts").should eq("/etc/hosts")
  end

  it "recognizes the same work" do
    a = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in")
    a.same?(SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in")).should be_true
    a.same?(SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in", all: true)).should be_false
    a.same?(SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/b"], "in")).should be_false
  end

  it "parses rsync progress lines" do
    job = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in")
    job.progress("        1.23G  45%   12.34MB/s    0:00:12 (xfr#3, to-chk=2/10)").should be_true
    job.percent.should eq(45)
    job.rate.should eq("12.34MB/s")
    job.eta.should eq("0:00:12")
    job.transferred.should eq("1.23G")
    job.progress("sending incremental file list").should be_false
  end

  it "retries only transfers that lost the connection" do
    now = Time.utc
    transfer = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Get, "pc", ["a"], "/tmp")
    transfer.begin_attempt(now)
    transfer.retry?(23, now).should be_false
    transfer.retry?(255, now).should be_true
    transfer.retry?(255, now).should be_true
    transfer.retry?(255, now).should be_false
    remote = SSHBridge::Job.remote("pc", ["true"])
    remote.begin_attempt(now)
    remote.retry?(255, now).should be_false
    remote.remote = "runs/x-1"
    remote.retry?(255, now).should be_true
    remote.retry?(1, now).should be_false
  end

  it "resets the failure count after progress" do
    now = Time.utc
    job = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["/a"], "in")
    job.begin_attempt(now)
    job.retry?(255, now).should be_true
    job.retry?(255, now).should be_true
    job.begin_attempt(now)
    job.progress("  1.00M  5%  1.00MB/s    0:01:00")
    job.retry?(255, now).should be_true
    job.failures.should eq(1)
    job.begin_attempt(now)
    job.retry?(255, now + SSHBridge::Job::STEADY).should be_true
    job.failures.should eq(1)
  end

  it "round-trips through JSON" do
    job = SSHBridge::Job.remote("pc", ["ls"])
    job.id = 7
    copy = SSHBridge::Job.from_json(job.to_json)
    copy.id.should eq(7)
    copy.state.queued?.should be_true
    copy.command.should eq(["ls"])
  end
end

describe SSHBridge::Format do
  it "adds notes under their row" do
    SSHBridge::Format.table(%w(A B), [%w(x y), %w(z w)], {1 => "broken"}).should eq("A  B\nx  y\nz  w\n  └ broken\n")
  end

  it "suggests the closest word" do
    SSHBridge::Format.suggest("stauts", %w(status pair)).should eq(" Did you mean 'status'?")
    SSHBridge::Format.suggest("zzzzzz", %w(status pair)).should eq("")
  end
end

describe SSHBridge::CLI do
  it "parses flags anywhere before the passthrough" do
    inv = SSHBridge::CLI.find("send").not_nil!.parse(%w(mainframe a.txt -t Pictures -w)).not_nil!
    inv.args.should eq(%w(mainframe a.txt))
    inv.value("to").should eq("Pictures")
    inv.flag?("wait").should be_true
  end

  it "leaves flags after the command of run alone" do
    inv = SSHBridge::CLI.find("run").not_nil!.parse(%w(-d mainframe ls -la)).not_nil!
    inv.args.should eq(%w(mainframe ls -la))
    inv.flag?("detach").should be_true
  end

  it "parses login and reboot flags" do
    login = SSHBridge::CLI.find("login").not_nil!.parse(%w(--lock mainframe)).not_nil!
    login.args.should eq(%w(mainframe))
    login.flag?("lock").should be_true
    reboot = SSHBridge::CLI.find("reboot").not_nil!.parse(%w(mainframe -n)).not_nil!
    reboot.args.should eq(%w(mainframe))
    reboot.flag?("no-wait").should be_true
  end

  it "ships a login script that sh parses" do
    status = Process.run("sh", ["-n", "-c", SSHBridge::Machine::LOGIN_SCRIPT])
    status.success?.should be_true
  end

  it "derives the KWallet key as pam_kwallet5 does" do
    key = OpenSSL::PKCS5.pbkdf2_hmac("secret", "salt".to_slice, SSHBridge::Machine::WALLET_ITERATIONS,
      OpenSSL::Algorithm::SHA512, SSHBridge::Machine::WALLET_KEY_SIZE)
    key.hexstring.should eq(`python3 -I -c 'import hashlib; print(hashlib.pbkdf2_hmac("sha512", b"secret", b"salt", 50000, 56).hex())'`.strip)
  end

  it "returns nil for --help" do
    SSHBridge::CLI.find("status").not_nil!.parse(%w(--help)).should be_nil
  end

  it "rejects unknown options and missing arguments" do
    expect_raises(SSHBridge::UsageError, /unknown option/) { SSHBridge::CLI.find("status").not_nil!.parse(%w(--bogus)) }
    expect_raises(SSHBridge::UsageError, /missing/) { SSHBridge::CLI.find("unpair").not_nil!.parse([] of String) }
  end

  it "groups visible commands and hides internal ones" do
    help = SSHBridge::CLI.help
    help.should contain("Setup:\n")
    help.should contain("Jobs:\n")
    help.should_not contain("  daemon ")
    help.should_not contain("  version ")
    SSHBridge::CLI.visible.none?(&.group.nil?).should be_true
    help.should contain("(default: show)")
    help.should_not contain("\e[")
  end

  it "shows notes only in a command's own help" do
    SSHBridge::CLI.help.should_not contain("Flags after CMD")
    SSHBridge::CLI.help("run").should contain("Flags after CMD belong to CMD.")
  end

  it "prints a usage line per action" do
    share = SSHBridge::CLI.find("share").not_nil!
    share.usage_line("sync").should eq("sshbridge share sync [NAME] [PEER]")
    share.usage_line("list").should eq("sshbridge share [list] [--json]")
    share.help.should contain("       sshbridge share add [-n NAME] [-m] [DIR] [PEER...]")
    SSHBridge::CLI.find("dock").not_nil!.choices.should eq(%w(open run read interrupt close))
  end
end

describe SSHBridge::Copy do
  it "sends when the destination is remote" do
    plan = SSHBridge::Copy.parse(%w(a.txt b/ mainframe:docs))
    plan.kind.send?.should be_true
    plan.peer.should eq("mainframe")
    plan.paths.should eq(%w(a.txt b/))
    plan.destination.should eq("docs")
  end

  it "uses the inbox for an empty remote path" do
    SSHBridge::Copy.parse(%w(a.txt mainframe:)).destination.should be_nil
  end

  it "gets when the sources are remote" do
    plan = SSHBridge::Copy.parse(%w(mainframe:logs/ mainframe:x .))
    plan.kind.get?.should be_true
    plan.paths.should eq(%w(logs/ x))
    plan.destination.should eq(".")
  end

  it "names the copy for one source and a destination without trailing slash" do
    SSHBridge::Copy.parse(%w(a.txt mainframe:b.txt)).named?.should be_true
    SSHBridge::Copy.parse(%w(mainframe:a.txt b.txt)).named?.should be_true
    SSHBridge::Copy.parse(%w(a.txt mainframe:docs/)).named?.should be_false
    SSHBridge::Copy.parse(%w(a.txt mainframe:)).named?.should be_false
    SSHBridge::Copy.parse(%w(a.txt b.txt mainframe:docs)).named?.should be_false
  end

  it "treats paths with a slash before the colon as local" do
    SSHBridge::Copy.remote("./a:b").should be_nil
    SSHBridge::Copy.remote("/x:y").should be_nil
  end

  it "rejects copies without exactly one remote side" do
    expect_raises(SSHBridge::UsageError, /local/) { SSHBridge::Copy.parse(%w(a b)) }
    expect_raises(SSHBridge::UsageError, /both remote/) { SSHBridge::Copy.parse(%w(p:a q:b)) }
    expect_raises(SSHBridge::UsageError, /one peer/) { SSHBridge::Copy.parse(%w(p:a q:b .)) }
  end
end

module SSHBridge::Completion
  def self.words(line : String) : Array(String)
    candidates(line).map(&.word)
  end
end

describe SSHBridge::Completion do
  it "completes commands, flags and choices" do
    SpecEnv.with_temp_home do
      SSHBridge::Completion.words("sshbridge sta").should eq(%w(status))
      SSHBridge::Completion.words("sshbridge status --j").should eq(%w(--json))
      SSHBridge::Completion.words("sshbridge completion z").should eq(%w(zsh))
      SSHBridge::Completion.words("sshbridge send ").should eq([] of String)
      SSHBridge::Completion.words("sshbridge input switch l").should eq(%w(local))
      SSHBridge::Completion.words("sshbridge dock r").should eq(%w(run read))
      SSHBridge::Completion.words("sshbridge config ").should eq(%w(show check edit path))
    end
  end

  it "describes candidates after a tab" do
    SpecEnv.with_temp_home do
      SSHBridge::Completion.candidates("sshbridge sta").map(&.to_s).should eq(["status\tShow daemon and peer status"])
      SSHBridge::Completion.candidates("sshbridge share a").first.description.should eq("[-n NAME] [-m] [DIR] [PEER...]")
      SSHBridge::Completion.candidates("sshbridge input switch l").first.description.should eq("this machine")
    end
  end

  it "returns a script per shell" do
    SSHBridge::Completion.script("fish").should contain("__complete")
    expect_raises(SSHBridge::UsageError) { SSHBridge::Completion.script("tcsh") }
  end
end

describe SSHBridge::PeerStore do
  it "defaults to the only peer, else the configured one" do
    store = SSHBridge::PeerStore.new
    store.add(sample_peer)
    store.default(nil).should eq("mainframe")
    store.add(sample_peer("desk", "192.168.0.43"))
    store.default("desk").should eq("desk")
    expect_raises(SSHBridge::Error, /which peer\? mainframe, desk/) { store.default(nil) }
    expect_raises(SSHBridge::Error, /not paired/) { store.default("laptop") }
  end
end

describe SSHBridge::Ignored do
  it "anchors git's ignored paths at the transfer root" do
    output = "/repo/\0build/\0a[1].log\0\0/repo/sub/\0./\0x.tmp\0\0"
    SSHBridge::Ignored.parse(output).should eq(["/repo/build/", "/repo/a\\[1].log", "/repo/sub/x.tmp"])
  end

  it "asks git, with negation and nested repositories" do
    root = Path[Dir.tempdir] / "sshbridge-ignored-#{Random.rand(1_000_000)}"
    repo = root / "repo"
    Dir.mkdir_p(repo / "build")
    Dir.mkdir_p(repo / "inner")
    File.write(repo / ".gitignore", "*.log\n!keep.log\nbuild/\n")
    File.write(repo / "inner" / ".gitignore", "*.tmp\n")
    %w(a.log keep.log build/x inner/y.tmp).each { |name| File.write(repo / name, "") }
    Process.run("git", ["init", "-q", repo.to_s])
    Process.run("git", ["init", "-q", (repo / "inner").to_s])
    job = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", [repo.to_s], "in")
    SSHBridge::Ignored.list(job).not_nil!.sort.should eq(["/repo/a.log", "/repo/build/", "/repo/inner/y.tmp"])
    contents = SSHBridge::Job.transfer(SSHBridge::Job::Kind::Send, "pc", ["#{repo}/"], "in")
    SSHBridge::Ignored.list(contents).not_nil!.sort.should eq(["/a.log", "/build/", "/inner/y.tmp"])
  ensure
    FileUtils.rm_rf(root.to_s) if root
  end
end

describe SSHBridge::Prompt do
  it "reads typed answers, falling back to the default" do
    SSHBridge::Prompt.answer?("y\n", false).should be_true
    SSHBridge::Prompt.answer?(" YES ", false).should be_true
    SSHBridge::Prompt.answer?("n", true).should be_false
    SSHBridge::Prompt.answer?("No", true).should be_false
    SSHBridge::Prompt.answer?("", false).should be_false
    SSHBridge::Prompt.answer?("", true).should be_true
    SSHBridge::Prompt.answer?("maybe", false).should be_false
    SSHBridge::Prompt.answer?(nil, true).should be_true
    SSHBridge::Prompt.answer?(nil, false).should be_false
  end

  it "keeps plain prompts without a terminal" do
    SSHBridge::Prompt.gum?.should be_false
    SSHBridge::Prompt.pick("Which peer?", %w(a b).map { |word| SSHBridge::Completion::Candidate.new(word) }).should be_nil
    SSHBridge::Prompt.input("Path").should be_nil
  end
end

describe SSHBridge::Menu do
  command = ->(name : String) { SSHBridge::CLI.find(name).not_nil! }

  it "derives positionals from a command's arguments" do
    SSHBridge::Menu.slots(command.call("unpair"), nil).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Peer, 1, false)]
    SSHBridge::Menu.slots(command.call("pair"), nil).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Target, 0, false)]
    SSHBridge::Menu.slots(command.call("run"), nil).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Peer, 1, false), SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Text, 1, true)]
    SSHBridge::Menu.slots(command.call("cp"), nil).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Location, 2, true)]
    SSHBridge::Menu.slots(command.call("send"), nil).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Peer, 1, false), SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::LocalPath, 0, true)]
    SSHBridge::Menu.slots(command.call("status"), nil).should be_empty
  end

  it "derives positionals from an action's arguments" do
    dock = command.call("dock")
    SSHBridge::Menu.slots(dock, dock.find_action("run")).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Peer, 1, false), SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Text, 1, true)]
    SSHBridge::Menu.slots(dock, dock.find_action("open")).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Peer, 1, false), SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Text, 0, false)]
    share = command.call("share")
    SSHBridge::Menu.slots(share, share.find_action("add")).should eq [SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::LocalPath, 0, false), SSHBridge::Menu::Slot.new(SSHBridge::CLI::Arg::Peer, 0, true)]
    SSHBridge::Menu.slots(share, share.find_action("list")).should be_empty
  end

  it "builds command lines with the tail after --" do
    SSHBridge::Menu::Line.new("run", nil, ["--detach"], ["mainframe", "make -j8"], 1).argv
      .should eq ["run", "--detach", "mainframe", "--", "make -j8"]
    SSHBridge::Menu::Line.new("share", "add", ["--name", "proj"], [] of String, nil).argv
      .should eq ["share", "add", "--name", "proj"]
  end

  it "asks nothing without a terminal and keeps the usage error" do
    expect_raises(SSHBridge::MissingArgument, "missing argument") { command.call("unpair").parse([] of String) }
  end
end
