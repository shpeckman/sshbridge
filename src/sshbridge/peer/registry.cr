module SSHBridge
  # :nodoc:
  #
  # Adds and removes peers together with every trust artifact that belongs to
  # them: peers.json, authorized_keys, known_hosts and the ssh_config.
  module Registry
    extend self

    def add(peer : Peer) : Nil
      store = PeerStore.load
      store.add(peer)
      store.save
      authorize(peer)
      trust(peer)
      SSH.write_config(store.values)
      SSH.include_config
    end

    def remove(name : String) : Peer
      store = PeerStore.load
      peer = store.delete(name) || raise Error.new("'#{name}' is not paired")
      store.save
      revoke(peer.name)
      distrust(peer)
      SSH.write_config(store.values)
      peer
    end

    def authorized_entry(peer : Peer) : String
      %(from="#{from_pattern(peer.address)}",no-agent-forwarding,no-X11-forwarding #{peer.user_key} #{comment(peer.name)})
    end

    # Limits logins to the peer's /24, so a changing DHCP lease keeps working,
    # and to the tailnet range.
    def from_pattern(address : String) : String
      return Tailnet::RANGE if Tailnet.includes?(address)
      octets = address.split('.')
      lan = octets.size == 4 ? "#{octets[0, 3].join('.')}.*" : address
      "#{lan},#{Tailnet::RANGE}"
    end

    # Rewrites the authorized_keys entries of *peers* whose address range
    # changed, e.g. after a peer paired over the tailnet shows up on the LAN.
    # Entries removed by hand stay removed.
    def reauthorize(peers : Enumerable(Peer)) : Nil
      lines = Files.lines(Paths.authorized_keys)
      updated = lines.map do |line|
        peer = peers.find { |candidate| line.ends_with?(" #{comment(candidate.name)}") }
        peer ? authorized_entry(peer) : line
      end
      return if updated == lines
      Files.write_lines(Paths.authorized_keys, updated)
      relabel
    end

    private def comment(name : String) : String
      "sshbridge:#{name}"
    end

    private def authorize(peer : Peer) : Nil
      edit(Paths.authorized_keys) { |lines| without_key(lines, peer.name) << authorized_entry(peer) }
      relabel
    end

    private def revoke(name : String) : Nil
      edit(Paths.authorized_keys) { |lines| without_key(lines, name) }
    end

    private def trust(peer : Peer) : Nil
      edit(Paths.known_hosts) { |lines| without_host(lines, peer) << "#{peer.host_alias} #{peer.host_key}" }
    end

    private def distrust(peer : Peer) : Nil
      edit(Paths.known_hosts) { |lines| without_host(lines, peer) }
    end

    private def without_key(lines : Array(String), name : String) : Array(String)
      lines.reject(&.ends_with?(" #{comment(name)}"))
    end

    private def without_host(lines : Array(String), peer : Peer) : Array(String)
      lines.reject(&.starts_with?("#{peer.host_alias} "))
    end

    private def edit(path : Path, & : Array(String) -> Array(String)) : Nil
      Files.write_lines(path, yield Files.lines(path))
    end

    # sshd under SELinux only reads authorized_keys labelled ssh_home_t.
    private def relabel : Nil
      return unless Process.find_executable("restorecon")
      Process.run("restorecon", ["-R", Paths.ssh_dir.to_s])
    end
  end
end
