"""Generate 60-manta-link.rules from protocol/manta-devices.json.

    python3 udev.py manta-devices.json > 60-manta-link.rules

One line per SYSMON-capable device, from the template in that file, so the
rule cannot drift from the device table the link matches against. install.sh
--udev runs this and installs the result with sudo.

Why the rule exists: /dev/hidraw* is root-only by default, and the app runs
as the desktop user. TAG+="uaccess" has logind grant the user at the seat an
ACL on the node while they are logged in - no group to join, no relogin.
"""
import json
import sys

HEADER = """\
# Manta Monitor: let the logged-in user write SYSMON telemetry to a Genki Manta.
# Generated from protocol/manta-devices.json by manta_monitor/udev.py.
"""


def _hex4(v):
    return "%04x" % int(str(v), 16)


def rules(devices_doc):
    template = devices_doc["udev"]["template"]
    out = [HEADER]
    for d in devices_doc["devices"]:
        if not d.get("sysmon"):
            continue
        out.append("# %s\n" % d.get("label", d.get("id", "")))
        # udev prints idVendor/idProduct as 4 lowercase hex digits, no 0x.
        out.append(template.replace("{vid}", _hex4(d["vid"])).replace("{pid}", _hex4(d["pid"])) + "\n")
    return "".join(out)


def main(argv):
    if len(argv) != 2:
        print("usage: udev.py <manta-devices.json>", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as f:
        sys.stdout.write(rules(json.load(f)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
