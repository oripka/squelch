# Squelch

You need a Mac with Apple Silicon (M1 or later) and macOS 15 or later.
The guide with pictures: https://ripka.tech/en/squelch#install

## Install (about 5 minutes, not during a call)

1. Open the disk image, drag Squelch into the Applications folder and open it from there. If you open it from somewhere else, it offers to move itself. It lives in the menu bar, and the Test window opens by itself while setup is incomplete.
2. Allow the microphone when macOS asks. Squelch filters it before your meeting app hears it.
3. Follow the setup steps at the top of the Test window:
   1. Install the microphone driver. macOS asks for your password, and sound stops for a few seconds.
   2. Turn on microphone protection.
   3. Switch Squelch on under Input Monitoring in System Settings. If it is not listed, add it with **+**. Restart Squelch if macOS asks for it.
   4. Choose **Squelch Mic** as the microphone in Zoom, Teams or Meet.
4. Optional: choose **Set up** next to Squelch Camera in the menu, allow the camera, switch Squelch on in System Settings, General, Login Items & Extensions, Camera Extensions, and choose **Squelch Camera** in your meeting app.

## Good to know

- In password fields the microphone goes completely silent until you leave them. This is on purpose. Some apps keep password protection on for a long time, for example Terminal with "Secure Keyboard Entry".
- Squelch only protects apps that use Squelch Mic or Squelch Camera.
- Everything Squelch learns stays on your Mac. Test recordings save video and sound to your Desktop; delete them when you are done.

## Remove it

Settings, Audio Driver, **Uninstall**. If you set up the camera, also choose **Deactivate**. Then quit Squelch and move it to the Trash. What it learned is in `~/Library/Application Support/Squelch`.

## License

MIT, see `License.txt`. The source code is at https://github.com/oripka/squelch
Questions: contact@ripka.tech
