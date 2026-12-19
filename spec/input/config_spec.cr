require "../spec_helper"

describe SSHBridge::Input::Config do
  it "is off without an input section and defaults with an empty one" do
    SSHBridge::Config.from_yaml("name: alpha").input.should be_nil
    config = SSHBridge::Config.from_yaml("input: {}").input.not_nil!
    config.hotkey.should eq "ctrl+alt+space"
    config.targets.should be_nil
    config.devices.should be_empty
    config.ignore.should eq ["poltergeist"]
    config.scale.should be_empty
  end

  it "reads hotkey, targets, devices and scale" do
    config = SSHBridge::Config.from_yaml("input:\n  hotkey: super+f12\n  targets: [nas]\n  devices: [Touchpad]\n  scale: {nas: 1.5, mainframe: 2}\n").input.not_nil!
    config.hotkey.should eq "super+f12"
    config.targets.should eq ["nas"]
    config.devices.should eq ["Touchpad"]
    config.scale.should eq({"nas" => 1.5, "mainframe" => 2.0})
  end

  it "shares every device but the ignored ones" do
    config = SSHBridge::Config.from_yaml("input: {}").input.not_nil!
    config.shares?("AT Translated Set 2 keyboard").should be_true
    config.shares?("poltergeist keyboard 4711").should be_false

    config = SSHBridge::Config.from_yaml("input: {devices: [touchpad, Mouse], ignore: [gaming]}").input.not_nil!
    config.shares?("ELAN Touchpad").should be_true
    config.shares?("AT Translated Set 2 keyboard").should be_false
    config.shares?("USB GAMING MOUSE").should be_false
    config.shares?("poltergeist touchpad 1").should be_true

    SSHBridge::Config.from_yaml("input: {ignore: []}").input.not_nil!.shares?("poltergeist mouse 1").should be_true
  end

  it "rejects invalid settings" do
    expect_raises(SSHBridge::Error, "config: input: hotkey 'space': needs at least one modifier") do
      SSHBridge::Config.from_yaml("input: {hotkey: space}")
    end
    expect_raises(SSHBridge::Error, "config: input: targets: 'local' is implied; list peers only") do
      SSHBridge::Config.from_yaml("input: {targets: [local]}")
    end
    expect_raises(SSHBridge::Error, "config: input: scale: mainframe: must be greater than 0") do
      SSHBridge::Config.from_yaml("input: {scale: {mainframe: 0}}")
    end
  end
end
