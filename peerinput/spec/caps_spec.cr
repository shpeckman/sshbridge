require "./spec_helper"

alias L = PeerInput::Linux

private def caps(codes, abs = {} of UInt16 => Array(Int32), props = [] of UInt16)
  PeerInput::Caps.new("dev", [3_u16, 1_u16, 2_u16, 1_u16], codes, abs, props)
end

describe PeerInput::Caps do
  it "classifies keyboards, pointers and touchpads" do
    caps({L::EV_KEY => (1_u16..60_u16).to_a}).kind.should eq PeerInput::Caps::Kind::Keyboard
    caps({L::EV_KEY => [L::BTN_LEFT], L::EV_REL => [L::REL_X, L::REL_Y]}).kind.should eq PeerInput::Caps::Kind::Pointer
    touchpad = {L::EV_KEY => [L::BTN_LEFT, L::BTN_TOUCH, L::BTN_TOOL_FINGER], L::EV_ABS => [L::ABS_X, L::ABS_Y, L::ABS_MT_SLOT, L::ABS_MT_POSITION_X]}
    caps(touchpad).kind.should eq PeerInput::Caps::Kind::Touchpad
    caps(touchpad, props: [L::INPUT_PROP_DIRECT]).kind.should be_nil
    caps({L::EV_KEY => [116_u16] of UInt16}).kind.should be_nil
  end

  it "round-trips through JSON" do
    original = caps({L::EV_KEY => [30_u16] of UInt16}, {0_u16 => [0, 0, 100, 0, 0, 10]})
    PeerInput::Caps.from_json(original.to_json).should eq original
  end
end
