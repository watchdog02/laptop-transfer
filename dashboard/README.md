# Transfer dashboard

Runs on macOS, Windows and Linux with Python 3.8 or later. Start it with the launcher for your system in the folder above, or run `python3 dashboard/dashboard.py` (Windows: `py -3 dashboard\dashboard.py`). Add `--demo` for a simulated transfer.

- `127.0.0.1:8787`: the dashboard and its controls. Reachable from this computer only.
- `<this computer's address>:8788`: used by the laptops. The kit download needs the code in the address, and reports need the token inside the kit. Traffic is plain HTTP, so use it on a network you trust.

Options: `--port`, `--laptop-port`, `--bind <address>`, `--data <folder>`, `--no-open`.

## If the laptops cannot reach it

- **Windows:** when the firewall asks about Python, allow it on private networks.
- **macOS:** if asked, allow incoming connections.
- **Linux:** open the port if you use a firewall, for example `sudo ufw allow 8788/tcp`. Remove it afterwards with `sudo ufw delete allow 8788/tcp`.
- Use the same network for all three computers, not a guest network, and turn VPNs off.
- If the address shown belongs to the wrong network card, pass the right one with `--bind`.

## Sleep

The dashboard keeps its computer from idling to sleep on macOS, Windows, and Linux with systemd. Closing a laptop's lid can still put it to sleep.

## Logs

Each transfer gets a folder in `dashboard/data/history/`:

| File | Contents |
|---|---|
| `samples.csv` | About every 2 seconds: time, state, folder, bytes and GB copied, files, rate in MB/s |
| `events.csv` | Status changes, folders, and buttons pressed |
| `summary.json` | Start and stop time, totals, average and peak rate, copying and paused time, laptop specs |

Sizes use 1 GB = 1024 MB, the same as Windows. The live rate is read from the old laptop's network card, so it includes other traffic it sends.

`dashboard/data/config.json` holds the token. Delete it to issue a new one; laptops then need a fresh download.
