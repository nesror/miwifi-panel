-- MiWiFi Enhanced Panel - Lua CGI backend
-- Runs on Xiaomi / Redmi stock firmware (RB06 etc.) under uhttpd.
-- Reads:  libuci Lua cursor (require "uci")
-- Writes: `uci` CLI so list/commit semantics match the firmware exactly.

local posix = require("posix")
local uci_lib = require("uci")

local DIR = "/data/miwifi-panel"
local TMP = "/tmp/miwifi-panel"
local SESSION_TTL = 12 * 3600
local COOKIE = "mp_session"
local VERSION = "1.0.0"

-- ---------------------------------------------------------------------------
-- Small utilities
-- ---------------------------------------------------------------------------
local function trim(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function sh(cmd)
  local f = io.popen(cmd .. " 2>&1")
  if not f then return "" end
  local out = f:read("*a") or ""
  f:close()
  return out
end

-- run command, return output and exit status
local function sh_rc(cmd)
  local f = io.popen(cmd .. " 2>&1; echo \"__RC__$?\"")
  if not f then return "", -1 end
  local out = f:read("*a") or ""
  local rc = tonumber(out:match("__RC__(%-?%d+)%s*$")) or -1
  out = out:gsub("__RC__%-?%d+%s*$", "")
  f:close()
  return out, rc
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(path, content)
  local f = io.open(path, "wb")
  if not f then return false end
  f:write(content)
  f:close()
  return true
end

local function rand_hex(nbytes)
  local f = io.open("/dev/urandom", "rb")
  if not f then
    return string.format("%x%x%x", os.time(), math.random(0, 0x7fffffff), math.random(0, 0x7fffffff))
  end
  local s = f:read(nbytes) or ""
  f:close()
  if #s == 0 then return string.format("%x%x", os.time(), math.random(0, 0x7fffffff)) end
  return (s:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end

local function ensure_tmp()
  sh("mkdir -p " .. TMP)
end

local function shq(s)
  -- POSIX single-quote escaping
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- ---------------------------------------------------------------------------
-- JSON encoding (cjson encodes empty tables as {}; we need real arrays)
-- ---------------------------------------------------------------------------
local ARRAY_MT = { __jarr = true }
local function arr(t)
  if type(t) ~= "table" then t = {} end
  return setmetatable(t, ARRAY_MT)
end

local function jesc(s)
  s = tostring(s)
  s = s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' end
    if c == '\\' then return '\\\\' end
    if c == '\n' then return '\\n' end
    if c == '\r' then return '\\r' end
    if c == '\t' then return '\\t' end
    return string.format('\\u%04x', string.byte(c))
  end)
  return s
end

local function jenc_num(v)
  if v ~= v or v == math.huge or v == -math.huge then return "null" end
  if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%.0f", v) end
  return string.format("%.14g", v)
end

local function jenc(v)
  local t = type(v)
  if t == "nil" then return "null" end
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then return jenc_num(v) end
  if t == "string" then return '"' .. jesc(v) .. '"' end
  if t == "table" then
    local mt = getmetatable(v)
    local is_arr = false
    if mt and mt.__jarr then
      is_arr = true
    else
      local n = #v
      local count, all_num = 0, true
      for k in pairs(v) do
        count = count + 1
        if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then all_num = false; break end
      end
      is_arr = (n > 0 and all_num)
    end
    if is_arr then
      local parts = {}
      for i = 1, #v do parts[i] = jenc(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    else
      local parts = {}
      for k, val in pairs(v) do
        if type(k) == "string" or type(k) == "number" then
          parts[#parts + 1] = jenc(tostring(k)) .. ":" .. jenc(val)
        end
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
  end
  return "null"
end

local STATUS_TEXT = {
  [200] = "OK", [400] = "Bad Request", [401] = "Unauthorized", [403] = "Forbidden",
  [404] = "Not Found", [429] = "Too Many Requests", [500] = "Internal Server Error",
}

local function json_response(status, obj, extra_headers)
  io.write("Content-Type: application/json; charset=utf-8\r\n")
  io.write("Cache-Control: no-store, no-cache, must-revalidate\r\n")
  io.write("X-Content-Type-Options: nosniff\r\n")
  io.write("X-Frame-Options: DENY\r\n")
  if extra_headers then
    for _, h in ipairs(extra_headers) do io.write(h .. "\r\n") end
  end
  if status and status ~= 200 then
    io.write("Status: " .. status .. " " .. (STATUS_TEXT[status] or "Error") .. "\r\n")
  end
  io.write("\r\n")
  local ok, body = pcall(jenc, obj)
  if not ok then body = '{"ok":false,"error":"serialization error"}' end
  io.write(body or "{}")
end

local function fail(status, msg)
  json_response(status, { ok = false, error = msg })
  return true
end

local function read_body()
  local len = tonumber(os.getenv("CONTENT_LENGTH") or "0") or 0
  if len <= 0 then return {} end
  if len > 2 * 1024 * 1024 then len = 2 * 1024 * 1024 end
  local raw = io.read(len) or ""
  if trim(raw) == "" then return {} end
  local ok, obj = pcall(function() return require("cjson").decode(raw) end)
  if ok and type(obj) == "table" then return obj end
  return {}
end

local function get_cookie(name)
  local c = os.getenv("HTTP_COOKIE") or ""
  for k, v in c:gmatch("([^;=%s]+)=([^;]*)") do
    if k == name then return v end
  end
  return nil
end

local function urldecode(s)
  if type(s) ~= "string" then return "" end
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function is_ajax()
  local ct = os.getenv("CONTENT_TYPE") or ""
  return ct:find("application/json", 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- Sessions
-- ---------------------------------------------------------------------------
local function load_sessions()
  ensure_tmp()
  local raw = read_file(TMP .. "/sessions.json")
  if not raw then return {} end
  local ok, t = pcall(function() return require("cjson").decode(raw) end)
  if ok and type(t) == "table" then return t end
  return {}
end

local function save_sessions(t)
  ensure_tmp()
  write_file(TMP .. "/sessions.json", require("cjson").encode(t))
  sh("chmod 600 " .. TMP .. "/sessions.json")
end

local function current_token()
  local tok = get_cookie(COOKIE)
  if not tok then return nil end
  local sessions = load_sessions()
  local exp = tonumber(sessions[tok] or 0) or 0
  if exp < os.time() then return nil end
  return tok, exp
end

local function root_hash()
  local raw = read_file("/etc/shadow") or ""
  local line = raw:match("^root:([^\n]+)")
  if not line then return nil end
  return line:match("^([^:]+):")
end

local function verify_password(pw)
  if type(pw) ~= "string" or pw == "" or #pw > 256 then return false end
  local hash = root_hash()
  if not hash or hash == "" or hash:sub(1, 1) == "!" or hash:sub(1, 1) == "*" then return false end
  local ok, res = pcall(posix.crypt, pw, hash)
  return ok and res == hash
end

-- ---------------------------------------------------------------------------
-- UCI read helpers (libuci cursor)
-- ---------------------------------------------------------------------------
local function uci_read()
  return uci_lib.cursor()
end

local function dnsmasq_section(c)
  local all = c:get_all("dhcp") or {}
  for sec, v in pairs(all) do
    if type(v) == "table" and v[".type"] == "dnsmasq" then return sec end
  end
  return nil
end

local function get_address_list(c)
  local sec = dnsmasq_section(c)
  if not sec then return {}, nil end
  local al = c:get("dhcp", sec, "address")
  if type(al) == "string" and al ~= "" then al = { al } end
  if type(al) ~= "table" then al = {} end
  return al, sec
end

local function parse_domain_entries(list)
  local out = {}
  for i, raw in ipairs(list) do
    local domain, ip = tostring(raw):match("^/([^/]+)/([^/]+)$")
    out[#out + 1] = {
      index = i, raw = raw,
      domain = domain or tostring(raw),
      ip = ip or "",
      parsed = (domain ~= nil and ip ~= nil),
    }
  end
  return arr(out)
end

local function ipv6_firewall_enabled(c)
  return tostring(c:get("ipv6", "settings", "firewall") or "0") == "1"
end

local function proto_label(p)
  if type(p) == "table" then p = table.concat(p, " ") end
  p = tostring(p or "")
  local t = p:find("tcp") ~= nil
  local u = p:find("udp") ~= nil
  if t and u then return "both" end
  if u then return "udp" end
  if t then return "tcp" end
  return p
end

local function list_ipv6_rules(c)
  local out = {}
  local all = c:get_all("firewall") or {}
  for sec, v in pairs(all) do
    if type(v) == "table" and v[".type"] == "rule" and sec:match("^mpv6_") then
      local name = tostring(v.name or ""):gsub("^MP:%s*", "")
      out[#out + 1] = {
        id = sec,
        name = name,
        proto = proto_label(v.proto),
        ports = tostring(v.dest_port or ""),
        dest_ip = tostring(v.dest_ip or ""),
        scope = (tostring(v.dest or "") == "lan") and "lan" or "router",
        enabled = (tostring(v.enabled or "1") ~= "0"),
      }
    end
  end
  table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
  return arr(out)
end

-- ---------------------------------------------------------------------------
-- Validation
-- ---------------------------------------------------------------------------
local function valid_domain(d)
  if type(d) ~= "string" then return false end
  d = trim(d)
  if d == "" or #d > 253 then return false end
  if not d:match("^[A-Za-z0-9]") then return false end
  if d:find("[^A-Za-z0-9%.%-_]") then return false end
  return true
end

local function valid_ipv4(ip)
  if type(ip) ~= "string" then return false end
  local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return false end
  for _, n in ipairs({ a, b, c, d }) do
    if #n > 3 or tonumber(n) > 255 then return false end
    if #n > 1 and n:sub(1, 1) == "0" then return false end
  end
  return true
end

local function valid_ipv6(ip)
  if type(ip) ~= "string" then return false end
  ip = ip:gsub("^%[", ""):gsub("%]$", "")
  if #ip < 2 or #ip > 45 then return false end
  if not ip:find(":") then return false end
  if ip:find("[^0-9A-Fa-f:%.]") then return false end
  if ip:find(":::", 1, true) then return false end
  return true
end

local function validate_ports(ports)
  ports = trim(tostring(ports or "")):gsub("[,，;；]", " ")
  if ports == "" then return nil, "端口不能为空" end
  local norm, count = {}, 0
  for tok in ports:gmatch("%S+") do
    count = count + 1
    if count > 100 then return nil, "单条规则最多 100 个端口" end
    local a, b = tok:match("^(%d+)%-(%d+)$")
    if a then
      a, b = tonumber(a), tonumber(b)
      if not a or not b or a < 1 or b > 65535 or a > b then return nil, "端口范围无效：" .. tok end
      norm[#norm + 1] = tostring(a) .. "-" .. tostring(b)
    elseif tok:match("^%d+$") then
      local n = tonumber(tok)
      if not n or n < 1 or n > 65535 then return nil, "端口超出范围（1-65535）：" .. tok end
      norm[#norm + 1] = tostring(n)
    else
      return nil, "端口格式无效：" .. tok
    end
  end
  return table.concat(norm, " ")
end

-- ---------------------------------------------------------------------------
-- UCI writes via CLI
-- ---------------------------------------------------------------------------
local function uci_run(script)
  return sh(script)
end

local function restart_dnsmasq()
  uci_run("/etc/init.d/dnsmasq restart >/dev/null 2>&1")
  for _ = 1, 8 do
    if trim(sh("pidof dnsmasq")) ~= "" then return true end
    sh("sleep 0.5")
    uci_run("/etc/init.d/dnsmasq start >/dev/null 2>&1")
  end
  return trim(sh("pidof dnsmasq")) ~= ""
end

local function write_domain_list(sec, list)
  local cmds = { "uci -q delete dhcp." .. sec .. ".address" }
  for _, v in ipairs(list) do
    cmds[#cmds + 1] = "uci -q add_list dhcp." .. sec .. ".address=" .. shq(v)
  end
  cmds[#cmds + 1] = "uci -q commit dhcp"
  return uci_run(table.concat(cmds, "; "))
end

local function reload_firewall()
  uci_run("/etc/init.d/firewall reload >/dev/null 2>&1")
end

-- ---------------------------------------------------------------------------
-- System / overview data
-- ---------------------------------------------------------------------------
local function parse_ip_addrs(family)
  local out = {}
  for line in sh("ip -o -" .. family .. " addr show scope global"):gmatch("[^\n]+") do
    -- note: PPPoE IPv4 lines look like "inet 10.x.x.x peer 10.y.y.y/32 ..." (no /prefix on our address)
    local ifname, addr, len = line:match("^%d+:%s+(%S+)%s+inet6?%s+([^%s/]+)/?(%d*)")
    if ifname then
      len = tonumber(len) or (family == "6" and 128 or 32)
      out[#out + 1] = { iface = ifname, addr = addr, prefix = len, cidr = addr .. "/" .. len }
    end
  end
  return out
end

local function parse_uptime()
  local raw = read_file("/proc/uptime") or "0"
  return tonumber(raw:match("^(%d+)") or "0") or 0
end

local function parse_mem()
  local raw = read_file("/proc/meminfo") or ""
  local total = tonumber(raw:match("MemTotal:%s+(%d+)")) or 0
  local avail = tonumber(raw:match("MemAvailable:%s+(%d+)")) or tonumber(raw:match("MemFree:%s+(%d+)")) or 0
  return { total_kb = total, available_kb = avail }
end

local function parse_router_version()
  local raw = read_file("/usr/share/xiaoqiang/xiaoqiang_version") or ""
  return {
    rom = raw:match("option%s+ROM%s+'([^']*)'") or "",
    channel = raw:match("option%s+CHANNEL%s+'([^']*)'") or "",
    hardware = raw:match("option%s+HARDWARE%s+'([^']*)'") or "",
    buildtime = raw:match("option%s+BUILDTIME%s+'([^']*)'") or "",
  }
end

local function upstream_dns()
  local raw = read_file("/tmp/resolv.conf.auto") or ""
  local out, seen = {}, {}
  for line in raw:gmatch("[^\n]+") do
    local ip = line:match("^nameserver%s+(%S+)")
    if ip and not seen[ip] then seen[ip] = true; out[#out + 1] = ip end
  end
  return arr(out)
end

local function lease_count()
  local raw = read_file("/tmp/dhcp.leases") or ""
  local n = 0
  for line in raw:gmatch("[^\n]+") do if line:match("%S") then n = n + 1 end end
  return n
end

local function services_status()
  local names = { "dnsmasq", "odhcpd", "nginx", "crond", "uhttpd" }
  local out = {}
  for _, n in ipairs(names) do out[n] = trim(sh("pidof " .. n)) ~= "" end
  return out
end

-- ---------------------------------------------------------------------------
-- IPv6 DNAT (port forwarding) helpers
-- ---------------------------------------------------------------------------
local DNAT_JSON = DIR .. "/dnat.json"

local function load_dnat()
  local raw = read_file(DNAT_JSON)
  if not raw or trim(raw) == "" then return { mode = "dnat", rules = {} } end
  local ok, t = pcall(function() return require("cjson").decode(raw) end)
  if ok and type(t) == "table" and type(t.rules) == "table" then
    t.mode = (t.mode == "relay") and "relay" or "dnat"
    return t
  end
  return { mode = "dnat", rules = {} }
end

local function save_dnat(cfg)
  -- atomic-ish write
  local tmp = DNAT_JSON .. ".tmp"
  write_file(tmp, require("cjson").encode(cfg))
  sh("mv -f " .. tmp .. " " .. DNAT_JSON)
  sh("chmod 644 " .. DNAT_JSON)
end

local function dnat_state()
  local raw = read_file(TMP .. "/dnat.state")
  if not raw then return nil end
  local ok, t = pcall(function() return require("cjson").decode(raw) end)
  if ok and type(t) == "table" then return t end
  return nil
end

local function dnat_apply()
  sh("sh " .. DIR .. "/dnat-run.sh >/dev/null 2>&1")
  return dnat_state()
end

local function dnat_summary()
  local cfg = load_dnat()
  local st = dnat_state()
  local st_rules = {}
  if st and type(st.rules) == "table" then
    for _, x in ipairs(st.rules) do st_rules[tostring(x.id)] = x end
  end
  local out = {}
  local active = 0
  for _, r in ipairs(cfg.rules) do
    local s = st_rules[tostring(r.id)] or {}
    local enabled = (r.enabled ~= false and tostring(r.enabled) ~= "0")
    local live = enabled and s.target6 and s.target6 ~= ""
    if live then active = active + 1 end
    out[#out + 1] = {
      id = r.id, name = r.name or "", enabled = enabled, proto = r.proto or "tcp",
      ports = r.ports or "", target_port = r.target_port or "",
      target_mac = r.target_mac or "", suffix = r.suffix or "",
      target_mode = r.target_mode or "suffix", target_ipv6 = r.target_ipv6 or "",
      target6 = s.target6 or "", note = s.note or "",
    }
  end
  return {
    rules = arr(out), active = active, total = #out,
    wan6 = st and st.wan6 or "", lan_prefix = st and st.lan_prefix or "",
    applied_at = st and st.applied_at or 0, ok = st and st.ok or false,
    mode = (cfg.mode == "relay") and "relay" or "dnat",
    relay_running = (st and st.relay_running) or (trim(sh("ps w | grep 'relay.lua' | grep -v grep | awk '{print $1}'")) ~= ""),
    hnat_ipv6_offload = st and st.hnat_ipv6_offload or false,
    hnat_disabled_by_panel = st and st.hnat_disabled_by_panel or false,
  }
end

-- parse "2001:db8:1:2::70f" -> stable suffix ":70f" when it matches current LAN prefix
local function suffix_from_addr(base, addr)
  if type(base) ~= "string" or base == "" or type(addr) ~= "string" then return nil end
  local b = trim(base):gsub("/.*$", ""):gsub(":+$", "")
  if addr:sub(1, #b) ~= b then return nil end
  local s = addr:sub(#b + 1)
  if s:match("^:[0-9A-Fa-f:]+$") then return s end
  return nil
end

-- current LAN global /64 base, e.g. "2001:db8:1:2"
local function lan_base_now()
  local out = sh("ip -6 route show dev br-lan 2>/dev/null")
  for line in out:gmatch("[^\n]+") do
    local p = line:match("^([0-9A-Fa-f:]+)/%d+")
    if p and not p:match("^fe80") and not p:match("^fd") and not p:match("^ff") then
      return p:gsub(":+$", "")
    end
  end
  return nil
end

-- discover the stable DHCPv6 suffix for a MAC from neighbor table / odhcpd leases
local function dnat_discover_suffix(mac)
  if type(mac) ~= "string" or mac == "" then return nil end
  mac = mac:lower()
  local base = lan_base_now()
  if not base then return nil end
  local best
  -- 1) kernel neighbor table
  for line in sh("ip -6 neigh show 2>/dev/null"):gmatch("[^\n]+") do
    local addr, llmac = line:match("^(%S+)%s+dev%s+%S+%s+lladdr%s+(%S+)")
    if addr and llmac and llmac:lower() == mac and addr:sub(1, #base) == base then
      local suffix = addr:sub(#base + 1)
      if suffix:match("^:[0-9A-Fa-f:]+$") and (not best or #suffix < #best) then best = suffix end
    end
  end
  if best then return best end
  -- 2) odhcpd host list: lines like "# br-lan <duid> <hostid> <name> ... <suffix> 128 <addr>/128"
  for line in sh("cat /tmp/hosts/odhcpd 2>/dev/null"):gmatch("[^\n]+") do
    local addr = line:match("([0-9A-Fa-f:]+)/128")
    if addr and addr:sub(1, #base) == base then
      -- find the matching lease line by MAC/DUID is not stored; skip (neighbors normally populated)
    end
  end
  return nil
end

local function overview(c)
  local v = parse_router_version()
  local model = trim(read_file("/proc/xiaoqiang/model") or "") or "XiaoQiang"
  local hostname = trim(read_file("/proc/sys/kernel/hostname") or "")
  local loadraw = trim(read_file("/proc/loadavg") or "")
  local l1, l2, l3 = loadraw:match("^(%S+)%s+(%S+)%s+(%S+)")
  local v4 = parse_ip_addrs("4")
  local v6 = parse_ip_addrs("6")
  local lan4, wan4, lan6, wan6 = nil, nil, nil, nil
  for _, a in ipairs(v4) do
    if a.iface == "br-lan" then lan4 = a end
    if a.iface == "pppoe-wan" or a.iface == "wan" then wan4 = a end
  end
  for _, a in ipairs(v6) do
    if a.iface == "br-lan" then lan6 = a end
    if a.iface == "pppoe-wan" or a.iface == "wan" then wan6 = a end
  end
  local mem = parse_mem()
  local rules = list_ipv6_rules(c)
  local domains = get_address_list(c)
  local up = services_status()
  return {
    model = model,
    hostname = hostname,
    kernel = trim(sh("uname -r")),
    version = v,
    uptime = parse_uptime(),
    load = { tonumber(l1) or 0, tonumber(l2) or 0, tonumber(l3) or 0 },
    memory = mem,
    wan_ipv4 = wan4 and wan4.addr or "",
    wan_ipv4_iface = wan4 and wan4.iface or "",
    wan_ipv6 = wan6 and wan6.addr or "",
    wan_ipv6_iface = wan6 and wan6.iface or "",
    lan_ipv4 = lan4 and lan4.cidr or "",
    lan_ipv6 = lan6 and lan6.cidr or "",
    dns_upstream = upstream_dns(),
    ipv6_firewall = ipv6_firewall_enabled(c),
    ipv6_rules_count = #rules,
    domains_count = #domains,
    leases_count = lease_count(),
    services = up,
    ssh_enabled = trim(sh("pidof dropbear")) ~= "",
    telnet_enabled = trim(sh("pidof telnetd")) ~= "",
    panel_version = VERSION,
    wan_proto = trim(sh("uci -q get network.wan.proto") or ""),
    ipv6_mode = trim(sh("uci -q get ipv6.settings.mode") or ""),
    ipv6_enabled = trim(sh("uci -q get ipv6.settings.enabled") or "") == "1",
    dnat = dnat_summary(),
  }
end

-- ---------------------------------------------------------------------------
-- Devices
-- ---------------------------------------------------------------------------
local function ip_key(ip)
  local a, b, c, d = tostring(ip):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return 9999999999 end
  return tonumber(a) * 16777216 + tonumber(b) * 65536 + tonumber(c) * 256 + tonumber(d)
end

local function is_hex_name(n)
  if not n then return true end
  n = tostring(n)
  return n == "" or (n:match("^[0-9a-fA-F]+$") ~= nil and #n >= 8)
end

local function devices(c)
  local now = os.time()
  local neigh = {}
  for line in sh("ip neigh show"):gmatch("[^\n]+") do
    local ip, mac, state = line:match("^(%S+)%s+.*lladdr%s+(%S+)%s+(%S+)")
    if ip and mac then neigh[ip] = { mac = mac:lower(), state = state } end
  end
  local static = {}
  local all = c:get_all("dhcp") or {}
  for sec, v in pairs(all) do
    if type(v) == "table" and v[".type"] == "host" and v.mac and v.ip then
      local mac = tostring(v.mac):lower()
      static[mac] = { name = tostring(v.name or ""), ip = tostring(v.ip), sec = sec }
    end
  end
  local function online_state(ip)
    local n = neigh[ip]
    local online = n ~= nil and (n.state == "REACHABLE" or n.state == "DELAY" or n.state == "PROBE")
    return online, n and n.state or "UNKNOWN"
  end
  local seen, out = {}, {}
  local raw = read_file("/tmp/dhcp.leases") or ""
  for line in raw:gmatch("[^\n]+") do
    local exp, mac, ip, hostname = line:match("^(%d+)%s+(%S+)%s+(%S+)%s+(%S+)")
    if mac then
      mac = mac:lower()
      seen[mac] = true
      local st = static[mac]
      local dn = hostname
      if dn == "*" or dn == "" then dn = nil end
      if not dn and st and not is_hex_name(st.name) then dn = st.name end
      local online, state = online_state(ip)
      out[#out + 1] = {
        name = dn or (st and st.name ~= "" and st.name or mac),
        hostname = (hostname ~= "*" and hostname) or "",
        ip = ip, mac = mac,
        static = st ~= nil,
        expires = tonumber(exp) or 0,
        remaining = math.max(0, (tonumber(exp) or 0) - now),
        online = online, state = state,
      }
    end
  end
  for mac, st in pairs(static) do
    if not seen[mac] then
      local online, state = online_state(st.ip)
      out[#out + 1] = {
        name = st.name ~= "" and st.name or mac,
        hostname = "", ip = st.ip, mac = mac, static = true, expires = 0, remaining = 0,
        online = online, state = state,
      }
    end
  end
  table.sort(out, function(a, b) return ip_key(a.ip) < ip_key(b.ip) end)
  return out
end

-- ---------------------------------------------------------------------------
-- Diagnostics
-- ---------------------------------------------------------------------------
local function valid_target(t)
  if type(t) ~= "string" then return false end
  t = trim(t)
  if t == "" or #t > 253 then return false end
  if not t:match("^[A-Za-z0-9]") then return false end
  if t:find("[^A-Za-z0-9%.:_%-]") then return false end
  return t
end

local function run_diag(d)
  local kind = trim(tostring(d.kind or ""))
  local target = valid_target(d.target)
  if not target then return nil, "目标地址无效（仅支持域名或 IP）" end
  local out
  if kind == "ping4" then
    out = sh("timeout -t 9 ping -4 -c 3 -W 2 -w 8 " .. target)
  elseif kind == "ping6" then
    out = sh("timeout -t 9 ping -6 -c 3 -W 2 -w 8 " .. target)
  elseif kind == "dns" then
    out = sh("timeout -t 9 nslookup " .. target .. " 127.0.0.1")
  elseif kind == "dns_public" then
    out = sh("timeout -t 9 nslookup " .. target .. " 223.5.5.5")
  elseif kind == "traceroute4" then
    out = sh("timeout -t 18 traceroute -4 -m 10 -w 1 -q 1 " .. target)
  elseif kind == "traceroute6" then
    out = sh("timeout -t 18 traceroute -6 -m 10 -w 1 -q 1 " .. target)
  elseif kind == "http" then
    local port = trim(tostring(d.port or ""))
    if port ~= "" then
      if not port:match("^%d+$") or tonumber(port) < 1 or tonumber(port) > 65535 then return nil, "端口无效（1-65535）" end
    end
    local scheme = (tostring(d.scheme or "") == "https") and "https" or "http"
    local host = target
    if host:find(":", 1, true) and not host:find("%[") then host = "[" .. host .. "]" end
    local url = scheme .. "://" .. host .. (port ~= "" and (":" .. port) or "") .. "/"
    out = sh("timeout -t 14 curl -sS -o /dev/null --connect-timeout 5 --max-time 10 -w 'HTTP 状态: %{http_code}\\n解析 IP: %{remote_ip}\\n连接耗时: %{time_connect}s\\nTLS 握手: %{time_appconnect}s\\n总耗时: %{time_total}s\\n' " .. shq(url))
  else
    return nil, "不支持的诊断类型"
  end
  out = out or ""
  if out == "" then out = "（无输出）" end
  if #out > 20000 then out = out:sub(1, 20000) .. "\n...（输出已截断）" end
  return out
end

-- ---------------------------------------------------------------------------
-- Handlers
-- ---------------------------------------------------------------------------
local handlers = {}

handlers["session"] = function()
  local tok, exp = current_token()
  json_response(200, {
    ok = true, authed = tok ~= nil, expires = exp or 0,
    version = VERSION,
    router = trim(read_file("/proc/xiaoqiang/model") or ""),
    rom = parse_router_version().rom,
  })
end

handlers["login"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local pw = d.password
  if type(pw) ~= "string" or pw == "" then return fail(400, "请输入密码") end
  if not verify_password(pw) then
    sh("sleep 1")
    return fail(403, "密码错误（请使用路由器管理密码 / root 密码）")
  end
  local tok = rand_hex(24)
  local sessions = load_sessions()
  local now = os.time()
  for k, v in pairs(sessions) do
    if tonumber(v) and tonumber(v) < now then sessions[k] = nil end
  end
  -- limit sessions to 8
  local count = 0
  for _ in pairs(sessions) do count = count + 1 end
  if count >= 8 then
    local oldest_k, oldest_v
    for k, v in pairs(sessions) do
      if not oldest_v or tonumber(v) < oldest_v then oldest_k, oldest_v = k, tonumber(v) end
    end
    if oldest_k then sessions[oldest_k] = nil end
  end
  sessions[tok] = now + SESSION_TTL
  save_sessions(sessions)
  json_response(200, { ok = true, expires = now + SESSION_TTL }, {
    "Set-Cookie: " .. COOKIE .. "=" .. tok .. "; Path=/; HttpOnly; SameSite=Strict; Max-Age=" .. SESSION_TTL,
  })
end

handlers["logout"] = function()
  local tok = get_cookie(COOKIE)
  if tok then
    local sessions = load_sessions()
    sessions[tok] = nil
    save_sessions(sessions)
  end
  json_response(200, { ok = true }, { "Set-Cookie: " .. COOKIE .. "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0" })
end

handlers["overview"] = function()
  json_response(200, { ok = true, overview = overview(uci_read()) })
end

-- IPv6 firewall ------------------------------------------------------------
handlers["ipv6/list"] = function()
  local c = uci_read()
  json_response(200, {
    ok = true,
    enabled = ipv6_firewall_enabled(c),
    rules = list_ipv6_rules(c),
    ipv6_mode = tostring(c:get("ipv6", "settings", "mode") or "off"),
    ipv6_enabled = tostring(c:get("ipv6", "settings", "enabled") or "0") == "1",
  })
end

handlers["ipv6/master"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local enable = d.enable == true or tostring(d.enable) == "1"
  local c = uci_read()
  if not c:get("ipv6", "settings") then return fail(400, "未找到 IPv6 配置") end
  uci_run("uci -q set ipv6.settings.firewall=" .. shq(enable and "1" or "0") .. "; uci -q commit ipv6")
  reload_firewall()
  sh("sleep 1")
  local c2 = uci_read()
  json_response(200, { ok = true, enabled = ipv6_firewall_enabled(c2) })
end

handlers["ipv6/save"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local is_new = (type(d.id) ~= "string" or d.id == "")
  local id = is_new and ("mpv6_" .. rand_hex(5)) or tostring(d.id)
  if not id:match("^mpv6_[0-9a-f]+$") then return fail(400, "规则标识无效") end
  local c = uci_read()
  if not is_new then
    local all = c:get_all("firewall") or {}
    if not all[id] or all[id][".type"] ~= "rule" then return fail(404, "规则不存在") end
  end
  local name = trim(tostring(d.name or ""))
  local bad = false
  for i = 1, #name do
    local b = name:byte(i)
    if b < 32 or b == 127 then bad = true end
  end
  if name == "" or #name > 60 or bad then return fail(400, "规则名称无效（1-60 字符，不能含控制字符）") end
  local proto = trim(tostring(d.proto or "both"))
  local proto_opt
  if proto == "tcp" then proto_opt = "tcp"
  elseif proto == "udp" then proto_opt = "udp"
  elseif proto == "both" then proto_opt = "tcp udp"
  else return fail(400, "协议无效") end
  local ports, perr = validate_ports(d.ports)
  if not ports then return fail(400, perr) end
  local dest_ip = trim(tostring(d.dest_ip or ""))
  if dest_ip ~= "" and not valid_ipv6(dest_ip) then return fail(400, "目标 IPv6 地址无效") end
  local scope = trim(tostring(d.scope or "lan"))
  if scope ~= "lan" and scope ~= "router" then return fail(400, "放行对象无效") end
  local enabled = (d.enabled ~= false and tostring(d.enabled) ~= "0")
  local cmds = {
    "uci -q set firewall." .. id .. "=rule",
    "uci -q set firewall." .. id .. ".name=" .. shq("MP: " .. name),
    "uci -q set firewall." .. id .. ".family=ipv6",
    "uci -q set firewall." .. id .. ".src=wan",
    "uci -q set firewall." .. id .. ".proto=" .. shq(proto_opt),
    "uci -q set firewall." .. id .. ".target=ACCEPT",
    "uci -q set firewall." .. id .. ".dest_port=" .. shq(ports),
    "uci -q set firewall." .. id .. ".enabled=" .. shq(enabled and "1" or "0"),
  }
  if scope == "lan" then
    cmds[#cmds + 1] = "uci -q set firewall." .. id .. ".dest=lan"
  else
    cmds[#cmds + 1] = "uci -q delete firewall." .. id .. ".dest"
    dest_ip = ""
  end
  if scope == "lan" and dest_ip ~= "" then
    cmds[#cmds + 1] = "uci -q set firewall." .. id .. ".dest_ip=" .. shq(dest_ip)
  else
    cmds[#cmds + 1] = "uci -q delete firewall." .. id .. ".dest_ip"
  end
  cmds[#cmds + 1] = "uci -q commit firewall"
  uci_run(table.concat(cmds, "; "))
  reload_firewall()
  sh("sleep 1")
  local c2 = uci_read()
  json_response(200, { ok = true, id = id, rules = list_ipv6_rules(c2), enabled = ipv6_firewall_enabled(c2) })
end

handlers["ipv6/delete"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local id = tostring(d.id or "")
  if not id:match("^mpv6_[0-9a-f]+$") then return fail(400, "规则标识无效") end
  local c = uci_read()
  local all = c:get_all("firewall") or {}
  if not all[id] then return fail(404, "规则不存在") end
  uci_run("uci -q delete firewall." .. id .. "; uci -q commit firewall")
  reload_firewall()
  sh("sleep 1")
  local c2 = uci_read()
  json_response(200, { ok = true, rules = list_ipv6_rules(c2), enabled = ipv6_firewall_enabled(c2) })
end

handlers["ipv6/toggle"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local id = tostring(d.id or "")
  if not id:match("^mpv6_[0-9a-f]+$") then return fail(400, "规则标识无效") end
  local c = uci_read()
  local all = c:get_all("firewall") or {}
  if not all[id] or all[id][".type"] ~= "rule" then return fail(404, "规则不存在") end
  local enabled = (d.enabled == true or tostring(d.enabled) == "1")
  uci_run("uci -q set firewall." .. id .. ".enabled=" .. shq(enabled and "1" or "0") .. "; uci -q commit firewall")
  reload_firewall()
  sh("sleep 1")
  local c2 = uci_read()
  json_response(200, { ok = true, rules = list_ipv6_rules(c2), enabled = ipv6_firewall_enabled(c2) })
end

-- Domain redirects ----------------------------------------------------------
handlers["domains/list"] = function()
  local c = uci_read()
  json_response(200, {
    ok = true,
    entries = parse_domain_entries(get_address_list(c)),
    dns_running = trim(sh("pidof dnsmasq")) ~= "",
  })
end

handlers["domains/save"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local domain = trim(tostring(d.domain or "")):lower()
  local ip = trim(tostring(d.ip or ""))
  if not valid_domain(domain) then return fail(400, "域名格式无效") end
  if not valid_ipv4(ip) and not valid_ipv6(ip) then return fail(400, "IP 地址格式无效（支持 IPv4 / IPv6）") end
  local c = uci_read()
  local list, sec = get_address_list(c)
  if not sec then return fail(500, "未找到 dnsmasq 配置") end
  local old = {}
  for i, v in ipairs(list) do old[i] = v end
  local new = {}
  for _, v in ipairs(list) do
    local dpart = tostring(v):match("^/([^/]+)/[^/]+$")
    if not dpart or dpart:lower() ~= domain then new[#new + 1] = v end
  end
  new[#new + 1] = "/" .. domain .. "/" .. ip
  write_domain_list(sec, new)
  if not restart_dnsmasq() then
    write_domain_list(sec, old)
    restart_dnsmasq()
    return fail(500, "dnsmasq 重启失败，已回滚")
  end
  local c2 = uci_read()
  json_response(200, { ok = true, entries = parse_domain_entries(get_address_list(c2)) })
end

handlers["domains/delete"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local raw = d.raw
  local idx = tonumber(d.index or 0)
  local c = uci_read()
  local list, sec = get_address_list(c)
  if not sec then return fail(500, "未找到 dnsmasq 配置") end
  local old = {}
  for i, v in ipairs(list) do old[i] = v end
  local new, removed = {}, false
  for i, v in ipairs(list) do
    if (type(raw) == "string" and v == raw) or (raw == nil and i == idx) then
      removed = true
    else
      new[#new + 1] = v
    end
  end
  if not removed then return fail(404, "未找到该条目") end
  write_domain_list(sec, new)
  if not restart_dnsmasq() then
    write_domain_list(sec, old)
    restart_dnsmasq()
    return fail(500, "dnsmasq 重启失败，已回滚")
  end
  local c2 = uci_read()
  json_response(200, { ok = true, entries = parse_domain_entries(get_address_list(c2)) })
end

-- Devices / diagnostics ------------------------------------------------------
handlers["devices/list"] = function()
  local c = uci_read()
  local list = devices(c)
  json_response(200, { ok = true, devices = arr(list), count = #list, lease_count = lease_count() })
end

handlers["diag/run"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local out, err = run_diag(d)
  if not out then return fail(400, err) end
  json_response(200, { ok = true, output = out })
end

-- Maintenance ---------------------------------------------------------------
handlers["maint/restart_dnsmasq"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local ok = restart_dnsmasq()
  if ok then json_response(200, { ok = true, running = true, message = "dnsmasq 已重启" })
  else fail(500, "dnsmasq 重启失败") end
end

handlers["maint/reload_firewall"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  reload_firewall()
  sh("sleep 1")
  dnat_apply()
  json_response(200, { ok = true, message = "防火墙规则已重载" })
end

-- IPv6 DNAT (port forwarding) ------------------------------------------------
handlers["dnat/list"] = function()
  local devices = devices(uci_read())
  local devs = {}
  for _, d in ipairs(devices) do
    local has6 = false
    if d.ip and d.online then has6 = true end
    devs[#devs + 1] = { name = d.name, ip = d.ip, mac = d.mac, online = d.online, static = d.static }
  end
  json_response(200, { ok = true, state = dnat_summary(), devices = arr(devs) })
end

handlers["dnat/save"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local cfg = load_dnat()
  local is_new = (type(d.id) ~= "string" or d.id == "")
  local id
  if is_new then
    id = "dnat_" .. rand_hex(6)
  else
    id = tostring(d.id)
    if not id:match("^dnat_[0-9a-f]+$") then return fail(400, "规则标识无效") end
  end
  local name = trim(tostring(d.name or ""))
  if name == "" or #name > 60 then return fail(400, "规则名称无效（1-60 字符）") end
  local proto = trim(tostring(d.proto or "tcp"))
  if proto ~= "tcp" and proto ~= "udp" and proto ~= "both" then return fail(400, "协议无效") end
  local ports, perr = validate_ports(d.ports)
  if not ports then return fail(400, perr) end
  local tport = trim(tostring(d.target_port or ""))
  if tport ~= "" then
    if not tport:match("^%d+$") or tonumber(tport) < 1 or tonumber(tport) > 65535 then
      return fail(400, "内网端口无效（1-65535，留空则与外网端口相同）")
    end
  end
  local mode = trim(tostring(d.target_mode or "suffix"))
  if mode ~= "suffix" and mode ~= "ipv6" then return fail(400, "目标模式无效") end
  local target_ipv6 = trim(tostring(d.target_ipv6 or ""))
  local suffix = trim(tostring(d.suffix or ""))
  local target_mac = trim(tostring(d.target_mac or "")):lower()
  if mode == "ipv6" then
    if target_ipv6 == "" then return fail(400, "请填写目标 IPv6 地址") end
    local lan_base = lan_base_now()
    if target_ipv6:sub(1, 1) ~= ":" and not valid_ipv6(target_ipv6) then return fail(400, "目标 IPv6 地址无效") end
    if target_ipv6:sub(1, 1) == ":" then
      if not target_ipv6:match("^:[0-9A-Fa-f:]+$") then return fail(400, "目标 IPv6 后缀无效") end
      suffix = target_ipv6
    else
      local sfx = suffix_from_addr(lan_base, target_ipv6)
      if sfx then suffix = sfx end
    end
  else
    if suffix == "" and target_mac ~= "" then
      suffix = dnat_discover_suffix(target_mac)
      if not suffix or suffix == "" then suffix = "" end
    end
    if suffix == "" then
      return fail(400, "无法确定目标设备的 IPv6 后缀：请填写 IPv6 后缀（如 :70f）或选择 IPv6 地址模式")
    end
    if suffix:sub(1, 1) ~= ":" then suffix = ":" .. suffix end
    if not suffix:match("^:[0-9A-Fa-f:]+$") then return fail(400, "IPv6 后缀无效（应形如 :70f）") end
  end
  local enabled = (d.enabled ~= false and tostring(d.enabled) ~= "0")
  local rule = {
    id = id, name = name, enabled = enabled, proto = proto,
    ports = ports, target_port = tport,
    target_mac = target_mac, suffix = suffix,
    target_mode = mode, target_ipv6 = target_ipv6,
  }
  local replaced = false
  local newrules = {}
  for _, r in ipairs(cfg.rules) do
    if tostring(r.id) == id then newrules[#newrules + 1] = rule; replaced = true
    else newrules[#newrules + 1] = r end
  end
  if not replaced then newrules[#newrules + 1] = rule end
  cfg.rules = newrules
  save_dnat(cfg)
  dnat_apply()
  json_response(200, { ok = true, id = id, state = dnat_summary() })
end

handlers["dnat/delete"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local id = tostring(d.id or "")
  if not id:match("^dnat_[0-9a-f]+$") then return fail(400, "规则标识无效") end
  local cfg = load_dnat()
  local newrules, found = {}, false
  for _, r in ipairs(cfg.rules) do
    if tostring(r.id) == id then found = true else newrules[#newrules + 1] = r end
  end
  if not found then return fail(404, "规则不存在") end
  cfg.rules = newrules
  save_dnat(cfg)
  dnat_apply()
  json_response(200, { ok = true, state = dnat_summary() })
end

handlers["dnat/toggle"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local id = tostring(d.id or "")
  if not id:match("^dnat_[0-9a-f]+$") then return fail(400, "规则标识无效") end
  local cfg = load_dnat()
  local found = false
  local enabled = (d.enabled == true or tostring(d.enabled) == "1")
  for _, r in ipairs(cfg.rules) do
    if tostring(r.id) == id then r.enabled = enabled; found = true end
  end
  if not found then return fail(404, "规则不存在") end
  save_dnat(cfg)
  dnat_apply()
  json_response(200, { ok = true, state = dnat_summary() })
end

handlers["dnat/apply"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  sh("rm -f " .. TMP .. "/dnat.state")
  dnat_apply()
  json_response(200, { ok = true, state = dnat_summary() })
end

handlers["dnat/mode"] = function()
  if not is_ajax() then return fail(403, "非法请求") end
  local d = read_body()
  local mode = trim(tostring(d.mode or ""))
  if mode ~= "dnat" and mode ~= "relay" then return fail(400, "模式无效（dnat / relay）") end
  local cfg = load_dnat()
  cfg.mode = mode
  save_dnat(cfg)
  sh("rm -f " .. TMP .. "/dnat.state")
  dnat_apply()
  json_response(200, { ok = true, state = dnat_summary() })
end

-- ---------------------------------------------------------------------------
-- Dispatch
-- ---------------------------------------------------------------------------
local qs = os.getenv("QUERY_STRING") or ""
local action = urldecode(qs:match("a=([^&]+)") or "")

if not action or action == "" then
  fail(400, "missing action")
  return
end

if action ~= "session" and action ~= "login" and action ~= "logout" then
  local tok = current_token()
  if not tok then
    fail(401, "未登录或会话已过期")
    return
  end
end

local h = handlers[action]
if not h then
  fail(404, "unknown action: " .. action)
  return
end

local ok, err = pcall(h)
if not ok then
  local msg = tostring(err):gsub("[\r\n]+", " ")
  fail(500, "服务器内部错误: " .. msg)
end
