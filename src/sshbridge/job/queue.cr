module SSHBridge
  # Runs queued jobs once their peer's link is up, limits concurrency per
  # peer, keeps a persisted history and reports jobs that end.
  private class JobQueue
    # Finished jobs kept in the history.
    HISTORY = 50
    TICK    = 2.seconds
    # Wait before a dropped job is retried, multiplied by its failure count.
    RETRY_DELAY = 10.seconds

    property max_per_peer : Int32

    @jobs = [] of Job
    @processes = {} of Int32 => Process
    @wake = Channel(Nil).new(1)

    # *ready* tells whether a peer's link is up, *lan* whether it is reached
    # over the LAN (transfers skip compression there).
    def initialize(@max_per_peer : Int32, @ready : String -> Bool, @lan : String -> Bool, &@ended : Job ->)
      load
    end

    def start : Nil
      Dir.mkdir_p(Paths.job_logs, 0o700)
      spawn schedule
    end

    def list : Array(Job)
      @jobs
    end

    # Returns the active jobs and those that ended within *span*.
    def recent(span : Time::Span) : Array(Job)
      since = Time.utc - span
      @jobs.select { |job| job.state.active? || job.finished_at.try(&.>= since) }
    end

    # Queues *job* and returns it with `true`, or returns the active job that
    # already does the same work with `false`.
    def submit(job : Job) : {Job, Bool}
      if existing = @jobs.find { |other| other.state.active? && other.same?(job) }
        return {existing, false}
      end
      job.id = (@jobs.max_of?(&.id) || 0) + 1
      job.remote = "#{Job::RUNS}/#{System.hostname}-#{job.id}-#{job.created_at.to_unix}" if job.kind.run?
      @jobs << job
      save
      wake
      {job, true}
    end

    def cancel(id : Int32) : Job
      job = @jobs.find(&.id.==(id)) || raise Error.new("no job #{id}")
      raise Error.new("job #{id} is already #{job.state.to_s.downcase}") unless job.state.active?
      job.state = Job::State::Cancelled
      job.finished_at = Time.utc
      @processes[id]?.try { |process| process.terminate rescue nil }
      job.kill_argv.try { |argv| spawn kill_remote(argv) } if job.attempts > 0
      save
      job
    end

    # Re-checks queued jobs now, e.g. after a link came up.
    def wake : Nil
      select
      when @wake.send(nil)
      else
      end
    end

    # Stops running jobs and queues them again for the next start. Detached
    # runs keep running on the peer and are reattached.
    def shutdown : Nil
      @jobs.each do |job|
        next unless job.state.running?
        requeue(job)
        @processes[job.id]?.try { |process| process.terminate rescue nil }
      end
      save
    end

    private def schedule : Nil
      loop do
        launch
        select
        when @wake.receive
        when timeout(TICK)
        end
      end
    end

    private def launch : Nil
      now = Time.utc
      running = @jobs.select(&.state.running?).tally_by(&.peer)
      @jobs.each do |job|
        next unless job.state.queued?
        next if job.retry_at.try(&.> now)
        next if running.fetch(job.peer, 0) >= @max_per_peer || !@ready.call(job.peer)
        running[job.peer] = running.fetch(job.peer, 0) + 1
        start(job)
      end
    end

    private def start(job : Job) : Nil
      job.state = Job::State::Running
      job.started_at ||= Time.utc
      job.begin_attempt
      save
      spawn execute(job)
    end

    # Lists what git ignores on the sending side first, which for `get`
    # takes a round trip to the peer, then starts the job's process.
    private def execute(job : Job) : Nil
      excludes = nil
      if job.transfer? && !job.all
        begin
          excludes = Ignored.write(job, exclude_file(job))
        rescue ex : Ignored::Failed
          return finish(job, ex.code, ex.message)
        rescue ex : File::NotFoundError | IO::Error
          return finish(job, nil, "cannot list ignored files: #{ex.message}")
        end
      end
      return unless job.state.running?
      argv = job.argv(excludes, compress: !@lan.call(job.peer))
      log = File.open(Paths.job_log(job.id), "a")
      log.sync = true
      begin
        process = Process.new(argv.first, argv[1..], input: Process::Redirect::Close,
          output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
      rescue ex : File::NotFoundError | IO::Error
        log.close
        return finish(job, nil, "cannot run #{argv.first}: #{ex.message}")
      end
      @processes[job.id] = process
      supervise(job, process, log)
    ensure
      File.delete?(exclude_file(job))
    end

    private def exclude_file(job : Job) : Path
      Paths.job_logs / "#{job.id}.exclude"
    end

    private def supervise(job : Job, process : Process, log : File) : Nil
      errors = Channel({String?, Int32?}).new(1)
      spawn { errors.send(copy_errors(process.error, log)) }
      job.transfer? ? track(job, process.output) : relay(job, process.output, log)
      error, remote_code = errors.receive
      status = process.wait
      @processes.delete(job.id)
      log.close
      finish(job, remote_code || status.exit_code?, job.explain(error))
    end

    # Reads rsync's carriage-return separated progress updates.
    private def track(job : Job, output : IO) : Nil
      line = String::Builder.new
      output.each_char do |char|
        if char.in?('\r', '\n')
          job.progress(line.to_s)
          line = String::Builder.new
        else
          line << char
        end
      end
    end

    # Appends a run's output to its log, counting bytes for reattaching.
    private def relay(job : Job, output : IO, log : IO) : Nil
      buffer = Bytes.new(8192)
      while (count = output.read(buffer)) > 0
        log.write(buffer[0, count])
        job.received += count
      end
    end

    # Copies stderr to the log and returns its first non-empty line, which
    # names the cause for both rsync and ssh, and a detached run's exit
    # status when the runner reported one.
    private def copy_errors(error : IO, log : IO) : {String?, Int32?}
      first = nil
      code = nil
      error.each_line do |line|
        if line.starts_with?(Job::EXIT_MARKER)
          value = line.lchop(Job::EXIT_MARKER)
          code = value.to_i? || 1
          first ||= "remote command ended without exit status" unless value.to_i?
          next
        end
        log.puts line
        first ||= line.strip.presence
      end
      {first, code}
    end

    private def finish(job : Job, code : Int32?, error : String?) : Nil
      return unless job.state.running?
      job.exit_code = code
      if code == 0
        job.state = Job::State::Done
        job.error = nil
        job.percent = 100 if job.transfer?
      elsif code && job.retry?(code)
        job.state = Job::State::Queued
        job.error = error || "connection lost"
        job.retry_at = Time.utc + RETRY_DELAY * job.failures
        return save
      else
        job.state = Job::State::Failed
        job.error = error || (code ? "exit #{code}" : "killed")
      end
      job.finished_at = Time.utc
      trim
      save
      @ended.call(job)
    end

    # Queues a job stopped by a daemon restart. Runs started before detached
    # runs existed cannot be reattached and stay interrupted.
    private def requeue(job : Job) : Nil
      if job.kind.run? && job.remote.nil?
        job.state = Job::State::Interrupted
        job.finished_at = Time.utc
      else
        job.state = Job::State::Queued
        job.error = "daemon restarted"
      end
    end

    private def kill_remote(argv : Array(String)) : Nil
      Process.run(argv.first, argv[1..])
    rescue ex : File::NotFoundError | IO::Error
      Log.warn { "cannot stop remote command: #{ex.message}" }
    end

    private def trim : Nil
      finished = @jobs.reject(&.state.active?)
      return unless finished.size > HISTORY
      finished.first(finished.size - HISTORY).each do |job|
        @jobs.delete(job)
        File.delete?(Paths.job_log(job.id))
      end
    end

    private def load : Nil
      path = Paths.jobs_file
      return unless File.exists?(path)
      @jobs = Array(Job).from_json(File.read(path))
      @jobs.each { |job| requeue(job) if job.state.running? }
    rescue ex : JSON::Error
      Log.warn { "#{path}: #{ex.message}; starting with no jobs" }
      @jobs = [] of Job
    end

    private def save : Nil
      Files.write(Paths.jobs_file, @jobs.to_json)
    end
  end
end
