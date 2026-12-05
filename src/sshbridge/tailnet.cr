module SSHBridge
  # :nodoc:
  #
  # Tailscale (or any 100.64.0.0/10 overlay) support: the route used when a
  # peer is not on the LAN.
  module Tailnet
    extend self

    # CGNAT range Tailscale assigns addresses from, in sshd `from=` syntax.
    RANGE = "100.64.0.0/10"

    def includes?(address : String) : Bool
      return false unless Socket::IPAddress.valid_v4?(address)
      octets = address.split('.')
      octets[0] == "100" && octets[1].to_i.in?(64..127)
    end

    # Returns this machine's tailnet IPv4 address, or nil without Tailscale.
    def address : String?
      output = IO::Memory.new
      status = Process.run("tailscale", %w(ip -4), output: output, error: Process::Redirect::Close)
      return unless status.success?
      address = output.to_s.lines.first?.try(&.strip)
      address if address && includes?(address)
    rescue File::NotFoundError | IO::Error
      nil
    end
  end
end
