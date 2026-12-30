LAPTOP TRANSFER, WINDOW VERSION: old Windows laptop -> new Windows laptop

1. Put this whole folder on both laptops (extract the zip; do not run it from inside the zip).
2. NEW laptop: double-click START and say Yes to the administrator prompt. In the window, choose
   New laptop if it asks. It checks this laptop's settings and says how to fix any problem.
   Then choose Get ready. It shows a computer name and a 4-number pairing code.
3. OLD laptop: double-click START, say Yes, look at the same check, choose the new laptop when it appears,
   and type the code.
   It then sends a small test file to be sure the two laptops work together.
4. OLD laptop: open Files, Windows settings and Passwords, tick what you want, and press Start transfer.
5. NEW laptop: when everything has arrived, choose what to put in place and press Finish setup.

START opens two windows. The black one does the work and must stay open. If the other one was closed or
did not open, press O in the black one.

Keep both laptops plugged in, lids open, on the same Wi-Fi or router. If anything is interrupted, run
START on both again: files that already arrived are skipped. It continues a transfer that was begun
with the text version, because both use C:\FromOldLaptop on the new laptop. Do not run both versions
at the same time.

Nothing on the old laptop is changed or deleted, and nothing on the new one is overwritten, except the
Windows settings you choose to apply. Those are backed up first.

BROWSER PASSWORDS: near the end, the old laptop asks you to export them from each browser yourself.
Exported files are readable by anyone who opens them, so both copies are deleted afterwards. If you
save an export anywhere else, delete that copy yourself.

UPDATES: if you downloaded this from the dashboard, the dashboard can send updates to both laptops while
their windows are open. They install only when nothing is being copied, and the pairing is kept. Updates are
signed with a key in dashboard.json, so do not share that file. If a new version does not start, the previous
one (kept in the _previous folder) is put back.

NOT MOVED: programs (you get a page of download links instead), Windows PIN, fingerprint and face
sign-in, passkeys, bookmarks, and files that exist only in the cloud.

To skip the name questions, save a file called laptops.json in this folder on both laptops:
  {"OldName": "OLD-LAPTOP", "NewName": "NEW-LAPTOP"}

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
