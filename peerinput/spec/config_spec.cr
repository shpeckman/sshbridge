require "./spec_helper"

describe PeerInput::Config do
  it "defaults without a file and cycles through all sshbridge peers" do
    SpecEnv.with_temp_home do |home|
      SpecEnv.write(home / ".config/sshbridge/peers.json", %([{"name":"mainframe"},{"name":"nas"}]))
      config = PeerInput::Config.load
      config.hotkey.should eq "ctrl+alt+space"
      config.devices.should be_empty
      config.target_names.should eq ["mainframe", "nas"]
    end
  end

  it "reads hotkey, targets and devices" do
    SpecEnv.with_temp_home do |home|
      SpecEnv.write(home / ".config/peerinput/config.yml", "hotkey: super+f12\ntargets: [nas]\ndevices: [Touchpad]\n")
      config = PeerInput::Config.load
      config.hotkey.should eq "super+f12"
      config.target_names.should eq ["nas"]
      config.devices.should eq ["Touchpad"]
    end
  end

  it "names the file in errors" do
    SpecEnv.with_temp_home do |home|
      SpecEnv.write(home / ".config/peerinput/config.yml", "hotkey: space\n")
      expect_raises(PeerInput::Error, /config\.yml: hotkey 'space': needs at least one modifier/) { PeerInput::Config.load }
      SpecEnv.write(home / ".config/peerinput/config.yml", "targets: [local]\n")
      expect_raises(PeerInput::Error, /targets: 'local' is implied/) { PeerInput::Config.load }
      SpecEnv.write(home / ".config/peerinput/config.yml", "hotkey: [\n")
      expect_raises(PeerInput::Error, /config\.yml/) { PeerInput::Config.load }
    end
  end
end
