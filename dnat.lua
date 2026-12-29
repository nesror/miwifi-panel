#!/usr/bin/lua
-- MiWiFi Enhanced Panel - IPv6 port forwarding (DNAT / hardware-offload-compatible relay)
-- Config: /data/miwifi-panel/dnat.json
--   { "mode": "dnat" | "relay", "rules": [ {id,name,enabled,proto,ports,target_port,
--     target_mode,target_ipv6,target_mac,suffix}, ... ] }
--
-- mode "dnat" (default):
--   ip6tables nat PREROUTING MP_DNAT: DNAT WAN:<port> -> [device IPv6]:<target_port>
--   + hairpin DNAT for LAN clients using the WAN address, MASQUERADE for hairpin,
--   filter FORWARD MP_DNAT_FWD accepts DNAT'ed flows.
--   MTK IPv6 hardware offload (HNAT) bypasses reverse-NAT, so it is disabled while
--   any rule is active in this mode.
--
-- mode "relay" (compatible with hardware acceleration):
--   REDIRECT WAN:<port> -> router local listener (relay.lua), relay forwards to the
--   device. Connections terminate on the router, so hardware offload can stay ON
--   (only the forwarded ports use the CPU).
--
-- Called by: boot.sh (firewall include), cron (every minute), api.lua after edits.

local DIR = "/data/miwifi-panel"
local TMP = "/tmp/miwifi-panel"
local DNAT_JSON = DIR .. "/dnat.json"
local RELAY_LUA = DIR .. "/relay.lua"
local RELAY_RUN = DIR .. "/relay-run.sh"
local RELAY_RULES = TMP .. "/relay.rules"
local RELAY_PID = TMP .. "/relay.pid"
local HNAT_IPV6 = "/sys/kernel/debug/hnat/ipv6_toggle"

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

local function read_file(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(p, s)
  local f = io.open(p, "wb")
  if not f then return false end
  f:write(s)
  f:close()
  return true
end

local function shq(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function valid_ipv6(ip)
  if type(ip) ~= "string" then return false end
  if #ip < 2 or #ip > 45 then return false end
  if not ip:find(":") then return false end
  if ip:find("[^0-9A-Fa-f:%.]") then return false end
  return true
end

local function get_wan_dev()
  local out = sh("ip -6 route show default 2>/dev/null")
  for line in out:gmatch("[^\n]+") do
    local dev = line:match("dev%s+(%S+)")
    if dev then return dev end
  end
  return "pppoe-wan"
end

local function get_if_ipv6(dev)
  local out = sh("ip -6 -o addr show dev " .. shq(dev) .. " scope global 2>/dev/null")
  for line in out:gmatch("[^\n]+") do
    local addr = line:match("inet6%s+([^/%s]+)/")
    if addr then return addr end
  end
  return ""
end

local function get_lan_prefix()
  local out = sh("ip -6 route show dev br-lan 2>/dev/null")
  for line in out:gmatch("[^\n]+") do
    local p = line:match("^([0-9A-Fa-f:]+/%d+)")
    if p and not p:match("^fe80") and not p:match("^fd") and not p:match("^ff") then
      local base = p:gsub("/.*$", ""):gsub(":+$", "")
      return base, p
    end
  end
  local out2 = sh("ip -6 -o addr show dev br-lan scope global 2>/dev/null")
  for line in out2:gmatch("[^\n]+") do
    local addr, plen = line:match("inet6%s+([^/%s]+)/(%d+)")
    if addr and plen == "64" then
      local base = addr:match("^(.-):[0-9A-Fa-f]*:[0-9A-Fa-f]*$")
      if base then return base, base .. "::/64" end
    end
  end
  return nil, nil
end

local function discover_suffix(mac, base)
  if not mac or mac == "" or not base then return nil end
  mac = mac:lower()
  local best
  for line in sh("ip -6 neigh show 2>/dev/null"):gmatch("[^\n]+") do
    local addr, llmac = line:match("^(%S+)%s+dev%s+%S+%s+lladdr%s+(%S+)")
    if addr and llmac and llmac:lower() == mac and addr:sub(1, #base) == base then
      local suffix = addr:sub(#base + 1)
      if suffix:match("^:[0-9A-Fa-f:]+$") and (not best or #suffix < #best) then best = suffix end
    end
  end
  return best
end

local function join_prefix(base, host)
  if type(base) ~= "string" or base == "" then return nil end
  base = base:gsub("/.*$", "")
  host = trim(tostring(host or ""))
  if host == "" then return nil end
  local h = host:gsub("^:+", "")
  if h == "" then return nil end
  return base:gsub(":+$", "") .. "::" .. h
end

local function norm_ports(s)
  s = trim(tostring(s or "")):gsub("[,，;；]", " ")
  local out = {}
  for tok in s:gmatch("%S+") do
    local a, b = tok:match("^(%d+)[%-:](%d+)$")
    if a then
      a, b = tonumber(a), tonumber(b)
      if not a or not b or a < 1 or b > 65535 or a > b then return nil end
      out[#out + 1] = tostring(a) .. ":" .. tostring(b)
    elseif tok:match("^%d+$") then
      local n = tonumber(tok)
      if not n or n < 1 or n > 65535 then return nil end
      out[#out + 1] = tostring(n)
    else
      return nil
    end
  end
  if #out == 0 or #out > 64 then return nil end
  return out
end

-- expand "8000:8100" or "8123" tokens into individual port numbers (capped)
local function expand_ports(tokens, cap)
  local out, seen = {}, {}
  for _, tok in ipairs(tokens or {}) do
    local a, b = tok:match("^(%d+):(%d+)$")
    if a then
      for p = tonumber(a), tonumber(b) do
        if #out >= cap then return nil end
        if not seen[p] then seen[p] = true; out[#out + 1] = p end
      end
    else
      local p = tonumber(tok)
      if #out >= cap then return nil end
      if p and not seen[p] then seen[p] = true; out[#out + 1] = p end
    end
  end
  return out
end

local function load_cfg()
  local raw = read_file(DNAT_JSON)
  if not raw or trim(raw) == "" then return { mode = "dnat", rules = {} } end
  local ok, t = pcall(function() return require("cjson").decode(raw) end)
  if ok and type(t) == "table" and type(t.rules) == "table" then
    t.mode = (t.mode == "relay") and "relay" or "dnat"
    return t
  end
  return { mode = "dnat", rules = {} }
end

local function set_ipv6_hnat(enable)
  local f = io.open(HNAT_IPV6, "w")
  if not f then return false end
  f:write(enable and "1" or "0")
  f:close()
  return true
end

local function get_ipv6_hnat()
  local f = io.open(HNAT_IPV6, "r")
  if not f then return nil end
  local s = f:read("*a") or ""
  f:close()
  return s:gsub("%s", "") == "1"
end

local function relay_pid()
  local pid = trim(read_file(RELAY_PID) or "")
  if pid == "" then return nil end
  if not pid:match("^%d+$") then return nil end
  local alive = trim(sh("kill -0 " .. pid .. " 2>/dev/null && echo yes"))
  if alive == "yes" and trim(sh("grep -q relay.lua /proc/" .. pid .. "/cmdline 2>/dev/null && echo yes")) == "yes" then
    return pid
  end
  return nil
end

local function relay_running()
  if relay_pid() then return true end
  local pids = trim(sh("ps w | grep 'relay.lua' | grep -v grep | awk '{print $1}'"))
  return pids ~= ""
end

local function ensure_relay(need)
  local running = relay_running()
  if need and not running then
    sh("mkdir -p " .. TMP)
    -- IMPORTANT: start the daemon with os.execute (not io.popen/sh()).
    -- io.popen waits for EOF on its pipe; a background daemon that inherited the
    -- pipe's write end would keep it open forever and hang the caller.
    -- Also close fd 3 (the flock lock held by dnat-run.sh) so the daemon does not
    -- keep dnat.lockfile locked after this process exits.
    os.execute("start-stop-daemon -S -b -m -p " .. shq(RELAY_PID) .. " -x /usr/bin/lua -- " .. shq(RELAY_LUA)
      .. " </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &")
    for _ = 1, 10 do
      sh("sleep 0.3")
      if relay_pid() then break end
    end
    return relay_running()
  elseif not need and running then
    local pid = relay_pid()
    if pid then sh("kill " .. pid .. " 2>/dev/null") end
    sh("pkill -f 'relay.lua' 2>/dev/null")
    sh("sleep 0.3")
    os.remove(RELAY_PID)
    return false
  end
  return running
end

-- ---------------------------------------------------------------------------
-- resolve targets
-- ---------------------------------------------------------------------------
local function resolve_rules(cfg, lan_base)
  local resolved = {}
  local active = 0
  for _, r in ipairs(cfg.rules) do
    local enabled = (r.enabled ~= false and tostring(r.enabled) ~= "0")
    local target6, note = nil, nil
    if enabled then
      if tostring(r.target_mode or "suffix") == "ipv6" then
        local v = trim(tostring(r.target_ipv6 or ""))
        if v:sub(1, 1) == ":" then
          if lan_base then target6 = join_prefix(lan_base, v) else note = "LAN IPv6 前缀未就绪" end
        elseif valid_ipv6(v) then
          target6 = v
        else
          note = "目标 IPv6 地址无效"
        end
      else
        local suffix = trim(tostring(r.suffix or ""))
        if suffix == "" then suffix = discover_suffix(tostring(r.target_mac or ""), lan_base) or "" end
        if suffix ~= "" then
          if suffix:sub(1, 1) ~= ":" then suffix = ":" .. suffix end
          if not suffix:match("^:[0-9A-Fa-f:]+$") then
            note = "IPv6 后缀无效"
          elseif not lan_base then
            note = "LAN IPv6 前缀未就绪"
          else
            target6 = join_prefix(lan_base, suffix)
          end
        else
          note = "无法解析目标设备的 IPv6 后缀"
        end
      end
      if target6 then
        local ports = norm_ports(r.ports)
        local proto = tostring(r.proto or "tcp")
        local tport = trim(tostring(r.target_port or ""))
        if not ports then note = "端口格式无效"; target6 = nil
        elseif proto ~= "tcp" and proto ~= "udp" and proto ~= "both" then note = "协议无效"; target6 = nil
        elseif tport ~= "" and not tport:match("^%d+$") then note = "内网端口无效"; target6 = nil
        elseif tport ~= "" and (tonumber(tport) < 1 or tonumber(tport) > 65535) then note = "内网端口超出范围"; target6 = nil
        end
      end
      if target6 then active = active + 1 end
    end
    resolved[#resolved + 1] = { r = r, enabled = enabled, target6 = target6, note = note or "" }
  end
  return resolved, active
end

-- ---------------------------------------------------------------------------
-- build the shell script for one mode
-- ---------------------------------------------------------------------------
local function base_cleanup(c)
  local function ad(x) c[#c + 1] = x end
  ad("while ip6tables -t nat -C PREROUTING -m comment --comment miwifi-panel-dnat -j MP_DNAT 2>/dev/null; do ip6tables -t nat -D PREROUTING -m comment --comment miwifi-panel-dnat -j MP_DNAT; done")
  ad("while ip6tables -t nat -C POSTROUTING -m comment --comment miwifi-panel-dnat -j MP_DNAT_POST 2>/dev/null; do ip6tables -t nat -D POSTROUTING -m comment --comment miwifi-panel-dnat -j MP_DNAT_POST; done")
  ad("while ip6tables -C FORWARD -m comment --comment miwifi-panel-dnat -j MP_DNAT_FWD 2>/dev/null; do ip6tables -D FORWARD -m comment --comment miwifi-panel-dnat -j MP_DNAT_FWD; done")
  ad("while ip6tables -C INPUT -m comment --comment miwifi-panel-relay -j MP_RELAY_IN 2>/dev/null; do ip6tables -D INPUT -m comment --comment miwifi-panel-relay -j MP_RELAY_IN; done")
  ad("ip6tables -t nat -N MP_DNAT 2>/dev/null; ip6tables -t nat -F MP_DNAT")
  ad("ip6tables -t nat -N MP_DNAT_POST 2>/dev/null; ip6tables -t nat -F MP_DNAT_POST")
  ad("ip6tables -N MP_DNAT_FWD 2>/dev/null; ip6tables -F MP_DNAT_FWD")
  ad("ip6tables -N MP_RELAY_IN 2>/dev/null; ip6tables -F MP_RELAY_IN")
end

local function build_dnat_mode(c, resolved, lan_cidr, wan_dev, wan6)
  local active = 0
  for _, x in ipairs(resolved) do if x.enabled and x.target6 then active = active + 1 end end
  if active == 0 then return end
  local function ad(x) c[#c + 1] = x end
  ad("ip6tables -t nat -I PREROUTING 1 -m comment --comment miwifi-panel-dnat -j MP_DNAT")
  ad("ip6tables -t nat -I POSTROUTING 1 -m comment --comment miwifi-panel-dnat -j MP_DNAT_POST")
  ad("ip6tables -I FORWARD 1 -m comment --comment miwifi-panel-dnat -j MP_DNAT_FWD")
  ad("ip6tables -A MP_DNAT_FWD -m conntrack --ctstate DNAT -j ACCEPT")

  for _, x in ipairs(resolved) do
    if x.enabled and x.target6 then
      local r = x.r
      local proto = tostring(r.proto or "tcp")
      local protos = (proto == "both") and { "tcp", "udp" } or { proto }
      local ports = norm_ports(r.ports) or {}
      local tport = trim(tostring(r.target_port or ""))
      for _, p in ipairs(protos) do
        for _, pt in ipairs(ports) do
          local to = "[" .. x.target6 .. "]" .. ((tport ~= "") and (":" .. tport) or "")
          ad(string.format("ip6tables -t nat -A MP_DNAT -i %s -p %s --dport %s -m comment --comment miwifi-panel-dnat -j DNAT --to-destination %s",
            shq(wan_dev), p, pt, shq(to)))
          if wan6 ~= "" and valid_ipv6(wan6) then
            ad(string.format("ip6tables -t nat -A MP_DNAT -i br-lan -d %s -p %s --dport %s -m comment --comment miwifi-panel-dnat-hairpin -j DNAT --to-destination %s",
              shq(wan6), p, pt, shq(to)))
          end
        end
      end
    end
  end
  if lan_cidr and lan_cidr ~= "" then
    ad(string.format("ip6tables -t nat -A MP_DNAT_POST -s %s -o br-lan -m conntrack --ctstate DNAT -j MASQUERADE", shq(lan_cidr)))
  end
end

-- returns relay rule list for relay mode
local function build_relay_mode(c, resolved, wan_dev, wan6)
  local function ad(x) c[#c + 1] = x end
  local rr = {}
  local any = false
  for _, x in ipairs(resolved) do
    if x.enabled and x.target6 then
      local r = x.r
      local proto = tostring(r.proto or "tcp")
      local protos = (proto == "both") and { "tcp", "udp" } or { proto }
      local ports = expand_ports(norm_ports(r.ports), 64)
      if ports then
        local tport = trim(tostring(r.target_port or ""))
        for _, p in ipairs(protos) do
          for _, port in ipairs(ports) do
            any = true
            rr[#rr + 1] = {
              listen = port, proto = p, target = x.target6,
              target_port = tonumber(tport ~= "" and tport or port),
              name = tostring(r.name or ""),
            }
          end
        end
      end
    end
  end
  if not any then return rr end
  ad("ip6tables -t nat -I PREROUTING 1 -m comment --comment miwifi-panel-dnat -j MP_DNAT")
  ad("ip6tables -I INPUT 1 -m comment --comment miwifi-panel-relay -j MP_RELAY_IN")

  -- dedupe by proto+port to avoid duplicate ip6tables rules
  local seen = {}
  for _, e in ipairs(rr) do
    local key = e.proto .. "|" .. e.listen
    if not seen[key] then
      seen[key] = true
      ad(string.format("ip6tables -t nat -A MP_DNAT -i %s -p %s --dport %d -m comment --comment miwifi-panel-relay -j REDIRECT --to-ports %d",
        shq(wan_dev), e.proto, e.listen, e.listen))
      if wan6 ~= "" and valid_ipv6(wan6) then
        ad(string.format("ip6tables -t nat -A MP_DNAT -i br-lan -d %s -p %s --dport %d -m comment --comment miwifi-panel-relay-hairpin -j REDIRECT --to-ports %d",
          shq(wan6), e.proto, e.listen, e.listen))
      end
      -- NOTE: do not use `-m conntrack --ctstate DNAT` here: on this firmware
      -- REDIRECT'ed WAN connections do not match that condition in the INPUT
      -- hook, so they fell through to fw3's reject rule (TCP RST). The relay
      -- sockets listen only on these exact ports and REDIRECT rewrites the
      -- destination port to the same value, so match by protocol + port.
      ad(string.format("ip6tables -A MP_RELAY_IN -p %s --dport %d -m comment --comment miwifi-panel-relay -j ACCEPT", e.proto, e.listen))
    end
  end
  return rr
end

-- ---------------------------------------------------------------------------
-- main
-- ---------------------------------------------------------------------------
local function apply()
  sh("mkdir -p " .. TMP)
  local cfg = load_cfg()
  local mode = cfg.mode or "dnat"
  local wan_dev = get_wan_dev()
  local wan6 = get_if_ipv6(wan_dev)
  local lan_base, lan_cidr = get_lan_prefix()
  local resolved, active = resolve_rules(cfg, lan_base)

  local old_raw = read_file(TMP .. "/dnat.state")
  local old = nil
  if old_raw then
    local ok, t = pcall(function() return require("cjson").decode(old_raw) end)
    if ok and type(t) == "table" then old = t end
  end

  -- fingerprint of desired state
  -- "r2": rule-schema version; bump when the generated ip6tables rules change so
  -- existing installs rebuild once instead of keeping the old rules.
  local parts = { "r2", mode, wan_dev, wan6 or "", tostring(lan_base), tostring(lan_cidr), tostring(active) }
  for _, x in ipairs(resolved) do
    if x.enabled and x.target6 then
      parts[#parts + 1] = x.r.id .. "|" .. tostring(x.r.proto) .. "|" .. tostring(x.r.ports) .. "|" .. tostring(x.r.target_port or "") .. "|" .. x.target6 .. "|" .. tostring(x.r.name or "")
    end
  end
  local fingerprint = table.concat(parts, ";")

  local function jumps_ok(m)
    if m == "relay" then
      if not sh("ip6tables -t nat -S PREROUTING 2>/dev/null"):find("miwifi-panel-dnat", 1, true) then return false end
      if not sh("ip6tables -S INPUT 2>/dev/null"):find("miwifi-panel-relay", 1, true) then return false end
      if not sh("ip6tables -t nat -S MP_DNAT 2>/dev/null"):find("REDIRECT", 1, true) then return false end
      return true
    else
      if not sh("ip6tables -t nat -S PREROUTING 2>/dev/null"):find("miwifi-panel-dnat", 1, true) then return false end
      if not sh("ip6tables -t nat -S POSTROUTING 2>/dev/null"):find("miwifi-panel-dnat", 1, true) then return false end
      if not sh("ip6tables -S FORWARD 2>/dev/null"):find("miwifi-panel-dnat", 1, true) then return false end
      if not sh("ip6tables -t nat -S MP_DNAT 2>/dev/null"):find("DNAT", 1, true) then return false end
      return true
    end
  end

  local relay_needed = (mode == "relay" and active > 0)

  -- fast path: nothing changed, rules still in place, relay still as expected
  if old and old.fingerprint == fingerprint then
    local ok_rules = (active == 0) or (old.mode == "dnat" and old.active == 0) or jumps_ok(mode)
    local ok_relay = (not relay_needed) or relay_running()
    if ok_rules and ok_relay then
      -- Do NOT touch the HNAT toggle here. Writing it re-triggers the driver's
      -- hook-enable path (clears the hardware flow table and logs a kernel
      -- message) every time this script runs, i.e. once a minute from cron.
      -- Only write the toggle when the desired state actually changes, below.
      return old
    end
  end

  -- 1) actual firewall script (also collects relay entries)
  local c = {}
  base_cleanup(c)
  local rr = {}
  if mode == "relay" then
    rr = build_relay_mode(c, resolved, wan_dev, wan6)
  else
    build_dnat_mode(c, resolved, lan_cidr, wan_dev, wan6)
  end
  sh(table.concat(c, "\n"))

  -- 2) relay rules file + daemon
  local relay_rules = { rules = {} }
  if relay_needed then
    for _, e in ipairs(rr) do relay_rules.rules[#relay_rules.rules + 1] = e end
  end
  write_file(RELAY_RULES, require("cjson").encode(relay_rules))
  local relay_ok = ensure_relay(relay_needed)

  -- 3) HNAT state
  -- desired value: relay mode keeps IPv6 offload on; direct DNAT with active
  -- rules turns it off; otherwise leave it alone (or restore if we disabled it).
  local old_written = old and tostring(old.hnat_written or "")
  local desired_hnat = nil
  local hnat_disabled = false
  if mode == "relay" then
    desired_hnat = "1"
    hnat_disabled = false
  elseif active > 0 then
    desired_hnat = "0"
    hnat_disabled = true
  else
    if old and old.hnat_disabled_by_panel then desired_hnat = "1" end
    hnat_disabled = false
  end
  local hnat_written = old_written
  if desired_hnat ~= nil and desired_hnat ~= old_written then
    set_ipv6_hnat(desired_hnat == "1")
    hnat_written = desired_hnat
  elseif desired_hnat ~= nil then
    hnat_written = desired_hnat
  end

  local state_rules = {}
  for _, x in ipairs(resolved) do
    state_rules[#state_rules + 1] = {
      id = x.r.id, enabled = x.enabled, target6 = x.target6 or "", note = x.note or "",
    }
  end

  -- hnat_ipv6_offload: the debugfs toggle file reads back empty on this firmware,
  -- so report the effective state derived from what we just configured.
  local offload_on = false
  if mode == "relay" then
    offload_on = true
  elseif active == 0 then
    offload_on = not (old and old.hnat_disabled_by_panel)
  end
  local state = {
    applied_at = os.time(),
    mode = mode,
    wan_dev = wan_dev, wan6 = wan6,
    lan_prefix = lan_base and (lan_base .. "::/64") or "",
    lan_cidr = lan_cidr or "",
    active = active,
    rules = state_rules,
    hnat_disabled_by_panel = hnat_disabled,
    hnat_written = hnat_written,
    hnat_ipv6_offload = offload_on,
    relay_running = relay_ok,
    fingerprint = fingerprint,
    ok = true,
  }
  write_file(TMP .. "/dnat.state", require("cjson").encode(state))
  return state
end

local state = apply()
if #arg > 0 and (arg[1] == "--print" or arg[1] == "--force") then
  print(require("cjson").encode(state))
end
