# oci-a1-grabber

Oracle Cloud Always Free `VM.Standard.A1.Flex` (2 OCPU / 12 GB, Tokyo) grab loop.

Free A1 capacity in Tokyo is scarce: the loop tries to launch a 2 OCPU /
12 GB instance every ~90 seconds until Oracle says yes, then optionally
installs a proxy node on it. In our own runs, thousands of attempts over
several weeks have all returned "Out of capacity" — treat this as a lottery
ticket, not a provisioning method.

## What it does

- **Phase 1 — grab:** launch `VM.Standard.A1.Flex` 2 OCPU / 12 GB
  (Ubuntu 24.04 aarch64, 50 GB boot volume, public IPv4) every 90 s until
  it succeeds. `Out of capacity` just means "try again"; HTTP 429 backs
  off 5 minutes.
- **Adopt:** if an instance with the same display name already exists
  (e.g. the loop was killed between launch and bookkeeping), adopt it
  instead of creating a duplicate.
- **Phase 2 — resize (adopted 1/1 only):** an adopted 1 OCPU / 1 GB
  instance is resized to 2 OCPU / 12 GB.
- **Phase 3 — install (best effort):** runs `~/oci-a1-retry/install.sh`
  over SSH if that script exists, and writes `success.json` + `links.txt`.
- **Resume:** `stage.json` records progress, so a restart continues where
  it left off instead of launching a second instance.

## Safety lines (baked into the script)

- Only Always Free shapes are ever used; no paid resource is created.
- Nothing is ever deleted — not even the instance it just created.
- OCI CLI retries are off (`OCI_CLI_MAX_RETRIES=0`); each round makes
  exactly one launch attempt.
- The systemd wrapper idles forever once `success.json` exists, so
  `Restart=always` can never launch a second instance after a grab.

## Requirements

- OCI CLI configured (`~/.oci/config` + API key) in a tenancy with an
  Always Free A1 allowance.
- An SSH key pair; the public key path defaults to `~/.ssh/oracle_jp.pub`.
- A VCN + subnet in the target region (looked up by display name).
- Only `bash`, `oci`, and `python3` (for JSON parsing) are needed.

## Configuration

All settings are environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `INSTANCE_NAME` | `jp-oci-a1` | Display name of the instance to create / adopt |
| `VCN_NAME` | _(required)_ | Display name of the VCN to use |
| `SUBNET_NAME` | _(required)_ | Display name of the subnet to use |
| `NOTIFY_EMAIL` | _(empty)_ | If set, a notification email body is written to `notify-email.txt` on success |
| `PROXY_CONNECT_PY` | _(empty)_ | If set, path to a ProxyCommand helper script (for SSH through an HTTP proxy); `bin/ssh` + `bin/scp` wrappers are generated only then |

## Install

```bash
git clone https://github.com/zjin4251-blip/oci-a1-grabber.git ~/oci-a1-scale
cd ~/oci-a1-scale
# Set VCN_NAME / SUBNET_NAME (and optionally NOTIFY_EMAIL) in the service
# unit or your shell, then:
sudo cp oci-a1-scale.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now oci-a1-scale
tail -f ~/oci-a1-scale/scale.log
```

## Files

- `grab-scale.sh` — the loop (grab + adopt + resize + install)
- `run-scale.sh` — systemd wrapper (idles after success)
- `oci-a1-scale.service` — systemd unit (adapt user / paths to your machine)
- `scale.log`, `stage.json`, `success.json`, `notify-email.txt` — runtime
  state, created locally and never committed (see `.gitignore`)

## License

MIT
