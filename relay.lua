#!/usr/bin/lua
-- MiWiFi Enhanced Panel - IPv6 port-forward relay (compatible with hardware offload)
-- Listens on [::]:<listen port> and forwards TCP/UDP to the real LAN target.
-- Rules come from /tmp/miwifi-panel/relay.rules (written by dnat.lua); reloaded on change.
-- Why: MTK HNAT offload bypasses reverse-NAT for IPv6 DNAT flows; connections that
-- terminate on the router itself avoid offload, so IPv6 hardware acceleration can stay on.

local socket = require("socket")
local cjson = require("cjson")

local RULES_FILE = "/tmp/miwifi-panel/relay.rules"
local LOG_FILE = "/tmp/miwifi-panel/relay.log"
local CONN_IDLE = 300
local UDP_IDLE = 90
local MAX_PENDING = 512 * 1024
local LOG_MAX = 256 * 1024      -- rotate relay.log when it grows past 256 KiB (it lives in RAM)

local function log(msg)
  -- size check: keep the log bounded so a long-running relay never fills tmpfs
  local probe = io.open(LOG_FILE, "rb")
  if probe then
    local size = probe:seek("end")
    probe:close()
    if size and size > LOG_MAX then
      os.rename(LOG_FILE, LOG_FILE .. ".1")   -- keep one previous file, drop the older one
    end
  end
  local f = io.open(LOG_FILE, "a")
  if f then f:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n"); f:close() end
end

-------------------------------------------------------------------------------
-- listeners
-------------------------------------------------------------------------------
local tcp_listeners = {}   -- listen port -> { sock, target, target_port, name }
local udp_listeners = {}

local function apply_listeners(want_tcp, want_udp)
  for port, l in pairs(tcp_listeners) do
    local w = want_tcp[port]
    if not w or l.target ~= w.target or l.target_port ~= w.target_port then
      pcall(function() l.sock:close() end)
      tcp_listeners[port] = nil
      log("tcp listener closed " .. port)
    end
  end
  for port, w in pairs(want_tcp) do
    if not tcp_listeners[port] then
      local s, err = socket.tcp6()
      if s then
        s:setoption("reuseaddr", true)
        s:settimeout(0)
        local ok, berr = s:bind("::", port)
        if ok and s:listen(128) then
          tcp_listeners[port] = { sock = s, port = port, target = w.target, target_port = w.target_port, name = w.name }
          log(string.format("tcp listen :%d -> [%s]:%d (%s)", port, w.target, w.target_port, tostring(w.name)))
        else
          log("tcp listen failed :" .. port .. " " .. tostring(berr)); pcall(function() s:close() end)
        end
      else
        log("tcp6 failed: " .. tostring(err))
      end
    end
  end
  for port, l in pairs(udp_listeners) do
    local w = want_udp[port]
    if not w or l.target ~= w.target or l.target_port ~= w.target_port then
      pcall(function() l.sock:close() end)
      udp_listeners[port] = nil
      log("udp listener closed " .. port)
    end
  end
  for port, w in pairs(want_udp) do
    if not udp_listeners[port] then
      local s, err = socket.udp6()
      if s then
        s:setoption("reuseaddr", true)
        s:settimeout(0)
        local ok, berr = s:bind("::", port)
        if ok then
          udp_listeners[port] = { sock = s, port = port, target = w.target, target_port = w.target_port, name = w.name }
          log(string.format("udp listen :%d -> [%s]:%d (%s)", port, w.target, w.target_port, tostring(w.name)))
        else
          log("udp bind failed :" .. port .. " " .. tostring(berr)); pcall(function() s:close() end)
        end
      else
        log("udp6 failed: " .. tostring(err))
      end
    end
  end
end

-------------------------------------------------------------------------------
-- TCP relay
-------------------------------------------------------------------------------
local conns = {}      -- ordered list
local by_sock = {}    -- sock -> conn (weak keys so closed socks don't leak)

local function remove_conn(conn, why)
  if conn.closed then return end
  conn.closed = true
  pcall(function() conn.client:close() end)
  pcall(function() conn.target:close() end)
  by_sock[conn.client] = nil
  by_sock[conn.target] = nil
  log(string.format("tcp close %s:%d (%s)", tostring(conn.remote or "?"), conn.lport, tostring(why)))
end

local function new_conn(listener)
  local client = listener.sock:accept()
  if not client then return end
  client:settimeout(0)
  local ok, ip, port = pcall(function() return client:getpeername() end)
  local conn = {
    client = client, lport = listener.port, remote = ip and (ip .. ":" .. tostring(port)) or "?",
    target_info = listener, c2t = {}, t2c = {}, c_eof = false, t_eof = false,
    connecting = true, last = socket.gettime(), closed = false,
  }
  local t = socket.tcp6()
  if not t then remove_conn(conn, "no tcp6"); return end
  t:settimeout(0)
  conn.target = t
  local r, err = t:connect(listener.target, listener.target_port)
  if r == 1 then conn.connecting = false
  elseif err ~= "timeout" then
    log("tcp connect err " .. tostring(err))
    remove_conn(conn, "connect " .. tostring(err)); return
  end
  by_sock[client] = conn
  by_sock[t] = conn
  conns[#conns + 1] = conn
end

local function flush(conn, sock, q)
  if #q == 0 then return true end
  local data = table.concat(q)
  local n, err, last = sock:send(data)
  local sent = n or last or 0
  if sent > 0 then
    local rest = data:sub(sent + 1)
    for i = #q, 1, -1 do q[i] = nil end
    if #rest > 0 then q[1] = rest end
  end
  if n then return true end
  if err == "timeout" then return true end
  return false, err
end

local function pump_tcp(recvt, sendt)
  for _, l in pairs(tcp_listeners) do recvt[#recvt + 1] = l.sock end
  for _, c in ipairs(conns) do
    if c.connecting then
      sendt[#sendt + 1] = c.target
    else
      if not c.c_eof then recvt[#recvt + 1] = c.client end
      if not c.t_eof then recvt[#recvt + 1] = c.target end
      if #c.t2c > 0 then sendt[#sendt + 1] = c.client end
      if #c.c2t > 0 then sendt[#sendt + 1] = c.target end
    end
  end
end

local function tcp_read(sock)
  -- is it a listener?
  for port, l in pairs(tcp_listeners) do
    if l.sock == sock then
      while true do
        local before = #conns
        new_conn(l)
        if #conns == before then break end
      end
      return
    end
  end
  local conn = by_sock[sock]
  if not conn or conn.closed or conn.connecting then return end
  local q = (sock == conn.client) and conn.c2t or conn.t2c
  if #q > MAX_PENDING then return end
  local data, err, partial = sock:receive(65536)
  local d = data or partial
  if d and #d > 0 then q[#q + 1] = d; conn.last = socket.gettime() end
  if err == "closed" then
    if sock == conn.client then conn.c_eof = true; pcall(function() conn.client:shutdown("send") end)
    else conn.t_eof = true; pcall(function() conn.target:shutdown("send") end) end
  elseif err and err ~= "timeout" then
    remove_conn(conn, "read " .. tostring(err))
  end
end

local function tcp_write(sock)
  local conn = by_sock[sock]
  if not conn or conn.closed then return end
  if conn.connecting then
    local ok, ip = pcall(function() return conn.target:getpeername() end)
    if ok and ip then
      conn.connecting = false
      conn.last = socket.gettime()
    else
      if socket.gettime() - conn.last > 6 then remove_conn(conn, "connect timeout") end
      return
    end
  end
  if sock == conn.target and #conn.c2t > 0 then
    local ok, err = flush(conn, conn.target, conn.c2t)
    if not ok then remove_conn(conn, "send target " .. tostring(err)) end
  elseif sock == conn.client and #conn.t2c > 0 then
    local ok, err = flush(conn, conn.client, conn.t2c)
    if not ok then remove_conn(conn, "send client " .. tostring(err)) end
  end
  conn.last = socket.gettime()
end

local function tcp_gc()
  local now = socket.gettime()
  local i = 1
  while i <= #conns do
    local c = conns[i]
    if c.closed then
      table.remove(conns, i)
    else
      if c.c_eof and c.t_eof and #c.c2t == 0 and #c.t2c == 0 then
        remove_conn(c, "eof"); table.remove(conns, i)
      elseif now - c.last > CONN_IDLE then
        remove_conn(c, "idle"); table.remove(conns, i)
      else
        i = i + 1
      end
    end
  end
end

-------------------------------------------------------------------------------
-- UDP relay
-------------------------------------------------------------------------------
local udp_clients = {}   -- key -> { sock, listener, cip, cport, last }

local function udp_readable(sock)
  for port, l in pairs(udp_listeners) do
    if l.sock == sock then
      while true do
        local data, ip, cport = sock:receivefrom()
        if not data then break end
        local key = l.port .. "|" .. ip .. "|" .. cport
        local uc = udp_clients[key]
        local now = socket.gettime()
        if not uc then
          local us = socket.udp6()
          if us then
            us:settimeout(0)
            local ok = us:connect(l.target, l.target_port)
            if ok then
              uc = { sock = us, listener = l, cip = ip, cport = cport, last = now }
              udp_clients[key] = uc
            else
              pcall(function() us:close() end)
            end
          end
        end
        if uc then
          uc.last = now
          local ok = uc.sock:send(data)
          if not ok then pcall(function() uc.sock:close() end); udp_clients[key] = nil end
        end
      end
      return
    end
  end
  for key, uc in pairs(udp_clients) do
    if uc.sock == sock then
      local data = sock:receive()
      if data then uc.listener.sock:sendto(data, uc.cip, uc.cport) end
      uc.last = socket.gettime()
      return
    end
  end
end

local function udp_gc()
  local now = socket.gettime()
  for key, uc in pairs(udp_clients) do
    if now - uc.last > UDP_IDLE then
      pcall(function() uc.sock:close() end)
      udp_clients[key] = nil
    end
  end
end

-------------------------------------------------------------------------------
-- main loop
-------------------------------------------------------------------------------
os.execute("mkdir -p /tmp/miwifi-panel")

local last_raw = nil
local last_check = 0
local want_tcp, want_udp = {}, {}

local function reload_config(force)
  local now = socket.gettime()
  if not force and now - last_check < 1 then return end
  last_check = now
  local f = io.open(RULES_FILE, "rb")
  local raw = f and (f:read("*a") or "") or ""
  if f then f:close() end
  if raw == last_raw and not force then return end
  last_raw = raw
  want_tcp, want_udp = {}, {}
  local ok, t = pcall(function() return cjson.decode(raw) end)
  if ok and type(t) == "table" and type(t.rules) == "table" then
    for _, r in ipairs(t.rules) do
      local proto = tostring(r.proto or "tcp")
      local listen = tonumber(r.listen)
      local target = tostring(r.target or "")
      local tport = tonumber(r.target_port or 0)
      if listen and target ~= "" and tport and tport > 0 then
        if proto == "tcp" and not want_tcp[listen] then
          want_tcp[listen] = { target = target, target_port = tport, name = r.name }
        elseif proto == "udp" and not want_udp[listen] then
          want_udp[listen] = { target = target, target_port = tport, name = r.name }
        end
      end
    end
  end
  apply_listeners(want_tcp, want_udp)
end

reload_config(true)

while true do
  local ok, err = pcall(function()
    reload_config(false)
    tcp_gc()
    udp_gc()
    local recvt, sendt = {}, {}
    pump_tcp(recvt, sendt)
    for _, l in pairs(udp_listeners) do recvt[#recvt + 1] = l.sock end
    for _, uc in pairs(udp_clients) do recvt[#recvt + 1] = uc.sock end
    local r, w = socket.select(recvt, sendt, 0.5)
    if r then
      for _, s in ipairs(r) do
        -- decide TCP vs UDP: UDP listeners/client socks are known
        local is_udp = false
        for _, l in pairs(udp_listeners) do if l.sock == s then is_udp = true; break end end
        if not is_udp then
          for _, uc in pairs(udp_clients) do if uc.sock == s then is_udp = true; break end end
        end
        if is_udp then udp_readable(s) else tcp_read(s) end
      end
    end
    if w then
      for _, s in ipairs(w) do tcp_write(s) end
    end
  end)
  if not ok then
    log("loop error: " .. tostring(err))
    socket.sleep(0.5)
  end
end
