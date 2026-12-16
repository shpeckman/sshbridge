require "../spec_helper"

# Runs *block* with a fake `ssh` first in PATH that acts as the input sink:
# it reports ready and answers each ping with a pong.
private def with_fake_sink(&)
  SpecEnv.with_temp_home do |home|
    bin = home / "bin"
    Dir.mkdir_p(bin)
    File.write(bin / "ssh", <<-SH, perm: 0o755)
      #!/bin/bash
      printf '%s 0\\n' '#{SSHBridge::Input::Protocol::READY}'
      while IFS= read -r -n1 byte; do [ "$byte" = P ] && printf p; done
      SH
    path = ENV["PATH"]
    ENV["PATH"] = "#{bin}:#{path}"
    begin
      yield
    ensure
      ENV["PATH"] = path
    end
  end
end

describe SSHBridge::Input::Link do
  it "delivers pings and reads the pongs" do
    with_fake_sink do
      messages = Channel(SSHBridge::Input::Router::Message).new(8)
      link = SSHBridge::Input::Link.new("peer", messages)
      messages.receive.should be_a(SSHBridge::Input::Router::LinkUp)
      before = link.last_pong
      deadline = Time.instant + 2.seconds
      until link.last_pong > before || Time.instant > deadline
        link.send(Bytes[SSHBridge::Input::Protocol::PING]).should be_true
        sleep 20.milliseconds
      end
      link.close
      link.last_pong.should be > before
    end
  end
end
