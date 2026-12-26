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
2. Open the address it shows on both laptops, then extract the zip that downloads.
3. On the **new** laptop, double-click `START` and type `new`. It shows its name and a pairing code.
4. On the **old** laptop, double-click `START`, type `old`, and enter that name and code.
5. Press **Start** on the dashboard.
6. When the old laptop is done, answer the prompt on the new one to move the files into place.

To go without the dashboard, copy the `LaptopTransfer` folder to both laptops and begin at step 3. [The kit's instructions](LaptopTransfer/README.txt) cover settings, passwords and what is not copied.

## How it works

- The new laptop opens a temporary encrypted share, with its own account and a firewall rule limited to the local network. All three are removed at the end.
- The old laptop sends files with Windows' own `robocopy`, checks them, and retries what is missing. Nothing on it is changed or deleted.
- Existing files on the new laptop are never overwritten. Clashing versions are kept apart for you to review.
- The laptops report progress to the dashboard and collect commands from it. If the dashboard goes away, the copy carries on.
- Browser passwords use the browser's own export and import. The kit does not extract them.

## Security

The dashboard and its controls open only on the computer running it. Laptops need a download code and a token. Progress reports contain folder names, sizes, laptop specs and error messages, and travel over plain HTTP, so use a network you trust. More in the [dashboard notes](dashboard/README.md).

## Tests

```
python3 -m unittest discover tests
```

The dashboard tests use only the standard library. They have been run on macOS, but not yet on Windows or Linux. The laptop kit was tested with simulated Windows commands; its live progress and pausing have not yet been confirmed with the real `robocopy`. Try a small folder first, and check your files before you erase anything.
