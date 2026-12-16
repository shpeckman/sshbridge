require "../spec_helper"

private alias L = SSHBridge::Input::Linux

private def triples(events)
  events.map { |event| {event.type, event.code, event.value} }
end

describe SSHBridge::Input::Evdev do
  it "lists each slot's values, then the current slot, then the single-touch axes" do
    slots = {L::ABS_MT_POSITION_X => [10, 20], L::ABS_MT_POSITION_Y => [30, 40]}
    events = SSHBridge::Input::Evdev.abs_events({L::ABS_X => 5, L::ABS_Y => 6}, slots, 1)
    triples(events).should eq [
      {L::EV_ABS, L::ABS_MT_SLOT, 0},
      {L::EV_ABS, L::ABS_MT_POSITION_X, 10},
      {L::EV_ABS, L::ABS_MT_POSITION_Y, 30},
      {L::EV_ABS, L::ABS_MT_SLOT, 1},
      {L::EV_ABS, L::ABS_MT_POSITION_X, 20},
      {L::EV_ABS, L::ABS_MT_POSITION_Y, 40},
      {L::EV_ABS, L::ABS_MT_SLOT, 1},
      {L::EV_ABS, L::ABS_X, 5},
      {L::EV_ABS, L::ABS_Y, 6},
      {L::EV_SYN, L::SYN_REPORT, 0},
    ]
  end

  it "ends the touches of lifted slots" do
    slots = {L::ABS_MT_POSITION_X => [10, 20]}
    events = SSHBridge::Input::Evdev.abs_events({} of UInt16 => Int32, slots, 0, [1])
    triples(events).should eq [
      {L::EV_ABS, L::ABS_MT_SLOT, 0},
      {L::EV_ABS, L::ABS_MT_POSITION_X, 10},
      {L::EV_ABS, L::ABS_MT_SLOT, 1},
      {L::EV_ABS, L::ABS_MT_POSITION_X, 20},
      {L::EV_ABS, L::ABS_MT_TRACKING_ID, -1},
      {L::EV_ABS, L::ABS_MT_SLOT, 0},
      {L::EV_SYN, L::SYN_REPORT, 0},
    ]
  end

  it "has only the single-touch axes without slots" do
    events = SSHBridge::Input::Evdev.abs_events({L::ABS_X => 5}, {} of UInt16 => Array(Int32), nil)
    triples(events).should eq [{L::EV_ABS, L::ABS_X, 5}, {L::EV_SYN, L::SYN_REPORT, 0}]
  end
end
