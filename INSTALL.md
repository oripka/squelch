# Squelch

You need a Mac with Apple Silicon (M1 or later) and macOS 15 or later.
The guide with pictures: https://ripka.tech/en/squelch#install

## Install (about 5 minutes, not during a call)

1. Open the disk image, drag Squelch into the Applications folder and open it from there. If you open it from somewhere else, it offers to move itself. It lives in the menu bar, and a Setup window opens the first time. Later you find it in the menu under **Finish setup**.
2. Allow the microphone when macOS asks. Squelch filters it before your meeting app hears it.
3. Follow the steps in the Setup window:
   1. Install the microphone driver. macOS asks for your password, and sound stops for a few seconds.
   2. Turn on microphone protection.
   3. Switch Squelch on under Input Monitoring in System Settings. If it is not listed, add it with **+**. Restart Squelch if macOS asks for it.
   4. Choose **Squelch Mic** as the microphone in the app you call with (Zoom, Teams, Meet or any other).
4. Optional: add the camera in the last step and allow it. System Settings opens: scroll down to Extensions, click **ⓘ** next to Squelch, switch on **Media Extension**, enter your password and click Done. Then choose **Squelch Camera** in the app you call with.
5. Try it: **Test** in the menu plays your typing without and with Squelch.

## Good to know

- In password fields the microphone goes completely silent until you leave them. This is on purpose. Some apps keep password protection on for a long time, for example Terminal with "Secure Keyboard Entry".
- Squelch only protects apps that use Squelch Mic or Squelch Camera.
- Everything Squelch learns stays on your Mac. Test recordings go to a temporary folder that macOS empties.

## Remove it

Settings, Audio Driver, **Uninstall**. If you set up the camera, also choose **Deactivate**. Then quit Squelch and move it to the Trash. What it learned is in `~/Library/Application Support/Squelch`.

## License

MIT, see `License.txt`. The source code is at https://github.com/oripka/squelch
Questions: contact@ripka.tech
