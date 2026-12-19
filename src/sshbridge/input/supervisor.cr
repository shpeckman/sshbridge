require "json"

module SSHBridge::Input
  # :nodoc:
  #
  # Runs `sshbridge __input` (`Worker`) for the daemon, restarts it when it
  # ends, and passes control requests to it and notifications from it.
  class Supervisor
    RETRY     = 1.second
    RETRY_MAX = 1.minute
    # A worker that ran this long restarts after `RETRY` again.
    STEADY = 1.minute

    @executable : String
    @input : IO::FileDescriptor? = nil
    @replies = {} of Int64 => Channel(String)
    @next_id = 0_i64
    @stopped = false

    # *notify* shows a desktop notification on this machine.
    def initialize(&@notify : String ->)
      @executable = Process.executable_path || "sshbridge"
    end

    def start : Nil
      spawn supervise
    end

    # Answers the control *command* `status` or `switch` (to *target*, or the
    # next one in the cycle) as JSON, like `Router#request`; an error when the
    # worker does not answer within *timeout*.
    def request(command : String, target : String? = nil, timeout limit : Time::Span? = nil) : String
      input = @input || return unavailable
      id = @next_id += 1
      reply = Channel(String).new(1)
      @replies[id] = reply
      begin
        input.print "#{{id: id, command: command, target: target}.to_json}\n"
      rescue IO::Error
        @replies.delete(id)
        return unavailable
      end
      return reply.receive unless limit
      select
      when text = reply.receive
        text
      when timeout(limit)
        @replies.delete(id)
        unavailable
      end
    end

    # Ends the worker's stdin; it then releases the devices and exits.
    def stop : Nil
      @stopped = true
      @input.try { |input| input.close rescue nil }
    end

    private def supervise : Nil
      delay = RETRY
      loop do
        started = Time.instant
        outcome = run_worker
        return if @stopped
        delay = RETRY if Time.instant - started >= STEADY
        Log.warn { "input: #{outcome}; restarting in #{delay.total_seconds.to_i} s" }
        sleep delay
        delay = {delay * 2, RETRY_MAX}.min
      end
    end

    # Runs the worker until it exits; returns how it ended.
    private def run_worker : String
      process = Process.new(@executable, ["__input"], input: :pipe, output: :pipe, error: :inherit)
      @input = process.input
      output = process.output
      while line = output.gets
        received(line)
      end
      "worker ended (#{process.wait.description})"
    rescue ex : IO::Error | File::Error
      "cannot run #{@executable} __input: #{ex.message}"
    ensure
      @input = nil
      @replies.each_value(&.send(unavailable))
      @replies.clear
    end

    private def received(line : String) : Nil
      message = JSON.parse(line)
      if id = message["id"]?.try(&.as_i64?)
        @replies.delete(id).try(&.send(message["reply"].as_s))
      elsif text = message["notify"]?.try(&.as_s?)
        @notify.call(text)
      end
    rescue JSON::ParseException | KeyError | TypeCastError
      Log.warn { "input: unexpected output from the worker: #{line}" }
    end

    private def unavailable : String
      {error: "input sharing is restarting; see: sshbridge logs"}.to_json
    end
  end
end
