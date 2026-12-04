#!/bin/sh
#
# reticulumStatus.sh — Reticulum + LXMF status for the node, from the right user and config.
#
# `rnstatus` on its own reads ~/.reticulum and starts a second Reticulum instance as root,
# which is not the node. This runs rnstatus and `lxmd --status` as the service user against
# the service configs, so both talk to the live daemons: interfaces and their peers first, then
# the propagation node's hash, uptime, store and peers.
#
# Usage:
#   sudo ./reticulumStatus.sh              Interfaces (rnstatus) + propagation node (lxmd --status)
#   sudo ./reticulumStatus.sh --paths      Path table instead (rnpath -t): who is reachable via whom
#   sudo ./reticulumStatus.sh --lxmf       Only the path table's LXMF addresses (delivery, propagation)
#   sudo ./reticulumStatus.sh --messages   The propagation node's message store, one line per message
#   sudo ./reticulumStatus.sh -a           Any rnstatus flag → rnstatus only, with that flag
#

set -eu

RNS_USER="${RNS_USER:-reticulum}"
RNS_CONFIG_DIR="${RNS_CONFIG_DIR:-/var/lib/reticulum/.reticulum}"
LXMD_CONFIG_DIR="${LXMD_CONFIG_DIR:-/var/lib/reticulum/.lxmd}"

err() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }
case "${1:-}" in -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
[ "$(id -u)" -eq 0 ] || { err "Run as root (sudo $0)"; exit 1; }
[ -f "${RNS_CONFIG_DIR}/config" ] || { err "RNS config not found at ${RNS_CONFIG_DIR}/config"; exit 1; }

as_service_user() { su -s /bin/sh "${RNS_USER}" -c "$*"; }

case "${1:-}" in
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --paths) shift; as_service_user "rnpath --config '${RNS_CONFIG_DIR}' -t $*" ;;
    --lxmf) as_service_user "python3 - '${RNS_CONFIG_DIR}'" <<'LXMFEOF'
import sys, time
import RNS

# How long rnsd gets to replay the announces of paths whose keys are not on disk yet.
REPLAY_WAIT = 5

try:
    reticulum = RNS.Reticulum(configdir=sys.argv[1], loglevel=RNS.LOG_CRITICAL, require_shared_instance=True)
except SystemError:
    print("rnsd is not running, so there is no path table to read (restartRnsd.sh starts it).", file=sys.stderr)
    sys.exit(1)

try:
    from LXMF.LXMF import display_name_from_app_data
except ImportError:
    def display_name_from_app_data(app_data):
        return None

LXMF_KINDS = (("delivery", "lxmf.delivery"), ("propagation", "lxmf.propagation"))

def kind_of(destination_hash):
    """'delivery' or 'propagation'; '' for any other destination; None when its key is unknown here."""
    # _no_use: a plain recall marks the destination used on rnsd, which exempts it from culling.
    identity = RNS.Identity.recall(destination_hash, _no_use=True)
    if identity is None:
        return None
    for kind, name in LXMF_KINDS:
        if RNS.Destination.hash_from_name_and_identity(name, identity) == destination_hash:
            return kind
    return ""

def ago(timestamp):
    seconds = max(0, int(time.time() - timestamp))
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    minutes = rem // 60
    if days:
        return f"{days}d {hours}h ago"
    if hours:
        return f"{hours}h {minutes}m ago"
    return f"{minutes}m ago"

table = reticulum.get_path_table()

# A hash says nothing about its name; the announced key does. rnsd saves announced keys only every
# 12 h, or when a local client leaves (at most every 5 min), so recent arrivals are missing from the
# file this client loaded. A path request for a destination rnsd has a path to is answered from its
# announce cache, to this client only.
unknown = [entry["hash"] for entry in table if kind_of(entry["hash"]) is None]
for destination_hash in unknown:
    RNS.Transport.request_path(destination_hash)
deadline = time.time() + REPLAY_WAIT
while unknown and time.time() < deadline:
    time.sleep(0.2)
    unknown = [destination_hash for destination_hash in unknown if kind_of(destination_hash) is None]

rows = []
for entry in table:
    kind = kind_of(entry["hash"])
    if not kind:
        continue
    name = None
    if kind == "delivery":
        name = display_name_from_app_data(RNS.Identity.recall_app_data(entry["hash"], _no_use=True))
    via = entry["via"]
    via = "direct" if via == entry["hash"] or not isinstance(via, bytes) else via.hex()
    rows.append((entry["timestamp"], entry["hash"].hex(), kind, entry["hops"], via, name or "-", entry["interface"]))
rows.sort(reverse=True)

if rows:
    print(f"{'ADDRESS':<32}  {'KIND':<11}  {'HOPS':>4}  {'SEEN':<11}  {'VIA':<32}  {'NAME':<16}  INTERFACE")
    for timestamp, address, kind, hops, via, name, interface in rows:
        print(f"{address:<32}  {kind:<11}  {hops:>4}  {ago(timestamp):<11}  {via:<32}  {name[:16]:<16}  {interface}")
    print()
summary = f"{len(rows)} LXMF address(es) among {len(table)} path(s)"
if unknown:
    summary += f"; {len(unknown)} path(s) not classified (rnsd replayed no announce for them)"
print(summary)
LXMFEOF
        ;;
    --messages) as_service_user "python3 - '${RNS_CONFIG_DIR}' '${LXMD_CONFIG_DIR}/storage/lxmf/messagestore'" <<'MESSAGESEOF'
import os, sys, time

STORE = sys.argv[2]
# A stored message starts with its recipient's address; the rest is encrypted for the recipient.
DESTINATION_LENGTH = 16

if not os.path.isdir(STORE):
    print(f"No message store at {STORE} (is lxmd running as a propagation node?).", file=sys.stderr)
    sys.exit(1)

def name_of(destination_hash):
    return None

# Names come from the keys rnsd heard announced. Without rnsd the store still lists, unnamed.
try:
    import RNS
    from LXMF.LXMF import display_name_from_app_data
    RNS.Reticulum(configdir=sys.argv[1], loglevel=RNS.LOG_CRITICAL, require_shared_instance=True)

    def name_of(destination_hash):
        # _no_use: a plain recall marks the destination used on rnsd, which exempts it from culling.
        try:
            return display_name_from_app_data(RNS.Identity.recall_app_data(destination_hash, _no_use=True))
        except Exception:
            return None
except (ImportError, SystemError):
    print("rnsd is not running or LXMF is not installed, so recipients are listed without names.", file=sys.stderr)

def ago(timestamp):
    seconds = max(0, int(time.time() - timestamp))
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    minutes = rem // 60
    if days:
        return f"{days}d {hours}h ago"
    if hours:
        return f"{hours}h {minutes}m ago"
    return f"{minutes}m ago"

def size_text(size):
    if size < 1024:
        return f"{size} B"
    if size < 1024 * 1024:
        return f"{size / 1024:.1f} KB"
    return f"{size / 1024 / 1024:.1f} MB"

# File name: <transient id>_<received>[_<stamp value>], as LXMRouter writes it.
rows = []
unreadable = 0
for filename in os.listdir(STORE):
    parts = filename.split("_")
    path = os.path.join(STORE, filename)
    try:
        received = float(parts[1])
        size = os.path.getsize(path)
        with open(path, "rb") as message_file:
            recipient = message_file.read(DESTINATION_LENGTH)
    except (IndexError, ValueError, OSError):
        unreadable += 1
        continue
    stamp = parts[2] if len(parts) > 2 else "-"
    rows.append((received, recipient, size, stamp, parts[0]))
rows.sort(reverse=True)

recipients = {recipient for _, recipient, _, _, _ in rows}
total = sum(size for _, _, size, _, _ in rows)
summary = f"{len(rows)} message(s), {size_text(total)}, for {len(recipients)} recipient(s)"
if unreadable:
    summary += f"; {unreadable} file(s) not readable as messages"
if rows:
    print(f"{'RECIPIENT':<32}  {'NAME':<16}  {'RECEIVED':<11}  {'SIZE':>8}  {'STAMP':>5}  ID")
    for received, recipient, size, stamp, transient_id in rows:
        name = name_of(recipient) or "-"
        print(f"{recipient.hex():<32}  {name[:16]:<16}  {ago(received):<11}  {size_text(size):>8}  {stamp:>5}  {transient_id[:16]}")
    print()
    print(summary)
    # The node keeps a message after its recipient fetched it, until it expires or the store is full.
    print("Kept until they expire (30 days) or the store is full, so fetched messages are listed too.")
else:
    print(summary)
MESSAGESEOF
        ;;
    "")
        as_service_user "rnstatus --config '${RNS_CONFIG_DIR}'"
        if [ -f "${LXMD_CONFIG_DIR}/config" ]; then
            echo
            as_service_user "lxmd --status --config '${LXMD_CONFIG_DIR}' --rnsconfig '${RNS_CONFIG_DIR}'"
        fi ;;
    *) as_service_user "rnstatus --config '${RNS_CONFIG_DIR}' $*" ;;
esac
