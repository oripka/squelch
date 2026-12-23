# Squelch

You need a Mac with Apple Silicon (M1 or later) and macOS 15 or later.
The guide with pictures: https://ripka.tech/en/squelch#install

## Install (about 5 minutes, not during a call)

1. Open the disk image, drag Squelch into the Applications folder and open it from there. If you open it from somewhere else, it offers to move itself (**Move and Reopen**). Squelch lives in the menu bar, and a Setup window opens the first time. Later you find it in the menu under **Finish setup**.
2. Follow the four steps in the Setup window:
   1. **Install the microphone driver.** Click **Install**, enter your Mac password and choose **Allow Access**. Sound stops for a few seconds.
   2. **Turn on microphone protection.** Click **Turn on**, and choose **Allow** when macOS asks for the microphone.
   3. **Allow Input Monitoring.** Click **Open Settings** and switch Squelch on in the list (if it is missing, add it with **+**). If macOS does not restart Squelch on its own, click **Restart Squelch** back in the Setup window.
   4. **Choose Squelch Mic** as the microphone in the app you call with (Zoom, Teams, Meet or any other), then click **Done**.
3. Optional: **Add camera** in the next step and allow camera access. System Settings opens: scroll down to **Extensions**, click **ⓘ** next to Squelch, switch on **Media Extension**, enter your password and click **Done**. Then choose **Squelch Camera** in the app you call with.
4. Try it: **Test** in the menu compares your typing and camera without and with Squelch.

## Good to know

- In password fields the microphone goes completely silent until you leave them. This is on purpose. Some apps keep password protection on for a long time, for example Terminal with "Secure Keyboard Entry".
- Squelch only protects apps that use Squelch Mic or Squelch Camera.
- Everything Squelch learns stays on your Mac. Test recordings go to a temporary folder that macOS empties.

## Remove it

Settings, Audio Driver, **Uninstall**. If you set up the camera, also choose **Deactivate**. Then quit Squelch and move it to the Trash. What it learned is in `~/Library/Application Support/Squelch`.

## License

MIT, see `License.txt`. The source code is at https://github.com/oripka/squelch
Questions: contact@ripka.tech
