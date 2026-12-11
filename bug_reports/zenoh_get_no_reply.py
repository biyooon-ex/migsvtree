# The same queries as zenohex_get_no_reply.exs, with Zenoh's own Python
# binding (eclipse-zenoh 1.10.2, on the same Rust zenoh 1.10.2 as
# zenohex 0.10.2).
#
#   pip install eclipse-zenoh==1.10.2
#   zenohd -c bug_reports/zenoh_storage.json5
#   python bug_reports/zenoh_get_no_reply.py
#
# Output on macOS 27.2.1, Python 3.10.21, zenohd 1.10.2:
#
#   a key that has no value (200):         {'[]': 200}
#   @/*/router, which always replies (500): {'[sample]': 500}
#   recv() after a finished query with no replies raises: ZError channel is empty and closed

import collections, time, zenoh

conf = zenoh.Config()
conf.insert_json5("mode", '"client"')
conf.insert_json5("connect/endpoints", '["tcp/127.0.0.1:7448"]')
s = zenoh.open(conf)
prefix = f"zenohex_repro/py{time.time_ns()}"

def show(key):
    return "[]" if list(s.get(key, timeout=3.0)) == [] else "[sample]"

no_value = [show(f"{prefix}/{i}") for i in range(200)]
print("a key that has no value (200):        ", dict(collections.Counter(no_value)))

# Needs `adminspace: { enabled: true, permissions: { read: true } }`.
router = [show("@/*/router") for _ in range(500)]
print("@/*/router, which always replies (500):", dict(collections.Counter(router)))

# The end of the replies, at the channel level.
replies = s.get(f"{prefix}/example", timeout=3.0)
try:
    replies.recv()
except Exception as e:
    print("recv() after a finished query with no replies raises:", type(e).__name__, e)

s.close()
