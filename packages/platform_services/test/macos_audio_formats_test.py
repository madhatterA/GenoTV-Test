"""Run the real native format predicate against CoreAudio SDK structures, no device changes."""
from pathlib import Path
import subprocess
import tempfile

plugin = Path(__file__).parents[1] / "macos/platform_services/Sources/platform_services/PlatformServicesPlugin.swift"
source = plugin.read_text()
start = source.index("  private func audioFormatSupportsBitstream(")
end = source.index("\n  private ", start + 1)
predicate = source[start:end].replace("private func", "func")
for name in ("audioTransportIsDigital", "passthroughFormats"):
    start = source.index(f"  private func {name}(")
    end = source.index("\n  private ", start + 1)
    predicate += "\n" + source[start:end].replace("private func", "func")
checks = r'''
let probe = Probe()
var failures = 0
var count = 0
func check(_ codec: String, _ id: AudioFormatID, _ rate: Double = 48000,
           _ bits: UInt32 = 16, _ channels: UInt32 = 2, _ flags: UInt32 = 0,
           _ digital: Bool = true, _ expected: Bool = true) {
  var format = AudioStreamBasicDescription()
  format.mFormatID = id
  format.mSampleRate = rate
  format.mBitsPerChannel = bits
  format.mChannelsPerFrame = channels
  format.mFormatFlags = flags
  let actual = probe.audioFormatSupportsBitstream(format, codec: codec, digital: digital)
  count += 1
  if actual != expected {
    failures += 1
    print("FAIL \(codec) id=\(id) rate=\(rate) bits=\(bits) channels=\(channels) flags=\(flags) digital=\(digital): \(actual) != \(expected)")
  }
}
for id in [kAudioFormatAC3, kAudioFormat60958AC3] {
  check("ac3", id)
  check("dts", id)
}
for codec in ["ac3", "dts"] {
  check(codec, kAudioFormatLinearPCM)
  check(codec, kAudioFormatLinearPCM, 48000, 16, 2, 0, false, false)
  check(codec, kAudioFormatLinearPCM, 48000, 16, 2, kAudioFormatFlagIsBigEndian, true, false)
  check(codec, kAudioFormatLinearPCM, 48000, 24, 2, 0, true, false)
  check(codec, kAudioFormatLinearPCM, 48000, 16, 6, 0, true, false)
  check(codec, kAudioFormatLinearPCM, 44100, 16, 2, 0, true, false)
  check(codec, kAudioFormatLinearPCM, 192000, 16, 2, 0, true, false)
}
check("eac3", kAudioFormatLinearPCM, 192000)
check("eac3", kAudioFormatLinearPCM, 48000, 16, 2, 0, true, false)
check("eac3", kAudioFormatLinearPCM, 192000, 16, 2, 0, false, false)
check("eac3", kAudioFormatEnhancedAC3, 192000, 16, 2, 0, true, false)
for codec in ["truehd", "dts-hd", "eac3-joc", "unknown"] {
  check(codec, kAudioFormatLinearPCM, 192000, 16, 2, 0, true, false)
}
// Kodi 1.5.8 device gate. Built-in output is never offered; digital devices list what their physical formats carry.
func gate(_ transport: UInt32, _ name: String, _ formats: [AudioStreamBasicDescription], _ expected: [String]) {
  let actual = probe.passthroughFormats(transport: transport, name: name, formats: formats)
  count += 1
  if actual != expected {
    failures += 1
    print("FAIL gate \(name) transport=\(transport): \(actual) != \(expected)")
  }
}
func pcm(_ rate: Double, _ channels: UInt32 = 2, _ bits: UInt32 = 16) -> AudioStreamBasicDescription {
  var f = AudioStreamBasicDescription()
  f.mFormatID = kAudioFormatLinearPCM; f.mSampleRate = rate
  f.mBitsPerChannel = bits; f.mChannelsPerFrame = channels
  return f
}
var ac3 = AudioStreamBasicDescription(); ac3.mFormatID = kAudioFormat60958AC3
gate(kAudioDeviceTransportTypeBuiltIn, "MacBook Pro Speakers", [pcm(44100), pcm(48000, 2, 32)], [])
gate(kAudioDeviceTransportTypeBuiltIn, "External Headphones", [pcm(48000)], [])
gate(kAudioDeviceTransportTypeBluetooth, "AirPods", [pcm(48000)], [])
gate(kAudioDeviceTransportTypeHDMI, "LG TV (HDMI)", [pcm(48000, 8), pcm(48000)], ["ac3", "dts"])
gate(kAudioDeviceTransportTypeHDMI, "Receiver", [pcm(48000), pcm(192000)], ["ac3", "dts", "eac3"])
gate(kAudioDeviceTransportTypeDisplayPort, "DP Display", [ac3], ["ac3", "dts"])
gate(kAudioDeviceTransportTypeBuiltIn, "Optical Digital Out", [pcm(48000)], ["ac3", "dts"])
gate(kAudioDeviceTransportTypeUSB, "USB DAC", [pcm(44100), pcm(96000)], [])
gate(kAudioDeviceTransportTypeUnknown, "HDMI Monitor", [ac3], ["ac3", "dts"])
gate(kAudioDeviceTransportTypeHDMI, "No formats", [], [])
print("CoreAudio format checks: \(count), failures: \(failures), skipped: 0")
exit(failures == 0 ? 0 : 1)
'''
with tempfile.TemporaryDirectory(prefix="native-audio-") as directory:
    swift = Path(directory) / "main.swift"
    swift.write_text("import CoreAudio\nimport Foundation\nclass Probe {\n" + predicate + "\n}\n" + checks)
    executable = Path(directory) / "checks"
    subprocess.run(["xcrun", "swiftc", str(swift), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
