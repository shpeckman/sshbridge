require "../spec_helper"
require "file_utils"

module SSHBridge
  describe ShareWatch do
    it "waits for changes without blocking the daemon's other fibers" do
      root = Path[Dir.tempdir, "sshbridge-watch-#{Random::Secure.hex(4)}"]
      Dir.mkdir_p(root)
      changed = Channel(Nil).new(1)
      watch = ShareWatch.new(root) do
        select
        when changed.send(nil)
        else
        end
      end
      watch.start
      begin
        IO::FileDescriptor.get_blocking(watch.@io.fd).should be_false
        ticked = false
        spawn { ticked = true }
        sleep 20.milliseconds
        ticked.should be_true
        File.write(root / "file", "x")
        select
        when changed.receive
        when timeout(2.seconds)
          fail "no change reported"
        end
      ensure
        watch.stop
        FileUtils.rm_rf(root)
      end
    end
  end
end
