module SSHBridge
  # Runs queued jobs once their peer's link is up, limits concurrency per
  # peer, keeps a persisted history and reports jobs that end.
  private class JobQueue
    # Finished jobs kept in the history.
    HISTORY = 50
    TICK    = 2.seconds
    # Wait before a dropped transfer is retried, multiplied by its attempt.
    RETRY_DELAY = 10.seconds

    property max_per_peer : Int32

    @jobs = [] of Job
    @processes = {} of Int32 => Process
    @wake = Channel(Nil).new(1)

    def initialize(@max_per_peer : Int32, @ready : String -> Bool, &@ended : Job ->)
      load
    end

    def start : Nil
      Dir.mkdir_p(Paths.job_logs, 0o700)
      spawn schedule
    end

    def list : Array(Job)
      @jobs
    end

    def submit(job : Job) : Job
      job.id = (@jobs.max_of?(&.id) || 0) + 1
      @jobs << job
      save
      wake
      job
    end

    def cancel(id : Int32) : Job
      job = @jobs.find(&.id.==(id)) || raise Error.new("no job #{id}")
      raise Error.new("job #{id} is already #{job.state.to_s.downcase}") unless job.state.active?
      job.state = Job::State::Cancelled
      job.finished_at = Time.utc
      @processes[id]?.try { |process| process.terminate rescue nil }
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

    # Stops running jobs; they are recorded as interrupted.
    def shutdown : Nil
      @jobs.each do |job|
        next unless job.state.running?
        job.state = Job::State::Interrupted
        job.finished_at = Time.utc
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
      job.attempts += 1
      job.retry_at = nil
      save
      argv = job.argv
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
      spawn supervise(job, process, log)
    end

    private def supervise(job : Job, process : Process, log : File) : Nil
      errors = Channel(String?).new(1)
      spawn { errors.send(copy_errors(process.error, log)) }
      job.transfer? ? track(job, process.output) : IO.copy(process.output, log)
      error = errors.receive
      status = process.wait
      @processes.delete(job.id)
      log.close
      finish(job, status.exit_code?, error)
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

    # Copies stderr to the log and returns its first non-empty line, which
    # names the cause for both rsync and ssh.
    private def copy_errors(error : IO, log : IO) : String?
      first = nil
      error.each_line do |line|
        log.puts line
        first ||= line.strip.presence
      end
      first
    end

    private def finish(job : Job, code : Int32?, error : String?) : Nil
      return unless job.state.running?
      job.exit_code = code
      if code == 0
        job.state = Job::State::Done
        job.error = nil
        job.percent = 100 if job.transfer?
      elsif code && job.retryable?(code)
        job.state = Job::State::Queued
        job.error = error || "connection lost"
        job.retry_at = Time.utc + RETRY_DELAY * job.attempts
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
      @jobs.each do |job|
        next unless job.state.running?
        job.state = Job::State::Interrupted
        job.finished_at = Time.utc
      end
    rescue ex : JSON::Error
      Log.warn { "#{path}: #{ex.message}; starting with no jobs" }
      @jobs = [] of Job
    end

    private def save : Nil
      Files.write(Paths.jobs_file, @jobs.to_json)
    end
  end
end
