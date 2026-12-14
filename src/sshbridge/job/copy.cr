module SSHBridge
  # :nodoc:
  #
  # Turns scp-style `cp` arguments into a send or get job: the last argument is
  # the destination and exactly one side uses `PEER:PATH`.
  module Copy
    extend self

    # A parsed copy: *destination* nil means the receiving side's inbox;
    # *named* means it names the copy itself (one source, no trailing slash),
    # so `cp a.txt :b.txt` copies to b.txt unless b.txt is a directory.
    record Plan, kind : Job::Kind, peer : String, paths : Array(String), destination : String? do
      def named? : Bool
        paths.size == 1 && !!destination.try { |path| !path.ends_with?('/') }
      end
    end

    REMOTE = /\A([a-z0-9][a-z0-9-]{0,62}):(.*)\z/m

    def parse(args : Array(String)) : Plan
      raise UsageError.new("missing argument", "cp") if args.size < 2
      sources = args[0...-1]
      destination = args.last
      if target = remote(destination)
        peer, path = target
        if local = sources.find { |source| remote(source) }
          raise UsageError.new("'#{local}' and '#{destination}' are both remote; one side must be local", "cp")
        end
        Plan.new(Job::Kind::Send, peer, sources, path.presence)
      else
        remotes = sources.map do |source|
          remote(source) || raise UsageError.new("'#{source}' is local and so is '#{destination}'; mark the remote side as PEER:PATH or :PATH", "cp")
        end
        peers = remotes.map(&.[0]).uniq
        raise UsageError.new("all sources must come from one peer (got #{peers.join(", ")})", "cp") if peers.size > 1
        if empty = remotes.find(&.[1].empty?)
          raise UsageError.new("'#{empty[0]}:' needs a path after the colon", "cp")
        end
        Plan.new(Job::Kind::Get, peers.first, remotes.map(&.[1]), destination)
      end
    end

    # Returns {peer, path} when *argument* is `PEER:PATH`, or `:PATH` for the
    # default peer. Paths with a slash before the colon (`./a:b`, `/x:y`) stay
    # local, as with scp.
    def remote(argument : String) : {String, String}?
      return {PeerStore.load.default, argument[1..]} if argument.starts_with?(':')
      match = REMOTE.match(argument) || return
      {match[1], match[2]}
    end
  end
end
