# Laptop transfer

Moves files, settings and an app list from an old Windows laptop to a new one over your own network. An optional live dashboard runs on macOS, Windows or Linux. There is no cloud service, and nothing to install on the laptops.

![Dashboard showing a simulated transfer](docs/dashboard.png)

## Try the dashboard

You need Python 3.8 or later. The demo simulates both laptops, so you can press Start, Pause, Resume and Stop.

| System | Command |
|---|---|
| macOS or Linux | `./open-dashboard.sh --demo` |
| Windows | `"Open Dashboard.bat" --demo` |

## Move to a new laptop

Both laptops need Windows 10 or 11, an administrator account, and the same network as the dashboard computer.

1. Start the dashboard: double-click `Open Dashboard.command` (macOS) or `Open Dashboard.bat` (Windows), or run `./open-dashboard.sh` (Linux).
2. On both laptops, open the address it shows **with `/window` added to the end**, then extract the zip that downloads.
3. On the **new** laptop, double-click `START` and choose **Get ready**. It shows its name and a 4-number pairing code.
4. On the **old** laptop, double-click `START`. It finds the new laptop by itself; type the code.
5. On the old laptop, tick the files, Windows settings and passwords to move, then press **Start transfer**.
6. When everything has arrived, choose what to put in place on the new laptop and press **Finish setup**.

To go without the dashboard, copy the `LaptopTransferWindow` folder to both laptops and begin at step 3. [Its instructions](LaptopTransferWindow/README.txt) cover settings, passwords and what is not copied.

### Two versions

| Folder | Download address | What it is |
|---|---|---|
| `LaptopTransferWindow` | `<address>/window` | A window with choices, checks of both laptops, and updates sent from the dashboard |
| `LaptopTransfer` | `<address>` | The original text version, started from the dashboard |

Use the same version on both laptops.

## What the window version adds

- **Checks before you start.** Each laptop looks at its network, sharing, sign-in and power settings and says how to fix a problem. Then a small test file is sent between them.
- **Choices.** Pick folders, Windows settings and passwords separately.
- **Updates.** The dashboard can send a newer version to both laptops while they are connected. Updates are signed and never installed during a copy.

Both versions also have:

- **Automatic finding.** The old laptop finds the new one on the local network, and again if its address changes. Only the name and version are announced, never the pairing code.
- **Short pairing code.** You type 4 numbers. They only unlock the handover of a long random password, using a password-authenticated key exchange (the SPAKE2 design). The code changes after 3 wrong tries, and pairing stops after 15.
- **Clear counts.** For each folder: files found, already copied, left to copy, and only in the cloud.
- **Slow connection help.** The measured speed gives an expected time, with a warning if it is slow. Fewer files are then sent at once, and files over 64 MB can resume if that mode is fast enough on your connection.
- **Background reports.** A busy network does not hold up the copy or the dashboard's buttons.

## Test a direct connection (experimental)

`direct-test/DirectNetworkTest.cmd` compares the speed of your home network with a direct Wi-Fi link between the laptops. Run it on the new laptop. It has not been tried on real laptops yet.

## How it works

- The new laptop opens a temporary encrypted share, with its own account and a firewall rule limited to the local network. All three are removed at the end.
- The old laptop sends files with Windows' own `robocopy`, checks them, and retries what is missing. Nothing on it is changed or deleted.
- Existing files on the new laptop are never overwritten. Clashing versions are kept apart for you to review.
- The laptops report progress to the dashboard and collect commands from it. If the dashboard goes away, the copy carries on.
- Browser passwords use the browser's own export and import. The kit does not extract them.

## Security

The dashboard and its controls open only on the computer running it. Laptops need a download code and a token. Progress reports contain folder names, sizes, laptop specs and error messages, and travel over plain HTTP, so use a network you trust. The 4-number pairing is this project's own implementation and has not been independently reviewed. More in the [dashboard notes](dashboard/README.md).

## Tests

```
python3 -m unittest discover tests
```

The dashboard tests use only the standard library. They have been run on macOS, but not yet on Windows or Linux.

The laptop kits are tested mainly with simulated Windows commands. The window version has also been used between two Windows 11 laptops for pairing, checks, folder counts and copying with live progress. Not yet confirmed on real Windows: automatic finding, the 4-number pairing, pausing, installing an update, the slow connection changes, and resuming large files. Try a small folder first, and check your files before you erase anything.
