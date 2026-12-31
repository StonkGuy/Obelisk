# ALVR over USB on macOS

The ALVR bridge can reach an Android headset through two ADB TCP forwards.
This path uses the ALVR Android client. It does not require VRmin, Google
Play services, or switching the headset to USB Ethernet.

## Connect

1. Connect one USB headset with a data cable, enable USB debugging and
   authorize this Mac. Check that `adb devices -l` lists it as `device`.
2. Stop any other ALVR server or USB relay using TCP ports 9943 or 9944.
   Run `./scripts/alvr-usb.sh` from the checkout. If ADB is outside your
   PATH, set `ADB` to the executable path. Leave the script running.
3. In Obelisk's VR settings enable **ALVR Bridge**, disable **Auto-Connect
   ALVR Headsets** to prevent Wi-Fi discovery from winning the connection
   race, and enter `127.0.0.1` as **Manual Headset IP**. Restart the VR
   stream so the bridge receives the manual target at startup.
4. Open ALVR on the headset and launch the game in VR. For a first test
   on PICO 4 Ultra, try HEVC at 90 Hz and 30 Mbps.
5. Check that the bridge reports a loopback peer and TCP. Use
   `adb forward --list` and `lsof -nP -iTCP:9943 -iTCP:9944` to verify
   both connections. A LAN peer means traffic still uses the network.

Stop the stream and press Ctrl+C to release the forwards. Rerun the
script after unplugging the cable. To return to Wi-Fi, clear the manual IP,
restore your discovery preference and restart the VR stream.

## Regression checks

- With USB auto-fix enabled, repeat device discovery. A PICO should keep
  its USB functions and ADB transport. Check Quest recovery separately.
- In a moving scene, move the headset and both controllers for at least
  one minute. Confirm video, pose and button updates continue after the
  first frame report. Sleep and wake the headset, then repeat.
- Check Wi-Fi separately with no forwards. A non-loopback connection
  should retain the configured protocol.
- Run `cargo test --locked --manifest-path crates/alvr-bridge/Cargo.toml`
  with the normal ALVR ports free. This crate is outside the root workspace.

## Troubleshooting

If tracking works but VRChat cannot sign in, check its log for DNS errors
and compare the Voile runtime's resolver with the current Mac network.
A resolver supplied by a VPN may stop working after a network change.
Avoid hardcoding a particular network's resolver into the bridge.

For a missing avatar, check the download and unpack timestamps before
clearing caches. For silent audio, check macOS system audio recording
permission and restart the capture process after changing it. Headset
microphone traffic alone does not verify game audio playback.
