#!/usr/bin/env python3
"""MONOVA DDR export for the Drilling Cost Control app.

Runs inside the company network. Reads daily drilling reports (time log and
consumption) from the MONOVA API and writes a CSV file that the app's
"MONOVA link" tab reads with no column mapping.

Standard library only (Python 3.9+). Settings live in monova_config.json.
Secrets (token, password) are read from environment variables, never the file.

Usage:
  python monova_export.py                    # last N days (days_back in config)
  python monova_export.py --from 2026-11-24 --to 2026-12-05
  python monova_export.py --sample           # no API call: writes a sample file to test the app
  python monova_export.py --dump ADD-10      # prints one raw API response, to set field names
"""
import argparse, base64, csv, datetime as dt, json, os, ssl, sys, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
COLUMNS = ["Well", "Report date", "Depth MD (m)", "Time code", "Hours", "P/NP",
           "Operations", "Item", "Volume", "Unit"]

SAMPLE = {"reports": [{
    "well": "ADD-10", "reportDate": "2026-12-05", "depthMd": 3720,
    "activities": [
        {"timeCode": "DRL", "hours": 9.5, "class": "P", "description": "Drill 6-1/8in hole 3,380-3,550 m"},
        {"timeCode": "TRIP", "hours": 3, "class": "NP", "description": "MWD pulse lost, trip to change tool"},
        {"timeCode": "DRL", "hours": 10, "class": "P", "description": "Drill 6-1/8in hole 3,550-3,720 m"},
        {"timeCode": "CIRC", "hours": 1.5, "class": "P", "description": "Circulate bottoms up"}],
    "consumption": [
        {"material": "Diesel fuel", "volume": 17.5, "uom": "m3"},
        {"material": "Barite", "volume": 12, "uom": "MT"}]}]}


def log(msg):
    print(f"{dt.datetime.now():%Y-%m-%d %H:%M:%S}  {msg}", flush=True)


def get(obj, path, default=None):
    """Read a dotted path such as 'data.reports' from nested JSON."""
    if not path:
        return obj
    for part in path.split("."):
        if isinstance(obj, dict) and part in obj:
            obj = obj[part]
        else:
            return default
    return obj


def hours_of(row, r):
    h = get(row, r.get("hours", ""))
    if h not in (None, ""):
        return float(h)
    start, end = get(row, r.get("time_start", "")), get(row, r.get("time_end", ""))
    if start and end:  # "HH:MM" pairs; 24:00 allowed
        def mins(t):
            hh, mm = str(t)[:5].split(":")
            return int(hh) * 60 + int(mm)
        span = mins(end) - mins(start)
        return round((span if span >= 0 else span + 1440) / 60, 2)
    return None


def to_rows(payload, cfg, well_hint=""):
    r = cfg["response"]
    reports = get(payload, r.get("reports_path", ""), [])
    if isinstance(reports, dict):
        reports = [reports]
    out = []
    for rep in reports or []:
        well = get(rep, r["well"]) or well_hint
        date = str(get(rep, r["date"]) or "")[:10]
        depth = get(rep, r["depth"], "")
        for a in get(rep, r["time_path"], []) or []:
            h = hours_of(a, r)
            if h is None:
                continue
            flag = str(get(a, r.get("npt_flag", ""), "") or "")
            out.append([well, date, depth, get(a, r["time_code"], ""), h, flag,
                        get(a, r.get("time_text", ""), ""), "", "", ""])
        for c in get(rep, r["cons_path"], []) or []:
            vol = get(c, r["volume"])
            if vol in (None, ""):
                continue
            out.append([well, date, depth, "", "", "", "", get(c, r["item"], ""), vol,
                        get(c, r.get("unit", ""), "")])
    return out


def opener(cfg):
    ctx = ssl.create_default_context(cafile=cfg.get("ca_bundle") or None)
    if cfg.get("verify_tls") is False:  # only for a test server; keep true in production
        ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
    handlers = [urllib.request.HTTPSHandler(context=ctx)]
    if cfg.get("proxy"):
        handlers.append(urllib.request.ProxyHandler({"http": cfg["proxy"], "https": cfg["proxy"]}))
    return urllib.request.build_opener(*handlers)


def auth_headers(cfg):
    a = cfg.get("auth", {})
    kind = a.get("type", "bearer")
    if kind == "none":
        return {}
    if kind == "basic":
        user, pw = os.environ.get(a.get("user_env", "MONOVA_USER"), ""), os.environ.get(a.get("password_env", "MONOVA_PASSWORD"), "")
        if not user:
            sys.exit(f"Set the {a.get('user_env', 'MONOVA_USER')} and password environment variables.")
        return {"Authorization": "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode()}
    token = os.environ.get(a.get("token_env", "MONOVA_TOKEN"), "")
    if not token:
        sys.exit(f"Set the {a.get('token_env', 'MONOVA_TOKEN')} environment variable.")
    if kind == "apikey":
        return {a.get("header", "X-API-Key"): token}
    return {"Authorization": "Bearer " + token}


def fetch(cfg, well, d_from, d_to):
    path = cfg["endpoint"].format(well=urllib.parse.quote(well), **{"from": d_from, "to": d_to})
    url = cfg["base_url"].rstrip("/") + "/" + path.lstrip("/")
    req = urllib.request.Request(url, headers={"Accept": "application/json", **auth_headers(cfg)})
    with opener(cfg).open(req, timeout=cfg.get("timeout_s", 60)) as resp:
        return json.loads(resp.read().decode("utf-8"))


def write_csv(rows, cfg, d_from, d_to):
    folder = cfg.get("output_dir") or os.path.join(HERE, "output")
    os.makedirs(folder, exist_ok=True)
    name = f"{cfg.get('file_prefix', 'monova-ddr')}_{d_from}_to_{d_to}.csv"
    path = os.path.join(folder, name)
    tmp = path + ".part"
    with open(tmp, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(COLUMNS)
        w.writerows(rows)
    os.replace(tmp, path)  # the file appears complete or not at all
    return path


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default=os.path.join(HERE, "monova_config.json"))
    ap.add_argument("--from", dest="d_from")
    ap.add_argument("--to", dest="d_to")
    ap.add_argument("--sample", action="store_true")
    ap.add_argument("--dump", metavar="WELL")
    a = ap.parse_args()
    with open(a.config, encoding="utf-8") as f:
        cfg = json.load(f)

    today = dt.date.today()
    d_to = a.d_to or today.isoformat()
    d_from = a.d_from or (today - dt.timedelta(days=int(cfg.get("days_back", 3)))).isoformat()

    if a.sample:
        rows = to_rows(SAMPLE, {**cfg, "response": SAMPLE_MAP})
        log(f"Sample: wrote {len(rows)} rows to {write_csv(rows, cfg, 'sample', 'sample')}")
        return
    if a.dump:
        print(json.dumps(fetch(cfg, a.dump, d_from, d_to), indent=2)[:20000])
        return

    rows, failed = [], []
    for well in cfg["wells"]:
        try:
            part = to_rows(fetch(cfg, well, d_from, d_to), cfg, well)
            rows += part
            log(f"{well}: {len(part)} rows")
        except Exception as e:  # keep going for the other wells
            failed.append(well)
            log(f"{well}: FAILED {type(e).__name__}: {e}")
    if rows:
        log(f"Wrote {len(rows)} rows to {write_csv(rows, cfg, d_from, d_to)}")
    else:
        log("No rows returned; no file written.")
    sys.exit(1 if failed else 0)


SAMPLE_MAP = {"reports_path": "reports", "well": "well", "date": "reportDate", "depth": "depthMd",
              "time_path": "activities", "time_code": "timeCode", "hours": "hours", "npt_flag": "class",
              "time_text": "description", "cons_path": "consumption", "item": "material",
              "volume": "volume", "unit": "uom"}

if __name__ == "__main__":
    main()
