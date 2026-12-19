import Testing
@testable import BusTap

struct DaemonTests {
    @Test func argsRoundTrip() {
        let c = DaemonControl.parseArgs("-b 500000 -c 1:250000 -l 3")
        #expect(c[0] == ChannelSetting(bitrate: 500_000))
        #expect(c[1] == ChannelSetting(bitrate: 250_000))
        #expect(c[3] == ChannelSetting(bitrate: 500_000, listenOnly: true))
        #expect(DaemonControl.buildArgs(c) == "-b 500000 -c 1:250000 -l 3")
        #expect(DaemonControl.parseArgs(DaemonControl.buildArgs(c)) == c)
        let all = [0: ChannelSetting(bitrate: 125_000), 1: ChannelSetting(bitrate: 125_000),
                   2: ChannelSetting(bitrate: 125_000), 3: ChannelSetting(bitrate: 1_000_000)]
        #expect(DaemonControl.buildArgs(all) == "-b 125000 -c 3:1000000")
    }

    @Test func parseRunningLog() {
        let out = """
        active=active
        args=-b 500000
        vn1640d: Vector CH2 -> vcan1, 500000 bit/s
        vn1640d: Vector CH3 -> vcan2, 250000 bit/s, listen-only
        """
        let st = DaemonControl.parseState(out)
        #expect(st.active && st.args == "-b 500000")
        #expect(st.running[0] == nil)
        #expect(st.running[1] == ChannelSetting(bitrate: 500_000))
        #expect(st.running[2] == ChannelSetting(bitrate: 250_000, listenOnly: true))
        #expect(DaemonControl.parseState("active=inactive\nargs=-b 500000\n").running.isEmpty)
        let two = DaemonControl.parseState("""
        active=active
        args=-b 500000
        dev=1-1|1071|Vector VN1640A||1-15
        dev=1-2|1300|Vector VN7610|12345|1-16
        vn1640d: opening 1-15:0 (firmware download takes a few seconds)
        vn1640d: Vector CH2 -> vcan1, 500000 bit/s
        """)
        #expect(two.devices.count == 2 && two.openedPort == "1-15")
        #expect(two.bridged?.title == "VN1640A")
        #expect(two.devices[1].title == "VN7610 S/N 12345")
    }
    @Test func liveTwoInterfacesDaemonStopped() {
        let st = DaemonControl.parseState("active=inactive\nargs=-b 500000\ndev=1-1|1071|Vector VN1640A||1-15\ndev=2-1|1212|Vector VN5620||2-2\n")
        #expect(st.devices.count == 2)
        #expect(st.devices.map(\.model) == ["VN1640A", "VN5620"])
        #expect(st.bridged == nil)
    }
    @Test func bridgeStatusFile() {
        let json = #"{"device": "VN1640A", "channels": [{"hw": "CH1", "vcan": "vcan0", "state": "not_detected"}, {"hw": "CH2", "vcan": "vcan1", "state": "active"}]}"#
        let st = DaemonControl.parseState("active=active\nbridge=\(json)\n")
        #expect(st.bridgeState == [0: "not_detected", 1: "active"])
    }
}

struct VN7600StateTests {
    @MainActor @Test func parse() {
        let out = """
        v76active=active
        v76args=-b 500000
        v76dev=1
        v76bridge={"device":"VN7600","usb_vid_pid":"1248:1030","usb_port":null,"serial":null,"daemon":"vn7600d","channels":[{"hw":"CAN1","vcan":"vcan7","bitrate":500000,"listen_only":false,"state":"active"},{"hw":"CAN2","vcan":"vcan8","bitrate":250000,"listen_only":true,"state":"active"},{"hw":"CAN3","vcan":"vcan9","bitrate":500000,"listen_only":false,"state":"not_detected"}]}
        """
        let st = DaemonControl.parseState(out)
        #expect(st.vn7600.allSatisfy { $0.present && $0.serviceActive })
        #expect(st.vn7600[0].running == ChannelSetting(bitrate: 500_000))
        #expect(st.vn7600[1].running == ChannelSetting(bitrate: 250_000, listenOnly: true))
        #expect(st.vn7600[2].running == nil)
        #expect(AppModel.channelName(7) == "7600/1" && AppModel.channelName(9) == "7600/3")
        #expect(AppModel.readOnlyBridge(8, st)?.daemon == "vn7600d")
    }
}
