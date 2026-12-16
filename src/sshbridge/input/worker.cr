require "json"

module SSHBridge::Input
  # :nodoc:
  #
  # `sshbridge __input`: runs the `Router` in a process of its own, so the
  # daemon's transfers, shares and garbage collection never hold up input.
  # The daemon's `Supervisor` starts it and exchanges JSON lines with it:
  #
  #   stdin:  {"id":N,"command":"status"|"switch","target":PEER|null}
  #   stdout: {"id":N,"reply":JSON}   the router's answer, as a string
  #           {"notify":MESSAGE}      a desktop notification to show
  #
  # It releases every device and exits when stdin ends or on SIGTERM/SIGINT.
  module Worker
    extend self

    @@output = Mutex.new
    @@stopping = false

    def run : Nil
      ::Log.setup(:info, ::Log::IOBackend.new(STDERR))
      STDOUT.exit_on_broken_pipe = false
      config = SSHBridge::Config.load.input || raise Error.new("input sharing is off")
      router = Router.new(config, PeerStore.load.peers.keys) { |message| emit({notify: message}) }
      router.start
      {Signal::TERM, Signal::INT}.each(&.trap { stop(router) })
      while line = STDIN.gets
        spawn answer(router, line)
      end
      stop(router)
    end

    private def answer(router : Router, line : String) : Nil
      request = JSON.parse(line)
      reply = router.request(request["command"].as_s, request["target"]?.try(&.as_s?))
      emit({id: request["id"].as_i64, reply: reply})
    rescue JSON::ParseException | KeyError | TypeCastError
      Log.warn { "input: bad request from the daemon: #{line}" }
    end

    private def emit(message) : Nil
      line = message.to_json
      @@output.synchronize do
        STDOUT.puts line
        STDOUT.flush
      end
    rescue IO::Error
    end

    private def stop(router : Router) : Nil
      return if @@stopping
      @@stopping = true
      router.stop
      exit 0
    end
  end
end
