#!/usr/bin/env python3
"""Check rtg/exceptions.yaml and apply it.

  exceptions.py trivyignore OUT     write the image entries as a Trivy ignore file
  exceptions.py npm AUDIT_JSON      fail on moderate+ npm advisories not listed
"""
import datetime, json, pathlib, re, sys, yaml

MAX_DAYS = 90
HERE = pathlib.Path(__file__).parent


def load():
    data = yaml.safe_load((HERE / "exceptions.yaml").read_text()) or {}
    today, errors = datetime.date.today(), []
    if set(data) - {"image", "npm"}:
        errors.append(f"unknown sections: {sorted(set(data) - {'image', 'npm'})}")
    for section in ("image", "npm"):
        for e in data.get(section) or []:
            name = f"{section}: {e.get('id')}"
            if not re.fullmatch(r"(CVE-\d{4}-\d+|GHSA(-[0-9a-z]{4}){3}|GO-\d{4}-\d+|[A-Z]+-\S+)", str(e.get("id"))):
                errors.append(f"{name}: bad id")
            if len(str(e.get("reason") or "").strip()) < 15:
                errors.append(f"{name}: needs a reason")
            exp = e.get("expires")
            if type(exp) is not datetime.date:
                errors.append(f"{name}: needs an expires date (YYYY-MM-DD)")
            elif exp < today:
                errors.append(f"{name}: expired on {exp}; fix it or review it again")
            elif (exp - today).days > MAX_DAYS:
                errors.append(f"{name}: expires more than {MAX_DAYS} days ahead")
    if errors:
        sys.exit("\n".join(f"::error::{e}" for e in errors))
    return data


def main():
    data = load()
    if sys.argv[1] == "trivyignore":
        out = {"vulnerabilities": [
            {"id": e["id"], "statement": e["reason"], "expired_at": e["expires"]}
            for e in data.get("image") or []]}
        pathlib.Path(sys.argv[2]).write_text(yaml.safe_dump(out))
        print(f"{len(out['vulnerabilities'])} accepted image finding(s)")
    elif sys.argv[1] == "npm":
        audit = json.loads(pathlib.Path(sys.argv[2]).read_text())
        if "vulnerabilities" not in audit:
            sys.exit(f"::error::npm audit did not run: {audit.get('message') or audit}")
        accepted, bad = {e["id"] for e in data.get("npm") or []}, set()
        for pkg, v in audit["vulnerabilities"].items():
            for via in v["via"]:
                if isinstance(via, dict) and via["severity"] in ("moderate", "high", "critical"):
                    ghsa = via["url"].rsplit("/", 1)[-1]
                    if ghsa not in accepted:
                        bad.add(f"{pkg}: {via['severity']} {ghsa} {via['title']}")
        print(f"{len(accepted)} accepted, {len(bad)} open npm advisories")
        if bad:
            sys.exit("\n".join(f"::error::{b}" for b in sorted(bad)))
    else:
        sys.exit(__doc__)


main()
