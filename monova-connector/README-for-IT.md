# MONOVA DDR export: setup guide for IT

## What it does
`monova_export.py` runs on a server inside the company network. Once a day it reads the approved daily drilling reports (DDRs) from the MONOVA API for the listed wells, then writes one CSV file per run. The file holds the time log (time code, hours, productive or NPT) and the consumption (item, volume, unit) for each well and day.

The drilling engineer loads that file into the Drilling Cost Control app (on its "MONOVA link" tab). The app prices the time and consumption at the contract rates.

The script only **reads** from MONOVA. It opens no inbound ports and sends nothing outside the network.

## What IT needs to provide
1. **A host machine:** a Windows or Linux server, or a VM, that can reach the MONOVA API. It needs Python 3.9 or later, and the script uses the standard library only, so there is nothing else to install. A small VM is enough.
2. **A read-only MONOVA API account:** a service account limited to reading DDR, time-log and consumption data for the drilling wells.
3. **The API details:** the base URL, the DDR endpoint, and the sign-in type (bearer token, API key header, or basic). Also an example response or the OpenAPI/Swagger file, so the field names in `monova_config.json` can be set.
4. **A shared output folder** that the drilling cost team can read, for example `\\fileserver\drilling\monova-export`.
5. **A daily schedule** with Windows Task Scheduler or cron, for example 07:00 local time, after the morning DDR is approved.
6. **A data approval:** when the engineer loads the CSV into the app, the DDR time and consumption data is stored in the Claude-hosted app. Please confirm this is allowed under the company's data policy. If it isn't, the app can be hosted internally instead (see "Later" below).

## Setup steps
1. Copy `monova_export.py` and `monova_config.json` to a folder on the host, for example `D:\monova-export\` or `/opt/monova-export/`.
2. Edit `monova_config.json`:
   - `base_url`, `endpoint`: the endpoint can use `{well}`, `{from}` and `{to}` (dates as YYYY-MM-DD).
   - `auth.type`: one of `bearer`, `apikey` (set `auth.header`), `basic` or `none`.
   - `wells`: the well names as MONOVA spells them.
   - `output_dir`: the shared folder.
   - `ca_bundle`: the company root CA file, if the API uses an internal certificate. Keep `verify_tls` set to `true`.
   - `proxy`: only if the host must use a proxy to reach MONOVA.
   - `response`: the field names in MONOVA's JSON. These are dotted paths, for example `data.reports`. If MONOVA gives start and end times instead of hours, set `time_start` and `time_end`.
3. Store the secret as an environment variable for the service account. Never put it in the config file.
   - Bearer token or API key: `MONOVA_TOKEN`.
   - Basic sign-in: `MONOVA_USER` and `MONOVA_PASSWORD`.
4. Test the setup:
   - `python monova_export.py --sample` writes a sample file with no API call, to check the folder and the app import.
   - `python monova_export.py --dump ADD-10` prints one raw API response. Use it to set the `response` field names.
   - `python monova_export.py --from 2026-11-24 --to 2026-12-05` runs a real export for a date range.
5. Schedule `python monova_export.py` to run daily. By default it exports the last 3 days, so a report corrected late is picked up again. The app replaces a report for the same well and date when it is loaded again.

## Running and monitoring
- **Exit codes:** the script exits with `0` on success and `1` if any well failed. Point the scheduler's failure alert at that.
- **Log:** one line per well with the row count, or the error. Redirect it to a log file.
- **Output file:** named `monova-ddr_<from>_to_<to>.csv`. It is written to a temporary name first, so a half-written file is never picked up.

## Later: a fully automatic link
To remove the manual file load, there are two options:
- Host the app on an internal web server with a small database. The script then writes straight into it.
- Allow one outbound HTTPS push from the host to an approved endpoint.

Either option is a decision for IT and data governance.
