LAPTOP TRANSFER: old Windows laptop -> new Windows laptop

1. Put this whole folder on both laptops (extract the zip; do not run it from inside the zip).
2. NEW laptop: double-click START, say Yes to the administrator prompt, and type new.
   It shows its computer name and a 4-number pairing code. Leave that window open.
3. OLD laptop: double-click START, say Yes, and type old. Enter the name and code from the new
   laptop, choose any extra folders, and start.
4. When the old laptop says DONE, answer the prompt on the NEW laptop to move files into place.

To skip the name questions, save a file called laptops.json in this folder on both laptops:
  {"OldName": "OLD-LAPTOP", "NewName": "NEW-LAPTOP"}

Keep both plugged in, lids open, on the same Wi-Fi or router. An Ethernet cable is much faster.
If anything is interrupted, run START on both again. It resumes and skips what is already copied.

COPIED: everything in your user folder (Desktop, Documents, Pictures, Music, Videos, Downloads,
and other folders), locally stored OneDrive files, plus extra folders and drives you say yes to.

NOT COPIED:
- Programs. A page of download links is put on the new laptop's Desktop instead.
- Browser passwords, bookmarks and profiles: see PASSWORDS below.
- Settings of most apps. Only the ones listed under SETTINGS below are moved.
- Files that exist only in the cloud. Signing in to OneDrive on the new laptop brings them back.
- Other people's Windows accounts on the old laptop.

Nothing on the old laptop is changed or deleted, and nothing on the new one is overwritten.

IF IT WILL NOT CONNECT: turn off VPNs and check that third-party antivirus (McAfee, Norton) is not
blocking file sharing. If START will not run at all, check whether Windows is in S mode
(Settings > System > Activation); S mode blocks scripts.

APP LIST ONLY (no files copied): run APPS instead of START, new laptop first, then the old one.
It uses its own pairing code. Let any running file transfer finish first.

SETTINGS ONLY (no files copied): run SETTINGS on both, new laptop first, then the old one.
START also offers this. It moves:
- Windows: mouse, cursors, keyboard, accessibility, region formats, File Explorer and taskbar
  options, light/dark mode, accent color and wallpaper. The new laptop's settings are backed up first.
- App preferences: Outlook signatures, Office dictionaries and templates, VS Code, Notepad++,
  Windows Terminal. Anything already on the new laptop is kept.
- Saved Wi-Fi networks and their passwords. The readable copies are deleted once they are added.
Not moved: display, power, printer, default-app and driver settings, which depend on the hardware.
For more, on the old laptop open Settings > Accounts > Windows backup and turn on "Remember my
preferences". Signing in with the same Microsoft account brings those to the new laptop.

PASSWORDS
- Easiest: in Edge, Chrome or Firefox on the old laptop, sign in and turn on sync, including
  passwords. Then sign in to the same browser on the new laptop.
- Without sync: run SETTINGS. It walks you through the browser's own export on the old laptop,
  sends the file over the encrypted connection, and walks you through importing it on the new one.
  Exported files are readable by anyone who opens them, so both copies are deleted afterwards.
  If you save an export anywhere else, delete that copy yourself.
- Other Windows passwords: on the old laptop run credwiz (Win+R), choose Back up, then run credwiz
  on the new laptop and choose Restore.
- Passkeys and authenticator apps do not move. Set those up again before erasing the old laptop.

DASHBOARD (optional): on a Mac, Windows or Linux computer, start the dashboard. It shows an address;
open that on both laptops to download this kit already linked to it. It shows progress, transfer rate,
start and stop times and laptop specs, and has Start, Pause, Resume and Stop. It only receives folder
names, sizes, specs and error messages, never your files, pairing codes or passwords. If it goes
offline the copy carries on. On the old laptop, P pauses, R resumes and Q stops. Pausing in the
middle of a very large file sends that one file again from its start.

SPEED: a small test file is sent first, and you see how long the transfer should take. On a slow connection
fewer files are sent at once, and large files can carry on where they stopped if the connection allows it.
A network cable from each laptop to the router is fastest, then the router's 5 GHz Wi-Fi.

FINDING EACH OTHER: while the new laptop shows a pairing code, the old laptop finds it by itself, so you only
type the code. The two must be on the same network, not a guest network. The new laptop answers with its
computer name and version, never the code, through a temporary firewall rule (UDP 8790, local network only)
that is removed at the end. If it is not found, type its name or IP address as before.

PAIRING CODE: the code is 4 numbers. It is not the password of the shared folder. That is long and random, and
the laptops hand it over in a way that lets nobody work out the code or the password by listening in. After 3
wrong codes the new laptop shows a new one, and after 15 it stops pairing until you run START there again.
Both laptops need this same version of the program.
