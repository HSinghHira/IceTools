# IceTools

Eight self-hosted tools behind **one login**, in **one container**, over
**HTTPS with no domain needed**:

| Tool | What it's for | Where |
|---|---|---|
| [IT-Tools](https://github.com/CorentinTh/it-tools) | Developer helpers: hashes, UUIDs, JSON, JWT, cron, network | `/it-tools/` |
| [xtools](https://github.com/chenguangming/x-tools) | Everyday and developer tools, image cropping, ID photos | `/x-tools/` |
| [CyberChef](https://github.com/gchq/CyberChef) | Encode, decode, encrypt and analyse data | `/cyberchef/` |
| [BentoPDF](https://github.com/alam00000/bentopdf) | PDF toolkit that runs in your browser | `/bentopdf/` |
| [ConvertX](https://github.com/C4illin/ConvertX) | Server-side converter for 1000+ formats | `/convertx/` |
| [Stirling-PDF](https://github.com/Stirling-Tools/Stirling-PDF) | Edit, merge, split, convert, sign and OCR PDFs | `/stirling-pdf/` |
| [OmniTools](https://github.com/iib0011/omni-tools) | Quick tools for images, PDFs, video, text and numbers | own port (8444) |
| [VERT](https://github.com/VERT-sh/VERT) + [vertd](https://github.com/VERT-sh/vertd) | File converter; video converts on your server | own port (8445) |

OmniTools and VERT only work at the root of a site, so they get their own
port. The login still covers them: browsers share the session cookie across
ports on the same host.

## Quick start

```yaml
services:
  icetools:
    image: ghcr.io/hsinghhira/icetools:latest
    container_name: icetools
    restart: unless-stopped
    privileged: true            # the server tools run in their own filesystems (chroot)
    ports:
      - "7035:8443"             # dashboard + tools on paths (HTTPS)
      - "7036:8444"             # OmniTools (HTTPS)
      - "7037:8445"             # VERT (HTTPS)
    environment:
      - TZ=Europe/London
      - ICETOOLS_ADDRESS=192.168.1.20   # the IP or name you type (for the certificate)
      - ICETOOLS_PORT=7035      # the published ports, so links and the login
      - OMNITOOLS_PORT=7036     # redirect from OmniTools and VERT point at
      - VERT_PORT=7037          # the right place
    volumes:
      - ./data:/data
```

Open `https://<server>:7035` (plain `http://` is redirected). Your browser
warns about the certificate the first time; see [HTTPS](#https) to make that
go away for good. **The first visit asks you to create the account**; after
that there is only a login page, with no sign-up. The logs print a
CREDENTIALS box with the address and the user name.

First start takes a minute; Stirling-PDF takes 1-3 minutes more before its
page answers.

## Settings

| Variable | Default | What it does |
|---|---|---|
| `ICETOOLS_ADDRESS` | (none) | The IP or host name you type, like `192.168.1.20`. Browsers send no name when you open a site by IP, so IceTools needs this to make a certificate that matches. Names (`zimaos.local`) work without it. |
| `ICETOOLS_HTTPS` | `true` | `false` serves plain http on all three ports instead (for use behind your own reverse proxy). |
| `DISABLED_TOOLS` | (none) | Comma-separated tools to turn off: `it-tools, x-tools, cyberchef, omnitools, vert, convertx, bentopdf, stirling-pdf`. A turned-off server tool (ConvertX, Stirling-PDF, vertd) doesn't start, which saves memory; its card leaves the dashboard. |
| `ICETOOLS_PORT` / `OMNITOOLS_PORT` / `VERT_PORT` | `7035` / `7036` / `7037` | The ports you published, used for links and the login redirect. |
| `OMNITOOLS_URL` / `VERT_URL` | (none) | Full addresses for those two when they sit behind a reverse proxy, like `https://vert.example.com`. |
| `SESSION_DAYS` | `30` | How long a login lasts. |
| `ICETOOLS_RESET_ADMIN` | (none) | Set to `true` and restart to delete the account and get the setup page back (forgotten password). Remove it afterwards. Tool data is kept. |
| `TZ` | `UTC` | Time zone. |

Passed through to the tools:

- **ConvertX:** `AUTO_DELETE_EVERY_N_HOURS`, `FFMPEG_ARGS`, `FFMPEG_OUTPUT_ARGS`, `HIDE_HISTORY`, `LANGUAGE`, `MAX_CONVERT_PROCESS`, `TIMEZONE`
- **Stirling-PDF:** `LANGS`, `SYSTEM_DEFAULTLOCALE`, `SYSTEM_MAXFILESIZE`, `UI_APPNAME`, `UI_HOMEDESCRIPTION`, `JAVA_CUSTOM_OPTS`, `INSTALL_BOOK_AND_ADVANCED_HTML_OPS`
- **vertd:** `VERTD_FORCE_GPU` (`intel`, `amd`, `nvidia`, `cpu`), `VERTD_VAAPI_DEVICE_PATH`, `MAX_UPLOAD_BYTES`

ConvertX's and Stirling-PDF's own logins are switched off: IceTools' login
protects them.

### GPU for video

vertd converts video on the CPU unless you pass in an Intel or AMD GPU:

```yaml
    devices:
      - /dev/dri:/dev/dri
```

## Data

Everything is in `/data`:

- `gateway/`: the account (`admin.json`, bcrypt hash) and the session key
- `caddy/`: IceTools' local certificate authority and certificates. **Keep it
  private**: devices that trust IceTools trust what this key signs
- `convertx/`: ConvertX's database and converted files
- `stirling-pdf/`: Stirling-PDF's `configs`, `customFiles`, `logs`, `pipeline`
- `state/secrets.env`: secrets made on first start

## HTTPS

Many browser features only work on `https://` (or `localhost`): the camera
and microphone, the clipboard, offline apps (service workers), WebCrypto and
fast multi-threaded WebAssembly, which several of these tools use. So IceTools
serves every port over HTTPS out of the box, without a domain:

- [Caddy](https://caddyserver.com) runs its own small certificate authority
  inside the container (`/data/caddy`) and makes a certificate for whatever
  IP or name you open IceTools by. Opened by IP, it uses `ICETOOLS_ADDRESS`.
- `http://` on the same ports is redirected to `https://`.
- Browsers don't know this authority yet, so they warn. Open
  `https://<server>:7035/trust`, download the certificate and trust it once
  on each device (steps for Windows, Mac, iPhone, Android and Firefox are on
  that page). The root lasts 10 years.

Only trust it on devices you own: a device that trusts it trusts anything
signed with the key in `/data/caddy`.

Already have a reverse proxy with a real domain? Set `ICETOOLS_HTTPS=false`
and point your proxy at the three ports (and set `OMNITOOLS_URL` and
`VERT_URL`).

## Resources

- Image: roughly 6-8 GB unpacked (Stirling-PDF and ConvertX each carry
  LibreOffice; vertd and ConvertX carry FFmpeg).
- Memory: about 1-1.5 GB with everything on, mostly Stirling-PDF's Java.
  `DISABLED_TOOLS=stirling-pdf,convertx` brings it down to well under 200 MB.

## How it works

```
browser ─▶ Caddy :8443/:8444/:8445 (HTTPS, local CA) ─▶ nginx 127.0.0.1:8080/:8081/:8082

nginx :8080 ──auth_request──▶ gateway (Go, 127.0.0.1:9000)
             │  /                 ─▶ gateway: login, setup, dashboard
             │  /it-tools/ /x-tools/ /cyberchef/ /bentopdf/  ─▶ static files
             │  /convertx/        ─▶ ConvertX     127.0.0.1:3000  (chroot)
             │  /stirling-pdf/    ─▶ Stirling-PDF 127.0.0.1:8090  (chroot)
nginx :8081                       ─▶ OmniTools static files
nginx :8082                       ─▶ VERT static files, /vertd/ ─▶ vertd 127.0.0.1:24153 (chroot)
```

- Static tools are copied from their images or rebuilt from pinned releases
  with their sub-path (IT-Tools, xtools, BentoPDF use `BASE_URL`; VERT is
  built from a pinned commit with its vertd address set to `/vertd` on its
  own origin).
- ConvertX, Stirling-PDF and vertd run inside their own upstream image's
  filesystem (chroot) under supervisord, started with their image's own
  entrypoint and environment.
- The gateway is a small Go program: one account (bcrypt), signed session
  cookies (a new password signs every device out), 10 wrong passwords per
  address per 15 minutes.

## Versions

| Part | Version |
|---|---|
| ConvertX | v0.20.0 |
| Stirling-PDF | 3.5.0 |
| vertd | sha-9bf1ea2 |
| VERT | commit 5f014fb |
| CyberChef | 11.6.0 |
| OmniTools | 0.7.0 |
| IT-Tools | v2024.10.22-7ca5933 |
| xtools | v1.0.3 |
| BentoPDF | v2.8.12 |
| Caddy | 2.11.9 |

To update one, change its tag or ref in the `Dockerfile`, bump `VERSION`,
and push. CI builds amd64 and arm64, runs `scripts/smoke.sh` (every tool,
through the login), and only then tags the image.

## Licences

IceTools' own code (the gateway, scripts and config) is MIT. Each bundled
tool keeps its own licence: IT-Tools and xtools GPL-3.0, CyberChef
Apache-2.0, OmniTools MIT, VERT AGPL-3.0, vertd GPL-3.0, ConvertX AGPL-3.0,
BentoPDF AGPL-3.0, Stirling-PDF MIT (core). Their sources are linked above
and on the dashboard. `run-svc` and `lib.sh` come from
[IceStore](https://github.com/HSinghHira/IceStore).
