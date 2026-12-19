require "json"
require "socket"

module SSHBridge
  # :nodoc:
  #
  # A paired peer as `sshbridge events` reports it. Fields that change with
  # every beacon or probe are left out, so a line means something happened.
  struct PeerEvent
    include JSON::Serializable

    getter name : String
    getter address : String?
    # `lan` or `tailnet`, nil while the peer is offline.
    getter route : String?
    getter error : String?
    getter version : String?

    def initialize(status : PeerStatus)
      @name = status.name
      @address = status.address
      @route = status.route
      @error = status.route ? nil : status.error
      @version = status.version
    end
  end

  # :nodoc:
  #
  # A job as `sshbridge events` reports it.
  struct JobEvent
    include JSON::Serializable

    getter id : Int32
    getter kind : Job::Kind
    getter peer : String
    getter state : Job::State
    getter label : String
    getter percent : Int32?
    getter exit_code : Int32?
    # What a finished job moved or why it failed, nil while it is active.
    getter outcome : String?
    # File holding the job's output.
    getter log : String

    def initialize(job : Job)
      @id = job.id
      @kind = job.kind
      @peer = job.peer
      @state = job.state
      @label = job.label
      @percent = job.percent
      @exit_code = job.exit_code
      @outcome = job.state.active? ? nil : job.detail
      @log = Paths.job_log(job.id).to_s
    end
  end

  # :nodoc:
  #
  # Streams state to `sshbridge events` clients: one JSON line per topic at
  # first, then the whole topic again whenever it changed.
  class Events
    TICK = 1.second
    # Ended jobs stay listed this long, so no client misses how one ended.
    RECENT = 5.minutes
    # Lines a client may fall behind before it is dropped.
    BACKLOG = 256

    @clients = [] of Channel(String)
    @joining = [] of Channel(String)
    @lines = {} of String => String
    @running = false

    # *topics* gives each topic's name and a reader of its state as JSON.
    def initialize(@topics : Hash(String, -> String), @tick : Time::Span = TICK)
    end

    # Writes events to *socket* until the client disconnects.
    def serve(socket : UNIXSocket) : Nil
      lines = Channel(String).new(BACKLOG)
      @joining << lines
      start
      spawn do
        # Clients send nothing more; a read ends when they disconnect.
        socket.gets rescue nil
        lines.close
      end
      while line = lines.receive?
        socket.puts line
      end
    rescue IO::Error
      # the client is gone
    ensure
      lines.try &.close
    end

    private def start : Nil
      return if @running
      @running = true
      spawn run
    end

    # Reads the topics only while someone listens.
    private def run : Nil
      loop do
        changed = refresh
        @clients.each { |client| changed.each { |line| deliver(client, line) } }
        joined, @joining = @joining, [] of Channel(String)
        joined.each { |client| @lines.each_value { |line| deliver(client, line) } }
        @clients.concat(joined)
        @clients.reject!(&.closed?)
        break if @clients.empty? && @joining.empty?
        sleep @tick
      end
    ensure
      @running = false
    end

    # Rereads every topic and returns the lines of those that changed.
    private def refresh : Array(String)
      @topics.compact_map do |topic, read|
        line = %({"topic":#{topic.to_json},"data":#{read.call}})
        next if @lines[topic]? == line
        @lines[topic] = line
      rescue ex
        Log.warn { "events: #{topic}: #{ex.message}" }
        nil
      end
    end

    private def deliver(client : Channel(String), line : String) : Nil
      select
      when client.send(line)
      else
        client.close
      end
    rescue Channel::ClosedError
      # disconnected
    end
  end
end
