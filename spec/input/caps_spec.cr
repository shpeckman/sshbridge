require "../spec_helper"

alias L = SSHBridge::Input::Linux

private def caps(codes, abs = {} of UInt16 => Array(Int32), props = [] of UInt16)
  SSHBridge::Input::Caps.new("dev", [3_u16, 1_u16, 2_u16, 1_u16], codes, abs, props)
end

describe SSHBridge::Input::Caps do
  it "classifies keyboards, pointers and touchpads" do
    caps({L::EV_KEY => (1_u16..60_u16).to_a}).kind.should eq SSHBridge::Input::Caps::Kind::Keyboard
    caps({L::EV_KEY => [L::BTN_LEFT], L::EV_REL => [L::REL_X, L::REL_Y]}).kind.should eq SSHBridge::Input::Caps::Kind::Pointer
    touchpad = {L::EV_KEY => [L::BTN_LEFT, L::BTN_TOUCH, L::BTN_TOOL_FINGER], L::EV_ABS => [L::ABS_X, L::ABS_Y, L::ABS_MT_SLOT, L::ABS_MT_POSITION_X]}
    caps(touchpad).kind.should eq SSHBridge::Input::Caps::Kind::Touchpad
    caps(touchpad, props: [L::INPUT_PROP_DIRECT]).kind.should be_nil
    caps({L::EV_KEY => [116_u16] of UInt16}).kind.should be_nil
  end

  it "round-trips through JSON" do
    original = caps({L::EV_KEY => [30_u16] of UInt16}, {0_u16 => [0, 0, 100, 0, 0, 10]})
    SSHBridge::Input::Caps.from_json(original.to_json).should eq original
  end

  it "divides touchpad resolution by the scale factor" do
    touchpad = {L::EV_KEY => [L::BTN_LEFT, L::BTN_TOUCH, L::BTN_TOOL_FINGER], L::EV_ABS => [L::ABS_X, L::ABS_Y, L::ABS_MT_SLOT, L::ABS_MT_POSITION_X]}
    abs = {L::ABS_X => [0, 0, 3000, 0, 0, 32], L::ABS_MT_SLOT => [0, 0, 4, 0, 0, 0]}
    scaled = caps(touchpad, abs).scaled(4.0 / 3)
    scaled.abs[L::ABS_X].should eq [0, 0, 3000, 0, 0, 24]
    scaled.abs[L::ABS_MT_SLOT].should eq [0, 0, 4, 0, 0, 0]
    caps(touchpad, abs).scaled(100.0).abs[L::ABS_X][5].should eq 1
    keyboard = caps({L::EV_KEY => (1_u16..60_u16).to_a})
    keyboard.scaled(2.0).should eq keyboard
  end
end
