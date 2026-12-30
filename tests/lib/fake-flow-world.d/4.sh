# tests/lib/fake-flow-world.d/4.sh: fake-world additions for the triage nudges (#9957).
# owner: BH-9924.4
#   ffw_board_rw   an in-app board on 127.0.0.1 that also reads and writes one
#                  ticket. Files in $T/ffw-brw/: GET <base>/x/boards ->
#                  boards.json, GET <base>/x/boards/<id>/tickets -> tickets.json,
#                  GET <base>/x/tickets/<id> -> ticket.<id>.json (404 when
#                  absent; status.get forces a status), POST
#                  <base>/x/tickets/<id>/triage -> the status in triage.status
#                  (default 200). Every request is one line `<METHOD> <path>
#                  <Authorization>` in requests.log. Sets FFW_BRW_BASE.
ffw_board_rw() {
  local port
  mkdir -p "$T/ffw-brw"; : > "$T/ffw-brw/requests.log"
  port=$(_ffw_py '
import http.server, sys, os, re
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def note(self):
        with open(os.path.join(D, "requests.log"), "a") as f:
            f.write(self.command + " " + self.path + " " + self.headers.get("Authorization", "") + "\n")
    def send(self, code, body):
        self.send_response(code); self.send_header("content-type", "application/json"); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        self.note()
        p = self.path.split("?")[0]
        st = os.path.join(D, "status.get")
        if os.path.exists(st):
            self.send(int(open(st).read().strip()), b"{}"); return
        m = re.match(r".*/tickets/([^/]+)$", p)
        if p.endswith("/boards"): name = "boards.json"
        elif re.match(r".*/boards/[^/]+/tickets$", p): name = "tickets.json"
        elif m: name = "ticket." + m.group(1) + ".json"
        else: name = None
        f = os.path.join(D, name) if name else None
        if not f or not os.path.exists(f):
            self.send(404, b"{}"); return
        self.send(200, open(f, "rb").read())
    def do_POST(self):
        self.note()
        n = int(self.headers.get("content-length", "0") or 0)
        if n: self.rfile.read(n)
        st = os.path.join(D, "triage.status")
        code = int(open(st).read().strip()) if os.path.exists(st) else 200
        if re.match(r".*/tickets/[^/]+/triage$", self.path.split("?")[0]):
            self.send(code, b"{\"ok\":true}")
        else:
            self.send(404, b"{}")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
' "$T/ffw-brw.port" "$T/ffw-brw")
  FFW_BRW_BASE="http://board.invalid:$port"   # 127.0.0.1, through the curl of ffw_net_guard (BH-11972)
}
